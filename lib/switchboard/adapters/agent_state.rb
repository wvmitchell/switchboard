# frozen_string_literal: true

require "set"
require "shellwords"
require_relative "../support/paths"

module Switchboard
  # Per-worktree agent state for the sidebar dots. Two presence signals, either
  # of which means "an agent is here":
  #   hook state — what Claude Code reported via sb-agent-hook (exact, instant).
  #                A recent report IS presence: the hook only fires from inside
  #                the worktree, so we don't second-guess presence with a process
  #                scan (the agent's process cwd can differ from its project dir).
  #                ONE exception: a fresh :thinking. No hook fires when you
  #                interrupt a turn (Esc/Ctrl-C), so a stale :thinking would spin
  #                for the full TTL after a cancel. So a fresh :thinking is
  #                corroborated against its work pane (pane_delta) — Claude's TUI
  #                animates while working and freezes at the prompt, so a pane gone
  #                static means the report is stale and the dot rests. Fail-safe:
  #                anything but a POSITIVE static reading keeps the :thinking.
  #   process    — Agents.active (tmux/pgrep) for hook-less agents (codex/aider,
  #                or Claude before `enable-hooks`); their state is the coarser
  #                busy/idle `activity` read of the pane.
  #
  # Returns Hash<worktree_path, :thinking|:done|:waiting>; absent = idle (no dot).
  # A hook report counts only while fresh (PRESENCE_TTL) so a closed agent's last
  # state ages out; the process scan covers a still-running idle agent past that.
  # The one exception is :waiting: an open prompt is unanswered however old, so a stale
  # :waiting stands while its agent lives (`stale_waiting`; Presence may overrule it
  # with a Claude session's own status).
  class AgentState
    STATES = %w[thinking done waiting].freeze
    PRESENCE_TTL = 900 # seconds a hook report counts as a live agent
    STALE_GC = 86_400 # seconds; an untracked dir's report older than this is reaped (global codex hook hygiene)
    KEPT = %w[done waiting].freeze # what a tracked worktree keeps past STALE_GC
    STATIC_MIN_AGE = 2.0 # seconds a work pane must hold identical content before a :static
                         # verdict — below REFRESH, above a rapid poke/reload rescan gap, so a
                         # sub-second re-scan can't misread a still-animating pane as idle

    # Hook-derived states from the last scan (path => state), excluding the
    # coarse activity fallback. The sidebar's PR-refresh edge trigger reads this
    # so it only fires on the exact hook signal, never the 3s capture-hash guess.
    attr_reader :last_hook_states
    attr_reader :last_hook_ages # worktree path => seconds since its hook state was written (hooked paths only)

    # Paths whose latest hook report is :waiting, however old. A prompt left open past
    # PRESENCE_TTL loses its ◆, but the one-press search open must still stop there: a
    # blind second ↵ on a permission prompt approves it. A stale report costs one keypress.
    attr_reader :last_waiting

    # Paths drawn :waiting only because their stale :waiting report outlived the TTL while
    # the agent lives, each with what the process fallback would have drawn instead (nil
    # when the scan was hooks_only). Presence demotes them where a readable Claude
    # session says otherwise.
    attr_reader :stale_waiting

    # Which report each :waiting path's state came from, fresh or stale-extended:
    # path => [inode, mtime], the mtime a nanosecond-exact Time. The reporter replaces its
    # file with `mv`, so every write is a new inode: two reports are two requests even
    # when their mtimes are equal. Presence closes a ◆ only against the report it belongs to.
    attr_reader :last_hook_reports

    # keep_roots: dirs whose reports are kept like a tracked worktree's even when absent from
    # a scan's paths (the config's worktree root), so a project whose tree failed to build
    # for one scan doesn't lose its old reports.
    def initialize(keep_roots: -> { [] })
      @keep_roots = keep_roots
      @seen = {} # pane_id => [last capture hash, monotonic when that content first appeared]
      @last_hook_states = {}
      @last_hook_ages = {}
      @last_waiting = Set.new
      @stale_waiting = {}
      @last_hook_reports = {}
    end

    # Where the reporter drops <state>\t<cwd>\t<epoch> files. Resolved from ENV on
    # every read (not frozen at load) so tests can redirect it per-example, and so
    # it tracks the exact precedence the hook sh-script uses: SWITCHBOARD_STATE_DIR,
    # else XDG_STATE_HOME, else ~/.local/state.
    def self.state_dir
      Paths.state("SWITCHBOARD_STATE_DIR", "agents")
    end

    # Wipe every hook-state file. Called on `quit`: tearing down all sb/ sessions
    # kills every agent at once, so their last-reported states are now stale — a
    # lingering :thinking would otherwise read as a live, working agent for up to
    # PRESENCE_TTL after the process is gone (you'd have to /resume to clear it).
    # Per-file isolated and fully rescued; a restarted agent re-reports its state
    # on SessionStart, so an over-eager wipe self-heals.
    def self.clear_all
      Dir.glob(File.join(state_dir, "*")).each do |file|
        File.delete(file) if File.file?(file)
      rescue StandardError
        next
      end
    rescue StandardError
      nil
    end

    # worktree_paths -> Hash<path, state>. Only worktrees with an agent appear.
    # hooks_only skips the Agents.active (tmux/pgrep/lsof) fallback entirely — the
    # warm-render path passes it so an off-screen sidebar stays cheap; hook-less /
    # activity-based dots just defer their freshness to the next visible scan.
    def scan(worktree_paths, hooks_only: false)
      hooks = read_hooks(worktree_paths + @keep_roots.call)
      process = nil # Agents.active, fetched lazily (skipped entirely if all hooked / hooks_only)
      panes = nil
      hook_states = {} # the hook-only subset, stashed for last_hook_states
      hook_ages = {}
      stale = {}
      reports = {}
      states = worktree_paths.each_with_object({}) do |wt, out|
        state, age = fresh_hook(wt, hooks)
        hook_ages[wt] = age if state
        if state == :thinking && !hooks_only && pane_delta(wt, panes ||= Tmux.work_panes) == :static
          # A fresh :thinking whose work pane has gone STATIC is a stale report —
          # the agent was interrupted / walked away (no Stop fires on Esc/Ctrl-C).
          # Render it resting (:done) but keep it OUT of hook_states, so the
          # completion edge (which rides hook_states only) rings no false chime —
          # exactly like the activity fallback below. Anything but :static falls
          # through to trust the hook (pane changed / no single pane / off-screen).
          out[wt] = :done
        elsif state
          out[wt] = hook_states[wt] = state
          reports[wt] = latest_hook(wt, hooks)[2] if state == :waiting
        elsif latest_hook(wt, hooks)&.first == :waiting &&
              (hooks_only ? @last_hook_states[wt] == :waiting : (process ||= Agents.active(worktree_paths)).include?(wt))
          # A prompt left open past the TTL. Off screen (hooks_only) it carries on only
          # if the previous scan held it, so a dead agent's report can't stand there forever.
          stale[wt] = hooks_only ? nil : activity(wt, panes ||= Tmux.work_panes)
          out[wt] = hook_states[wt] = :waiting
          reports[wt] = latest_hook(wt, hooks)[2]
        elsif !hooks_only && (process ||= Agents.active(worktree_paths)).include?(wt)
          out[wt] = activity(wt, panes ||= Tmux.work_panes)
        end
      end
      @last_hook_states = hook_states
      @last_hook_ages = hook_ages
      @stale_waiting = stale
      @last_hook_reports = reports
      @last_waiting = worktree_paths.select { |wt| latest_hook(wt, hooks)&.first == :waiting }.to_set
      states
    end


    # The freshest hook report at or under one worktree (:thinking, :done, :waiting), or nil:
    # what an agent there was doing when it last reported.
    def last_report(worktree_path)
      root = real(worktree_path)
      read_hooks([worktree_path]).select { |cwd, _| under?(cwd, root) }.min_by { |_, (_, age)| age }&.dig(1, 0)
    end

    private

    # Per-scan access to the resolved state dir — delegates to ::state_dir so the
    # read path and the teardown wipe (clear_all) always agree on the location.
    def state_dir
      self.class.state_dir
    end

    # Hook files: one line "<state>\t<cwd>\t<epoch>", keyed by the canonicalized
    # cwd as [state, age, [inode, mtime]]. Contents and stat come from one descriptor, so a
    # reporter `mv` between two reads can't pair one report's state with another's time. A fully-formed line whose worktree no longer exists is
    # garbage-collected so the dir can't grow without bound. Requiring all three
    # fields keeps a torn mid-write read from ever deleting a live worktree's file
    # — it just gets skipped for this cycle. Keying by realpath (not the raw cwd)
    # collapses two reports that resolve to the same dir into one entry, freshest
    # kept: a rename leaves a bridge symlink (old -> new) so a running agent's
    # frozen project dir keeps resolving, which aliases its stale pre-move file
    # and its fresh post-move file onto the same worktree.
    def read_hooks(worktree_paths = [])
      now = Time.now.to_i
      tracked = nil # canonicalized only when a report is old enough to need it
      Dir.glob(File.join(state_dir, "*")).each_with_object({}) do |file, h|
        text, stat = File.open(file) { |io| [io.read, io.stat] }
        state, cwd, epoch = text.chomp.split("\t", 3)
        next unless state && cwd && epoch && STATES.include?(state)

        unless Dir.exist?(cwd)
          File.delete(file)
          next
        end

        key = real(cwd)
        age = now - epoch.to_i
        # Age-based GC: the global codex hook reports from EVERY dir codex runs in (not
        # just switchboard worktrees), so an existing-dir file long past use would linger
        # forever on the dir-exists GC alone. Drop an untracked dir's report older than
        # STALE_GC. `age >` (not `.abs`) so a future-epoch/backward-clock file isn't reaped
        # as stale. A tracked worktree's (or kept root's) `done` or `waiting` has no age limit
        # (a killed agent's `thinking` still goes): a prompt left open over a
        # weekend is still unanswered, delete trusts an idle agent's `done` however old, and
        # the file goes with its folder or when delete clears it.
        if age > STALE_GC && (!KEPT.include?(state) || (tracked ||= worktree_paths.map { |wt| real(wt) }).none? { |wt| under?(key, wt) })
          File.delete(file)
          next
        end

        h[key] = [state.to_sym, age, [stat.ino, stat.mtime]] if !h.key?(key) || age < h[key][1]
      rescue StandardError
        next
      end
    rescue StandardError
      {}
    end

    # The freshest hook cwd at or under the worktree wins (deepest on a tie: an agent
    # launched in a subdir), but only if its report is still fresh: [state, age in seconds], or nil. Keys are already canonicalized
    # (read_hooks), so we only canonicalize the worktree — a symlinked worktree
    # root still matches the hook's physical `pwd -P`.
    def fresh_hook(worktree, hooks)
      state, age = latest_hook(worktree, hooks)
      [state, age] if state && age.abs <= PRESENCE_TTL # abs so a backward clock step (future epoch) still ages out
    end

    def latest_hook(worktree, hooks)
      wt = real(worktree)
      # The freshest report, the deepest on a tie: a kept report from a subdir the agent
      # left must not outrank a newer one from where it runs now.
      cwd = hooks.keys.select { |c| under?(c, wt) }.max_by { |c| [-hooks[c][1], c.length] }
      cwd && hooks[cwd]
    end

    # Did `worktree`'s agent WORK pane change since the last scan? The three-way
    # answer the coarse fallback (activity) and the :thinking corroboration share:
    #   :changed | :static | :unknown (no single pane, no baseline, failed capture,
    #                                   or content not yet held long enough to trust)
    # The pane is found by worktree PATH, not command — an agent's
    # pane_current_command is unreliable (Claude reports its version). Requires
    # EXACTLY ONE non-sidebar candidate; 0 or >1 (multi-window / extra shell) is
    # :unknown, so the caller trusts the hook rather than hash the wrong pane. A
    # :static verdict additionally requires the content to have held identical for
    # >= STATIC_MIN_AGE — so a sub-REFRESH rescan (a PR-poke, an action reload)
    # landing a fraction of a second after the last can't misread a still-animating
    # pane (two equal frames 0.3s apart) as idle. Age is measured from when the
    # content FIRST appeared, so a burst of rapid rescans can't keep resetting it.
    def pane_delta(worktree, panes)
      wt = real(worktree)
      under = panes.select { |_id, path| under?(real(path), wt) }
      return :unknown unless under.one?

      id, = under.first
      now = capture_hash(id)
      return :unknown if now.nil? # a FAILED capture is indistinguishable from static by value,
      #                             so treat it as "can't tell" — never downgrade on a tmux hiccup

      prev = @seen[id] # [hash, monotonic-when-this-content-first-appeared], nil on first sighting
      if prev.nil? || prev[0] != now
        @seen[id] = [now, monotonic] # new content (or first sighting): stamp when it appeared
        return prev.nil? ? :unknown : :changed
      end
      # Same content as last scan: only "static" once it has held long enough that a
      # working pane's animated TUI would have moved; else keep trusting the hook.
      monotonic - prev[1] >= STATIC_MIN_AGE ? :static : :unknown
    end

    # Coarse busy/idle for a hook-less agent: pane changed since last scan ->
    # thinking, else done. A missing pane / first sighting both read done (as
    # before). Can't tell "wants input" from "done" without hooks -> never :waiting.
    def activity(worktree, panes)
      pane_delta(worktree, panes) == :changed ? :thinking : :done
    end

    # A hash of the pane's visible content, or nil when the capture failed/was empty.
    # nil (not a constant like "".hash / 0) so pane_delta can tell a genuine read from
    # a tmux hiccup — else two failed captures would compare equal and read as static.
    def capture_hash(pane_id)
      out = `tmux -u capture-pane -p -t #{Shellwords.escape(pane_id)} 2>/dev/null`
      $?.success? && !out.empty? ? out.hash : nil
    rescue StandardError
      nil
    end

    # Monotonic clock (a seam the tests stub) — pane_delta measures how long a work
    # pane has held identical content against it. Monotonic, not wall-clock, so an
    # NTP/DST step can't make a just-seen pane read as long-static.
    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def under?(path, root)
      path == root || path.start_with?("#{root}/")
    end

    def real(path) = Paths.real_or_self(path)
  end
end
