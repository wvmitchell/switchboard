# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "shellwords"
require "timeout"

module Switchboard
  # Starting switchboard at login: a macOS LaunchAgent that runs `switchboard boot` through
  # the user's login shell, so the tmux server it starts (and every sidebar, hook and restore
  # that server runs) sees the same environment as a terminal. Opt-in, Homebrew-only, and
  # written only by the installed binary; removed by any binary.
  #
  # zsh's login shell reads .zprofile but not .zshrc, so the variables switchboard itself
  # reads (where its config and state live, the agents' config dirs, a proxy) are captured
  # from the installing shell into the plist. PATH is captured too, minus anything inside a
  # project or a temporary folder, which could otherwise choose the tmux or git that runs
  # unattended at every login.
  module LoginItem
    LABEL = "com.github.wvmitchell.switchboard"
    SHELLS = %w[zsh bash fish sh].freeze
    FALLBACK_SHELL = "/bin/zsh"
    ENV_KEYS = %w[TMUX_TMPDIR XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_CACHE_HOME SWITCHBOARD_CONFIG
                  CLAUDE_CONFIG_DIR CODEX_HOME HTTPS_PROXY https_proxy NO_PROXY no_proxy].freeze
    SYSTEM_PATH = %w[/opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin /usr/bin /bin /usr/sbin /sbin].freeze
    SHELL_CHECK = 10       # seconds a login shell may take to start before install warns
    LOG_ROTATE = 1_048_576 # bytes: install moves a bigger boot.log to boot.log.1
    ORIGIN_FLAG = "--from-login-item"

    # A refusal or failure: its stable token, the message, and the fix.
    Problem = Struct.new(:token, :message, :fix, :exit, keyword_init: true)

    # Every token start at login can print, and its exit (reference-cli "start-at-login").
    EXIT = {
      "unknown-flag" => 2,
      "login-item-macos-only" => 1, "login-item-homebrew-only" => 1, "login-item-not-installed-bin" => 1,
      "login-item-disabled" => 1, "login-item-write-failed" => 1, "login-item-load-failed" => 1,
      "boot-failed" => 1, "restore-network-timeout" => 1
    }.freeze

    # The one stderr line for a problem, in delete's [token] ...; changed: ...; fix: ... shape.
    def self.line(problem, changed)
      "[#{problem.token}] #{problem.message}; changed: #{changed}; fix: #{problem.fix} " \
        "(reference-cli.md#start-at-login-#{problem.token})"
    end

    module_function

    def plist_path = File.join(Dir.home, "Library", "LaunchAgents", "#{LABEL}.plist")
    def log_path = Paths.state("SWITCHBOARD_BOOT_LOG", "boot.log")
    def domain = "gui/#{Process.uid}"
    def service = "#{domain}/#{LABEL}"
    def macos? = RUBY_PLATFORM.include?("darwin")

    # Every launchctl call goes through here: the test suite refuses one it didn't stub.
    def launchctl(*args)
      raise "launchctl called from a test without a stub" unless ENV["SWITCHBOARD_NO_LAUNCHCTL"].to_s.empty?

      Open3.capture3("launchctl", *args)
    rescue SystemCallError => e
      ["", e.message, nil]
    end

    # ---- the plist ----

    # The shell the item starts through: the user's, when it's one whose `-l -c` we know.
    def shell(login_shell = ENV["SHELL"].to_s)
      SHELLS.include?(File.basename(login_shell)) && File.executable?(login_shell) ? login_shell : FALLBACK_SHELL
    end

    # The variables switchboard reads that the installing shell sets.
    def captured_env(env = ENV)
      ENV_KEYS.filter_map { |k| [k, env[k]] unless env[k].to_s.empty? }.to_h
    end

    # The PATH the item starts with: the installing one without relative, empty, temporary or
    # project entries, then the system and Homebrew folders. [path, dropped entries].
    def login_path(path, untrusted_roots)
      kept, dropped = path.to_s.split(":").uniq.partition { |dir| trusted_dir?(dir, untrusted_roots) }
      [(kept + SYSTEM_PATH).uniq.join(":"), dropped.reject(&:empty?)]
    end

    def trusted_dir?(dir, untrusted_roots)
      return false if dir.empty? || !dir.start_with?("/")

      real = Paths.real_prefix(dir)
      untrusted_roots.none? { |root| real == root || real.start_with?("#{root}/") }
    end

    # Folders whose programs must never run unattended at login: every registered project,
    # the worktree root, and the temporary folders.
    def untrusted_roots(config)
      roots = config.projects.filter_map { |p| p["path"] } + [config.worktree_root, ENV["TMPDIR"], "/tmp", "/var/folders"]
      roots.compact.reject(&:empty?).map { |r| Paths.real_prefix(File.expand_path(r)) }.uniq
    end

    # The plist, as text: one function, so install's "is it current" and doctor's are the same.
    def plist(shell:, bin:, env:, log:)
      args = [shell, "-l", "-c", "exec #{Shellwords.escape(bin)} boot #{ORIGIN_FLAG}"]
      vars = { "LANG" => "en_US.UTF-8" }.merge(env)
      <<~XML
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>#{xml(LABEL)}</string>
        \t<key>ProgramArguments</key>
        \t<array>
        #{args.map { |a| "\t\t<string>#{xml(a)}</string>" }.join("\n")}
        \t</array>
        \t<key>EnvironmentVariables</key>
        \t<dict>
        #{vars.sort.map { |k, v| "\t\t<key>#{xml(k)}</key>\n\t\t<string>#{xml(v)}</string>" }.join("\n")}
        \t</dict>
        \t<key>RunAtLoad</key>
        \t<true/>
        \t<key>AbandonProcessGroup</key>
        \t<true/>
        \t<key>ProcessType</key>
        \t<string>Interactive</string>
        \t<key>StandardInPath</key>
        \t<string>/dev/null</string>
        \t<key>StandardOutPath</key>
        \t<string>#{xml(log)}</string>
        \t<key>StandardErrorPath</key>
        \t<string>#{xml(log)}</string>
        </dict>
        </plist>
      XML
    end

    def xml(str) = str.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")

    # The installed plist's fields, as plutil reads them, or nil.
    def read
      out, _err, status = Open3.capture3("plutil", "-convert", "json", "-o", "-", plist_path)
      status&.success? ? JSON.parse(out) : nil
    rescue StandardError
      nil
    end

    # The switchboard binary an installed item starts, from its -c line.
    def started_bin(data = read)
      line = data&.dig("ProgramArguments")&.last.to_s
      words = Shellwords.split(line)
      words.first == "exec" ? words[1] : nil
    rescue ArgumentError
      nil
    end

    # ---- state ----

    # :absent, :disabled (switched off in Login Items), :loaded or :not_loaded.
    def status
      return :absent unless File.exist?(plist_path)

      out, _err, st = launchctl("print-disabled", domain)
      return :disabled if st&.success? && out.match?(/"#{Regexp.escape(LABEL)}"\s*=>\s*(true|disabled)/)

      _out, _err, st = launchctl("print", service)
      st&.success? ? :loaded : :not_loaded
    end

    def gui_session?
      _out, _err, st = launchctl("print", domain)
      st&.success? ? true : false
    end

    # ---- on / off ----

    # Write and load the item. Returns [exit code, lines for stdout, problems for stderr].
    # `changed` in the result says whether the plist was written (the macOS-chain note prints
    # only then).
    def on(config, bin: ENV["SWITCHBOARD_BIN"].to_s)
      problem = refusal
      return [problem.exit, [], [problem], false] if problem

      lines = []
      path, dropped = login_path(ENV["PATH"], untrusted_roots(config))
      lines << "left out of the login item's PATH (inside a project or a temporary folder): #{dropped.join(', ')}" unless dropped.empty?
      lines << "tmux isn't on the login item's PATH (#{path}); install it with Homebrew" unless path.split(":").any? { |d| File.executable?(File.join(d, "tmux")) }
      sh = shell
      lines << "using #{sh} (#{ENV['SHELL']} isn't one of #{SHELLS.join(', ')})" if sh != ENV["SHELL"].to_s
      lines << "#{sh} -l -c true </dev/null didn't finish in #{SHELL_CHECK}s: something in your login files waits for input, and would hang every login" unless shell_returns?(sh)

      content = plist(shell: sh, bin: bin, env: captured_env.merge("PATH" => path), log: log_path)
      state = status
      return [0, lines + ["login item: already on (#{plist_path})"], [], false] if state == :loaded && current?(content)
      return [1, lines, [disabled_problem], false] if state == :disabled

      write(content)
      launchctl("bootout", service) if state == :loaded
      code, more, problems = load_now
      [code, lines + more, problems, true]
    rescue SystemCallError => e
      [1, [], [Problem.new(token: "login-item-write-failed", message: "couldn't write #{plist_path}: #{e.message}",
                           fix: "check that folder's permissions, then rerun `switchboard login-item on`", exit: 1)], false]
    end

    def refusal
      unless macos?
        return Problem.new(token: "login-item-macos-only", message: "start at login is macOS only",
                           fix: "drop --at-login", exit: 1)
      end
      unless Installer.homebrew?
        return Problem.new(token: "login-item-homebrew-only", message: "start at login needs the Homebrew install",
                           fix: "brew install wvmitchell/switchboard/switchboard && switchboard install --at-login", exit: 1)
      end
      return if Installer.installed_bin?

      Problem.new(token: "login-item-not-installed-bin", message: "start at login is written by the installed switchboard",
                  fix: "run `switchboard login-item on` from a plain shell, not this checkout", exit: 1)
    end

    def disabled_problem
      Problem.new(token: "login-item-disabled", message: "switchboard's login item is switched off in Login Items",
                  fix: "switch it on in System Settings > General > Login Items, then rerun `switchboard login-item on`", exit: 1)
    end

    def current?(content)
      File.read(plist_path) == content
    rescue SystemCallError
      false
    end

    def write(content)
      FileUtils.mkdir_p([File.dirname(plist_path), File.dirname(log_path)])
      rotate_log
      MarkerBlock.atomic_write(plist_path, content)
    end

    def rotate_log
      File.rename(log_path, "#{log_path}.1") if File.size?(log_path).to_i > LOG_ROTATE
    rescue SystemCallError
      nil
    end

    def load_now
      _out, err, st = launchctl("bootstrap", domain, plist_path)
      return [0, ["login item on: switchboard starts at login, and just started now if it wasn't running"], []] if st&.success?
      return [0, ["login item written; it loads at your next login (no login session here: #{err.strip})"], []] unless gui_session?

      [1, [], [Problem.new(token: "login-item-load-failed",
                           message: "launchctl bootstrap failed (#{st&.exitstatus}): #{err.strip}; the item is written and loads at your next login",
                           fix: "rerun `switchboard login-item on`, or log out and back in", exit: 1)]]
    end

    # Unload and remove the item and its boot files. Allowed from any binary. [code, lines].
    def off
      state = status
      return [0, ["login item: already off"]] if state == :absent

      _out, err, st = launchctl("bootout", service) if %i[loaded disabled].include?(state)
      FileUtils.rm_f([plist_path, BootStatus.path, log_path, "#{log_path}.1"])
      return [0, ["login item off: switchboard no longer starts at login"]] if st.nil? || st.success? || err.match?(/no such process|not find/i)

      [0, ["login item removed; launchctl bootout said: #{err.strip} (it's gone at your next login)"]]
    end

    # The installed plist rewritten for `bin`, keeping its shell, settings and log path, or nil
    # when there's no item (or it can't be read).
    def expected(data = read, bin: ENV["SWITCHBOARD_BIN"].to_s)
      args = data&.dig("ProgramArguments")
      return nil unless args.is_a?(Array) && args.first && data["StandardOutPath"]

      env = (data["EnvironmentVariables"] || {}).reject { |k, _| k == "LANG" }
      plist(shell: args.first, bin: bin, env: env, log: data["StandardOutPath"])
    end

    # An item that starts another binary than this one (an upgrade moved it), or written by an
    # older release in a different shape.
    def stale?
      return false unless File.exist?(plist_path)

      want = expected
      !want.nil? && !current?(want)
    end

    # [ok, what happened]: rewrite a stale item and reload it.
    def reensure
      want = expected or return [false, "couldn't read #{plist_path}; rerun `switchboard login-item on`"]
      state = status
      write(want)
      launchctl("bootout", service) if state == :loaded
      return [true, "updated (switched off in Login Items, so it stays off)"] if state == :disabled

      code, lines, problems = load_now
      code.zero? ? [true, "updated; #{lines.last}"] : [false, LoginItem.line(problems.first, "the item is rewritten")]
    rescue SystemCallError => e
      [false, "couldn't update #{plist_path}: #{e.message}"]
    end

    # Does a login shell start and exit with no terminal? One that waits on a prompt would
    # hang every login.
    def shell_returns?(sh, secs = SHELL_CHECK)
      pid = Process.spawn(sh, "-l", "-c", "true", in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
      Timeout.timeout(secs) { Process.wait(pid) }
      true
    rescue Timeout::Error
      reap(pid)
      false
    rescue SystemCallError
      false
    end

    def reap(pid)
      Process.kill("KILL", -pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end

    # The macOS settings a power-cut recovery also needs, none of which switchboard changes.
    def macos_chain_note
      <<~NOTE.chomp
        Coming back on its own after a power cut also needs, in macOS: "Start up automatically after a
        power failure" (Energy settings, or `sudo pmset -a autorestart 1`), and automatic login, which
        macOS allows only with FileVault off. Whether to turn FileVault off is your call: with it on, the
        Mac waits at the password screen after a power cut, and everything comes back once you log in.
        switchboard changes none of these.
      NOTE
    end
  end
end
