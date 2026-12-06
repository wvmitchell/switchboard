# frozen_string_literal: true

require "json"
require "fileutils"

module Switchboard
  # Bringing workspaces back when switchboard starts again, without anyone opening them: every
  # workspace whose session was alive when switchboard last went down (`q`, a crash, a reboot,
  # a dead tmux server) gets its session back, resuming its agent's conversation (Resume).
  #
  # The sidebars keep a "live set" per tmux server: the workspaces with a session, and when
  # each was last seen. A set belongs to one generation, the tmux server's pid and start time
  # plus a quit counter, so a set from before the restart is told apart from the one the new
  # server is already writing, even when `q` left the same server running. A sidebar that
  # starts and finds a set from another generation spawns `switchboard resume-all`, which
  # restores from it once under a per-server lock and deletes it when done. A session closed by
  # hand is gone from the set, so only what was running comes back.
  module Restore
    STAGGER = 2         # seconds between restored sessions
    PROMPTED_STAGGER = 10 # ...after one that's told something (it starts a turn)
    STALE_AFTER = 14 * 86_400 # a workspace not seen alive for this long doesn't come back
    RESEEN = 3600       # a scan refreshes a workspace's "seen" at most this often
    QUIT_WAIT = 2       # how long `q` waits for a running restore to stop
    BUSY = 75           # resume-all's exit when another run holds the lock

    Result = Struct.new(:wt, :code, :agent, keyword_init: true)

    module_function

    def dir = KeyedMarkerStore.dir("SWITCHBOARD_RESUME_SERVER_DIR", "resume-server")
    def socket_key = KeyedMarkerStore.key(Restart::Requests.socket)
    def lock_file = File.join(dir, "#{socket_key}.lock")
    def epoch_file = File.join(dir, "#{socket_key}.epoch")
    def last_file = File.join(dir, "#{socket_key}.last")
    def progress_file = File.join(dir, "#{socket_key}.progress")
    def live_file(gen) = File.join(dir, "#{socket_key}.#{KeyedMarkerStore.key(gen)}.live")
    def live_files = Dir.glob(File.join(dir, "#{socket_key}.*.live"))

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

    # ---- the live set ----

    # Record which workspaces have a session now (a sidebar scan, and quit just before it
    # kills them). Rewritten only when the set changes or a "seen" time is an hour old.
    def note_live(worktrees, live_sessions = Tmux.sessions)
      return unless enabled? && live_sessions
      gen = generation or return

      now = Time.now.to_i
      alive = worktrees.select { |wt| Tmux.session_for(wt, live_sessions) }.map { |wt| Paths.real_or_self(wt.path) }
      old = read_live(live_file(gen))
      seen = alive.to_h { |real| [real, old && old["seen"][real] && now - old["seen"][real] < RESEEN ? old["seen"][real] : now] }
      return if old && old["seen"] == seen

      write_json(live_file(gen), { "generation" => gen, "seen" => seen })
    rescue StandardError
      nil
    end

    def read_live(file)
      data = JSON.parse(File.read(file))
      data.is_a?(Hash) && data["seen"].is_a?(Hash) && data["generation"].is_a?(String) ? data : nil
    rescue StandardError
      nil
    end

    # The newest set from another generation, as [file, data], or nil.
    def previous(gen = generation)
      live_files.filter_map { |f| (d = read_live(f)) && d["generation"] != gen ? [f, d] : nil }
                .max_by { |f, _| File.mtime(f) }
    rescue StandardError
      nil
    end

    # Should a starting sidebar spawn a restore? A cheap check: a set waiting from another
    # generation, and no run holding the lock.
    def due?
      enabled? && !previous.nil? && lock_free?
    end

    def lock_free?
      FileUtils.mkdir_p(dir)
      File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |f|
        f.flock(File::LOCK_EX | File::LOCK_NB) ? (f.flock(File::LOCK_UN) || true) : false
      end
    rescue StandardError
      false
    end

    def spawn
      bin = ENV["SWITCHBOARD_BIN"] or return
      Process.detach(Process.spawn(bin, "resume-all", pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL))
    rescue SystemCallError
      nil
    end

    # ---- the run ----

    # `switchboard resume-all`: restore from the previous generation's set. Returns
    # [exit code, results]. `dry_run` decides and prints but creates nothing, and with no
    # previous set shows what the current one would bring back. `out` gets one line per
    # workspace.
    def run(config, dry_run: false, out: $stdout, sleeper: ->(s) { sleep s })
      return [1, []].tap { out.puts "no tmux server: nothing to restore" } unless (gen = generation)

      FileUtils.mkdir_p(dir)
      File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |lock|
        return [BUSY, []] unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        _file, data = previous(gen)
        return [0, preview(config, out)] if dry_run && data.nil?
        return [0, []] unless data

        results = restore(config, data, gen, dry_run: dry_run, out: out, sleeper: sleeper)
        finish(gen, results) unless dry_run
        [0, results]
      end
    rescue StandardError => e
      write_json(last_file, { "at" => Time.now.to_i, "error" => "#{e.class}: #{e.message}",
                              "trace" => e.backtrace.to_a.first(6) })
      [1, []]
    ensure
      FileUtils.rm_f(progress_file) unless dry_run
    end

    def restore(config, data, gen, dry_run:, out:, sleeper:)
      by_real = Model.new(config, with_dirty: false).projects.flat_map(&:worktrees).reject(&:primary)
                     .to_h { |wt| [Paths.real_or_self(wt.path), wt] }
      live = Tmux.sessions || []
      now = Time.now.to_i
      plans = data["seen"].map do |real, seen|
        wt = by_real[real]
        next Result.new(wt: nil, code: :worktree_gone) unless wt

        plan(config, wt, seen, now, live)
      end
      results = plans.select { |r| r.wt.nil? || r.code != :resumes }
      todo = plans.select { |r| r.wt && r.code == :resumes }.sort_by { |r| ResumeRecord.read(r.wt.path)&.dig("monitoring") ? 0 : 1 }
      results.each { |r| say(out, r, dry_run) }
      todo.each_with_index do |r, i|
        progress(i, todo.size) unless dry_run
        rec = ResumeRecord.read(r.wt.path)
        prompted = rec && Resume.prompt_for(rec) # read before the launch: the resumed agent's SessionStart rewrites it
        r = dry_run ? r : launch(config, r.wt, gen)
        say(out, r, dry_run)
        results << r
        break if r.code == :canceled

        sleeper.call(prompted ? PROMPTED_STAGGER : STAGGER) if !dry_run && r.code == :resumed && i < todo.size - 1
      end
      results
    end

    # Whether the workspace comes back on start, by Resume's open rules plus restore's own.
    def plan(config, wt, seen, now, live)
      rec = ResumeRecord.read(wt.path)
      return Result.new(wt: wt, code: :no_record) unless rec
      return Result.new(wt: wt, code: :stale_record, agent: rec["agent"]) if now - seen.to_i > STALE_AFTER
      return Result.new(wt: wt, code: :session_exists, agent: rec["agent"]) if Tmux.session_for(wt, live)

      cmd, reason = Resume.for_open(config, wt)
      Result.new(wt: wt, code: cmd ? :resumes : reason, agent: rec["agent"])
    end

    # Create one workspace's session, re-checking everything that could have changed while
    # earlier ones started: a `q` (the epoch), a new tmux server, a dispatch's unfinished
    # setup, a delete in progress.
    def launch(config, wt, gen)
      return Result.new(wt: wt, code: :canceled) unless generation == gen
      return Result.new(wt: wt, code: :not_set_up) unless Creation.certified?(Creation.for_path(wt.path))
      return Result.new(wt: wt, code: :deleting) if deleting?(wt)

      cmd, reason = Resume.for_open(config, wt)
      return Result.new(wt: wt, code: reason) unless cmd

      name = Tmux.session_name(wt)
      return Result.new(wt: wt, code: :session_exists) unless Tmux.ensure_session(name, wt.path, cmd)

      Tmux.ensure_sidebar(name)
      Resume.launched(wt.path)
      Result.new(wt: wt, code: :resumed, agent: ResumeRecord.read(wt.path)&.dig("agent"))
    end

    def deleting?(wt)
      real = Paths.real_or_self(wt.path)
      PendingDelete.pending([wt.path], gc: false).any? || !DeleteReceipt.read(real).nil?
    rescue StandardError
      true # unsure: don't restore into a delete
    end

    def result_label(result) = result.wt ? "#{result.wt.project}/#{result.wt.display_name}" : "(a removed workspace)"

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

    # Every set from an earlier generation is spent now: the newest was restored, and the
    # older ones describe runs before it.
    def finish(gen, results)
      live_files.each { |f| FileUtils.rm_f(f) unless read_live(f)&.dig("generation") == gen }
      write_json(last_file, { "at" => Time.now.to_i,
                              "results" => results.map { |r| { "workspace" => r.wt && Paths.real_or_self(r.wt.path), "code" => r.code.to_s } } })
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

    # A deleted workspace leaves nothing: drop it from every live set and the last report.
    def forget(real)
      (live_files + [last_file]).each do |f|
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
