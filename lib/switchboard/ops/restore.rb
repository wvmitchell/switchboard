# frozen_string_literal: true

require "json"
require "fileutils"

module Switchboard
  # Bringing workspaces back when switchboard starts again, without anyone opening them: every
  # workspace whose session was alive when switchboard last went down (`q`, a crash, a reboot,
  # a dead tmux server) gets its session back, resuming its agent's conversation (Resume).
  #
  # Each tmux server keeps a "live set": the workspaces with a session, and when each was last
  # seen. A set belongs to one generation, the tmux server's pid and start time plus a quit
  # counter, so a set from before the restart is told apart from the one the new server is
  # already writing, even when `q` left the same server running. The writers are the tmux
  # session hooks (`note-live`, from the full project listing, never from what a sidebar has
  # drawn), visible sidebars' scans, `q`, and `monitoring on` (a detached monitor's "seen").
  #
  # A run (`resume-all`) first moves every earlier generation's set into the server's pending
  # ledger, one entry per workspace, and retires those sets only once the ledger is written. An
  # entry leaves the ledger when its workspace comes back, when it shouldn't (no conversation,
  # opted out, gone), or when any later generation sees a session for it: opened by hand, it's
  # the user's again, so a later hand close keeps it closed. Whatever couldn't be decided (the
  # provider unreachable, the projects unreadable, a quit mid-run) stays for the next run.
  module Restore
    STAGGER = 2         # seconds between restored sessions
    PROMPTED_STAGGER = 10 # ...after one that's told something (it starts a turn)
    STALE_AFTER = 14 * 86_400 # a workspace not seen alive for this long doesn't come back
    RESEEN = 3600       # a scan refreshes a workspace's "seen" at most this often
    QUIT_WAIT = 2       # how long `q` waits for a running restore to stop
    BUSY = 75           # resume-all's exit when another run holds the lock
    LOCK_RETRY = 3      # a sidebar's run waits this long for a run that's stopping
    PROBE_EVERY = 30    # seconds between network probes while waiting
    MANUAL_WAIT = 120   # `resume-all` by hand waits at most this long for the network
    # How long each kind of run waits for an agent's provider: a run at login waits as long as
    # it takes (nobody's there to retry), a sidebar's start doesn't (someone's at the keyboard).
    WAITS = { booted: Float::INFINITY, sidebar: 0, manual: MANUAL_WAIT, none: 0 }.freeze
    # Codes that leave the workspace pending for the next run; every other code settles it.
    UNSETTLED = %i[canceled projects_unreadable config_unreadable launch_failed awaiting_network].freeze

    Result = Struct.new(:wt, :code, :agent, :real, :monitor, :at, keyword_init: true)

    module_function

    def dir = KeyedMarkerStore.dir("SWITCHBOARD_RESUME_SERVER_DIR", "resume-server")
    def socket_key = KeyedMarkerStore.key(Restart::Requests.socket)
    def lock_file = File.join(dir, "#{socket_key}.lock")
    def epoch_file = File.join(dir, "#{socket_key}.epoch")
    def last_file = File.join(dir, "#{socket_key}.last")
    def progress_file = File.join(dir, "#{socket_key}.progress")
    def pending_file = File.join(dir, "#{socket_key}.pending")
    def nowait_file = File.join(dir, "#{socket_key}.nowait")
    def live_file(gen) = File.join(dir, "#{socket_key}.#{KeyedMarkerStore.key(gen)}.live")
    def live_files = Dir.glob(File.join(dir, "#{socket_key}.*.live"))
    def state_lock = File.join(dir, "#{socket_key}.state.lock")

    # Restore runs for real tmux use only: the sandbox and the smoke layer run switchboard
    # against throwaway servers with the user's real state, unless the smoke test opts in.
    def enabled?
      ENV["SWITCHBOARD_SANDBOX"].to_s.empty? || !ENV["SWITCHBOARD_RESUME_SMOKE"].to_s.empty?
    end

    def epoch
      File.read(epoch_file).to_i
    rescue StandardError
      0
    end

    # "<server pid>-<server start>/<quit counter>", or nil without a tmux server.
    def generation
      server = Tmux.server_identity or return nil
      "#{server}/#{epoch}"
    end

    # The live sets and the ledger change under one lock: hooks, sidebars, monitors and a
    # run all write them, and a read-modify-write that raced another would drop its change.
    def with_state
      FileUtils.mkdir_p(dir)
      File.open(state_lock, File::RDWR | File::CREAT, 0o600) do |f|
        f.flock(File::LOCK_EX)
        yield
      end
    end

    # ---- the live set ----

    # Record which workspaces have a session now. Rewritten only when the set changes or a
    # "seen" time is an hour old. Every workspace seen alive is settled in the ledger.
    def note_live(worktrees, live_sessions = Tmux.sessions)
      return unless enabled? && live_sessions
      gen = generation or return

      now = Time.now.to_i
      alive = worktrees.select { |wt| Tmux.session_for(wt, live_sessions) }.map { |wt| Paths.real_or_self(wt.path) }
      with_state do
        settle_locked(alive) unless alive.empty?
        old = read_live(live_file(gen))
        seen = alive.to_h { |real| [real, old && old["seen"][real] && now - old["seen"][real] < RESEEN ? old["seen"][real] : now] }
        write_json(live_file(gen), { "generation" => gen, "seen" => seen }) unless old && old["seen"] == seen
      end
    rescue StandardError
      nil
    end

    # `switchboard note-live` (the tmux session hooks): the set from the full project listing
    # and tmux itself, so it's right with no sidebar drawn. Writes nothing when a project
    # couldn't be listed: a workspace missing from a failed listing isn't a closed one.
    def note_live_now(config)
      return unless enabled?

      by_real, complete = inventory(config)
      note_live(by_real.values) if complete
    end

    # `monitoring on`, every cycle: a monitor running for weeks with no sidebar drawn stays fresh.
    def note_seen(path)
      return unless enabled?
      gen = generation or return

      real = Paths.real_or_self(path)
      with_state do
        data = read_live(live_file(gen)) or next
        seen = data["seen"][real] or next
        next if Time.now.to_i - seen.to_i < RESEEN

        data["seen"][real] = Time.now.to_i
        write_json(live_file(gen), data)
      end
    rescue StandardError
      nil
    end

    def read_live(file)
      data = JSON.parse(File.read(file))
      data.is_a?(Hash) && data["seen"].is_a?(Hash) && data["generation"].is_a?(String) ? data : nil
    rescue StandardError
      nil
    end

    # Sets from generations other than this one, as [[file, data]].
    def earlier(gen = generation)
      live_files.filter_map { |f| (d = read_live(f)) && d["generation"] != gen ? [f, d] : nil }
    rescue StandardError
      []
    end

    # The newest earlier set, as [file, data], or nil.
    def previous(gen = generation)
      earlier(gen).max_by { |f, _| File.mtime(f) }
    rescue StandardError
      nil
    end

    # ---- the pending ledger ----

    # { real path => seen } of the workspaces still waiting to come back.
    def pending
      data = JSON.parse(File.read(pending_file))
      data.is_a?(Hash) && data["seen"].is_a?(Hash) ? data["seen"] : {}
    rescue StandardError
      {}
    end

    # Move every earlier set into the ledger, keeping the latest "seen" per workspace, and
    # retire those sets only once the ledger reads back with them in it.
    def absorb(gen)
      with_state do
        sets = earlier(gen)
        ledger = pending
        next ledger if sets.empty?

        sets.each { |_, d| d["seen"].each { |real, seen| ledger[real] = [ledger[real].to_i, seen.to_i].max } }
        write_json(pending_file, { "seen" => ledger })
        next nil unless pending == ledger

        sets.each { |f, _| FileUtils.rm_f(f) }
        ledger
      end
    end

    def settle(reals)
      with_state { settle_locked(reals) }
    end

    def settle_locked(reals)
      ledger = pending
      return if (ledger.keys & reals).empty?

      reals.each { |r| ledger.delete(r) }
      ledger.empty? ? FileUtils.rm_f(pending_file) : write_json(pending_file, { "seen" => ledger })
    end

    # Should a starting sidebar spawn a restore? A cheap check: a set waiting from another
    # generation or a pending entry, and no run holding the lock.
    def due?
      enabled? && (!previous.nil? || !pending.empty?) && lock_free?
    end

    def lock_free?
      FileUtils.mkdir_p(dir)
      File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |f|
        f.flock(File::LOCK_EX | File::LOCK_NB) ? (f.flock(File::LOCK_UN) || true) : false
      end
    rescue StandardError
      false
    end

    def spawn(mode = :sidebar)
      bin = ENV["SWITCHBOARD_BIN"] or return
      Process.detach(Process.spawn(bin, "resume-all", "--started-by=#{mode}", pgroup: true,
                                   in: File::NULL, out: File::NULL, err: File::NULL))
    rescue SystemCallError
      nil
    end

    # Every workspace by real path, and whether the listing is whole: the config parsed,
    # every project's folder is there, and every listing read. Only a whole listing can say a
    # workspace is gone.
    def inventory(config)
      projects = Model.new(config, with_dirty: false).projects
      complete = config.load_error.nil? && projects.size == config.projects.size &&
                 projects.all? { |p| WorkspaceList.trees(p.path, strict: true, kind: p.kind) }
      [projects.flat_map(&:worktrees).reject(&:primary).to_h { |wt| [Paths.real_or_self(wt.path), wt] }, complete]
    end

    # ---- the run ----

    # `switchboard resume-all`: bring back what's pending. Returns [exit code, results].
    # `mode` says who started it and so how long it waits for the network (WAITS).
    # `dry_run` decides and prints but creates nothing, and with nothing pending shows what
    # the current set would bring back. `out` gets one line per workspace, `err` the wait.
    def run(config, dry_run: false, mode: :manual, out: $stdout, err: $stderr, sleeper: ->(s) { sleep s })
      return [1, []].tap { out.puts "no tmux server: nothing to restore" } unless (gen = generation)

      FileUtils.mkdir_p(dir)
      File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |lock|
        unless take_lock(lock, mode == :sidebar ? LOCK_RETRY : 0, sleeper)
          return [0, []].tap { File.write(nowait_file, "") && out.puts("told the waiting restore to go ahead now") } if mode == :none

          return [BUSY, []]
        end

        begin
          FileUtils.rm_f(nowait_file)
          return [0, preview(config, out)] if dry_run && previous(gen).nil? && pending.empty?

          ledger = dry_run ? merged(gen) : absorb(gen)
          return [1, []].tap { out.puts "couldn't write the pending list in #{dir}" } if ledger.nil?
          return [0, []] if ledger.empty?

          restore(config, ledger, gen, dry_run: dry_run, mode: mode, out: out, err: err, sleeper: sleeper)
        ensure
          FileUtils.rm_f(progress_file) unless dry_run
        end
      end
    rescue StandardError => e
      write_json(last_file, { "at" => Time.now.to_i, "error" => "#{e.class}: #{e.message}",
                              "trace" => e.backtrace.to_a.first(6) })
      [1, []]
    end

    def take_lock(lock, secs, sleeper)
      waited = 0
      until lock.flock(File::LOCK_EX | File::LOCK_NB)
        return false if waited >= secs

        sleeper.call(0.25)
        waited += 0.25
      end
      true
    end

    # What a run would read, without moving anything: the ledger plus every earlier set.
    def merged(gen)
      earlier(gen).each_with_object(pending.dup) { |(_, d), all| d["seen"].each { |r, s| all[r] = [all[r].to_i, s.to_i].max } }
    end

    def restore(config, ledger, gen, dry_run:, mode:, out:, err:, sleeper:)
      by_real, complete = inventory(config)
      live = Tmux.sessions || []
      now = Time.now.to_i
      plans = ledger.map do |real, seen|
        wt = by_real[real]
        next Result.new(real: real, code: complete ? :worktree_gone : :projects_unreadable) unless wt

        plan(config, wt, seen, now, live)
      end
      results = plans.reject { |r| r.code == :resumes }
      results.each { |r| say(out, r, dry_run) }
      settle(results.reject { |r| UNSETTLED.include?(r.code) }.map(&:real)) unless dry_run
      todo = plans.select { |r| r.code == :resumes }.sort_by { |r| ResumeRecord.read(r.wt.path)&.dig("monitoring") ? 0 : 1 }
      if dry_run
        todo.each { |r| say(out, r, true) }
        return [0, results + todo]
      end

      code = bring_back(config, todo, ledger, gen, mode, results, out, err, sleeper)
      report(results)
      [code, results]
    end

    # Launch the planned workspaces as their providers come up, monitors first.
    def bring_back(config, todo, ledger, gen, mode, results, out, err, sleeper)
      @probed = nil
      wait = wait_for(mode)
      waited = 0
      done = 0
      told = false
      until todo.empty?
        ready, todo = todo.partition { |r| reachable(r.agent, wait) }
        ready.each_with_index do |r, i|
          progress(done, done + ready.size + todo.size)
          rec = ResumeRecord.read(r.wt.path)
          prompted = rec && Resume.prompt_for(rec) # read before the launch: the resumed agent's SessionStart rewrites it
          r = launch(config, r.wt, gen, ledger[r.real])
          r.monitor = rec&.dig("monitoring") ? true : nil
          r.at = Time.now.to_i
          say(out, r, false)
          results << r
          report(results)
          settle([r.real]) unless UNSETTLED.include?(r.code)
          return 0 if r.code == :canceled

          done += 1
          sleeper.call(prompted ? PROMPTED_STAGGER : STAGGER) if r.code == :resumed && (i < ready.size - 1 || !todo.empty?)
        end
        break if todo.empty?

        unless told
          err.puts "waiting for the network (#{todo.map { |r| probe_label(r.agent) }.uniq.join(', ')}) before restoring " \
                   "#{todo.size} workspace#{'s' unless todo.size == 1}; Ctrl-C to stop or rerun with --no-wait"
          told = true
        end
        outcome = pause(gen, [PROBE_EVERY, wait - waited].min, sleeper)
        return 0.tap { todo.each { |r| results << r.dup.tap { |x| x.code = :canceled } } } if outcome == :canceled

        waited += PROBE_EVERY
        wait = 0 if outcome == :go
        next if waited < wait || wait.zero?

        todo.each { |r| say(out, r.dup.tap { |x| x.code = :awaiting_network }, false) }
        results.concat(todo.map { |r| r.dup.tap { |x| x.code = :awaiting_network } })
        err.puts "[restore-network-timeout] #{todo.size} workspace#{'s' unless todo.size == 1} still waiting for the network; " \
                 "changed: nothing for those; fix: rerun `switchboard resume-all` once online, or `--no-wait` to restore offline " \
                 "(reference-cli.md#start-at-login-restore-network-timeout)"
        return 1
      end
      0
    end

    def wait_for(mode)
      override = ENV["SWITCHBOARD_RESTORE_NET_WAIT"].to_s
      return Integer(override, exception: false) || WAITS.fetch(mode, 0) unless override.empty?

      WAITS.fetch(mode, 0)
    end

    # A provider counts as reachable when nothing waits for it, or a probe gets through.
    def reachable(agent, wait)
      return true if wait.zero?

      @probed ||= {}
      @probed[agent] = NetWait.probe(*NetWait.target(agent)) if !@probed.key?(agent) || @probed[agent]
      @probed[agent].nil?
    end

    def probe_label(agent)
      host, port = NetWait.target(agent)
      failure = @probed && @probed[agent]
      "#{host}:#{port}#{": #{failure}" if failure}"
    end

    # Sleep up to `secs` a second at a time: :canceled when a quit or a new tmux server came
    # (the next start retries), :go when `resume-all --no-wait` asked to stop waiting.
    def pause(gen, secs, sleeper)
      @probed = nil
      secs.to_i.times do
        return :canceled unless generation == gen
        return :go.tap { FileUtils.rm_f(nowait_file) } if File.exist?(nowait_file)

        sleeper.call(1)
      end
      :again
    end

    # Whether the workspace comes back on start, by Resume's open rules plus restore's own.
    def plan(config, wt, seen, now, live)
      real = Paths.real_or_self(wt.path)
      rec = ResumeRecord.read(wt.path)
      return Result.new(wt: wt, real: real, code: :no_record) unless rec
      return Result.new(wt: wt, real: real, code: :stale_record, agent: rec["agent"]) if now - seen.to_i > STALE_AFTER
      return Result.new(wt: wt, real: real, code: :session_exists, agent: rec["agent"]) if Tmux.session_for(wt, live)

      cmd, reason = Resume.for_open(config, wt)
      Result.new(wt: wt, real: real, code: cmd ? :resumes : reason, agent: rec["agent"])
    end

    # Create one workspace's session, re-deciding with everything that could have changed
    # while earlier ones started or the network was down: a `q` (the epoch), a new tmux
    # server, the config or the conversation record, a session opened by hand, a dispatch's
    # unfinished setup, a delete in progress.
    def launch(config, wt, gen, seen = Time.now.to_i)
      real = Paths.real_or_self(wt.path)
      return Result.new(wt: wt, real: real, code: :canceled) unless generation == gen

      fresh = Config.new(config.file)
      return Result.new(wt: wt, real: real, code: :config_unreadable) if fresh.load_error
      return Result.new(wt: wt, real: real, code: :not_set_up) unless Creation.certified?(Creation.for_path(wt.path))
      return Result.new(wt: wt, real: real, code: :deleting) if deleting?(wt)

      planned = plan(fresh, wt, seen, Time.now.to_i, Tmux.sessions || [])
      return planned unless planned.code == :resumes

      cmd, reason = Resume.for_open(fresh, wt)
      return Result.new(wt: wt, real: real, code: reason) unless cmd

      name = Tmux.session_name(wt)
      unless Tmux.ensure_session(name, wt.path, cmd)
        held = Tmux.sessions&.any? { |s| s[:name] == name }
        return Result.new(wt: wt, real: real, code: held ? :session_exists : :launch_failed, agent: planned.agent)
      end

      Tmux.ensure_sidebar(name)
      Resume.launched(wt.path)
      Result.new(wt: wt, real: real, code: :resumed, agent: ResumeRecord.read(wt.path)&.dig("agent"))
    end

    def deleting?(wt)
      real = Paths.real_or_self(wt.path)
      PendingDelete.pending([wt.path], gc: false).any? || !DeleteReceipt.read(real).nil?
    rescue StandardError
      true # unsure: don't restore into a delete
    end

    RUN_REASONS = {
      worktree_gone: "the workspace is gone",
      projects_unreadable: "couldn't list the projects (kept for the next start)",
      config_unreadable: "config failed to parse (kept for the next start)",
      launch_failed: "tmux couldn't create its session (kept for the next start)",
      awaiting_network: "its provider isn't reachable yet (kept for the next start)",
      stale_record: "not seen running for 14 days",
      session_exists: "its session is already open",
      canceled: "stopped by a quit or a new tmux server (kept for the next start)",
      not_set_up: "its setup never finished",
      deleting: "it's being deleted"
    }.freeze

    def result_label(result)
      return "#{result.wt.project}/#{result.wt.display_name}" if result.wt

      result.code == :worktree_gone ? "(a removed workspace)" : result.real.to_s
    end

    def say(out, result, dry_run)
      label = result_label(result)
      line = case result.code
             when :resumes then "resume #{result.agent}"
             when :resumed then "resumed #{result.agent}"
             else "skip: #{Resume.code(result.code)}"
             end
      out.puts "#{label}  #{line}"
    rescue StandardError
      nil
    end

    # What this run decided so far, rewritten as each workspace settles, for doctor.
    def report(results)
      write_json(last_file, { "at" => Time.now.to_i,
                              "results" => results.map { |r| { "workspace" => r.real, "code" => r.code.to_s, "monitor" => r.monitor, "at" => r.at }.compact } })
    end

    def progress(done, total)
      write_json(progress_file, { "pid" => Process.pid, "done" => done, "total" => total })
    end

    # [done, total] while a restore runs on this server, for the sidebar's footer.
    def in_progress
      data = JSON.parse(File.read(progress_file))
      return nil unless ProcessIdentity.alive?(data["pid"].to_i)

      [data["done"].to_i, data["total"].to_i]
    rescue StandardError
      nil
    end

    # What the last run on this server left: its results, or the error it stopped on.
    def last_run
      data = JSON.parse(File.read(last_file))
      data.is_a?(Hash) ? data : nil
    rescue StandardError
      nil
    end

    # ---- quit ----

    # Before `q` kills the sessions: record which workspaces are running, bump the epoch (a
    # running restore stops before its next session, and the next start sees this set as the
    # previous generation's), wait briefly for that run, and say what will come back.
    # Returns [will resume, [[wt, code]] that won't].
    def before_quit(config, worktrees)
      return [0, []] unless enabled?

      live = Tmux.sessions || []
      note_live(worktrees, live)
      running = worktrees.select { |wt| Tmux.session_for(wt, live) }
      sessions = ClaudeSessions.scan(running.map(&:path))
      Resume.refresh_rc(sessions)
      Resume.note_cut_short(running, sessions)
      FileUtils.mkdir_p(dir)
      File.write(epoch_file, (epoch + 1).to_s)
      wait_for_lock(QUIT_WAIT)
      projection(config, running)
    rescue StandardError
      [0, []]
    end

    def wait_for_lock(secs)
      stop = Time.now + secs
      File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |f|
        until f.flock(File::LOCK_EX | File::LOCK_NB)
          return if Time.now > stop

          sleep 0.1
        end
        f.flock(File::LOCK_UN)
      end
    rescue StandardError
      nil
    end

    # What the next start will bring back of the workspaces running now: each with a
    # recorded conversation whose agent is running, unless something would stop it.
    def projection(config, running)
      codes = running.map { |wt| [wt, quit_code(config, wt)] }
      [codes.count { |_, code| code.nil? }, codes.reject { |_, code| code.nil? }]
    end

    # Why a running workspace wouldn't come back after a quit, or nil when it would.
    def quit_code(config, wt)
      rec = ResumeRecord.read(wt.path)
      if rec.nil? then :no_record
      elsif !config.resume_on_restart_for(wt.project) then :opted_out
      elsif rec["failed"] then :resume_failed
      elsif !File.file?(rec["transcript"]) then :transcript_gone
      elsif Resume.command(rec, config.session_command_for(wt.project)).first.nil? then :command_not_plain
      end
    end

    # The dry run with no restart pending: what a quit now would bring back on the next start.
    def preview(config, out)
      live = Tmux.sessions || []
      running = Model.new(config, with_dirty: false).projects.flat_map(&:worktrees).reject(&:primary)
                     .select { |wt| Tmux.session_for(wt, live) }
      out.puts "no restart pending; after a quit, the next start would bring back:"
      running.map do |wt|
        rec = ResumeRecord.read(wt.path)
        code = quit_code(config, wt) || :resumes
        result = Result.new(wt: wt, code: code, agent: rec&.dig("agent"))
        note = rec&.dig("monitoring") && code == :resumes ? " (told to pick its loop back up)" : ""
        out.puts "#{result_label(result)}  #{code == :resumes ? "resume #{result.agent}#{note}" : "skip: #{Resume.code(code)}"}"
        result
      end
    end

    # ---- leftovers ----

    # A deleted workspace leaves nothing: drop it from every live set, the ledger and the last report.
    def forget(real)
      (live_files + [last_file, pending_file]).each do |f|
        data = JSON.parse(File.read(f))
        changed = false
        if data["seen"].is_a?(Hash) && data["seen"].key?(real)
          data["seen"].delete(real)
          changed = true
        end
        if data["results"].is_a?(Array) && data["results"].any? { |r| r["workspace"] == real }
          data["results"].reject! { |r| r["workspace"] == real }
          changed = true
        end
        write_json(f, data) if changed
      rescue StandardError
        next
      end
    end

    def write_json(file, data)
      KeyedMarkerStore.write!(File.dirname(file), File.basename(file), JSON.generate(data))
    end
  end
end
