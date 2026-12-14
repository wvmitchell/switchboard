# frozen_string_literal: true

require "digest"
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
  #
  # The item starts through Switchboard.app, a frozen launcher, so macOS credits the tmux
  # server with that app's Local Network permission (a bare login shell can't hold one). The
  # plist records which launcher bytes it was written for (ID_VAR) or that the user opted out
  # (OPT_OUT_VAR); both are cross-version contracts.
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
    ID_VAR = "SWITCHBOARD_LAUNCHER_ID"
    OPT_OUT_VAR = "SWITCHBOARD_LAUNCHER"
    IDENTITY_VARS = [ID_VAR, OPT_OUT_VAR].freeze
    LAUNCHER_SUFFIX = "Switchboard.app/Contents/MacOS/Switchboard"
    SPAWN_FAILED = "[launcher-spawn-failed]"
    READY_DEADLINE = 45 # seconds: the 15s LAN wait, the login shell, boot's settles, the sidebar
    LC_UUID = 0x1b

    # A refusal or failure: its stable token, the message, and the fix.
    Problem = Struct.new(:token, :message, :fix, :exit, keyword_init: true)

    # Every token start at login can print, and its exit (reference-cli "start-at-login").
    EXIT = {
      "unknown-flag" => 2,
      "login-item-macos-only" => 1, "login-item-homebrew-only" => 1, "login-item-not-installed-bin" => 1,
      "login-item-disabled" => 1, "login-item-write-failed" => 1, "login-item-load-failed" => 1,
      "boot-failed" => 1, "restore-network-timeout" => 1, "launcher-spawn-failed" => 127, "launcher-missing" => 0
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

    # ---- the launcher ----

    # This install's Switchboard.app executable, at its stable (opt/) path, or nil.
    def launcher_path(root = Installer.repo_root)
      path = File.join(root, "launcher", LAUNCHER_SUFFIX)
      File.executable?(path) ? path : nil
    end

    # Is an argument the launcher? A suffix match, so an item whose app is gone still parses.
    def launcher?(arg) = arg.to_s.end_with?("/#{LAUNCHER_SUFFIX}")

    # The shell an item starts through, in either shape. An older release's rewrite of a
    # launcher item leaves `-l` where the shell was; that reads as the fallback shell, so the
    # next upgrade heals the item instead of writing a shell named `-l`.
    def shell_of(args)
      return args&.first unless launcher?(args&.first)

      args[1].to_s.empty? || args[1].start_with?("-") ? FALLBACK_SHELL : args[1]
    end

    # Which bytes macOS is asked about: the binary's per-slice LC_UUIDs (the identity the
    # permission follows; a re-sign keeps them) and Info.plist (an edit to it re-prompts).
    def revision(exe)
      uuids = macho_uuids(File.binread(exe))
      return nil if uuids.empty?

      info = File.binread(File.expand_path("../Info.plist", File.dirname(exe)))
      Digest::SHA256.hexdigest((uuids + [Digest::SHA256.hexdigest(info)]).join("\n"))
    rescue SystemCallError
      nil
    end

    # LC_UUID of each slice of a (universal) 64-bit Mach-O, read with no tools.
    def macho_uuids(bytes)
      if bytes[0, 4]&.unpack1("N") == 0xcafebabe
        (0...bytes[4, 4].unpack1("N")).flat_map { |i| macho_uuids(bytes[bytes[16 + (i * 20), 4].unpack1("N")..].to_s) }
      elsif bytes[0, 4]&.unpack1("V") == 0xfeedfacf
        pos = 32
        bytes[16, 4].unpack1("V").times do
          cmd, size = bytes[pos, 8].unpack("VV")
          return [bytes[pos + 8, 16].unpack1("H*").upcase] if cmd == LC_UUID
          return [] if size.to_i.zero?

          pos += size
        end
        []
      else
        []
      end
    rescue NoMethodError, TypeError, ArgumentError
      []
    end

    # The plist for a shell, binary and captured settings: through the launcher (with its
    # revision) unless opted out or the app is missing, which write today's shape.
    def render(shell:, bin:, env:, log:, opted_out:, launcher: launcher_path)
      rev = launcher && !opted_out ? revision(launcher) : nil
      ids = opted_out ? { OPT_OUT_VAR => "off" } : (rev ? { ID_VAR => rev } : {})
      plist(shell: shell, bin: bin, env: env.reject { |k, _| IDENTITY_VARS.include?(k) }.merge(ids), log: log, launcher: rev && launcher)
    end

    def opted_out?(data = read) = data&.dig("EnvironmentVariables", OPT_OUT_VAR) == "off"

    # :launcher, :opted_out, :old (the pre-feature shape, with this install's app present),
    # :missing (today's shape because the app is missing), or nil without an item.
    def shape(data = read)
      args = data&.dig("ProgramArguments") or return nil
      return :launcher if launcher?(args.first)
      return :opted_out if opted_out?(data)

      launcher_path ? :old : :missing
    end

    # The plist, as text: one function, so install's "is it current" and doctor's are the same.
    def plist(shell:, bin:, env:, log:, launcher: nil)
      args = [launcher, shell, "-l", "-c", "exec #{Shellwords.escape(bin)} boot #{ORIGIN_FLAG}"].compact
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

    # ---- the hold (Boot#held) ----

    # :live (the loaded job is the one boot recorded holding the running server), :lost (it
    # held this server, but launchd's job is gone or a later one), or nil (no hold for this
    # server). launchd's job pid is the launcher's, which boot recorded as its parent.
    def hold_state(boot = BootStatus.last_login)
      return nil unless boot&.dig("hold") && boot["server"] == Tmux.server_identity

      out, _err, st = launchctl("print", service)
      pid = st&.success? ? out[/^\tpid = (\d+)$/, 1].to_i : 0
      pid.positive? && pid == boot["launcher"].to_i ? :live : :lost
    end

    RELOAD_COST = "reloading it ends the running tmux server's Local Network access until your next login " \
                  "(macOS 27 credits it only while Switchboard.app runs)"

    # ---- on / off ----

    # Write and load the item. Returns [exit code, lines for stdout, problems for stderr].
    # `changed` in the result says whether the plist was written (the macOS-chain note prints
    # only then).
    # `launcher`: true (--launcher), false (--no-launcher), or nil to keep the item's choice,
    # so the fix lines that say "rerun `login-item on`" never undo an opt-out.
    def on(config, bin: ENV["SWITCHBOARD_BIN"].to_s, launcher: nil)
      problem = refusal
      return [problem.exit, [], [problem], false] if problem

      lines = []
      path, dropped = login_path(ENV["PATH"], untrusted_roots(config))
      lines << "left out of the login item's PATH (inside a project or a temporary folder): #{dropped.join(', ')}" unless dropped.empty?
      lines << "tmux isn't on the login item's PATH (#{path}); install it with Homebrew" unless path.split(":").any? { |d| File.executable?(File.join(d, "tmux")) }
      sh = shell
      lines << "using #{sh} (#{ENV['SHELL']} isn't one of #{SHELLS.join(', ')})" if sh != ENV["SHELL"].to_s
      lines << "#{sh} -l -c true </dev/null didn't finish in #{SHELL_CHECK}s: something in your login files waits for input, and would hang every login" unless shell_returns?(sh)

      before = read
      opted_out = launcher.nil? ? opted_out?(before) : !launcher
      content = render(shell: sh, bin: bin, env: captured_env.merge("PATH" => path), log: log_path, opted_out: opted_out)
      warnings = opted_out || launcher_path ? [] : [missing_problem]
      state = status
      if state == :loaded && current?(content) && loaded_current? != :stale && !last_start_failed?
        return [0, lines + ["login item: already on (#{plist_path})"], warnings, false]
      end
      return [1, lines, [disabled_problem], false] if state == :disabled

      lines << "login item: #{RELOAD_COST}" if state == :loaded && hold_state == :live
      write(content)
      gone = unload(state) and return [1, lines, warnings + [gone], true]
      nonce = BootRequest.write
      code, more, problems = load_now
      notes = lan_note(before, content, code.zero? && more.first&.start_with?("login item on") ? :loaded : :next_login)
      [code, lines + more + notes, warnings + problems, true, code.zero? && more.first&.start_with?("login item on") ? nonce : nil]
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

    def missing_problem
      Problem.new(token: "launcher-missing",
                  message: "Switchboard.app is missing at #{File.join(Installer.repo_root, 'launcher', LAUNCHER_SUFFIX)}, so sessions " \
                           "started at login won't reach your local network",
                  fix: "brew reinstall wvmitchell/switchboard/switchboard, then switchboard login-item on", exit: 0)
    end

    # Bootout the loaded job; a Problem if it's still registered afterwards.
    def unload(state)
      return nil unless state == :loaded

      launchctl("bootout", service)
      return nil unless status == :loaded

      Problem.new(token: "login-item-load-failed", message: "launchctl bootout left the old login item loaded; the new item is written",
                  fix: "rerun `switchboard login-item on`, or log out and back in", exit: 1)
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
      FileUtils.rm_f([plist_path, BootStatus.path, BootRequest.path, log_path, "#{log_path}.1"])
      return [0, ["login item off: switchboard no longer starts at login"]] if st.nil? || st.success? || err.match?(/no such process|not find/i)

      [0, ["login item removed; launchctl bootout said: #{err.strip} (it's gone at your next login)"]]
    end

    # The installed plist rewritten for `bin`, keeping its shell, settings and log path, or nil
    # when there's no item (or it can't be read).
    # An item always renders in the current shape (so a pre-feature item migrates), with the
    # current launcher revision (so new launcher bytes reload while someone is at the keyboard),
    # except an opted-out one, which stays opted out.
    def expected(data = read, bin: ENV["SWITCHBOARD_BIN"].to_s)
      args = data&.dig("ProgramArguments")
      return nil unless args.is_a?(Array) && args.first && data["StandardOutPath"]

      env = (data["EnvironmentVariables"] || {}).reject { |k, _| k == "LANG" }
      render(shell: shell_of(args), bin: bin, env: env, log: data["StandardOutPath"], opted_out: opted_out?(data))
    end

    # An item that starts another binary than this one (an upgrade moved it), or written by an
    # older release in a different shape.
    def stale?
      return false unless File.exist?(plist_path)

      want = expected
      !want.nil? && !current?(want)
    end

    # Should `upgrade` rewrite or reload the item? Only a Homebrew install's own binary does (a
    # clone first on PATH must never take over the item); and only for a stale plist, or a
    # registration that isn't what's on disk: a loaded job that differs, or an enabled item a
    # failed migration left unloaded while someone is logged in.
    def refreshable?
      return false unless Installer.homebrew? && Installer.installed_bin? && File.exist?(plist_path)
      return true if stale?

      case status
      # A reload deferred for a live hold isn't unfinished: the next login loads the file.
      when :loaded then loaded_current? == :stale && hold_state != :live
      when :not_loaded then gui_session?
      else false
      end
    end

    # [ok, what happened, notes, stderr lines]: rewrite the item in the current shape and reload it.
    def reensure
      before = read
      want = expected(before) or return [false, "couldn't read #{plist_path}; rerun `switchboard login-item on`", [], []]
      state = status
      warnings = opted_out?(before) || launcher_path ? [] : [LoginItem.line(missing_problem, "the item is rewritten in today's shape")]
      write(want)
      # An unattended reload would cut a held server off: the file is written, and the next
      # login loads it (an explicit `login-item on` reloads now, and says what it costs).
      if state == :loaded && hold_state == :live
        return [true, "updated for your next login; not reloaded now, since #{RELOAD_COST}; `switchboard login-item on` " \
                      "reloads it now anyway", [], warnings]
      end
      gone = unload(state) and return [false, LoginItem.line(gone, "the item is rewritten"), [], warnings]
      return [true, "updated (switched off in Login Items, so it stays off)", lan_note(before, want, :disabled), warnings] if state == :disabled

      BootRequest.write
      code, lines, problems = load_now
      return [false, LoginItem.line(problems.first, "the item is rewritten"), [], warnings] unless code.zero?

      [true, "updated; #{lines.last}", lan_note(before, want, lines.last.start_with?("login item on") ? :loaded : :next_login), warnings]
    rescue SystemCallError => e
      [false, "couldn't update #{plist_path}: #{e.message}", [], []]
    end

    # ---- what launchd has loaded ----

    # :current, :stale or :unknown: is the loaded job the plist on disk? Arguments and the whole
    # environment are compared here and never printed (a captured proxy URL can hold a
    # password). launchctl's print format isn't documented, so one this can't read is :unknown,
    # and callers fall back to the plist on disk: an unrecognized shape is no signal.
    def loaded_current?(data = read)
      out, _err, st = launchctl("print", service)
      return :unknown unless st&.success? && data

      args = print_block(out, "arguments") or return :unknown
      return :stale unless args == data["ProgramArguments"]

      env = print_block(out, "environment")&.to_h { |l| l.split(" => ", 2) } or return :unknown
      want = data["EnvironmentVariables"] || {}
      # Every key we manage, so one the new plist dropped but launchd still holds is stale too.
      (ENV_KEYS + IDENTITY_VARS + want.keys).uniq.all? { |k| env[k] == want[k] } ? :current : :stale
    end

    def print_block(out, name)
      m = out.match(/^\t#{name} = \{\n(.*?)^\t\}/m) or return nil
      m[1].lines.map { |l| l.chomp.sub(/\A\t\t/, "") }
    end

    # Did the item's last start fail? A failed boot record, or the launcher's own spawn
    # failure as the log's last word (zsh exits 126/127 too, so the code alone proves nothing).
    # A SIGTERM from a bootout or a logout isn't a failure.
    def last_start_failed?
      BootStatus.last_login&.dig("outcome") == "failed" || spawn_failed?
    end

    def spawn_failed?
      File.read(log_path).lines.map(&:strip).reject(&:empty?).last.to_s.start_with?(SPAWN_FAILED)
    rescue SystemCallError
      false
    end

    # ---- after a reload ----

    # Wait for this launch's boot (the record carrying `nonce`), up to the deadline.
    # [exit code, lines for stdout, lines for stderr].
    def await_ready(nonce, deadline: READY_DEADLINE, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                    sleeper: ->(s) { sleep s })
      start = clock.call
      loop do
        rec = BootStatus.last_login
        return ready(rec) if rec && rec["nonce"] == nonce && rec["outcome"] != "starting"

        code = exited_with
        if code && code != 0
          return [1, [], ["start at login exited #{code} before switchboard started; changed: the item is written and loaded; " \
                          "fix: check `switchboard doctor` (log: #{log_path})"]]
        end
        if clock.call - start >= deadline
          return [0, ["start at login: still starting (it may be waiting on the Local Network prompt on this Mac's screen); " \
                      "check with `switchboard login-item status`"], []]
        end

        sleeper.call(0.5)
      end
    end

    # The job's last exit code once it has exited since loading, else nil.
    def exited_with
      out, _err, st = launchctl("print", service)
      return nil unless st&.success?

      out[/^\s*last exit code = (-?\d+)/, 1]&.to_i
    end

    def ready(rec)
      lan = lan_clause(rec["lan"])
      if rec["outcome"] == "failed"
        return [1, [], ["[boot-failed] #{rec['error']}; changed: the item is written and loaded; fix: check `switchboard doctor`, " \
                        "then rerun `switchboard login-item on` (reference-cli.md#start-at-login-boot-failed)"]]
      end
      if rec["exit"].to_i != 0
        return [1, [], ["[boot-failed] home came up, but the restore didn't start; changed: the item is written and loaded; " \
                        "fix: run `switchboard resume-all` (reference-cli.md#start-at-login-boot-failed)"]]
      end
      if rec["outcome"] == "already_running" || rec["server_found"]
        what = "start at login: a tmux server was already running, so its sessions keep whatever Local Network access that server has"
        return [0, [[what, lan].compact.join("; ")], []]
      end
      [0, [["start at login: running in the background; run `switchboard` to attach", lan].compact.join("; ")], []]
    end

    def lan_clause(lan)
      case lan&.dig("outcome")
      when nil then nil
      when "allowed" then "Local Network: allowed"
      when "refused" then "Local Network: refused in the tmux server (errno 65); run `switchboard doctor --lan` for the fix"
      when "undecided"
        "Local Network: undecided after #{lan['waited']}s (answer the prompt on this Mac's screen, or switch Switchboard off and on " \
          "in System Settings > Privacy & Security > Local Network)"
      when "offline" then "Local Network: not checked (no network yet)"
      else "Local Network: couldn't be checked (errno #{lan['errno'] || 'none'}); run `switchboard doctor --lan`"
      end
    end

    # What the user should expect after a reload, only when the shape or the launcher changed
    # (never on a plain bin-path rewrite), worded by what the load did.
    def lan_note(before, after, load)
      was = before&.dig("ProgramArguments")&.first
      now = after[%r{<string>([^<]*/#{Regexp.escape(LAUNCHER_SUFFIX)})</string>}, 1]
      return [] unless now

      old_id = before&.dig("EnvironmentVariables", ID_VAR)
      new_id = after[%r{<key>#{ID_VAR}</key>\s*<string>([^<]+)</string>}, 1]
      return [] if launcher?(was) && old_id == new_id

      ask = { loaded: "allow \"Switchboard\" if macOS asks now (the prompt is on this Mac's own screen)",
              next_login: "macOS asks at your next login, on this Mac's own screen",
              disabled: "the item is switched off in Login Items, so nothing asks until it's on" }.fetch(load)
      ["Local Network: sessions started at login now go through Switchboard.app; #{ask}. They get local network access " \
       "from the next login. macOS's \"can run in the background\" notice and any folder prompts now name Switchboard " \
       "too. If something can't reach your network: docs/howto-install-and-upgrade.md#no-route-to-host-after-login-errno-65"]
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
