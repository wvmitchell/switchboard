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

    # Returns the exit code; one line on `out`, failures on `err`.
    def run(origin:, out: $stdout, err: $stderr, sleeper: ->(s) { sleep s })
      status = { "at" => Time.now.to_i, "origin" => origin.to_s, "outcome" => "starting" }
      BootStatus.write(status)
      return failed(status, "tmux isn't on PATH (#{ENV['PATH']})", err) unless tmux_on_path?

      if Tmux.has_session?(Tmux::HOME)
        restore = queue_restore(sleeper)
        return finish(status, "already_running", restore, out, "switchboard is already running; #{describe(restore)}")
      end

      created = Tmux.ensure_session(Tmux::HOME, Tmux.home_dir, command: Tmux.home_work_argv, size: SIZE)
      return failed(status, "couldn't create the home session", err) unless created || Tmux.has_session?(Tmux::HOME)

      size_windows
      restore = queue_restore(sleeper)
      Tmux.ensure_sidebar(Tmux::HOME)
      return failed(status, "home's sidebar didn't start", err, restore) unless settled(sleeper) { Tmux.window_sidebar_pane(Tmux::HOME) }

      finish(status.merge("server" => Tmux.server_identity), "started", restore, out, "switchboard started; #{describe(restore)}")
    rescue StandardError => e
      failed(status, "#{e.class}: #{e.message}", err)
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

    def finish(status, outcome, restore, out, line)
      BootStatus.write(status.merge("outcome" => outcome, "restore" => restore, "finished" => Time.now.to_i))
      out.puts line
      restore == "spawn_failed" ? 1 : 0
    end

    def failed(status, message, err, restore = nil)
      BootStatus.write(status.merge("outcome" => "failed", "error" => message, "restore" => restore, "finished" => Time.now.to_i).compact)
      err.puts "[boot-failed] #{message}; changed: #{restore ? 'a restore was queued' : 'nothing past the tmux server'}; " \
               "fix: check `switchboard doctor`, then rerun `switchboard boot` (reference-cli.md#start-at-login-boot-failed)"
      1
    end
  end
end
