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
        Paths.real_prefix(s)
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

      TTL = 600 # a request older than this was a worker's that stopped early: never a new run's

      # Every waiting request, removed as it's read. One older than TTL is dropped unread, so an
      # old `--all` never widens a later run.
      def take(socket, now: Time.now)
        files(socket).filter_map do |f|
          fresh = now - File.mtime(f) <= TTL
          data = fresh ? JSON.parse(File.read(f)) : nil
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

      # Returns why it ended: :done, :idle (nothing was asked of it), :stopped (TERM), :busy
      # (another worker has the lock), :canary_failed, :unreadable (couldn't plan for the
      # whole ceiling) or :error.
      def run(socket, workspaces:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
              sleeper: ->(s) { Restart.pause(s) })
        lock = try_lock(socket) or return :busy
        @stop = false
        run_passes(socket, workspaces, clock, sleeper)
      rescue StandardError => e
        fail_run(e)
        :error
      ensure
        notify_left_off if lock
        FileUtils.rm_f(state_file(socket)) if lock
        lock&.close
      end

      def run_passes(socket, workspaces, clock, sleeper)
        @owed = []
        @left_off = []
        @rc_halt = false
        scope_all = false
        initiator = nil
        progress = {}
        probes = {}
        error_since = nil
        ceiling = Restart.setting("CEILING", 3600)
        start = clock.call
        RemoteControl.take_over
        sweep
        first = true
        asked = false
        stop = nil
        loop do
          # Stopping (a failed canary, an hour unable to plan): first finish every session whose
          # RC this run turned off. Only --stop leaves one off, and doctor names it.
          if stop
            return :stopped if stopping?

            @owed = held_entries(socket)
            write_state(socket, @owed, progress, ceiling, closing: @owed.empty?)
            return stop if @owed.empty?

            pass(@owed, progress, ceiling, clock, socket)
            sleeper.call(FAST)
            next
          end

          requests = Requests.take(socket)
          # Spawned for a request that's gone (its caller gave up waiting) and no RC session to
          # finish: nothing was asked, so nothing is typed.
          return :idle if first && requests.empty? && RemoteControl::Pending.all.none? { |r| RemoteControl::Pending.ours?(r) }

          first = false
          asked ||= requests.any?
          requests.each do |r|
            scope_all ||= r["all"] == true
            initiator ||= r["initiator"]
          end
          requeue(progress) if requests.any?
          plan = Restart.plan(workspaces.call, all: scope_all, probes: probes)
          if plan.error
            write_state(socket, @owed, progress, ceiling, closing: false) # still here, for --status and --stop
            return :stopped if stopping?

            error_since ||= clock.call
            stop = give_up(:unreadable) if clock.call - error_since >= ceiling
            unless stop || (held = held_entries(socket)).empty? # can't plan, but RC we turned off can't wait
              planned, @owed = @owed, held
              pass(held, progress, ceiling, clock, socket)
              @owed = planned
            end
          else
            error_since = nil
            plan.skipped.each { |e| Outcome.record(e, e.reason) }
            forget_caught_up(plan, progress)
            if canary_left?(progress, plan)
              stop = :canary_failed
              next
            end

            halt_rc(plan, progress, clock) if @rc_halt
            @owed = plan.owed.reject { |e| progress.dig(e.key, :done) }
            @owed.select! { |e| RemoteControl.rc_off?(e) } unless asked # nobody asked: only finish RC we turned off
            # RC we turned off stays owed even when this plan couldn't place its session.
            held_entries(socket).each { |h| @owed << h unless @owed.any? { |e| e.key == h.key } }
            write_state(socket, @owed, progress, ceiling, closing: false)
            return :stopped if stopping?

            if @owed.empty?
              write_state(socket, @owed, progress, ceiling, closing: true)
              next if Requests.pending?(socket)

              sweep
              return :done
            end
            stop = :canary_failed if pass(order(@owed, initiator, progress), progress, ceiling, clock, socket) == :canary_failed
          end
          sleeper.call(clock.call - start >= FAST_FOR ? SLOW_CAP : FAST)
        end
      end

      # Sessions whose RC this worker's server has off by our hand, live, read from Pending (the
      # record that outlasts a plan that can't place them).
      def held_entries(socket)
        RemoteControl::Pending.all.filter_map do |r|
          next unless RemoteControl::Pending.ours?(r) && (r["socket"] || socket) == socket
          next if ProcessIdentity.identity(r["pid"], r["proc_start"]) == :different

          RemoteControl::Pending.entry(r)
        end
      end

      # After a reconnect fails, no other RC session is touched this run: only the failed one
      # is still retried. The rest are left as they are (still listed by the next run).
      def halt_rc(plan, progress, clock)
        plan.owed.each do |e|
          next unless rc_work?(e, progress) && !progress.dig(e.key, :rc_failed)
          next if RemoteControl.rc_off?(e) # RC-off by our hand: it must be finished

          (progress[e.key] ||= { first: clock.call, first_at: Time.now.to_i, tries: 0, entry: e, group: group(e) })[:done] = true
        end
      end

      # A session now on its target has nothing left to report, except Remote Control left off,
      # reported until it's back whatever the version.
      def forget_caught_up(plan, progress)
        Array(plan.current_keys).each do |k|
          next if progress.dig(k, :done)

          row = Outcome.read(k)
          Outcome.forget(k) if row && !(Outcome::RC_OFF.include?(row["kind"]) && Outcome.holds?(row))
        end
      end

      # Planning failed for the whole ceiling: every session still owed gets an Outcome, so the
      # run never ends looking like a success.
      def give_up(reason)
        @owed.each { |e| Outcome.record(e, :worker_error, "couldn't read the sessions or tmux for an hour") }
        reason
      end

      # A rerun that joins the worker asks again for sessions this run gave up on: a cleared
      # prompt, a busy hour, an unconfirmed restart.
      def requeue(progress)
        progress.reject! { |_, p| p[:done] && p[:retryable] }
      end

      # A canary per install: sessions started from one launcher, behind one target. Until one
      # of them confirms, only one is in flight; another install's success proves nothing.
      def group(entry) = [entry.binary.to_s, entry.target.to_s]

      def confirmed?(progress, entry) = progress.values.any? { |p| p[:confirmed] && p[:group] == group(entry) }

      # The canary is the session sent /restart before any of its install confirmed. It's held
      # across passes, not found in each plan: one that drops out of the plan without
      # confirming (it exited, or RC came on) ends the run, unless it reached its target after
      # all. True when the run must stop.
      def canary_left?(progress, plan)
        progress.each do |key, prog|
          next unless prog[:tries].positive? && !prog[:done] && !confirmed?(progress, prog[:entry])
          next if plan.owed.any? { |e| e.key == key }

          e = prog[:entry]
          if ProcessIdentity.identity(e.pid, e.proc_start) == :different
            finish(e, prog, :lost_after_restart)
            return true
          end
          if Claude.reached?(PaneKeys.current(e.pid), e)
            Outcome.forget(e.key)
            prog[:done] = prog[:confirmed] = true
            next
          end
          finish(e, prog, :canary_failed)
          return true
        end
        false
      end

      # Sessions without Remote Control first, then RC sessions one at a time (the one already
      # RC-off first; none at all once a reconnect failed), and the asker last: only once
      # everything else is done.
      def order(owed, initiator, progress = {})
        asker = ->(e) { initiator && e.pid == initiator["pid"] && e.proc_start == initiator["proc_start"] }
        # A session whose RC we turned off comes first, even the asker's (it's someone's phone),
        # and while it's off no other RC session is touched. Sessions without RC go on beside it.
        active = owed.find { |e| RemoteControl.rc_off?(e) || progress.dig(e.key, :rc_failed) }
        others = owed.reject(&asker)
        list = others.empty? ? owed : others
        plain, rc = list.partition { |e| !rc_work?(e, progress) }
        plain = plain.sort_by { |e| e.label.to_s }
        picked = if active then [active] + (plain - [active])
                 elsif !plain.empty? then plain
                 elsif @rc_halt then []
                 else [rc.min_by { |e| e.label.to_s }]
                 end
        # An install's canary in flight is always in the pass (its install waits on it), even if
        # it has since gained RC; after the RC-off session, which stays first.
        inflight = owed.select { |e| (p = progress[e.key]) && p[:tries].to_i.positive? && !p[:done] && !confirmed?(progress, e) }
        (picked.first(active ? 1 : 0) + inflight + picked).uniq(&:key)
      end

      def rc_work?(entry, progress) = entry.rc || progress.dig(entry.key, :rc_failed) ||
                                      RemoteControl::Pending.read(entry.key)&.[]("had_rc")

      def pass(entries, progress, ceiling, clock, socket)
        # An install's canary in flight, wherever this pass's order put it (or left it out).
        trying = {}
        owed = Array(@owed).map(&:key)
        progress.each do |key, p|
          next unless owed.include?(key) && p[:tries].positive? && !p[:done] && !confirmed?(progress, p[:entry])

          trying[p[:group]] ||= p[:entry]
        end
        trying = trying.to_h { |g, e| [g, entries.find { |x| x.key == e.key } || e] }
        # A session whose RC we turned off is always finished, canary or not; while it's off, no
        # other session's RC is touched.
        held = Array(@owed).find { |e| RemoteControl.rc_off?(e) }
        visit = entries.select do |e|
          confirmed?(progress, e) || trying[group(e)].nil? || trying[group(e)].key == e.key || held&.key == e.key
        end
        rc_visited = false
        visit.each do |e|
          return :stopped if stopping?
          next if rc_visited && rc_work?(e, progress)
          next if !confirmed?(progress, e) && trying[group(e)] && trying[group(e)].key != e.key && held&.key != e.key
          next if held && held.key != e.key && rc_work?(e, progress)

          prog = progress[e.key] ||= { first: clock.call, first_at: Time.now.to_i, tries: 0, entry: e, group: group(e) }
          canary = confirmed?(progress, e)
          # The start deadline holds until RC is off; from then RemoteControl's own clocks run.
          if clock.call - prog[:first] >= ceiling && !RemoteControl.rc_off?(e)
            if prog[:tries].positive? && !canary # the canary never got its retry: stop, don't move on
              finish(e, prog, :canary_failed)
              return :canary_failed
            end
            Outcome.record(e, :start_ceiling, prog[:last]&.to_s)
            prog[:done] = prog[:retryable] = true
            next
          end
          prog[:last] = :visiting # --status names the session in hand, not "queued"
          write_state(socket, @owed, progress, ceiling, closing: false)
          sent = false
          on_send = lambda {
            sent = true
            prog[:tries] += 1
          }
          result = rc_work?(e, progress) ? RemoteControl.visit(e, on_send: on_send) : Claude.restart(e, on_send: on_send)
          prog[:last] = result
          return :canary_failed if settle(e, prog, result, canary) == :canary_failed

          # One in flight per install until its first confirms; one RC session at a time.
          trying[group(e)] = e if sent && !prog[:confirmed]
          rc_visited = true if rc_work?(e, progress) # one RC session per pass
        end
        :waiting
      end

      def settle(entry, prog, result, canary)
        capture = RemoteControl::Menu.take_capture(entry.key) # this visit's, whatever it ends in
        case result
        when :confirmed
          Outcome.forget(entry.key)
          prog[:done] = prog[:confirmed] = true
        # A canary that dies or sticks in its prompt stops the run like one that never confirms:
        # a broken update must not walk the fleet one session at a time.
        when :lost, :failed_send
          rc_off = result == :failed_send && RemoteControl.rc_off?(entry)
          finish(entry, prog, result == :lost ? :lost_after_restart : :failed_send)
          prog[:retryable] = result == :failed_send
          # Our /restart is stuck in a session whose RC we turned off: keep visiting it, so RC
          # comes back on (or is reported left off) once the prompt is cleared.
          prog[:done] = false if rc_off
          return :canary_failed unless canary || rc_off
        when :gone, :rc
          if prog[:tries].positive? && !canary # the canary exited, or RC came on, before it confirmed
            finish(entry, prog, result == :gone ? :lost_after_restart : :canary_failed)
            return :canary_failed
          end
          prog[:done] = true
        when :unconfirmed
          return unless prog[:tries] > RETRIES

          finish(entry, prog, canary ? :restart_unconfirmed : :canary_failed)
          prog[:retryable] = true
          return :canary_failed unless canary
        when :restart_unconfirmed # two restarts that never confirmed; RC is back on
          finish(entry, prog, :restart_unconfirmed)
          prog[:retryable] = true
          return :canary_failed unless canary
        when :menu_unrecognized, :restart_ceiling, :rc_left_off
          finish(entry, prog, result, capture: capture)
          RemoteControl::Pending.delete(entry.key) if result == :rc_left_off
          if result == :rc_left_off
            @left_off << entry.label
            @rc_halt = true # RC given up on: touch no other session's
          end
          prog[:retryable] = result == :restart_ceiling
          # RC left off after a restart that reached its target is no failed update; any other is.
          reached = result == :rc_left_off && Claude.reached?(Claude.current(entry.pid), entry)
          return :canary_failed if !canary && prog[:tries].positive? && !reached
        when :rc_reconnect_failed # keep trying this one; touch no other RC session
          Outcome.record(entry, :rc_reconnect_failed)
          prog[:rc_failed] = true
          @rc_halt = true
        end
        nil
      end

      def finish(entry, prog, kind, capture: nil)
        Outcome.record(entry, kind, capture: capture)
        prog[:done] = true
      end

      # One notice naming every session this run left with Remote Control off, held long enough
      # to read, like the rename sync's leftover notice.
      def notify_left_off
        return if @left_off.nil? || @left_off.empty?

        Tmux.notify_everyone("switchboard: Remote Control is off in #{@left_off.join(', ')}; type /remote-control there",
                             display_time: PaneKeys::LEFTOVER_MS.to_s)
      rescue StandardError
        nil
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
