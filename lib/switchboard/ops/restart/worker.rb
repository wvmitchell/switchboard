# frozen_string_literal: true

require "fileutils"
require "time"

module Switchboard
  module Restart
    # A request for a run: which sessions (`all`), and who asked (the session to restart
    # last; it's usually the monitor that ran the command). One file each, bound to a tmux
    # server: a worker serves only the server its caller runs on.
    module Requests
      module_function

      def dir = File.join(Restart.dir, ".requests")

      # The server's socket path ($TMUX names it inside tmux; outside, tmux's default socket), so a
      # run from a plain terminal and one inside tmux share one worker for one server.
      def socket
        s = ENV["TMUX"].to_s.split(",").first.to_s
        s = File.join(ENV["TMUX_TMPDIR"].to_s.empty? ? "/tmp" : ENV["TMUX_TMPDIR"], "tmux-#{Process.uid}", "default") if s.empty?
        Paths.real_or_self(s)
      end

      def prefix(socket) = KeyedMarkerStore.key(socket)

      # The request's file, or nil when it couldn't be written.
      def write(socket, all:, initiator: nil)
        name = "#{prefix(socket)}-#{Process.pid}-#{rand(2**32).to_s(16)}"
        who = initiator && { "pid" => initiator[:pid], "proc_start" => initiator[:proc_start] }
        body = JSON.generate("all" => all, "initiator" => who, "socket" => socket)
        KeyedMarkerStore.write!(dir, name, body).nil? ? File.join(dir, name) : nil
      end

      def files(socket) = Dir.glob(File.join(dir, "#{prefix(socket)}-*")).reject { |f| f.end_with?(".tmp") }

      def pending?(socket) = files(socket).any?

      # Every waiting request, removed as it's read.
      def take(socket)
        files(socket).filter_map do |f|
          data = JSON.parse(File.read(f))
          File.delete(f)
          data.is_a?(Hash) ? data : nil
        rescue StandardError
          FileUtils.rm_f(f)
          nil
        end
      end
    end

    # The detached run (`switchboard restart-stale-worker`): one per tmux server, holding a
    # flock for its whole life. Each pass re-plans from the sessions files and visits every
    # session it still owes an attempt. The first restart is a canary: until one confirms,
    # only one session is in flight, and if it can't be confirmed the run stops. The session
    # that asked goes last. A busy session yields its turn; each has an hour from its first
    # visit, then an Outcome. TERM stops it before its next key.
    module Worker
      FAST = 2
      FAST_FOR = 300
      SLOW_CAP = 30
      RETRIES = 1 # one more /restart after an unconfirmed one, then an Outcome

      module_function

      def dir = File.join(Restart.dir, ".workers")
      def state_file(socket) = File.join(dir, "#{Requests.prefix(socket)}.json")
      def lock_file(socket) = File.join(dir, "#{Requests.prefix(socket)}.lock")
      def error_log = File.join(Restart.dir, "worker-error.log")

      # The live worker's state for this server, or nil. ps failing counts as live.
      def running(socket)
        data = JSON.parse(File.read(state_file(socket)))
        return nil unless data.is_a?(Hash) && data["pid"].is_a?(Integer)

        ProcessIdentity.identity(data["pid"], data["proc_start"]) == :different ? nil : data
      rescue StandardError
        nil
      end

      def try_lock(socket)
        FileUtils.mkdir_p(dir)
        f = File.open(lock_file(socket), File::RDWR | File::CREAT, 0o600)
        return f if f.flock(File::LOCK_EX | File::LOCK_NB)

        f.close
        nil
      end

      # The CLI's side, after it wrote `request`: start a worker when none holds the lock,
      # else join the one running. A worker closing down re-checks for requests under its
      # lock after it says so (`closing`), so a request written while it isn't closing is
      # always seen, and one written while it is waits for the lock to free up.
      def hand_off(socket, request, spawn:, wait: 2.0, sleeper: ->(s) { sleep(s) })
        stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
        loop do
          if (lock = try_lock(socket))
            lock.close
            spawn.call or return [:failed, "couldn't start `switchboard restart-stale-worker`"]
            return started?(socket, request, stop + wait, sleeper) ? [:started] : [:failed, "it didn't report in within #{wait.to_i} s"]
          end
          st = running(socket)
          return [:joined] if (st && !st["closing"]) || !File.exist?(request)
          return [:failed, "a worker holds the lock but isn't answering"] if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= stop

          sleeper.call(0.05)
        end
      end

      def started?(socket, request, deadline, sleeper)
        until Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          return true if running(socket) || !File.exist?(request)

          sleeper.call(0.05)
        end
        false
      end

      def stop!
        @stop = true
      end

      def stopping? = @stop == true

      # Returns why it ended: :done, :stopped (TERM), :busy (another worker has the
      # lock), :canary_failed, :unreadable (couldn't plan for the whole ceiling) or :error.
      def run(socket, workspaces:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
              sleeper: ->(s) { Restart.pause(s) })
        lock = try_lock(socket) or return :busy
        @stop = false
        run_passes(socket, workspaces, clock, sleeper)
      rescue StandardError => e
        fail_run(e)
        :error
      ensure
        FileUtils.rm_f(state_file(socket)) if lock
        lock&.close
      end

      def run_passes(socket, workspaces, clock, sleeper)
        @owed = []
        scope_all = false
        initiator = nil
        progress = {}
        start = clock.call
        ceiling = Restart.setting("CEILING", 3600)
        sweep
        loop do
          Requests.take(socket).each do |r|
            scope_all ||= r["all"] == true
            initiator ||= r["initiator"]
          end
          plan = Restart.plan(workspaces.call, all: scope_all)
          if plan.error
            write_state(socket, [], progress, ceiling, closing: false) # still here, for --status and --stop
            return :unreadable if clock.call - start >= ceiling
          else
            plan.skipped.each { |e| Outcome.record(e, e.reason) }
            return :canary_failed if canary_left?(progress, plan)

            @owed = plan.owed.reject { |e| progress.dig(e.key, :done) }
            write_state(socket, @owed, progress, ceiling, closing: false)
            return :stopped if stopping?

            if @owed.empty?
              write_state(socket, @owed, progress, ceiling, closing: true)
              next if Requests.pending?(socket)

              sweep
              return :done
            end
            return :canary_failed if pass(order(@owed, initiator), progress, ceiling, clock, socket) == :canary_failed
          end
          sleeper.call(clock.call - start >= FAST_FOR ? SLOW_CAP : FAST)
        end
      end

