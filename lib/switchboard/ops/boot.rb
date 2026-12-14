# frozen_string_literal: true

module Switchboard
  # `switchboard boot`: everything a plain `switchboard` does to start, except attaching a
  # terminal. The login item runs it at login; a person can run it over ssh. It starts the
  # tmux server and home, hands any pending restore to a run that waits for the network as
  # long as it takes, and only then gives home its sidebar, so that sidebar's own start finds
  # the restore already running instead of starting one that doesn't wait.
  module Boot
    SIZE = [200, 50]   # no client to size the first windows: born roughly screen-sized
    TMUX_DEFAULT_SIZE = "80x24"
    SETTLE = 5         # seconds to wait for the restore to take its lock, and for home's sidebar

    module_function

    # Returns the exit code; one line on `out`, failures on `err`. `lan`, `in_server`,
    # `folders` and `holder` are the Local Network checks, the folder pass and the hold,
    # injectable for tests.
    def run(origin:, out: $stdout, err: $stderr, sleeper: ->(s) { sleep s }, lan: LanProbe.method(:check),
            in_server: LanProbe.method(:in_server), folders: method(:touch_folders), holder: method(:hold))
      launcher_id = ENV.delete(LoginItem::ID_VAR) # read, then kept out of every pane tmux starts
      ENV.delete(LoginItem::OPT_OUT_VAR)
      nonce = BootRequest.consume
      before = (launcher_id && BootStatus.last_login&.slice("server", "hold", "launcher")) || {}
      status = { "at" => Time.now.to_i, "origin" => origin.to_s, "outcome" => "starting", "nonce" => nonce }.compact
      BootStatus.write(status)
      return failed(status, "tmux isn't on PATH (#{ENV['PATH']})", err) unless tmux_on_path?

      # Panes inherit whoever started the server, so "found" means a server existed before
      # the check finished, with or without home.
      found = Tmux.server_identity
      check_lan(status, launcher_id, out, sleeper, lan) if launcher_id
      found ||= Tmux.server_identity
      ours = !found # from here on, a server that exists is one this run started
      settle = launcher_id ? ->(st) { verify_lan(st, out, in_server) } : ->(st) { st }
      code = start(status, found, out, err, sleeper, before, settle)
      folders.call(sleeper: sleeper) if nonce && launcher_id && code.zero?
      # Whatever the exit: a server this run started (a restore that didn't spawn, a sidebar
      # that didn't come up, an exception) still loses its access the moment the app exits.
      held(out, holder) if launcher_id && ours && Tmux.server_identity
      code
    rescue StandardError => e
      code = failed(status, "#{e.class}: #{e.message}", err)
      begin
        held(out, holder) if launcher_id && ours && Tmux.server_identity
      rescue StandardError
        nil
      end
      code
    end

    # `before`: the last login start's server and hold, kept while that server lives, so doctor
    # can still say its hold ended (a reload's bootout) after this run rewrites the record.
    # `settle` runs before the final write, which readiness takes as the result.
    def start(status, found, out, err, sleeper, before = {}, settle = ->(st) { st })
      if Tmux.has_session?(Tmux::HOME)
        status = status.merge(before.slice("server", "hold", "launcher")) if before["hold"] && before["server"] == Tmux.server_identity
        status = settle.call(status)
        restore = queue_restore(sleeper)
        return finish(status, "already_running", restore, out, "switchboard is already running; #{describe(restore)}")
      end

      created = Tmux.ensure_session(Tmux::HOME, Tmux.home_dir, command: Tmux.home_work_argv, size: SIZE)
      return failed(status, "couldn't create the home session", err) unless created || Tmux.has_session?(Tmux::HOME)

      size_windows
      restore = queue_restore(sleeper)
      Tmux.ensure_sidebar(Tmux::HOME)
      return failed(status, "home's sidebar didn't start", err, restore) unless settled(sleeper) { Tmux.window_sidebar_pane(Tmux::HOME) }

      status = status.merge("server_found" => true) if found
      status = settle.call(status)
      finish(status.merge("server" => Tmux.server_identity), "started", restore, out, "switchboard started; #{describe(restore)}")
    end

    def tmux_on_path? = ENV["PATH"].to_s.split(":").any? { |d| File.executable?(File.join(d, "tmux")) }

    # A server born with no client: let windows created later default to SIZE too, unless the
    # user's tmux.conf already chose a size.
    def size_windows
      current = `tmux -u show-options -gv default-size 2>/dev/null`.strip
      return unless current.empty? || current == TMUX_DEFAULT_SIZE

      system("tmux", "-u", "set-option", "-g", "default-size", SIZE.join("x"), out: File::NULL, err: File::NULL)
    end

    # "queued", "running" (another run has the lock) or "nothing_pending".
    def queue_restore(sleeper)
      return "nothing_pending" unless Restore.enabled? && (!Restore.previous.nil? || !Restore.pending.empty?)
      return "running" unless Restore.lock_free?

      had_previous = !Restore.previous.nil?
      since = Time.now
      Restore.spawn(:boot)
      settled(sleeper) { restore_started?(had_previous, since) } ? "queued" : "spawn_failed"
    end

    # The run holds its lock, or already did its work: a fast one can start and finish between
    # two looks at the lock.
    def restore_started?(had_previous, since)
      !Restore.lock_free? || (had_previous && Restore.previous.nil?) ||
        (File.exist?(Restore.last_file) && File.mtime(Restore.last_file) >= since)
    end

    def settled(sleeper)
      (SETTLE * 4).times do
        return true if yield

        sleeper.call(0.25)
      end
      yield ? true : false
    end

    def describe(restore)
      { "queued" => "bringing back what was running (it waits for the network first)",
        "running" => "a restore is already running", "nothing_pending" => "nothing to bring back",
        "spawn_failed" => "the restore didn't start: run `switchboard resume-all`" }.fetch(restore, restore)
    end

    # The record keeps boot's exit code: "started" with exit 1 means home came up but the
    # restore didn't start, which readiness must report as a failure.
    def finish(status, outcome, restore, out, line)
      code = restore == "spawn_failed" ? 1 : 0
      BootStatus.write(status.merge("outcome" => outcome, "restore" => restore, "finished" => Time.now.to_i, "exit" => code))
      out.puts line
      code
    end

    def failed(status, message, err, restore = nil)
      BootStatus.write(status.merge("outcome" => "failed", "error" => message, "restore" => restore,
                                    "finished" => Time.now.to_i, "exit" => 1).compact)
      # A launcher item reruns through launchd: a boot run by hand starts tmux outside Switchboard.app.
      rerun = status["lan"] ? "switchboard login-item on" : "switchboard boot"
      err.puts "[boot-failed] #{message}; changed: #{restore ? 'a restore was queued' : 'nothing past the tmux server'}; " \
               "fix: check `switchboard doctor`, then rerun `#{rerun}` (reference-cli.md#start-at-login-boot-failed)"
      1
    end

    # ---- the Local Network check (only for an item that runs through Switchboard.app) ----

    LAN_BUDGET = 15 # seconds to wait while macOS asks; a deliberate "Don't Allow" pays this each login
    SIGNALS = %w[TERM INT HUP].freeze
    LAN_WHAT = {
      "allowed" => "sessions started now may use your local network",
      "refused" => "this process may use your local network, but a test packet from the tmux server was refused (errno 65)",
      "undecided" => "macOS hasn't let Switchboard reach your local network yet (its prompt may be waiting, or it was denied)",
      "offline" => "no network yet, so Local Network wasn't checked",
      "unchecked" => "Local Network couldn't be checked"
    }.freeze
    LAN_FIX = {
      "undecided" => "answer the Local Network prompt on this Mac's screen (it reaches running sessions); if there's none, " \
                     "switch Switchboard off and on in System Settings > Privacy & Security > Local Network, which applies " \
                     "from the next start of the tmux server (log out and in, or restart tmux when nothing in it needs to " \
                     "keep running); then check with `switchboard doctor --lan`",
      "refused" => "run `switchboard doctor --lan`, which names what it can prove; a server switchboard didn't start at login " \
                   "has the access of whatever started it",
      "offline" => "once the network is up, run `switchboard doctor --lan`; if it reports a refused packet, see " \
                   "reference-cli.md#lan-check-undecided",
      "unchecked" => "run `switchboard doctor --lan` to check again"
    }.freeze

    # Before the server starts, so it's born after the user's answer: `lan` goes into the
    # status hash (waiting first, for readiness to report), so every later write keeps it.
    def check_lan(status, launcher_id, out, sleeper, lan)
      status["lan"] = { "outcome" => "waiting", "launcher_id" => launcher_id }
      BootStatus.write(status)
      result = trapping_signals(status) { lan.call(budget: LAN_BUDGET, sleeper: sleeper) }
      status["lan"] = result.merge("launcher_id" => launcher_id)
      BootStatus.write(status)
      out.puts lan_line(result)
    end

    def lan_line(result)
      outcome = result["outcome"]
      line = "[lan-#{outcome}] #{LAN_WHAT.fetch(outcome, outcome)}; waited #{result['waited']}s, errno #{result['errno'] || 'none'}"
      line += "; fix: #{LAN_FIX[outcome]}" if LAN_FIX[outcome]
      "#{line} (reference-cli.md#lan-check-#{outcome})"
    end

    # The boot process's answer says nothing about the server it then starts or finds (one
    # started from a terminal, or one whose launcher was booted out), so ask from inside it:
    # the server's definite answer settles allowed vs refused.
    # Returns the status with `lan` settled; the caller writes it.
    def verify_lan(status, out, in_server)
      lan = status["lan"] or return status
      word = in_server.call
      outcome = case word
                when "0" then "allowed"
                when "65" then lan["outcome"] == "allowed" ? "refused" : lan["outcome"]
                else lan["outcome"]
                end
      changed = outcome != lan["outcome"]
      lan = lan.merge("server" => word, "outcome" => outcome)
      lan = lan.merge("errno" => word.to_i) if changed
      out.puts lan_line(lan) if changed
      status.merge("lan" => lan)
    end

    # ---- the hold (only for a launcher item that started the server) ----

    # macOS 27 credits the server with Switchboard.app's Local Network permission only while
    # the app is alive, and the app lives exactly as long as its child: this process. So boot
    # ends by becoming a tiny shell that waits on the server (a `wait-for` client is no
    # attached client, and returns when the server exits). A TERM (bootout, logout) ends it
    # and its client, never the server; every end exits 0, so launchd's last exit reads clean.
    HOLD = 'trap \'kill "$c" 2>/dev/null; exit 0\' TERM INT HUP; tmux -u wait-for "$1" & c=$!; wait "$c"; exit 0'

    # Records the hold's pid and the launcher's (launchd's job pid), so doctor can tell this
    # hold from a later job of the same item.
    def held(out, holder)
      # The server too: a failed start's record has none, and every hold check keys on it.
      BootStatus.write(BootStatus.read.merge("hold" => Process.pid, "launcher" => Process.ppid, "server" => Tmux.server_identity))
      out.flush
      holder.call("sb-hold-#{Process.pid}")
    end

    def hold(channel)
      raise "the hold would replace a test process" unless ENV["SWITCHBOARD_NO_LAUNCHCTL"].to_s.empty?

      exec("/bin/sh", "-c", HOLD, "switchboard-hold", channel)
    end

    # A bootout during the wait ends boot with a signal Ruby's rescue never sees: record it
    # (keeping `lan`) so the status never stays "waiting", then die by it as before.
    def trapping_signals(status)
      old = SIGNALS.to_h { |sig| [sig, Signal.trap(sig) { |signo| stopped(status, signo) }] }
      yield
    ensure
      old&.each { |sig, handler| Signal.trap(sig, handler || "DEFAULT") }
    end

    def stopped(status, signo)
      BootStatus.write(status.merge("outcome" => "failed", "error" => "stopped by SIG#{Signal.signame(signo)} during the Local Network check",
                                    "finished" => Time.now.to_i, "exit" => 128 + signo))
      Signal.trap(signo, "DEFAULT")
      Process.kill(signo, Process.pid)
    end

    # ---- folder prompts at the keyboard (only for a reload someone is watching) ----

    PROTECTED = %w[Documents Desktop Downloads].freeze
    NETWORK_FS = %w[smbfs nfs afpfs webdav cifs].freeze
    FOLDER_BOUND = 10 # seconds: an unanswered folder prompt blocks the listing until it's answered

    # Lists (never reads) each registered project folder macOS protects, so its "Switchboard
    # would like to access…" prompt appears while someone is at the keyboard rather than at an
    # unattended login. One child for all of them, stopped at the first denial, and killed at
    # the bound so a waiting prompt or a dead mount can't outlive the reload.
    def touch_folders(sleeper:, dirs: protected_project_dirs, bound: FOLDER_BOUND)
      return if dirs.empty?

      pid = Process.spawn("/bin/sh", "-c", 'for d; do ls -- "$d" >/dev/null 2>&1 || exit 1; done', "sh", *dirs,
                          in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
      (bound * 10).ceil.times do
        return pid = nil if Process.wait(pid, Process::WNOHANG)

        sleeper.call(0.1)
      end
    rescue SystemCallError
      nil
    ensure
      # Also on a TERM mid-pass: the child has its own process group, so nothing else reaps it.
      kill_group(pid) if pid
    end

    def kill_group(pid)
      Process.kill("KILL", -pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end

    # Chosen by path alone: a stat of a folder whose prompt is unanswered, or on a dead mount,
    # would block boot itself, so only the bounded child touches the filesystem.
    def protected_project_dirs(projects = Config.new.projects, mounts: local_mounts)
      roots = PROTECTED.map { |d| File.join(Dir.home, d) }
      projects.filter_map { |p| p["path"] }.map { |d| File.expand_path(d) }.uniq.select do |dir|
        roots.any? { |r| dir == r || dir.start_with?("#{r}/") } || (dir.start_with?("/Volumes/") && mounts.call(dir))
      end
    rescue StandardError
      []
    end

    # Is the volume holding `dir` local? Network filesystems can hang a listing on a dead mount.
    def local_mounts
      table = `/sbin/mount 2>/dev/null`.lines.filter_map { |l| l.match(/ on (.+) \((\w+)/)&.captures }
      lambda do |dir|
        point, type = table.select { |m, _| dir == m || dir.start_with?("#{m}/") }.max_by { |m, _| m.length }
        point && !NETWORK_FS.include?(type)
      end
    end
  end
end
