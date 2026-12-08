# frozen_string_literal: true

require_relative "../adapters/claude_sessions"
require_relative "monitoring"
require_relative "notify"
require_relative "remote_link"

module Switchboard
  # What's running where, read from every source at once: raw evidence only. Policy that
  # needs a front end's state stays with that front end (the sidebar settles ◷ against its
  # edge tracker and rings its own edges).
  module Presence
    # agents: the dots, after merge_waiting. hook_states: the hook states the edge tracker
    # diffs, after the same merge. confirmed, answered: carry into the next scan
    # (merge_waiting). monitoring, notify: per the source. sessions: nil when that read failed
    # (no evidence, which must not read as "finished"). offstage, handoff, idle, fresh: see
    # session_evidence.
    Snapshot = Struct.new(:agents, :hook_states, :confirmed, :answered, :sessions, :offstage, :handoff, :idle,
                          :fresh, :monitoring, :notify, keyword_init: true)

    # merge_waiting's result. confirmed and answered map a path to the hook report
    # (AgentState#last_hook_reports) they belong to.
    Merge = Struct.new(:agents, :hook_states, :confirmed, :answered, keyword_init: true)

    module_function

    # An agent_state or monitoring failure raises, which the caller treats as a failed scan.
    # The other sources degrade alone. hooks_only (the dots) and cheap (sessions, off screen)
    # are independent: an on-screen reload after a delete passes only hooks_only.
    # `confirmed` and `answered` are the previous snapshot's.
    def scan(paths, agent_state:, hooks_only: false, cheap: false, confirmed: {}, answered: {})
      agents = agent_state.scan(paths, hooks_only: hooks_only)
      # AFTER the hooks: Claude writes `done` 13-29ms before `idle`, so a session read
      # that precedes the hook read (its ps/lsof take ~30-125ms) would widen that race.
      sessions = claude_sessions(paths, cheap: cheap)
      merge = merge_waiting(agents: agents, hook_states: agent_state.last_hook_states,
                            stale: agent_state.stale_waiting, sessions: sessions, confirmed: confirmed,
                            reports: agent_state.last_hook_reports, answered: answered, cheap: cheap)
      offstage, handoff, idle, fresh = session_evidence(sessions)
      Snapshot.new(agents: merge.agents, hook_states: merge.hook_states, confirmed: merge.confirmed,
                   answered: merge.answered, sessions: sessions, offstage: offstage, handoff: handoff, idle: idle,
                   fresh: fresh, monitoring: Monitoring.monitored(paths), notify: Notify.pending(paths))
    end

    # A Claude session's own status is the ◆'s evidence: the hook file says only that a
    # dialog opened (PermissionRequest), and nothing fires when you answer it. Per path,
    # with sessions read, in this order:
    #   - a session reads `waiting`: draw ◆, and hand the edge tracker :waiting too, so a
    #     background subagent's `done` over the open dialog rings nothing and the real finish
    #     still rings. The path is `confirmed` for its current report.
    #   - answered (below) for the current report: the approved tool is running, so draw ⠹
    #     and feed :thinking, keeping the baseline off :waiting so no later read re-rings. A
    #     settled idle (an Esc mid-tool fires no hook) or a session gone after a good read
    #     (the agent exited) rests it as ● silently, still answered, so it can't come back as
    #     a ◆. A failed read, an unknown status or a fresh idle keeps it at ⠹.
    #   - closed: busy/shell beside the very report the session confirmed (fresh or past
    #     the TTL), or beside a fresh report whose session status was written after it (Claude writes `busy` ~100ms after the answer,
    #     so an approval between two scans still counts). Draw ⠹, feed :thinking, and mark it
    #     answered. A cheap scan's records skip the process check, so its own timestamp
    #     evidence draws ⠹ but marks nothing and leaves the edge input alone.
    #   - a confirmed ◆ (any report while the hook still reads waiting) beside a settled
    #     idle: rejected with Esc. Rest it as ●, silently.
    #     Only a dialog the session reported clears this way.
    #   - a ◆ kept only by AgentState's stale-waiting extension, beside a session that
    #     reads a recognized idle/busy/shell: the session wins.
    # An unknown or missing status is no evidence of a close (fail closed). A failed session
    # read (nil) changes nothing but the answered carry. Returns a Merge of new objects.
    def merge_waiting(agents:, hook_states:, stale:, sessions:, confirmed: {}, reports: {}, answered: {}, cheap: false)
      # A confirmation outlives a rewrite of its report (the ~6s Notification, or the
      # PermissionRequest landing after a scan saw `waiting`): an idle can't sit beside an
      # open dialog, so the Esc rest below may trust it. Only the busy close needs the
      # exact report, since a busy can belong to the dialog before it.
      confirmed = confirmed.select { |path, _| hook_states[path] == :waiting }
      answered = current(answered, hook_states, reports)
      return carry_answered(agents, hook_states, confirmed, answered) if sessions.nil?

      merged = agents.dup
      effective = hook_states.dup
      kept = {}
      held = {}
      (agents.keys | sessions.keys | confirmed.keys | answered.keys).each do |path|
        recs = sessions.fetch(path, nil) # never sessions[path]: its default proc would add the key
        report = reports[path]
        if ClaudeSessions.waiting?(recs)
          merged[path] = :waiting
          effective[path] = :waiting if effective.key?(path)
          kept[path] = report
          next
        end
        next unless hook_states[path] == :waiting

        activity = ClaudeSessions.activity(recs)
        this_dialog = confirmed.key?(path) && confirmed[path] == report
        if answered.key?(path)
          held[path] = report
          if activity == :idle || (recs.nil? || recs.empty?)
            merged[path] = :done
            effective.delete(path)
          else
            merged[path] = effective[path] = :thinking
          end
        elsif activity == :offstage && (this_dialog || (!stale.key?(path) && answered_after?(recs, report)))
          merged[path] = :thinking
          if this_dialog || !cheap
            effective[path] = :thinking
            held[path] = report
          end
          kept[path] = report if this_dialog
        elsif confirmed.key?(path)
          kept[path] = confirmed[path]
          next unless activity == :idle

          merged[path] = :done
          effective.delete(path)
        elsif stale.key?(path) && activity
          merged[path] = stale[path] || :done
          effective.delete(path)
        end
      end
      Merge.new(agents: merged, hook_states: effective, confirmed: kept, answered: held)
    rescue StandardError
      carry_answered(agents, hook_states, confirmed, answered)
    end

    # The entries of a confirmed/answered map still about the report each path holds now:
    # a path whose hook moved off :waiting, whose report was replaced (a new request), or
    # that left the tree drops out.
    def current(map, hook_states, reports)
      map.select { |path, report| hook_states[path] == :waiting && reports[path] == report }
    end

    # Did a session record its busy/shell after this report was written, so the dialog it
    # opened has been answered? Exact: Time against Claude's integer epoch ms, never a Float.
    # A whole-second mtime (a coarse filesystem) can't order against a status in the same
    # second, and a status time that isn't an integer is no evidence.
    def answered_after?(recs, report)
      return false if report.nil?

      mtime = report[1]
      return false unless mtime.is_a?(Time) && mtime.nsec.positive?

      written_ms = mtime.to_r * 1000
      recs.any? do |r|
        ClaudeSessions::OFFSTAGE_STATUSES.include?(r[:status]) && r[:status_at].is_a?(Integer) &&
          r[:status_at] > written_ms
      end
    end

    # No session evidence this scan (the read failed, or the merge raised): everything passes
    # through, except that an answered prompt keeps its ⠹ and its :thinking edge input, so a
    # failed read can't put the baseline back to :waiting and ring an answered dialog again.
    # Can't raise: it falls back to the raw inputs.
    def carry_answered(agents, hook_states, confirmed, answered)
      merged = agents.dup
      effective = hook_states.dup
      answered.each_key { |path| merged[path] = effective[path] = :thinking }
      Merge.new(agents: merged, hook_states: effective, confirmed: confirmed, answered: answered)
    rescue StandardError
      Merge.new(agents: agents, hook_states: hook_states, confirmed: {}, answered: {})
    end

    # Live /remote-control links per worktree. Its own rescue (RemoteLink.scan is total
    # already) because a raise reaching a scan's failure handling would blank every dot.
    # `cheap` while off screen, so a hidden pane spawns no ps/lsof for links. `sessions` is
    # the scan's read; nil (it failed, or the scan raised before it) makes RemoteLink read
    # for itself. A separate call so a caller can run it after a failed scan.
    def links(paths, cheap:, sessions:, stale_after:)
      RemoteLink.scan(paths, stale_after: stale_after, cheap: cheap, sessions: sessions)
    rescue StandardError
      {}
    end

    def claude_sessions(paths, cheap:)
      ClaudeSessions.scan(paths, cheap: cheap)
    rescue StandardError
      nil
    end

    # The ◷ evidence: [{ path => pid } of sessions still running work after their turn
    # (busy/shell: draws ◷), the same for `busy` alone (a background agent: holds the
    # chime), Set of paths whose sessions read a settled idle, Set of paths with an idle
    # too fresh to trust]. Empty on no evidence.
    def session_evidence(sessions, now: Time.now)
      offstage = {}
      handoff = {}
      idle = Set.new
      fresh = Set.new
      (sessions || {}).each do |path, recs|
        case ClaudeSessions.activity(recs, now: now)
        when :offstage
          offstage[path] = recs.find { |r| ClaudeSessions::OFFSTAGE_STATUSES.include?(r[:status]) }[:pid]
          agent = recs.find { |r| r[:status] == ClaudeSessions::HANDOFF_STATUS }
          handoff[path] = agent[:pid] if agent
        when :idle then idle << path
        else fresh << path if recs.any? { |r| r[:status] == "idle" && !ClaudeSessions.settled_idle?(r, now) }
        end
      end
      [offstage, handoff, idle, fresh]
    rescue StandardError
      [{}, {}, Set.new, Set.new]
    end
  end
end