# The canary is the session sent /restart before any confirmed. It's held across passes, not
# found in each plan: one that drops out of the plan without confirming (it exited, or RC came
# on) ends the run, unless its version moved after all. True when the run must stop.
def canary_left?(progress, plan)
  return false if progress.values.any? { |p| p[:confirmed] }

  key, prog = progress.find { |_, p| p[:tries].positive? && !p[:done] }
  return false if prog.nil? || plan.owed.any? { |e| e.key == key }

  e = prog[:entry]
  if ProcessIdentity.identity(e.pid, e.proc_start) == :different
    finish(e, prog, :lost_after_restart)
    return true
  end
  now = Restart.parse_version(PaneKeys.current(e.pid)&.[](:version))
  if now && now > e.running
    Outcome.forget(e.key)
    prog[:done] = prog[:confirmed] = true
    return false
  end
  finish(e, prog, :canary_failed)
  true
end

      # The asker last: only once everything else is done.
      def order(owed, initiator)
        others = owed.reject { |e| initiator && e.pid == initiator["pid"] && e.proc_start == initiator["proc_start"] }
        (others.empty? ? owed : others).sort_by { |e| e.label.to_s }
      end

      def pass(entries, progress, ceiling, clock, socket)
        canary = progress.values.any? { |p| p[:confirmed] }
        # Until one confirms, a session already sent /restart is the canary, and only it is visited.
        trying = canary ? nil : entries.find { |e| (p = progress[e.key]) && p[:tries].positive? && !p[:done] }
        (trying ? [trying] : entries).each do |e|
          return :stopped if stopping?

          prog = progress[e.key] ||= { first: clock.call, first_at: Time.now.to_i, tries: 0, entry: e }
          if clock.call - prog[:first] >= ceiling
            if prog[:tries].positive? && !canary # the canary never got its retry: stop, don't move on
              finish(e, prog, :canary_failed)
              return :canary_failed
            end
            Outcome.record(e, :start_ceiling, prog[:last]&.to_s)
            prog[:done] = true
            next
          end
          prog[:last] = :visiting # --status names the session in hand, not "queued"
          write_state(socket, @owed, progress, ceiling, closing: false)
          sent = false
          result = Claude.restart(e, on_send: lambda {
            sent = true
            prog[:tries] += 1
          })
          prog[:last] = result
          return :canary_failed if settle(e, prog, result, canary) == :canary_failed

          canary ||= prog[:confirmed]
          return :waiting if sent && !canary # one session in flight until the first confirms
        end
        :waiting
      end

      def settle(entry, prog, result, canary)
        case result
        when :confirmed
          Outcome.forget(entry.key)
          prog[:done] = prog[:confirmed] = true
        # A canary that dies or sticks in its prompt stops the run like one that never confirms:
        # a broken update must not walk the fleet one session at a time.
        when :lost, :failed_send
          finish(entry, prog, result == :lost ? :lost_after_restart : :failed_send)
          return :canary_failed unless canary
        when :gone, :rc
          if prog[:tries].positive? && !canary # the canary exited, or RC came on, before it confirmed
            finish(entry, prog, result == :gone ? :lost_after_restart : :canary_failed)
            return :canary_failed
          end
          prog[:done] = true
        when :unconfirmed
          return unless prog[:tries] > RETRIES

          finish(entry, prog, canary ? :restart_unconfirmed : :canary_failed)
          return :canary_failed unless canary
        end
        nil
      end

      def finish(entry, prog, kind)
        Outcome.record(entry, kind)
        prog[:done] = true
      end

      # Only the worker deletes Outcomes: the rows that no longer hold.
      def sweep
        Outcome.all.reject { |o| Outcome.holds?(o) }.each { |o| Outcome.forget(o["key"]) }
      end

      def write_state(socket, owed, progress, ceiling, closing:)
        rows = owed.map do |e|
          p = progress[e.key]
          { "label" => e.label, "pane" => e.pane, "running" => e.running.to_s, "target" => e.target.to_s,
            "step" => p ? (p[:last] || :waiting).to_s : "queued",
            "since" => p&.[](:first_at), "deadline" => p && p[:first_at] + ceiling.to_i }
        end
        data = { "pid" => Process.pid, "proc_start" => ProcessIdentity.start_of(Process.pid), "version" => VERSION,
                 "closing" => closing, "at" => Time.now.to_i, "sessions" => rows }
        MarkerBlock.atomic_write(state_file(socket), JSON.generate(data), mode: 0o600, follow: false)
      end

      # The class, message and a short backtrace, never screen text; and an Outcome for every
      # session the run still owed.
      def fail_run(error)
        trace = (error.backtrace || []).first(8).map { |l| "  #{l.sub(Dir.home, '~')}" }
        MarkerBlock.atomic_write(error_log, "switchboard #{VERSION} #{Time.now.utc.iso8601}\n#{error.class}: #{error.message}\n#{trace.join("\n")}\n",
                                 mode: 0o600, follow: false)
        (@owed || []).each { |e| Outcome.record(e, :worker_error) }
      rescue StandardError
        nil
      end
    end
  end
end
