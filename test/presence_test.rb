# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # The reads behind the sidebar's dots. What a failure does to the sidebar is pinned in
  # sidebar_test ("one presence source failing"); this pins the module's own contract.
  class PresenceTest < SandboxTest
    def agent_state(result = {}, &block)
      Object.new.tap do |as|
        as.define_singleton_method(:scan, &(block || ->(_paths, hooks_only: false) { result }))
        as.define_singleton_method(:last_hook_states) { result }
        as.define_singleton_method(:stale_waiting) { {} }
        as.define_singleton_method(:last_hook_reports) { {} }
      end
    end

    # Claude writes `done` 13-29ms before `idle`, so a session read ahead of the hook read
    # would widen that race with its ps/lsof.
    def test_the_hooks_are_read_before_the_sessions
      reads = []
      as = agent_state do |_paths, hooks_only: false|
        reads << :hooks
        {}
      end
      stub_method(ClaudeSessions, :scan, ->(*, **) { reads << :sessions; {} }) do
        Presence.scan(["/wt/a"], agent_state: as)
      end
      assert_equal %i[hooks sessions], reads
    end

    # The on-screen reload after a delete passes hooks_only alone, and a hidden pane's normal
    # scan passes cheap alone, so neither knob may imply the other.
    def test_hooks_only_reaches_the_agents_and_cheap_reaches_the_sessions
      [[true, false], [false, true]].each do |hooks_only, cheap|
        seen = []
        as = agent_state do |_paths, hooks_only: false|
          seen << hooks_only
          {}
        end
        stub_method(ClaudeSessions, :scan, ->(_paths, cheap: false) { seen << cheap; {} }) do
          Presence.scan(["/wt/a"], agent_state: as, hooks_only: hooks_only, cheap: cheap)
        end
        assert_equal [hooks_only, cheap], seen
      end
    end

    # Value: protects=idle and fresh reach the snapshot unswapped; fails_when=scan crosses the two
    # fields; why_new=the sidebar seam test stubs scan, so a swap survived the suite; seam=none;
    # no_claim=real session files (records stubbed)
    def test_a_snapshot_carries_each_source
      a = File.realpath(path)
      Monitoring.mark(a)
      Notify.mark(a)
      now_ms = Time.now.to_f * 1000
      settled = { status: "idle", status_at: now_ms - ((ClaudeSessions::SETTLE + 5) * 1000) }
      recs = { a => [{ status: "busy", pid: 7 }], "/settled" => [settled], "/fresh" => [{ status: "idle", status_at: now_ms }] }
      snap = stub_method(ClaudeSessions, :scan, ->(*, **) { recs }) do
        Presence.scan([a], agent_state: agent_state({ a => :done }))
      end
      assert_equal({ a => :done }, snap.agents)
      assert_equal recs, snap.sessions
      assert_equal({ a => 7 }, snap.offstage)
      assert_equal({ a => 7 }, snap.handoff)
      assert_equal Set["/settled"], snap.idle
      assert_equal Set["/fresh"], snap.fresh
      assert_includes snap.monitoring, a
      assert_includes snap.notify, a
    end

    # Value: protects=handoff names the busy session beside a shell one; fails_when=handoff reuses
    # the first offstage pid; why_new=every other row has one record, so that survived; seam=none;
    # no_claim=real session files (literal records)
    # --- merge_waiting: a Claude session's `waiting` is the ◆'s evidence ------------------
    # [agents, hook_states, confirmed, answered], positional for the older rows below.
    def merge(agents, hooks, stale, sessions, confirmed, **kw)
      Presence.merge_waiting(agents: agents, hook_states: hooks, stale: stale, sessions: sessions,
                             confirmed: confirmed, **kw).to_a
    end

    def waiting_rec = { status: "waiting", pid: 7 }
    def settled_idle = { status: "idle", pid: 7, status_at: (Time.now.to_f - ClaudeSessions::SETTLE - 5) * 1000 }
    def fresh_idle = { status: "idle", pid: 7, status_at: Time.now.to_f * 1000 }

    # Value: protects=a subagent's tool call can't turn an open dialog into a bold ● and a false chime; fails_when=the hook file wins over the session; why_new=Presence had no merge; seam=none; no_claim=real sessions-file semantics (live probe, 2.1.327)
    def test_a_session_at_a_dialog_overrules_a_hook_overwritten_to_done
      agents, hooks, confirmed = merge({ "/a" => :done }, { "/a" => :done }, {},
                                                        { "/a" => [waiting_rec] }, {})
      assert_equal({ "/a" => :waiting }, agents)
      assert_equal({ "/a" => :waiting }, hooks, "the edge tracker sees a steady waiting: no edge, baseline stays waiting")
      assert_equal({ "/a" => nil }, confirmed)
    end

    def test_an_unhooked_claude_at_a_dialog_draws_waiting_but_feeds_no_edge
      agents, hooks, = merge({}, {}, {}, { "/a" => [waiting_rec] }, {})
      assert_equal({ "/a" => :waiting }, agents)
      assert_empty hooks
    end

    # Value: protects=a rejected prompt's ◆ goes when its session settles idle, with no chime; fails_when=the confirmed rule is dropped or the path stays in the edge input; why_new=no Esc case existed; seam=none; no_claim=real Esc timing (live probe)
    def test_a_confirmed_dialog_rejected_with_esc_rests_without_an_edge
      agents, hooks, confirmed = merge({ "/a" => :waiting }, { "/a" => :waiting }, {},
                                                        { "/a" => [settled_idle] }, { "/a" => nil })
      assert_equal({ "/a" => :done }, agents)
      assert_empty hooks, "left out of the edge input: a waiting→done here would chime for a reject"
      assert_equal({ "/a" => nil }, confirmed, "stays cleared until the hook leaves waiting")
    end

    # Value: protects=the sessions file can't hide a dialog it never reported; fails_when=the clear skips the confirmed check; why_new=pins D9's fail-visible guard; seam=none; no_claim=which dialogs Claude reports as waiting
    def test_an_unconfirmed_waiting_beside_an_idle_session_keeps_its_diamond
      agents, hooks, confirmed = merge({ "/a" => :waiting }, { "/a" => :waiting }, {},
                                                        { "/a" => [settled_idle] }, {})
      assert_equal({ "/a" => :waiting }, agents)
      assert_equal({ "/a" => :waiting }, hooks)
      assert_empty confirmed
    end

    def test_a_confirmed_dialog_waits_for_a_settled_idle
      agents, = merge({ "/a" => :waiting }, { "/a" => :waiting }, {}, { "/a" => [fresh_idle] }, { "/a" => nil })
      assert_equal({ "/a" => :waiting }, agents, "an idle inside the 2s race window is no evidence yet")
    end

    def test_confirmed_ends_when_the_hook_moves_on
      _, _, confirmed = merge({ "/a" => :thinking }, { "/a" => :thinking }, {},
                                               { "/a" => [{ status: "busy", pid: 7 }] }, { "/a" => nil })
      assert_empty confirmed, "the next prompt starts fresh"
    end

    # Value: protects=Claude with a readable session gets no TTL extension (D2); fails_when=a stale ◆ ignores the session; why_new=stale_waiting is new; seam=none; no_claim=none beyond protects
    def test_a_readable_session_overrules_the_stale_waiting_extension
      agents, hooks, = merge({ "/a" => :waiting, "/b" => :waiting }, { "/a" => :waiting, "/b" => :waiting },
                                              { "/a" => :done, "/b" => nil }, { "/a" => [settled_idle] }, {})
      assert_equal :done, agents["/a"], "a session that says otherwise wins"
      assert_equal :waiting, agents["/b"], "no session (Codex): the extension stands"
      assert_equal({ "/b" => :waiting }, hooks)
    end

    # Value: protects=an undocumented session status can't erase a live ◆ (fail closed); fails_when=any non-empty session overrules the extension; why_new=the test above uses a recognized idle only; seam=none; no_claim=which statuses Claude adds later
    def test_an_unrecognized_session_status_leaves_the_stale_waiting_standing
      [{ status: "compacting", pid: 7 }, { pid: 7 }, fresh_idle].each do |rec|
        agents, hooks, = merge({ "/a" => :waiting }, { "/a" => :waiting }, { "/a" => :done },
                                                { "/a" => [rec] }, {})
        assert_equal :waiting, agents["/a"], "#{rec.inspect} is no evidence"
        assert_equal({ "/a" => :waiting }, hooks)
      end
    end

    # Value: protects=the merge never writes into the scan's shared sessions hash; fails_when=it reads sessions[path] through the default proc; why_new=ClaudeSessions.scan's hash keeps that proc; seam=none; no_claim=none beyond protects
    def test_the_merge_leaves_the_sessions_hash_untouched
      sessions = Hash.new { |h, k| h[k] = [] }
      merge({ "/a" => :done }, { "/a" => :done }, {}, sessions, { "/b" => nil })
      assert_empty sessions
    end

    def test_a_failed_session_read_changes_nothing
      args = [{ "/a" => :waiting }, { "/a" => :waiting }, { "/a" => :done }, nil, { "/a" => nil }]
      assert_equal args.values_at(0, 1, 4) + [{}], merge(*args)
    end

    # --- the answered close: a status written after the report closes the ◆ ---------------
    # A report one minute old with a fractional mtime: a whole-second fixture would take the
    # "no timestamp evidence" branch and every close test below would pass by accident.
    def report_time = @report_time ||= Time.at(Time.now.to_i - 60, 250_000_000, :nsec)
    def report = [42, report_time]
    def report_ms = (report_time.to_r * 1000).to_i
    def busy_at(offset_ms, status = "busy") = { status: status, pid: 7, status_at: report_ms + offset_ms }

    def merge_r(sessions, stale: {}, confirmed: {}, answered: {}, reports: { "/a" => report }, cheap: false,
                hooks: { "/a" => :waiting })
      merge(hooks.dup, hooks, stale, sessions, confirmed, reports: reports, answered: answered, cheap: cheap)
    end

    def test_the_fixture_report_has_a_fractional_mtime
      refute_equal 0, report_time.nsec
    end

    # Value: protects=an approval between two 3s scans clears the ◆ (the reported bug); fails_when=the close stays confirmed-only or compares Floats; why_new=no unconfirmed close existed; seam=none; no_claim=Claude's real timing (fixture times; the live check covers it)
    def test_a_busy_written_after_the_report_answers_an_unseen_dialog
      agents, hooks, confirmed, answered = merge_r({ "/a" => [busy_at(1_500)] })
      assert_equal({ "/a" => :thinking }, agents)
      assert_equal({ "/a" => :thinking }, hooks, "the answer leaves the baseline off :waiting")
      assert_empty confirmed
      assert_equal({ "/a" => report }, answered)
      assert_equal({ "/a" => report }, merge_r({ "/a" => [busy_at(1_500, "shell")] })[3], "shell counts like busy")
    end

    # Value: protects=the running turn's busy can't hide the ◆ it precedes; fails_when=the comparison ignores the report time or is non-strict; why_new=new rule; seam=none; no_claim=none beyond protects
    def test_a_busy_written_before_the_report_is_no_answer
      [-1_000, 0].each do |offset|
        agents, hooks, _, answered = merge_r({ "/a" => [busy_at(offset)] })
        assert_equal({ "/a" => :waiting }, agents, "#{offset}ms")
        assert_equal({ "/a" => :waiting }, hooks)
        assert_empty answered
      end
    end

    # Value: protects=an off-screen guess can't persist an answer; fails_when=a cheap scan records answered from its unverified records; why_new=new rule; seam=none; no_claim=process-identity checks (cheap path stubbed)
    def test_a_cheap_scan_draws_the_answer_but_records_nothing
      agents, hooks, _, answered = merge_r({ "/a" => [busy_at(1_500)] }, cheap: true)
      assert_equal({ "/a" => :thinking }, agents)
      assert_equal({ "/a" => :waiting }, hooks, "the edge input waits for a visible scan")
      assert_empty answered
    end

    # Value: protects=a confirmed dialog answered off screen is recorded, so the pane's next read can't re-ring it; fails_when=the cheap gate also skips confirmed closes; why_new=every confirmed close ran on a full scan; seam=none; no_claim=none beyond protects
    def test_a_confirmed_dialog_beside_busy_is_answered_whenever_it_was_written
      %w[busy shell].product([false, true]).each do |status, cheap|
        agents, hooks, confirmed, answered = merge_r({ "/a" => [busy_at(-5_000, status)] }, confirmed: { "/a" => report },
                                                                                            cheap: cheap)
        assert_equal({ "/a" => :thinking }, agents, "#{status} cheap=#{cheap}")
        assert_equal({ "/a" => :thinking }, hooks)
        assert_equal({ "/a" => report }, confirmed)
        assert_equal({ "/a" => report }, answered)
      end
    end

    # Value: protects=a confirmation of one request can't close the next; fails_when=confirmed is keyed by path alone; why_new=new keying; seam=none; no_claim=none beyond protects
    def test_a_confirmation_of_a_replaced_report_closes_nothing
      newer = [43, report_time + 3]
      agents, _, confirmed, answered = merge_r({ "/a" => [busy_at(1_500)] }, confirmed: { "/a" => report },
                                                                           reports: { "/a" => newer })
      assert_equal({ "/a" => :waiting }, agents, "the busy predates the newer report")
      assert_equal({ "/a" => report }, confirmed, "kept for an Esc, which can't sit beside an open dialog")
      assert_empty answered
    end

    # Value: protects=an Esc still rests a dialog whose report was rewritten after a scan saw it (the ~6s Notification, or a PermissionRequest landing after the session read waiting); fails_when=the Esc rest requires the exact report; why_new=identity keying made this fail; seam=none; no_claim=none beyond protects
    def test_an_esc_rests_a_confirmed_dialog_whose_report_was_rewritten
      [report, nil].each do |seen|
        agents, hooks, = merge_r({ "/a" => [settled_idle] }, confirmed: { "/a" => seen }, reports: { "/a" => [43, report_time + 6] })
        assert_equal({ "/a" => :done }, agents, seen.inspect)
        assert_empty hooks, "silent"
      end
    end

    def test_a_dialog_whose_own_waiting_is_read_keeps_its_diamond_beside_another_busy
      agents, _, confirmed, answered = merge_r({ "/a" => [{ status: "waiting", pid: 8 }, busy_at(1_500)] })
      assert_equal({ "/a" => :waiting }, agents)
      assert_equal({ "/a" => report }, confirmed)
      assert_empty answered
    end

    # Value: protects=a failed or unclear read never re-rings an answered dialog; fails_when=the hold drops on no evidence; why_new=new carry; seam=none; no_claim=none beyond protects
    def test_an_answer_holds_through_reads_that_say_nothing
      [nil, { "/a" => [{ status: "compacting", pid: 7 }] }, { "/a" => [fresh_idle] }].each do |sessions|
        agents, hooks, _, answered = merge_r(sessions, answered: { "/a" => report })
        assert_equal({ "/a" => :thinking }, agents, sessions.inspect)
        assert_equal({ "/a" => :thinking }, hooks)
        assert_equal({ "/a" => report }, answered)
      end
    end

    def test_a_merge_that_raises_still_holds_the_answer
      result = stub_method(ClaudeSessions, :waiting?, ->(*) { raise "boom" }) do
        merge_r({ "/a" => [busy_at(1_500)] }, answered: { "/a" => report })
      end
      assert_equal [{ "/a" => :thinking }, { "/a" => :thinking }, {}, { "/a" => report }], result
    end

    # Value: protects=an answered ◆ never comes back to ring after an Esc mid-tool or the agent's exit; fails_when=answered is dropped once the session rests; why_new=the resurrection path; seam=none; no_claim=none beyond protects
    def test_an_answered_dialog_rests_silently_and_never_comes_back
      [{ "/a" => [settled_idle] }, {}].each do |rest|
        answered = { "/a" => report }
        [rest, rest, {}].each do |sessions|
          agents, hooks, _, answered = merge_r(sessions, answered: answered)
          assert_equal({ "/a" => :done }, agents, sessions.inspect)
          assert_empty hooks, "left out of the edge input"
          assert_equal({ "/a" => report }, answered, "still answered, so it can't resurrect as a ◆")
        end
      end
    end

    def test_a_second_dialog_after_an_answer_draws_its_diamond_again
      agents, hooks, confirmed, answered = merge_r({ "/a" => [waiting_rec] }, answered: { "/a" => report })
      assert_equal({ "/a" => :waiting }, agents)
      assert_equal({ "/a" => :waiting }, hooks, "thinking → waiting: the new dialog rings")
      assert_equal({ "/a" => report }, confirmed)
      assert_empty answered
    end

    # Value: protects=a new request is never quieted by an old answer; fails_when=answered is keyed by path alone; why_new=new keying; seam=none; no_claim=none beyond protects
    def test_a_new_report_is_a_new_request_even_with_no_evidence
      [[43, report_time], [43, report_time + 2]].each do |newer|
        [nil, {}].each do |sessions|
          agents, hooks, _, answered = merge_r(sessions, answered: { "/a" => report }, reports: { "/a" => newer })
          assert_equal({ "/a" => :waiting }, agents, "#{newer.inspect} #{sessions.inspect}")
          assert_equal({ "/a" => :waiting }, hooks)
          assert_empty answered
        end
      end
    end

    def test_both_maps_drop_a_path_whose_hook_moved_on_or_that_left_the_tree
      sessions = { "/a" => [busy_at(1_500)] }
      [{ "/a" => :thinking }, {}].each do |hooks|
        _, _, confirmed, answered = merge_r(sessions, hooks: hooks, confirmed: { "/a" => report }, answered: { "/a" => report })
        assert_empty confirmed, hooks.inspect
        assert_empty answered
      end
    end

    # Value: protects=a long approved tool doesn't re-ring when its report passes the TTL; fails_when=the identity is dropped for stale reports; why_new=new carry; seam=none; no_claim=none beyond protects
    def test_an_answer_survives_the_report_going_stale
      [nil, { "/a" => [busy_at(1_500)] }].each do |sessions|
        agents, hooks, _, answered = merge_r(sessions, stale: { "/a" => :done }, answered: { "/a" => report })
        assert_equal({ "/a" => :thinking }, agents, sessions.inspect)
        assert_equal({ "/a" => :thinking }, hooks)
        assert_equal({ "/a" => report }, answered)
      end
    end

    # Value: protects=a dialog the session confirmed, answered after it outlived the TTL, turns to the spinner; fails_when=the confirmed close requires a fresh report again; why_new=three reviewers found the stale ◆ stuck; seam=none; no_claim=none beyond protects
    def test_a_confirmed_dialog_answered_past_the_ttl_is_answered
      agents, hooks, _, answered = merge_r({ "/a" => [busy_at(-5_000)] }, stale: { "/a" => :done }, confirmed: { "/a" => report })
      assert_equal({ "/a" => :thinking }, agents)
      assert_equal({ "/a" => :thinking }, hooks)
      assert_equal({ "/a" => report }, answered)
    end

    # The timestamp close stays fresh-only: an unconfirmed stale ◆ beside a later busy takes the stale branch.
    def test_an_unconfirmed_stale_dialog_beside_a_later_busy_rests
      agents, hooks, _, answered = merge_r({ "/a" => [busy_at(1_500)] }, stale: { "/a" => nil })
      assert_equal({ "/a" => :done }, agents)
      assert_empty hooks
      assert_empty answered
    end

    # A confirmed dialog whose session left (the agent exited with it open) keeps its ◆: no answer was seen.
    def test_a_confirmed_dialog_whose_session_left_keeps_its_diamond
      agents, _, confirmed, answered = merge_r({}, confirmed: { "/a" => report })
      assert_equal({ "/a" => :waiting }, agents)
      assert_equal({ "/a" => report }, confirmed)
      assert_empty answered
    end

    # Value: protects=an Esc stays confirmed-only, so the sessions file never hides a ◆ it didn't report; fails_when=the timestamp rule closes on idle; why_new=new rule beside the old guard; seam=none; no_claim=none beyond protects
    def test_a_later_idle_never_closes_an_unconfirmed_dialog
      agents, = merge_r({ "/a" => [{ status: "idle", pid: 7, status_at: report_ms + 1_000 }] })
      assert_equal({ "/a" => :waiting }, agents)
    end

    def test_a_whole_second_mtime_or_an_odd_status_time_is_no_evidence
      coarse = [42, Time.at(report_time.to_i)]
      assert_equal({ "/a" => :waiting }, merge_r({ "/a" => [busy_at(1_500)] }, reports: { "/a" => coarse })[0])
      [nil, "1800000000000", 1.0 / 0].each do |at|
        agents, = merge_r({ "/a" => [{ status: "busy", pid: 7, status_at: at }] })
        assert_equal({ "/a" => :waiting }, agents, at.inspect)
      end
    end

    # The live trace (2.1.337): the ~6s permission_prompt Notification rewrites the report
    # while the dialog is open, and the answer's busy still follows it.
    def test_the_slow_approval_trace_closes_against_the_rewritten_report
      rewritten = [43, report_time + 6]
      assert_equal({ "/a" => :waiting }, merge_r({ "/a" => [busy_at(3_000)] }, reports: { "/a" => rewritten })[0])
      assert_equal({ "/a" => rewritten }, merge_r({ "/a" => [busy_at(8_000)] }, reports: { "/a" => rewritten })[3])
    end

    def test_session_evidence_sorts_each_session_state
      now = Time.at(1_000)
      at = ->(secs_ago) { (now.to_f - secs_ago) * 1000 }
      offstage, handoff, idle, fresh = Presence.session_evidence(
        {
          "/agent" => [{ status: "busy", pid: 1 }],
          "/shell" => [{ status: "shell", pid: 2 }],
          "/mixed" => [{ status: "shell", pid: 3 }, { status: "busy", pid: 4 }],
          "/settled" => [{ status: "idle", status_at: at.call(ClaudeSessions::SETTLE) }],
          "/fresh" => [{ status: "idle", status_at: at.call(0) }],
          "/waiting" => [{ status: "waiting" }]
        },
        now: now
      )
      assert_equal({ "/agent" => 1, "/shell" => 2, "/mixed" => 3 }, offstage)
      assert_equal({ "/agent" => 1, "/mixed" => 4 }, handoff, "only a background agent holds the chime")
      assert_equal Set["/settled"], idle
      assert_equal Set["/fresh"], fresh
    end

    # Value: protects=scan hands merge_waiting the hook reports, the carried answers and cheap; fails_when=scan drops reports:, answered: or cheap: on the way in; why_new=every merge test calls merge_waiting directly and scan's stub had no reports; seam=none; no_claim=real session files (records stubbed)
    def test_scan_wires_the_reports_answers_and_cheap_into_the_merge
      a = File.realpath(path)
      at = Time.at(Time.now.to_i - 60, 250_000_000, :nsec)
      rep = [42, at]
      as = agent_state({ a => :waiting })
      as.define_singleton_method(:last_hook_reports) { { a => rep } }
      busy = { a => [{ status: "busy", pid: 7, status_at: (at.to_r * 1000).to_i + 1_500 }] }
      snap = stub_method(ClaudeSessions, :scan, ->(*, **) { busy }) { Presence.scan([a], agent_state: as) }
      assert_equal({ a => :thinking }, snap.agents, "the report reaches the timestamp close")
      assert_equal({ a => rep }, snap.answered)
      snap = stub_method(ClaudeSessions, :scan, ->(*, **) { busy }) { Presence.scan([a], agent_state: as, cheap: true) }
      assert_empty snap.answered, "a cheap scan records nothing"
      assert_equal({ a => :waiting }, snap.hook_states)
      snap = stub_method(ClaudeSessions, :scan, ->(*, **) { raise "unreadable" }) do
        Presence.scan([a], agent_state: as, answered: { a => rep })
      end
      assert_equal({ a => rep }, snap.answered, "the carried answer survives a failed read")
      assert_equal({ a => :thinking }, snap.hook_states)
    end

    def test_a_failed_session_read_is_nil_not_empty
      snap = stub_method(ClaudeSessions, :scan, ->(*, **) { raise "unreadable" }) do
        Presence.scan(["/wt/a"], agent_state: agent_state)
      end
      assert_nil snap.sessions, "{} would read as every session finished"
      assert_empty snap.offstage
    end

    # The read succeeded, so the evidence blanks without the read reporting a failure.
    def test_a_fault_reading_the_evidence_keeps_the_sessions
      recs = { "/wt/a" => [{ status: "busy", pid: 7 }] }
      snap = stub_method(ClaudeSessions, :scan, ->(*, **) { recs }) do
        stub_method(ClaudeSessions, :activity, ->(*, **) { raise "odd record" }) do
          Presence.scan(["/wt/a"], agent_state: agent_state)
        end
      end
      assert_equal recs, snap.sessions
      assert_empty snap.offstage
      assert_empty snap.handoff
    end

    def test_an_agent_state_fault_raises_to_the_caller
      as = agent_state { |*, **| raise "hook dir vanished" }
      assert_raises(RuntimeError) { Presence.scan(["/wt/a"], agent_state: as) }
    end

    def test_a_monitoring_fault_raises_to_the_caller
      stub_method(Monitoring, :monitored, ->(*) { raise "marker dir vanished" }) do
        assert_raises(RuntimeError) { Presence.scan(["/wt/a"], agent_state: agent_state) }
      end
    end

    def test_links_pass_every_argument_through
      seen = nil
      stub_method(RemoteLink, :scan, ->(paths, **kw) { seen = [paths, kw]; { "/wt/a" => [] } }) do
        result = Presence.links(["/wt/a"], cheap: true, sessions: { "/wt/a" => [] }, stale_after: 60)
        assert_equal({ "/wt/a" => [] }, result)
      end
      assert_equal [["/wt/a"], { stale_after: 60, cheap: true, sessions: { "/wt/a" => [] } }], seen
    end

    def test_a_link_fault_is_empty_links
      stub_method(RemoteLink, :scan, ->(*, **) { raise "format changed" }) do
        assert_equal({}, Presence.links(["/wt/a"], cheap: false, sessions: nil, stale_after: nil))
      end
    end
  end
end
