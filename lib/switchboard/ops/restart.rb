# frozen_string_literal: true

require "json"
require_relative "../support/keyed_marker_store"
require_relative "../support/marker_block"
require_relative "../support/paths"
require_relative "pane_keys"

module Switchboard
  # Restarting the Claude sessions still running an older binary after an update
  # (`switchboard restart-stale`). Claude installs updates in the background, but a
  # session keeps its binary until someone types `/restart` in it, and `/restart`
  # re-execs in place: the same pid, procStart and conversation, the sessions file's
  # `version` moving within seconds (verified live on 2.1.335 → 2.1.337).
  #
  # This file finds the stale sessions and keeps what a run couldn't do (Outcome, for
  # doctor and `--status`). Restart::Claude types `/restart` through PaneKeys' gates, the
  # rename sync's; Restart::Worker runs the detached passes; Restart::Requests hands a
  # request to it. Sessions with Remote Control on are listed, not restarted: Claude
  # refuses `/restart` while it's connected.
  module Restart
    VERSION_RE = /\d+\.\d+\.\d+/
    PROBE_TIMEOUT = 5 # seconds for `claude --version`
    PROBE_CAP = 4096  # bytes of its output kept
    # Where a launcher we're willing to run `--version` on may live. Never a workspace's
    # own `claude` (a repo can ship a wrapper by that name).
    TRUSTED_PREFIXES = %w[~/.local/bin ~/.local/share/claude /opt/homebrew /usr/local /usr/bin
                          ~/.npm-global ~/.nvm ~/.volta ~/.bun].freeze
    BY_HAND = "type /restart in it"
    BY_HAND_RC = "restart it by hand: /remote-control → Disconnect, /restart, then /remote-control"

    # One session the plan looked at. `real` is its workspace's realpath (or, under --all,
    # its folder); `label` is how people name it.
    Entry = Struct.new(:pid, :proc_start, :session_id, :real, :label, :running, :target,
                       :binary, :pane, :rc, :reason, keyword_init: true) do
      def key = Restart.key(pid, proc_start)
    end

    # stale: sessions to restart (rc ones included, flagged, and any we turned RC off in until
    # it's back); current_keys: the sessions already on their target; skipped: stale-or-unknown
    # sessions a run can't reach, each with a reason (an Outcome kind); current: how many are
    # already on their target; outside: live sessions outside every workspace (--all adds
    # them); elsewhere: stale sessions in another tmux server's panes (that server's run restarts
    # them); unverified: sessions whose own launcher can't be asked, already on the newest version
    # a trusted one reports (listed, never counted current or flagged); error: :sessions_unreadable or :tmux_unreadable, when nothing could be planned.
    Plan = Struct.new(:stale, :skipped, :current, :current_keys, :outside, :elsewhere, :unverified, :targets, :error,
                      keyword_init: true) do
      def owed = stale
      def rc = stale.select(&:rc)
    end

    module_function

    def key(pid, proc_start) = KeyedMarkerStore.key("#{pid}-#{proc_start}")

    def dir = KeyedMarkerStore.dir("SWITCHBOARD_RESTART_DIR", "restart")

    # A number from SWITCHBOARD_RESTART_<NAME>, for the tests and a slow machine.
    def setting(name, default)
      value = ENV["SWITCHBOARD_RESTART_#{name}"]
      value.to_s.match?(/\A\d+(\.\d+)?\z/) ? value.to_f : default
    end

    def parse_version(text)
      v = text.to_s[VERSION_RE] or return nil
      Gem::Version.new(v)
    rescue ArgumentError
      nil
    end

    # Every live interactive Claude session in scope, sorted into the plan. `workspaces` is
    # { realpath => Worktree }; `all` adds sessions outside them. `probes` caches each
    # launcher's `--version` by path and mtime (a worker passes one for its whole run).
    def plan(workspaces, all: false, probes: {})
      dir = ClaudeSessions.sessions_dir
      return Plan.new(error: :sessions_unreadable) if File.exist?(dir) && !(File.directory?(dir) && File.readable?(dir))

      live = ClaudeSessions.records.select do |r|
        r[:kind] == ClaudeSessions::INTERACTIVE && ProcessIdentity.alive?(r[:pid]) && ProcessIdentity.same?(r[:pid], r[:proc_start])
      end
      out = Plan.new(stale: [], skipped: [], current: 0, current_keys: [], outside: 0, elsewhere: 0, unverified: [], targets: [])
      return out if live.empty?

      panes = Tmux.panes_by_tty or return Plan.new(error: :tmux_unreadable)
      cwds = Agents.cwds_of(live.map { |r| r[:pid] })
      roots = workspaces.keys.to_h { |k| [k.b, k] }
      seen = {}
      live.each { |r| sort_into(out, r, cwds[r[:pid]], roots, workspaces, panes, probes, all, seen) }
      out.targets = seen.values.compact.uniq.sort
      # A launcher we won't run can't say what's installed. A session already on the newest
      # version any trusted launcher reports is listed as unverified: a skip would flag it
      # forever, and calling it current could hide an update installed only for its launcher.
      newest = out.targets.max
      out.unverified, out.skipped = out.skipped.partition { |e| %i[skipped_no_binary skipped_ambiguous_launcher].include?(e.reason) && newest && e.running >= newest }
      out
    end

    def sort_into(out, rec, cwd, roots, workspaces, panes, probes, all, seen = {})
      real = cwd && ClaudeSessions.owner(Paths.real_or_self(cwd).b, roots)
      entry = Entry.new(pid: rec[:pid], proc_start: rec[:proc_start], session_id: rec[:session_id],
                        rc: !rec[:bridge_id].to_s.empty?)
      if real
        w = workspaces[real]
        entry.real = real
        entry.label = "#{w.project}/#{w.display_name}"
      else
        recorded = ClaudeSessions.owner(Paths.real_or_self(rec[:cwd]).b, roots)
        if cwd.nil? && recorded # lsof couldn't place one that says it's in a workspace: unknown, never "fine"
          entry.real = recorded
          entry.label = "#{workspaces[recorded].project}/#{workspaces[recorded].display_name}"
          entry.running = parse_version(rec[:version])
          return skip(out, entry, :skipped_unknown_cwd)
        end
        out.outside += 1
        # A session whose RC we turned off is finished whatever the scope: recovery must reach it.
        return unless (all || RemoteControl::Pending.rc_off?(entry.key)) && cwd

        entry.real = Paths.real_or_self(cwd)
        entry.label = Paths.home_relative(cwd)
      end

      rc_off = RemoteControl::Pending.rc_off?(entry.key)
      entry.running = parse_version(rec[:version])
      entry.binary = entry.running && binary_of(rec[:pid], workspaces.keys)
      ambiguous = entry.binary == :ambiguous
      entry.binary = nil if ambiguous
      entry.target = entry.binary && (seen[entry.binary] = probe(entry.binary, probes))
      # Our RC-off session is owed whatever discovery says, against the target it was owed when
      # RC went off (never its own version: that would read a reconnect as a confirmed restart).
      if rc_off
        entry.target ||= parse_version(RemoteControl::Pending.read(entry.key)&.[]("target"))
        entry.running ||= Gem::Version.new("0")
      end
      return skip(out, entry, :skipped_unknown_version) unless entry.running
      return skip(out, entry, ambiguous ? :skipped_ambiguous_launcher : :skipped_no_binary) unless entry.target
      # On target, unless we turned its RC off: then it's owed until RC is back.
      if entry.running >= entry.target && !rc_off
        out.current_keys << entry.key
        return out.current += 1
      end

      tty = Tmux.normalize_tty(PaneKeys.tty_of(rec[:pid]).to_s)
      entry.pane = tty && panes[tty]&.[](:pane)
      return out.elsewhere += 1 if entry.pane.nil? && under_tmux?(rec[:pid]) # another server's pane: its own run's
      return skip(out, entry, :skipped_not_in_tmux) unless entry.pane

      out.stale << entry
    end

    # Does a tmux server run this process (a pane's shell, then the agent)? Unknown is yes:
    # a skip there would be a false report.
    def under_tmux?(pid, depth: 6)
      depth.times do
        pid = ClaudeSessions.parent_of(pid) or return true
        return false if pid <= 1

        comm = IO.popen(["ps", "-o", "comm=", "-p", pid.to_s], err: File::NULL, &:read).to_s.strip
        return true if comm.split("/").last.to_s.start_with?("tmux")
      end
      false
    rescue StandardError
      true
    end

    def skip(out, entry, reason)
      entry.reason = reason
      out.skipped << entry
      out
    end

    # The launcher the session was started with, which is what `/restart` re-execs: the
    # first argv word named `claude` (argv[0] is `node` for an npm install), resolved
    # through PATH when bare, never through its symlink (~/.local/bin/claude points at the
    # running version, so following it would make nothing look stale). nil unless trusted.
    def binary_of(pid, workspace_roots = [])
      argv = IO.popen(["ps", "-o", "command=", "-p", pid.to_s], err: File::NULL, &:read).to_s.split
      word = argv.first(2).find { |w| File.basename(w) == "claude" } or return nil
      path = word.include?("/") ? File.expand_path(word) : search_path(word)
      return path if path == :ambiguous

      path && trusted?(path, workspace_roots) ? path : nil
    rescue StandardError
      nil
    end

    # A bare `claude` resolves through our PATH, not the session's. With more than one install
    # on it (different files), which one the session ran can't be told: nil, never a guess.
    def search_path(word)
      dirs = ENV["PATH"].to_s.split(File::PATH_SEPARATOR) + [File.expand_path("~/.local/bin")]
      found = dirs.map { |d| File.join(File.expand_path(d), word) }.select { |p| File.file?(p) && File.executable?(p) }
      return nil if found.empty?

      found.map { |p| Paths.real_or_self(p) }.uniq.size == 1 ? found.first : :ambiguous
    end

    # `installed`, cached by path and mtime: an update moves the mtime. A failed probe isn't
    # kept, so one timeout doesn't last the run.
    def probe(binary, probes)
      stamp = [binary, (File.mtime(binary).to_f rescue nil)]
      return probes[stamp] if probes[stamp]

      (v = installed(binary)) ? probes[stamp] = v : nil
    end

    # An executable file you (or root) own, nobody else can write, in a known install
    # location, and outside every workspace: the only kind whose `--version` we run.
    def trusted?(path, workspace_roots, known: TRUSTED_PREFIXES.map { |p| File.expand_path(p) })
      st = File.stat(path)
      real = Paths.real_or_self(path)
      st.file? && File.executable?(path) && [Process.uid, 0].include?(st.uid) && (st.mode & 0o022).zero? &&
        [path, real].all? { |p| known.any? { |k| p.start_with?("#{k}/") } } &&
        workspace_roots.none? { |r| [path, real].any? { |p| p.start_with?("#{r}/") } }
    rescue StandardError
      false
    end

    # `<binary> --version` as a Gem::Version: no shell, capped output, a timeout.
    def installed(binary)
      parse_version(capture([binary, "--version"]))
    end

    def capture(argv, timeout: PROBE_TIMEOUT)
      r, w = IO.pipe
      pid = Process.spawn(*argv, in: File::NULL, out: w, err: File::NULL, pgroup: true)
      w.close
      out = +""
      stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        left = stop - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if left <= 0 || !r.wait_readable(left)
          ProcessIdentity.terminate_group(pid)
          out = nil
          break
        end

        chunk = r.read_nonblock(PROBE_CAP, exception: false)
        break if chunk.nil?

        out << chunk unless chunk == :wait_readable || out.bytesize >= PROBE_CAP
      end
      # EOF isn't exit: a launcher that closes its output and hangs still gets the deadline.
      if out && !ProcessIdentity.wait_within(pid, [stop - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.05].max)
        ProcessIdentity.terminate_group(pid)
        out = nil
      end
      out
    rescue StandardError
      nil
    ensure
      r&.close
    end

    # What a run couldn't do, one row per session (keyed by pid-procStart, so two sessions
    # in one workspace never overwrite each other). Readers re-check every row and show
    # only those that still hold; only the worker deletes (a reader racing it must not drop
    # the row it's about to rewrite).
    module Outcome
      # kind => [what happened, the fix]. Skips come first; codes print as [kebab-case].
      KINDS = {
        "skipped_not_in_tmux" => ["stale, and not in a tmux pane switchboard can reach", BY_HAND],
        "skipped_no_binary" => ["couldn't find a trusted claude launcher to ask for the installed version", BY_HAND],
        "skipped_ambiguous_launcher" => ["it was started as plain `claude` and more than one claude is installed on PATH, " \
                                         "so which one it runs can't be told",
                                         "start Claude by its full path, or remove the extra install; or type /restart in it"],
        "skipped_unknown_version" => ["Claude's sessions file has no version, so switchboard can't tell if it's stale",
                                      "type /restart in it if its footer says an update is installed"],
        "skipped_unknown_cwd" => ["couldn't tell which folder it runs in", BY_HAND],
        "restart_unconfirmed" => ["typed /restart twice but its version didn't change", "type /restart there"],
        "failed_send" => ["couldn't take /restart back out of its prompt", "clear that prompt"],
        "start_ceiling" => ["never found a quiet moment within the hour (busy, someone at the pane, or a draft in the prompt)",
                            "rerun `switchboard restart-stale`"],
        "lost_after_restart" => ["the session exited during its restart", "reopen it with `claude --resume <id>` in its folder"],
        "canary_failed" => ["the first restart didn't confirm, so the run stopped before touching other sessions",
                            "type /restart there, then rerun `switchboard restart-stale`"],
        "worker_error" => ["the restart worker stopped on an unexpected error", "rerun `switchboard restart-stale`"],
        "menu_unrecognized" => ["the Remote Control menu didn't look as expected, so no option was chosen",
                                "if its menu is still open, press Esc there; then #{BY_HAND_RC}"],
        "restart_ceiling" => ["Remote Control was turned off but no quiet moment came to restart within half an hour, " \
                              "so it was turned back on", "rerun `switchboard restart-stale`"],
        "rc_reconnect_failed" => ["Remote Control didn't come back after the restart, so other Remote Control sessions " \
                                  "were left alone", "type /remote-control in it"],
        "rc_left_off" => ["Remote Control is still off after its restart", "type /remote-control in it"]
      }.freeze
      LOST_FOR = 86_400 # a lost session's row outlives its pid, for a day
      RC_OFF_FOR = 86_400
      RC_OFF = %w[rc_left_off rc_reconnect_failed].freeze # hold while RC is off, whatever the version

      module_function

      def dir = Restart.dir

      # `capture`: the menu screen this attempt kept, if any.
      def record(entry, kind, detail = nil, capture: nil)
        return if ENV["SWITCHBOARD_SANDBOX"] && kind.to_s.start_with?("skipped_")
        return unless KINDS.key?(kind.to_s)

        row = { "pid" => entry.pid, "proc_start" => entry.proc_start, "real" => entry.real, "label" => entry.label,
                "kind" => kind.to_s, "running" => entry.running&.to_s, "target" => entry.target&.to_s,
                "session_id" => entry.session_id, "pane" => entry.pane, "detail" => detail, "capture" => capture,
                "at" => Time.now.to_i }
        old = read(entry.key)
        # Remote Control still off outranks whatever comes later (a give-up, a failed send): the
        # row keeps saying so, and names the later kind as well.
        if old && RC_OFF.include?(old["kind"]) && !RC_OFF.include?(row["kind"]) && holds?(old)
          row = old.merge("detail" => ["also: #{row['kind']}", detail].compact.join(" — ")) # its day runs from RC going off
        end
        return if old && old.reject { |k, _| k == "at" } == row.reject { |k, _| k == "at" } # once, not every check

        KeyedMarkerStore.write(dir, entry.key, JSON.generate(row))
      end

      def forget(key) = KeyedMarkerStore.delete(dir, key)

      def read(key)
        data = JSON.parse(File.read(File.join(dir, key)))
        data.is_a?(Hash) ? data : nil
      rescue StandardError
        nil
      end

      def all
        KeyedMarkerStore.entries(dir).filter_map do |file, content, _|
          data = JSON.parse(content)
          next nil unless data.is_a?(Hash) && KINDS.key?(data["kind"]) && data["pid"].is_a?(Integer) && data["proc_start"].is_a?(String)

          data.merge("key" => File.basename(file))
        rescue StandardError
          nil
        end
      end

      # The rows that still hold: the session is still its process and still behind its
      # target. A lost one holds for LOST_FOR. ps failing keeps a row (unknown is not gone).
      def live(now: Time.now)
        all.select do |o|
          holds?(o, now)
        rescue StandardError # one odd row never hides the rest, or crashes doctor
          true
        end.sort_by { |o| [o["label"].to_s, o["at"].to_i] }
      end

      def holds?(row, now = Time.now)
        return now.to_i - row["at"].to_i < LOST_FOR if row["kind"] == "lost_after_restart"
        if RC_OFF.include?(row["kind"])
          return false if ProcessIdentity.identity(row["pid"], row["proc_start"]) == :different

          return false if now.to_i - row["at"].to_i >= RC_OFF_FOR # reported a day; then it's the owner's choice

          live = PaneKeys.current(row["pid"]) or return true # unreadable but alive: still off, as far as we know (the day bounds it)
          return live[:bridge_id].to_s.empty?
        end
        return false if ProcessIdentity.identity(row["pid"], row["proc_start"]) == :different

        running = Restart.parse_version(PaneKeys.current(row["pid"])&.[](:version))
        target = Restart.parse_version(row["target"])
        # A skip has no target: it holds until the session runs another version than it did
        # (restarted by hand), or the process is gone.
        return running.nil? || running == Restart.parse_version(row["running"]) unless target

        !(running && target && running >= target)
      end

      # `[restart-unconfirmed] app/x (pane %41): stayed on 2.1.335, target 2.1.337 — <what>; <fix>`
      def line(row)
        what, fix = KINDS.fetch(row["kind"])
        fix = fix.sub("<id>", row["session_id"].to_s) if row["session_id"]
        fix = "#{fix} (details in #{Worker.error_log})" if row["kind"] == "worker_error"
        where = row["pane"] ? " (pane #{row['pane']})" : ""
        versions = row["running"] && row["target"] ? ": on #{row['running']}, target #{row['target']}" : ""
        kept = row["capture"].is_a?(String) ? " (its screen is in #{row['capture'].sub(Dir.home, '~')})" : ""
        "[#{row['kind'].tr('_', '-')}] #{row['label']}#{where}#{versions} — #{what}; #{fix}#{kept}"
      end
    end

    def pause(secs)
      sleep(secs)
    end
  end
end

require_relative "restart/claude"
require_relative "restart/remote_control"
require_relative "restart/worker"
