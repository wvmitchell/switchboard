# frozen_string_literal: true

require "timeout"
require_relative "support/sidebar_case"

module Switchboard
  # The sidebar's code reload (#48): asked by SIGUSR1 or the moved-keg backstop, it
  # execs itself in place at a safe point and the new image resumes from the payload.
  # exec, the preflight and tmux are stubbed; the decisions are what's pinned here
  # (the real exec is in test/smoke/sidebar_reload_smoke_test.rb).
  class SidebarReloadTest < SidebarCase
    def teardown
      trap(CodeReload::SIGNAL, "DEFAULT") # a test that installed the real trap never leaks it
      super
    end

    # --- start-up: the cold start is unchanged (R3), a resume shows no blank frame ----

    # Drives the real `run` against an EOF stdin (the loop exits on its first read).
    # Returns [stdout, call log, sidebar].
    def run_sidebar(visible:, resume: nil, prewarm: true, session: "sb/app/x", held_stdin: nil)
      File.write(ENV["SWITCHBOARD_CONFIG"], "projects: []\n")
      ENV[CodeReload::RESUME_ENV] = resume if resume
      sb = Sidebar.new
      sb.instance_variable_get(:@config).define_singleton_method(:prewarm?) { prewarm }
      log = []
      %i[pin_if_resized cursor_to_current render reconcile_on_launch].each { |m| sb.define_singleton_method(m) { |*| log << m } }
      sb.define_singleton_method(:reload) { |**kw| log << [:reload, kw] }
      sb.define_singleton_method(:warm_reload) { |*| log << :warm_reload }
      stdin, w = IO.pipe
      held_stdin ? held_stdin.call(sb, w) : w.close
      stdin.define_singleton_method(:raw!) { nil }
      stdin.define_singleton_method(:cooked!) { nil }
      tag = ->(_pane, value, **) { log << [:tag, value, sb.instance_variable_get(:@reloader).wake_r ? :trap_first : :tag_first] }
      out = with_stdin(stdin) do
        stub_method(Tmux, :enable_focus_events, -> {}) do
          stub_method(Tmux, :session_of, ->(*) { session }) do
            stub_method(Tmux, :pane_tty, ->(*) { nil }) do
              stub_method(CodeReload, :tag_sidebar_pane, tag) do
                stub_method(Tmux, :visible?, ->(*) { visible }) do
                  stub_method(Tmux, :focused?, ->(*) { false }) { capture_stdout { sb.run } }
                end
              end
            end
          end
        end
      end
      [out, log, sb]
    end

    def untagged(log) = log.reject { |e| e.is_a?(Array) && e.first == :tag }

    def wheel_flood(tick_due:)
      ticks = 0
      _out, log, = run_sidebar(visible: true, held_stdin: lambda { |sb, w|
        sb.define_singleton_method(:scan_due?) { tick_due }
        sb.define_singleton_method(:tick) { ticks += 1; true }
        w.write("\e[<64;5;5M" * 300) # past one READ_BYTES read, so a report splits
        w.close
      })
      [log.count(:render), ticks]
    end

    # Value: protects=a wheel flood costs no repaints and can't starve the tick that applies a
    # mouse-off or config edit; fails_when=the render skip or the post-read tick goes, or the
    # skip reuses handle's return (ending the loop); why_new=both Eng voices; seam=none;
    # no_claim=real trackpad rates
    def test_a_wheel_flood_skips_its_repaint_but_still_ticks
      renders, ticks = wheel_flood(tick_due: false)
      assert_equal 2, renders, "the opening paint and the first loop top, none for the flood"
      assert_equal 0, ticks
      renders, ticks = wheel_flood(tick_due: true)
      assert_operator ticks, :>=, 1, "a due tick runs though the select never timed out"
      assert_operator renders, :>, 2, "and what it changed is painted"
    end
    def reloader(sb) = sb.instance_variable_get(:@reloader)
    def request(sb) = reloader(sb).request_reload(visible: sb.instance_variable_get(:@visible))

    # Value: protects=today's first paint for every normal spawn (R3); fails_when=the resume
    # branch leaks into a cold start; why_new=run's startup had no unit test; seam=none;
    # no_claim=real terminal rendering (stubbed tmux, captured stdout)
    def test_a_cold_start_on_screen_is_unchanged
      out, log, = run_sidebar(visible: true)
      assert_includes out, "\e[2J", "a fresh sidebar clears its pane"
      assert_equal [:pin_if_resized, :render, [:reload, {}], :cursor_to_current, :render], untagged(log)
    end

    def test_a_cold_start_off_screen_paints_nothing
      out, log, = run_sidebar(visible: false)
      assert_includes out, "\e[2J"
      assert_empty untagged(log), "no paint, no reload: a hidden pane waits for its switch-in"
    end

    # Value: protects=a reload of the home sidebar never re-runs launch-time pruning (a fleet
    # reload would prune N times); fails_when=the @resume guard is dropped; seam=none
    def test_only_a_launch_of_home_prunes_not_a_reload
      _, log, = run_sidebar(visible: false, session: Tmux::HOME)
      assert_includes log, :reconcile_on_launch, "a fresh home sidebar prunes, as before"
      _, log, = run_sidebar(visible: false, session: Tmux::HOME, resume: CodeReload.encode)
      refute_includes log, :reconcile_on_launch
    end

    def test_the_tag_goes_on_after_the_trap
      _, log, = run_sidebar(visible: false)
      assert_equal [[:tag, Process.pid, :trap_first]], log.select { |e| e.is_a?(Array) && e.first == :tag },
                   "a sender may signal the moment it sees the tag (R4)"
    end

    def test_run_restores_the_signal_handler_on_exit
      before = trap(CodeReload::SIGNAL, "DEFAULT")
      trap(CodeReload::SIGNAL, before)
      run_sidebar(visible: false)
      assert_equal before, trap(CodeReload::SIGNAL, "DEFAULT"), "teardown puts back what was there"
    end

    def test_a_resume_on_screen_skips_the_clear_and_the_empty_paint
      out, log, sb = run_sidebar(visible: true, resume: CodeReload.encode(offset: 2, announce: true))
      refute_includes out, "\e[2J", "the old image's frame stays up until ours overwrites it"
      assert_equal [:pin_if_resized, [:reload, { announce_sounds: true }], :cursor_to_current, :render], untagged(log),
                   "no carried cursor (a respawned old sidebar): start on the current workspace, like a fresh one"
      assert_equal 2, offset_of(sb)
      refute ENV.key?(CodeReload::RESUME_ENV), "taken, so no child inherits it"
    end

    # Value: protects=a reloaded sidebar keeps its own cursor row instead of jumping "here";
    # fails_when=the fallback runs even with a carried cursor; seam=none
    def test_a_resume_with_a_cursor_leaves_it_to_the_carried_row
      cursor = { "kind" => "ws", "project" => "app", "path" => "/wt/b", "branch" => nil }
      _, log, = run_sidebar(visible: true, resume: CodeReload.encode(cursor: cursor))
      refute_includes log, :cursor_to_current, "restore_resumed_cursor owns it (with its own fallback)"
    end

    def test_a_resume_announces_only_when_the_payload_says_so
      _, log, = run_sidebar(visible: true, resume: CodeReload.encode)
      assert_includes log, [:reload, { announce_sounds: false }], "a switch-in reload owes a silent catch-up (R7)"
    end

    # Value: protects=a fleet restarted at once doesn't rescan git at once (P1); fails_when=a
    # resumed hidden pane warms immediately; seam=none
    def test_a_resume_off_screen_waits_out_the_spread_before_its_first_warm
      ENV[CodeReload::SPREAD_ENV] = "30"
      _, log, sb = run_sidebar(visible: false, resume: CodeReload.encode)
      assert_empty untagged(log)
      assert_operator reloader(sb).instance_variable_get(:@warm_not_before), :>, sb.send(:monotonic)
      refute reloader(sb).send(:warm_spread_over?)
    end

    def test_a_resume_restores_the_carried_baseline
      _, _, sb = run_sidebar(visible: false, resume: CodeReload.encode(hook_states: { "/wt/a" => :thinking }))
      assert_equal :thinking, sb.instance_variable_get(:@edges).last_state("/wt/a")
    end

    def test_a_resume_restores_the_answered_dialogs
      at = Time.at(1_790_000_000, 123_456_789, :nsec)
      _, _, sb = run_sidebar(visible: false, resume: CodeReload.encode(answered: { "/wt/a" => [42, at] }))
      assert_equal({ "/wt/a" => [42, at] }, sb.instance_variable_get(:@waiting_answered))
      _, _, sb = run_sidebar(visible: false, resume: BARE_PAYLOAD)
      assert_equal({}, sb.instance_variable_get(:@waiting_answered), "an older payload starts with none")
    end

    # Value: protects=a reload hands its answered dialogs to the new image; fails_when=resume_payload stops passing @waiting_answered; why_new=the test above decodes a hand-built payload; seam=none; no_claim=none beyond protects
    def test_the_payload_carries_the_answered_dialogs
      at = Time.at(1_790_000_000, 123_456_789, :nsec)
      sb = sidebar(nodes: [proj("app"), ws("a", path: "/wt/a")])
      sb.instance_variable_set(:@waiting_answered, { "/wt/a" => [42, at] })
      assert_equal({ "/wt/a" => [42, at] }, CodeReload.decode(sb.send(:resume_payload))[:answered])
    end

    # --- payloads older code handed over (the cross-version contract) -------------

    CARRIED_CURSOR = { "kind" => "ws", "project" => "app", "path" => "/wt/b", "branch" => nil }.freeze
    # Printed by CodeReload.encode as those releases shipped it. Never regenerate these.
    FULL_PAYLOADS = {
      "0.59.0" => '{"v":1,"cursor":{"kind":"ws","project":"app","path":"/wt/b","branch":null},"offset":3,' \
                  '"hook_states":{"/wt/a":"thinking","/wt/c":"done"},"notify":{"/wt/a":[1790000000,123456789]},"announce":true}',
      "0.66.12" => '{"v":1,"cursor":{"kind":"ws","project":"app","path":"/wt/b","branch":null},"offset":3,' \
                   '"hook_states":{"/wt/a":"thinking","/wt/c":"done"},"notify":{"/wt/a":[1790000000,123456789]},"announce":true}'
    }.freeze
    # The respawn marker those releases hand a restarted sidebar, and the least decode accepts.
    BARE_PAYLOAD = '{"v":1,"cursor":null,"offset":0,"hook_states":{},"notify":{},"announce":false}'
    MINIMAL_PAYLOAD = '{"v":1,"cursor":{"kind":"ws","project":"app","path":"/wt/b","branch":null}}'

    # Value: protects=a sidebar upgraded from any shipped release keeps its cursor, scroll, dots
    # and alert cursors across the exec; fails_when=the resume path stops reading a shipped field;
    # why_new=encode and decode were only tested against each other; seam=none;
    # no_claim=running the old image itself (the sandbox round trip does)
    def test_a_shipped_full_payload_resumes_with_everything_it_carried
      FULL_PAYLOADS.each do |release, raw|
        _, log, sb = run_sidebar(visible: true, resume: raw)
        edges = sb.instance_variable_get(:@edges)
        assert_includes log, [:reload, { announce_sounds: true }], release
        refute_includes log, :cursor_to_current, release
        assert_equal CARRIED_CURSOR, sb.instance_variable_get(:@resume_cursor), release
        assert_equal 3, offset_of(sb), release
        assert_equal :thinking, edges.last_state("/wt/a"), release
        assert_equal :done, edges.last_state("/wt/c"), release
        assert_equal({ "/wt/a" => Time.at(1_790_000_000, 123_456_789, :nsec) }, edges.baseline[:notify], release)
      end
    end

    def test_a_minimal_payload_resumes_silently_on_its_cursor
      _, log, sb = run_sidebar(visible: true, resume: MINIMAL_PAYLOAD)
      assert_includes log, [:reload, { announce_sounds: false }]
      refute_includes log, :cursor_to_current
      assert_equal CARRIED_CURSOR, sb.instance_variable_get(:@resume_cursor)
      assert_equal 0, offset_of(sb)
    end

    def test_a_bare_respawn_marker_resumes_on_the_current_workspace
      out, log, = run_sidebar(visible: true, resume: BARE_PAYLOAD)
      refute_includes out, "\e[2J", "still a reload, not a launch"
      assert_equal [:pin_if_resized, [:reload, { announce_sounds: false }], :cursor_to_current, :render], untagged(log)
    end

    # Value: protects=the preflight an older sidebar runs against this code accepts what that
    # sidebar hands over, or the whole fleet stays on old code and flags itself failed;
    # fails_when=Sidebar.check stops applying a shipped payload; seam=none
    def test_the_check_accepts_every_shipped_payload_shape
      File.write(ENV["SWITCHBOARD_CONFIG"], "projects: []\n")
      [*FULL_PAYLOADS.values, BARE_PAYLOAD, MINIMAL_PAYLOAD].each do |raw|
        ENV[CodeReload::RESUME_ENV] = raw
        assert Sidebar.check, raw
        refute ENV.key?(CodeReload::RESUME_ENV), "taken, so no child inherits it"
      end
    end

    # --- the carried cursor -------------------------------------------------------

    def test_the_cursor_returns_to_its_row_by_identity
      b = ws("b")
      sb = sidebar(nodes: [proj("app"), ws("a"), b])
      sb.instance_variable_set(:@resume_cursor, { "kind" => "ws", "project" => "app", "path" => b.path, "branch" => nil })
      sb.send(:restore_resumed_cursor)
      assert_equal "b", current_node(sb).name
      assert_nil sb.instance_variable_get(:@resume_cursor), "once only"
    end

    # Value: protects=a hot reload never leaves the cursor on the header, where d offers to remove
    # the project, when only the selected branch row went; fails_when=the header is tried before
    # the workspace; why_new=the tests around it carry a workspace row; seam=none
    def test_a_vanished_branch_row_falls_back_to_its_workspace
      b = ws("b")
      sb = sidebar(nodes: [proj("app"), ws("a"), b])
      sb.instance_variable_set(:@resume_cursor, { "kind" => "br", "project" => "app", "path" => b.path, "branch" => "gone" })
      sb.send(:restore_resumed_cursor)
      assert_equal "b", current_node(sb).name
    end

    def test_a_vanished_cursor_row_falls_back_to_its_project_header
      sb = sidebar(nodes: [proj("app"), ws("a"), ws("b")], current_path: "/wt/a", cursor: 2)
      sb.instance_variable_set(:@resume_cursor, { "kind" => "ws", "project" => "app", "path" => "/wt/gone", "branch" => nil })
      sb.send(:restore_resumed_cursor)
      assert_equal "proj", current_node(sb).kind, "a row just deleted"
    end

    def test_a_vanished_cursor_row_with_no_header_falls_back_to_the_current_workspace
      a = ws("a")
      sb = sidebar(nodes: [proj("app"), a, ws("b")], current_path: a.path, cursor: 2)
      sb.instance_variable_set(:@resume_cursor, { "kind" => "ws", "project" => "gone", "path" => "/wt/gone", "branch" => nil })
      sb.send(:restore_resumed_cursor)
      assert_equal "a", current_node(sb).name
    end

    # An older sidebar's search could show a folded project's rows, so its resume payload can
    # carry a cursor inside one.
    def test_an_older_sidebars_cursor_inside_a_folded_project_lands_on_its_header
      sb = sidebar(nodes: [proj("app"), proj("api"), ws("oauth", project: "api")], collapsed: ["api"], cursor: 0)
      sb.instance_variable_set(:@resume_cursor, { "kind" => "ws", "project" => "api", "path" => "/wt/oauth", "branch" => nil })
      sb.send(:restore_resumed_cursor)
      assert_equal %w[proj api], [current_node(sb).kind, current_node(sb).project]
    end

    # --- when it execs ------------------------------------------------------------

    def reloading(visible:)
      sb = sidebar(nodes: [proj("app"), ws("a")])
      sb.instance_variable_set(:@visible, visible)
      execs = []
      sb.define_singleton_method(:reexec) { execs << :exec }
      [sb, execs]
    end

    def test_a_signal_on_screen_execs_at_the_next_loop_top
      sb, execs = reloading(visible: true)
      reloader(sb).instance_variable_set(:@reload_signal, true)
      sb.send(:maybe_reexec)
      assert_equal [:exec], execs
    end

    def test_off_screen_it_waits_for_its_spread_then_execs
      ENV[CodeReload::SPREAD_ENV] = "30"
      sb, execs = reloading(visible: false)
      reloader(sb).instance_variable_set(:@reload_signal, true)
      sb.send(:maybe_reexec)
      assert_empty execs, "a hidden pane spreads out"
      reloader(sb).instance_variable_set(:@reexec_at, sb.send(:monotonic) - 1)
      sb.send(:maybe_reexec)
      assert_equal [:exec], execs
    end

    def test_a_switch_in_makes_a_waiting_reload_due_at_once
      ENV[CodeReload::SPREAD_ENV] = "30"
      sb, execs = reloading(visible: false)
      request(sb)
      sb.instance_variable_set(:@visible, true) # what the C-l switch poke does
      sb.send(:maybe_reexec)
      assert_equal [:exec], execs, "D2: switch in before it reloaded, see it within a second"
    end

    # Value: protects=a turn that finished while this pane was away rings nowhere across a switch-in
    # swap: the payload carries the silent catch-up's baseline; fails_when=the swap runs before the
    # switch-in scan, or that scan stops advancing the baseline; why_new=the ordering test stubs
    # reload, so no real scan feeds a real payload; seam=none; no_claim=the new image's real boot
    # (payload decoded into a fresh Edges; rebuild, diffs, PR/update spawns stubbed)
    def test_a_switch_in_swap_carries_the_catch_up_baseline_so_nothing_replays
      a = real_dir("a")
      sb, = reloading(visible: false)
      sb.instance_variable_set(:@nodes, [proj("app"), ws("a", path: a)])
      sb.instance_variable_get(:@edges).restore_baseline(hook_states: { a => :thinking }, notify: {}) # left mid-turn
      as = Struct.new(:last_hook_states, :stale_waiting, :last_hook_reports).new({ a => :done }, {}, {})                                          # finished while away
      as.define_singleton_method(:scan) { |_paths, hooks_only: false| { a => :done } }
      sb.instance_variable_set(:@agent_state, as)
      %i[rebuild locate refresh_diffs].each { |m| sb.define_singleton_method(m) { |*| nil } }
      sb.instance_variable_get(:@update).define_singleton_method(:maybe_check) { |*| nil }
      sb.instance_variable_get(:@edges).define_singleton_method(:refresh_stale_prs) { |*| nil }
      sb.instance_variable_get(:@edges).define_singleton_method(:maybe_refresh_prs) { |*| nil }
      payload = nil
      sb.define_singleton_method(:reexec) { payload = CodeReload.decode(resume_payload) }
      sounds = []
      stub_method(Sound, :play, ->(spec, **) { sounds << spec }) do
        request(sb)
        stub_method(Tmux, :visible?, ->(*) { true }) { sb.send(:reload_and_refresh) }
        sb.send(:maybe_reexec)
        refute_nil payload, "the swap still happens after the catch-up"
        assert_equal({ a => :done }, payload[:hook_states], "the payload is the catch-up's baseline")
        refute payload[:announce], "a silent catch-up doesn't license the new image's first scan to ring"
        fresh = Sidebar::Edges.new
        fresh.restore_baseline(hook_states: payload[:hook_states], notify: payload[:notify])
        assert_empty fresh.on_scan({ a => :done }, monitoring: Set.new, nodes: [ws("a", path: a)], config: Config.new,
                                                   current_path: nil, announce_sounds: true, refresh_prs: false),
                     "the new image sees no edge for a turn the old one already caught up on"
      end
      assert_empty sounds, "rung by the pane on screen when it finished, never again here"
    end

    def test_a_switch_storm_still_coalesces_with_a_reload_pending
      sb, = reloading(visible: false)
      request(sb)
      sb.instance_variable_set(:@last_reload, sb.send(:monotonic)) # reloaded just now
      log = []
      sb.define_singleton_method(:reload) { |**| log << :reload }
      sb.define_singleton_method(:locate) { log << :locate }
      stub_method(Tmux, :visible?, ->(*) { true }) { sb.send(:reload_and_refresh) }
      assert_equal [:locate], log, "inside POKE_TTL the poke only locates, reload pending or not"
    end

    # Value: protects=a switch-in reload that adds a row above the cursor leaves it on the same
    # workspace, so a key read with the poke acts on what was selected; fails_when=the reload
    # keeps the row index instead of its identity; seam=none
    def test_the_switch_in_reload_keeps_the_cursor_on_its_workspace
      sb = sidebar(nodes: [proj("app"), ws("b", path: "/wt/b")], cursor: 1)
      grown = [proj("app"), ws("a", path: "/wt/a"), ws("b", path: "/wt/b")] # "a" made in another session
      sb.define_singleton_method(:reload) do |**|
        @nodes = grown
        recompute_rows
      end
      stub_method(Tmux, :visible?, ->(*) { true }) { sb.send(:reload_and_refresh) }
      assert_equal "/wt/b", sb.send(:current).path
    end

    # Value: protects=a cursor on a workspace's second branch row stays on that branch through a
    # switch-in reload (sibling branch rows share the path); fails_when=row identity ignores the
    # branch; seam=none
    def test_the_switch_in_reload_keeps_the_cursor_on_its_branch_row
      rows = [proj("app"), ws("a", path: "/wt/a"),
              Tree::Node.new(kind: "br", project: "app", path: "/wt/a", branch: "one"),
              Tree::Node.new(kind: "br", project: "app", path: "/wt/a", branch: "two")]
      sb = sidebar(nodes: rows, cursor: 3)
      sb.define_singleton_method(:reload) { |**| recompute_rows }
      stub_method(Tmux, :visible?, ->(*) { true }) { sb.send(:reload_and_refresh) }
      assert_equal "two", sb.send(:current).branch
    end

    # Value: protects=a switch-in inside POKE_TTL with a reload pending hands the new image a
    # silent first scan (no catch-up re-baselined it); fails_when=the announce stamp survives;
    # seam=none
    def test_a_throttled_switch_in_hands_over_a_silent_payload
      sb, = reloading(visible: false)
      request(sb)
      sb.instance_variable_set(:@last_reload, sb.send(:monotonic))
      reloader(sb).instance_variable_set(:@last_announce_scan, sb.send(:monotonic)) # rang just before leaving
      sb.define_singleton_method(:locate) { nil }
      stub_method(Tmux, :visible?, ->(*) { true }) { sb.send(:reload_and_refresh) }
      refute CodeReload.decode(sb.send(:resume_payload))[:announce]
    end

    # Value: protects=the caught-up tree is on screen while the preflight runs (up to 3s), not
    # the frame from before the switch; fails_when=reexec checks before it paints; seam=none
    def test_reexec_paints_before_its_preflight
      order = []
      sb = sidebar(nodes: [proj("app"), ws("a")])
      sb.define_singleton_method(:render) { order << :render }
      exec_sidebar(preflight: :failed, sb: sb) { flunk "no exec" }
      stub_method(CodeReload, :preflight, ->(*, **) { order << :preflight; :failed }) do
        stub_method(CodeReload, :real_bin, ->(*) { "/Cellar/new/bin/switchboard" }) do
          stub_method(CodeReload, :flag_failed_reload, ->(*) {}) { sb.send(:reexec) }
        end
      end
      assert_equal %i[render preflight], order.last(2)
    end

    # Value: protects=a hidden pane never paints for a swap (a hidden pane's frame shows on its
    # switch-in); fails_when=the paint loses its visibility gate; seam=none
    def test_a_hidden_panes_reexec_paints_nothing
      sb = sidebar(nodes: [proj("app"), ws("a")])
      sb.instance_variable_set(:@visible, false)
      sb.define_singleton_method(:render) { flunk "no paint off screen" }
      ENV["SWITCHBOARD_BIN"] = "/opt/sb/bin/switchboard"
      stub_method(CodeReload, :real_bin, ->(*) { "/Cellar/new/bin/switchboard" }) do
        stub_method(CodeReload, :preflight, ->(*, **) { :failed }) do
          stub_method(CodeReload, :flag_failed_reload, ->(*) {}) { sb.send(:reexec) }
        end
      end
    end

    # Value: protects=a switch-in with a code reload pending catches up silently BEFORE the swap,
    # and a key read in the same batch as the poke acts on that caught-up tree; fails_when=the
    # pending-reload skip comes back, or the catch-up moves to the loop top or after exec; seam=none
    def test_keys_batched_with_the_switch_poke_see_the_caught_up_tree
      sb, execs = reloading(visible: false)
      request(sb)
      sb.define_singleton_method(:reload) { |**kw| execs << [:reload, kw] }
      sb.define_singleton_method(:move) { |*| execs << :move }
      stub_method(Tmux, :visible?, ->(*) { true }) { sb.send(:handle, "\fj") }
      sb.send(:maybe_reexec)
      assert_equal [[:reload, { announce_sounds: false }], :move, :exec], execs
    end

    def test_an_overlay_holds_the_reload
      [[:@help, true], [:@link_view, { path: "/wt/a" }]].each do |ivar, value|
        sb, execs = reloading(visible: true)
        sb.instance_variable_set(ivar, value)
        request(sb)
        sb.send(:maybe_reexec)
        assert_empty execs, "#{ivar} open: wait"
        sb.instance_variable_set(ivar, ivar == :@help ? false : nil)
        sb.send(:maybe_reexec)
        assert_equal [:exec], execs, "#{ivar} closed: go"
      end
    end

    def test_typing_a_search_holds_the_reload_and_committing_it_lets_go
      sb, execs = reloading(visible: true)
      sb.send(:dispatch, "/")
      sb.send(:handle, "a")
      request(sb)
      sb.send(:maybe_reexec)
      assert_empty execs, "typing: wait"
      sb.send(:handle, "\r")
      refute sb.instance_variable_get(:@search).typing?
      sb.send(:maybe_reexec)
      assert_equal [:exec], execs, "done typing: go"
    end

    # Value: protects=a held reload never spins the CPU (R8); fails_when=frame_timeout honors a
    # passed deadline while blocked; seam=none
    def test_a_blocked_overdue_reload_keeps_the_normal_timeout
      sb, = reloading(visible: false)
      reloader(sb).instance_variable_set(:@reload_requested, true)
      reloader(sb).instance_variable_set(:@reexec_at, sb.send(:monotonic) - 5)
      sb.instance_variable_set(:@help, true)
      assert_equal Sidebar::IDLE, sb.send(:frame_timeout)
      sb.instance_variable_set(:@help, false)
      assert_equal 0, sb.send(:frame_timeout), "unblocked: wake now"
    end

    def test_a_spread_reload_shortens_the_off_screen_wait
      sb, = reloading(visible: false)
      reloader(sb).instance_variable_set(:@reload_requested, true)
      reloader(sb).instance_variable_set(:@reexec_at, sb.send(:monotonic) + 2)
      assert_operator sb.send(:frame_timeout), :<=, 2
      # Value: protects=a far deadline never stretches the sleep, so tick keeps polling visibility;
      # fails_when=frame_timeout sleeps until the deadline; why_new=only a near deadline was tried;
      # seam=none; no_claim=real select timing (reads the timeout only)
      reloader(sb).instance_variable_set(:@reexec_at, sb.send(:monotonic) + 1000)
      assert_equal Sidebar::IDLE, sb.send(:frame_timeout)
    end

    def test_the_switch_poke_still_reloads_while_an_overlay_holds_the_exec
      sb, = reloading(visible: false)
      request(sb)
      sb.instance_variable_get(:@search).start(nil) # a typing search holds the exec
      reloads = 0
      sb.define_singleton_method(:reload) { |**| reloads += 1 }
      sb.define_singleton_method(:reload_due?) { true }
      stub_method(Tmux, :visible?, ->(*) { true }) { sb.send(:reload_and_refresh) }
      assert_equal 1, reloads, "a held reload must not starve the switch-in refresh"
    end

    # Value: protects=a split escape never reaches the new image as a bare key (`O` opens the
    # repo); fails_when=exec runs with a partial sequence pending; seam=none
    def test_a_half_read_escape_sequence_holds_the_exec
      sb, execs = reloading(visible: true)
      sb.instance_variable_set(:@pending, +"\e[")
      request(sb)
      sb.send(:maybe_reexec)
      assert_empty execs
      sb.instance_variable_set(:@pending, +"")
      sb.send(:maybe_reexec)
      assert_equal [:exec], execs
    end

    # Value: protects=a held escape never spins the CPU on an overdue reload (Red Team pass 2);
    # fails_when=the pending gate lives outside reexec_allowed?; seam=none
    def test_a_pending_escape_keeps_the_normal_timeout_past_the_deadline
      sb, = reloading(visible: false)
      reloader(sb).instance_variable_set(:@reload_requested, true)
      reloader(sb).instance_variable_set(:@reexec_at, sb.send(:monotonic) - 5)
      sb.instance_variable_set(:@pending, +"\e[")
      assert_equal Sidebar::IDLE, sb.send(:frame_timeout)
    end

    # Value: protects=a signal reaches a pane asleep on its long off-screen wait at once, and the
    # pipe is emptied so select can sleep again; fails_when=the wake pipe leaves the select set or
    # is never drained (a spin); why_new=every other test runs the loop against an EOF stdin;
    # seam=none; no_claim=a signal sent by another process (the smoke test does)
    def test_a_signal_wakes_the_sleeping_loop_and_the_pipe_is_drained
      ENV[CodeReload::SPREAD_ENV] = "0"
      woke_after = drained = nil
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      held = lambda do |sb, w|
        rl = sb.instance_variable_get(:@reloader)
        sb.define_singleton_method(:reexec) do
          woke_after = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          drained = IO.select([rl.wake_r], nil, nil, 0).nil?
          w.close # EOF: the loop exits
        end
        Thread.new do
          sleep 0.01 until rl.wake_r # the trap is in, so the signal can't kill the test run
          sleep 0.3 # the loop is asleep in select by now
          Process.kill(CodeReload::SIGNAL, Process.pid)
        end
        Thread.new do # a lost signal fails here instead of hanging the suite
          sleep Sidebar::IDLE * 2
          w.close
        end
      end
      run_sidebar(visible: false, held_stdin: held)
      refute_nil woke_after, "the signal never produced a swap"
      assert_operator woke_after, :<, Sidebar::IDLE / 2.0, "the signal cut the off-screen sleep short"
      assert drained, "an unread byte would make every select return at once"
    end

    # Value: protects=a swap that fails waits for the next ask instead of retrying on every loop
    # pass; fails_when=the signal flag survives its request; seam=none
    def test_a_signal_is_one_request
      sb, execs = reloading(visible: true)
      reloader(sb).instance_variable_set(:@reload_signal, true)
      sb.send(:maybe_reexec)
      reloader(sb).instance_variable_set(:@reload_requested, false) # what a real reexec does first
      sb.send(:maybe_reexec)
      assert_equal [:exec], execs
    end

    # --- the backstop -------------------------------------------------------------

    def test_a_moved_keg_requests_a_reload_from_tick
      sb, = reloading(visible: false)
      sb.instance_variable_get(:@config).define_singleton_method(:prewarm?) { false }
      stub_method(CodeReload, :stale?, ->(*) { true }) do
        stub_method(CodeReload, :current_root, ->(*) { "/Cellar/new" }) do
          stub_method(Tmux, :visible?, ->(*) { false }) do
            stub_method(Tmux, :window_panes, ->(*) { 2 }) { sb.send(:tick) }
          end
        end
      end
      assert reloader(sb).instance_variable_get(:@reload_requested)
    end

    # Value: protects=a `brew upgrade` doesn't reboot a whole hidden fleet at once; fails_when=
    # tick asks with the wrong visibility; seam=none
    def test_a_moved_keg_spreads_a_hidden_panes_reload
      sb, = reloading(visible: false)
      sb.instance_variable_get(:@config).define_singleton_method(:prewarm?) { false }
      stub_method(CodeReload, :spread_delay, ->(*) { 25.0 }) do
        stub_method(CodeReload, :stale?, ->(*) { true }) do
          stub_method(CodeReload, :current_root, ->(*) { "/Cellar/new" }) do
            stub_method(Tmux, :visible?, ->(*) { false }) do
              stub_method(Tmux, :window_panes, ->(*) { 2 }) { sb.send(:tick) }
            end
          end
        end
      end
      assert_operator reloader(sb).reexec_wait, :>, 20
    end

    def test_a_requested_reload_stops_asking_whether_the_keg_moved
      sb, = reloading(visible: false)
      request(sb)
      stub_method(CodeReload, :stale?, ->(*) { flunk "already asked: no stat per tick" }) { refute reloader(sb).code_moved? }
    end

    # Value: protects=a half-typed count can't outlive leaving the pane when no focus-out
    # escape arrives (focus-events off); fails_when=tick stops clearing @count on lost focus;
    # why_new=adversarial review (Claude + Codex); seam=none
    def test_tick_drops_a_pending_count_once_the_pane_has_lost_focus
      sb, = reloading(visible: false)
      tick = lambda do |visible, focused|
        stub_method(Tmux, :visible?, ->(*) { visible }) do
          stub_method(Tmux, :focused?, ->(*) { focused }) do
            stub_method(Tmux, :window_panes, ->(*) { 2 }) { sb.send(:tick) }
          end
        end
      end
      sb.instance_variable_set(:@count, "3")
      tick.call(true, true)
      assert_equal "3", sb.instance_variable_get(:@count), "a focused pane keeps the count being typed"
      tick.call(true, false)
      assert_nil sb.instance_variable_get(:@count), "on screen but unfocused drops it"
      sb.instance_variable_set(:@count, "3")
      tick.call(false, false)
      assert_nil sb.instance_variable_get(:@count), "off screen drops it"
    end

    # Value: protects=a resumed fleet's hidden panes don't all warm (git rescan) at once (P1);
    # fails_when=tick's warm branch stops consulting warm_spread_over?; why_new=the existing test
    # pins only the predicate, never that tick obeys it; seam=none
    def test_tick_holds_a_resumed_hidden_panes_warm_until_its_spread_ends
      sb, = reloading(visible: false)
      warms = 0
      sb.define_singleton_method(:warm_fingerprint) { "moved" }
      sb.define_singleton_method(:warm_reload) { |*| warms += 1; false }
      ENV["SWITCHBOARD_BIN"] = File.join(CodeReload::LOADED_ROOT, "bin", "switchboard")
      tick = lambda do
        stub_method(Tmux, :visible?, ->(*) { false }) do
          stub_method(Tmux, :window_panes, ->(*) { 2 }) { sb.send(:tick) }
        end
      end
      reloader(sb).instance_variable_set(:@warm_not_before, sb.send(:monotonic) + 30)
      tick.call
      assert_equal 0, warms, "inside its spread: no warm"
      reloader(sb).instance_variable_set(:@warm_not_before, sb.send(:monotonic) - 1)
      tick.call
      assert_equal 1, warms, "spread over: the normal warm gate applies"
    end

    # Value: protects=repeated signals can't postpone a hidden pane's reload forever;
    # fails_when=request_reload overwrites @reexec_at instead of keeping the earliest;
    # why_new=only single requests were tested; seam=none
    def test_a_second_request_never_pushes_the_deadline_back
      ENV[CodeReload::SPREAD_ENV] = "30"
      sb, = reloading(visible: false)
      first = sb.send(:monotonic) + 1
      reloader(sb).instance_variable_set(:@reexec_at, first)
      reloader(sb).instance_variable_set(:@reload_requested, true)
      stub_method(CodeReload, :spread_delay, ->(*) { 25.0 }) { request(sb) }
      assert_equal first, reloader(sb).instance_variable_get(:@reexec_at)
    end

    # Value: protects=a reload of an on-screen sidebar keeps ringing (its first scan announces);
    # fails_when=refresh_agents stops stamping @last_announce_scan, or stamps it on silent
    # scans; why_new=the payload test sets the stamp by hand; seam=none
    def test_an_announcing_on_screen_scan_is_what_lets_the_payload_announce
      a = real_dir("a")
      sb = sidebar(nodes: [ws("a", path: a)])
      states = { a => :done }
      as = Struct.new(:last_hook_states, :stale_waiting, :last_hook_reports).new(states, {}, {})
      as.define_singleton_method(:scan) { |_paths, hooks_only: false| states }
      sb.instance_variable_set(:@agent_state, as)
      sb.instance_variable_set(:@visible, true)
      stub_method(Sound, :play, ->(*) {}) do
        sb.send(:refresh_agents, announce_sounds: false, refresh_prs: false)
        refute CodeReload.decode(sb.send(:resume_payload))[:announce], "a silent catch-up scan doesn't count"
        sb.send(:refresh_agents, refresh_prs: false)
      end
      assert CodeReload.decode(sb.send(:resume_payload))[:announce]
    end

    def test_a_root_whose_preflight_failed_is_not_retried
      sb, = reloading(visible: false)
      reloader(sb).instance_variable_set(:@reexec_blocked_root, "/Cellar/broken")
      stub_method(CodeReload, :stale?, ->(*) { true }) do
        stub_method(CodeReload, :current_root, ->(*) { "/Cellar/broken" }) { refute reloader(sb).send(:code_moved?) }
        stub_method(CodeReload, :current_root, ->(*) { "/Cellar/fixed" }) { assert reloader(sb).send(:code_moved?), "a newer keg gets its own try" }
      end
    end

    # Value: protects=an idle hidden pane still costs ~one tmux call per IDLE (R3);
    # fails_when=the backstop or the tag adds tmux work to every tick; seam=none
    def test_a_tick_with_an_unmoved_install_adds_no_tmux_calls
      sb, = reloading(visible: false)
      sb.instance_variable_get(:@config).define_singleton_method(:prewarm?) { false }
      ENV["SWITCHBOARD_BIN"] = File.join(CodeReload::LOADED_ROOT, "bin", "switchboard")
      calls = Hash.new(0)
      stub_method(Tmux, :visible?, ->(*) { calls[:visible?] += 1; false }) do
        stub_method(Tmux, :window_panes, ->(*) { calls[:window_panes] += 1; 2 }) do
          stub_method(CodeReload, :tag_sidebar_pane, ->(*) { flunk "no tag per tick" }) { sb.send(:tick) }
        end
      end
      assert_equal({ visible?: 1, window_panes: 1 }, calls)
      refute reloader(sb).instance_variable_get(:@reload_requested)
    end

    # Value: protects=the tick is what retries an owed tag (one call while owed, none after),
    # and a tag that never lands stops costing ticks after TAG_TRIES (R3); fails_when=the tick
    # stops calling retry_tag, or keeps calling it past the cap; seam=none
    def test_a_tick_retries_an_owed_tag_until_it_lands_or_runs_out
      sb, = reloading(visible: false)
      sb.instance_variable_get(:@config).define_singleton_method(:prewarm?) { false }
      ENV["SWITCHBOARD_BIN"] = File.join(CodeReload::LOADED_ROOT, "bin", "switchboard")
      reloader(sb).instance_variable_set(:@tag_pending, Process.pid)
      reloader(sb).instance_variable_set(:@tag_tries, 1)
      tags = []
      stub_method(Tmux, :visible?, ->(*) { false }) do
        stub_method(Tmux, :window_panes, ->(*) { 2 }) do
          stub_method(CodeReload, :tag_sidebar_pane, ->(_p, v, **) { tags << v; true }) { 2.times { sb.send(:tick) } }
        end
      end
      assert_equal [Process.pid], tags, "retried on the next tick, then nothing once it landed"

      reloader(sb).instance_variable_set(:@tag_pending, Process.pid)
      reloader(sb).instance_variable_set(:@tag_tries, 1)
      tries = 0
      stub_method(Tmux, :visible?, ->(*) { false }) do
        stub_method(Tmux, :window_panes, ->(*) { 2 }) do
          stub_method(CodeReload, :tag_sidebar_pane, ->(*, **) { tries += 1; false }) { (Sidebar::Reloader::TAG_TRIES + 3).times { sb.send(:tick) } }
        end
      end
      assert_equal Sidebar::Reloader::TAG_TRIES - 1, tries, "a tag that never lands (tmux < 3.0) stops costing ticks"
    end

    # --- the exec itself ----------------------------------------------------------

    def exec_sidebar(preflight: :ok, root: "/Cellar/new", sb: nil, &on_exec)
      ENV["SWITCHBOARD_BIN"] = "/opt/sb/bin/switchboard"
      sb ||= sidebar(nodes: [proj("app"), ws("a"), ws("b")], cursor: 2)
      sb.instance_variable_set(:@visible, true)
      reloader(sb).instance_variable_set(:@reload_requested, true)
      tags = []
      reloader(sb).define_singleton_method(:exec) { |*argv| on_exec.call(argv) }
      flags = []
      calls = []
      order = []
      handlers = []
      lands = @tag_lands.nil? || @tag_lands # a local: the stub runs with CodeReload as self
      stub_method(CodeReload, :preflight, ->(*args, **kw) { calls << [args, kw]; preflight }) do
        stub_method(CodeReload, :real_bin, ->(*) { root && "#{root}/bin/switchboard" }) do
          stub_method(CodeReload, :flag_failed_reload, ->(_p, r) { flags << r; order << [:flag, r] }) do
            stub_method(CodeReload, :tag_sidebar_pane, lambda { |_p, v, clear_failed: true|
              tags << v
              order << [:tag, v, clear_failed]
              handlers << trap(CodeReload::SIGNAL, "IGNORE").tap { |h| trap(CodeReload::SIGNAL, h) }
              lands
            }) { capture_stdout { sb.send(:reexec) } }
          end
        end
      end
      @failure_flags = flags
      @preflight_calls = calls
      @tmux_order = order
      @handlers_at_tag = handlers
      [sb, tags]
    end

    # Value: protects=the new image starts clean and can't be killed by a second signal (R4);
    # fails_when=SB_REEXEC leaks into the exec, the payload is missing, or USR1 isn't ignored; seam=none
    def test_exec_hands_over_the_payload_ignores_the_signal_and_clears_the_tag
      ENV["SB_REEXEC"] = "1"
      seen = nil
      _, tags = exec_sidebar do |argv|
        seen = { argv: argv, payload: CodeReload.decode(ENV[CodeReload::RESUME_ENV]),
                 reexec: ENV.key?("SB_REEXEC"), usr1: trap(CodeReload::SIGNAL, "IGNORE") }
        raise Errno::ENOENT, "stop here"
      end
      assert_equal ["/Cellar/new/bin/switchboard", "sidebar"], seen[:argv], "the keg the check ran, not the opt link"
      assert_equal "/opt/sb/bin/switchboard", ENV["SWITCHBOARD_BIN"], "the stable path stays the env the new image inherits"
      assert_equal ws("b").path, seen[:payload][:cursor]["path"]
      refute seen[:reexec], "a system-Ruby re-exec must still happen in the new image"
      assert_equal "IGNORE", seen[:usr1], "ignored across exec (R4)"
      assert_equal [0, Process.pid], tags, "0 while between images, then restored after the failed exec"
    end

    # Value: protects=any exec failure (a keg gone, not executable, or not a program) leaves the
    # pane running its old code; fails_when=the rescue narrows to one errno and the others close
    # the pane; why_new=only ENOENT was raised; seam=none; no_claim=a real failed exec (stubbed)
    def test_a_failed_exec_keeps_running_with_its_state_put_back
      [Errno::ENOENT, Errno::EACCES, Errno::ENOEXEC].each do |failure|
        ENV["SB_REEXEC"] = "1"
        sb, = exec_sidebar { raise failure, "gone" }
        refute ENV.key?(CodeReload::RESUME_ENV), failure
        assert_equal "1", ENV["SB_REEXEC"], failure
        refute_equal "IGNORE", trap(CodeReload::SIGNAL, "DEFAULT"), "the handler is back"
        assert_equal "/Cellar/new", reloader(sb).instance_variable_get(:@reexec_blocked_root), failure
        refute reloader(sb).instance_variable_get(:@reload_requested), failure
        assert_equal [[:tag, 0, true], [:tag, Process.pid, false], [:flag, "/Cellar/new"]], @tmux_order,
                     "the old code's re-tag leaves the failure flag alone, and the flag lands last"
      end
    end

    # Value: protects=the last frame reaches the pane before exec drops the buffer, and a failed
    # exec takes signals again before its tag invites them (R4); fails_when=the flush goes, or the
    # re-tag beats the trap so a reload sent on seeing it is ignored; why_new=both were unordered;
    # seam=none; no_claim=a real terminal or a real sender (stubbed exec, spy on stdout)
    def test_exec_flushes_first_and_a_failed_one_rearms_before_its_tag
      flushed = flushed_at_exec = false
      sb = sidebar(nodes: [proj("app"), ws("a"), ws("b")], cursor: 2)
      sb.define_singleton_method(:render) do
        $stdout.define_singleton_method(:flush) do
          flushed = true
          self
        end
      end
      exec_sidebar(sb: sb) do
        flushed_at_exec = flushed
        raise Errno::ENOENT, "gone"
      end
      assert flushed_at_exec, "flushed before the exec"
      assert_equal "IGNORE", @handlers_at_tag.first, "between images"
      assert_kind_of Proc, @handlers_at_tag.last, "the re-tag finds the handler back"
    end

    # Value: protects=with no SWITCHBOARD_BIN there's nothing to swap to: the request is dropped
    # quietly, with no paint and no failure flag for doctor to report; fails_when=the guard goes
    # and a nil bin flags the pane; why_new=every exec test sets the env; seam=none;
    # no_claim=which installs run without it (CodeReload stubbed)
    def test_a_sidebar_with_no_stable_path_drops_the_request_quietly
      ENV.delete("SWITCHBOARD_BIN")
      sb = sidebar(nodes: [proj("app"), ws("a")])
      sb.instance_variable_set(:@visible, true)
      request(sb)
      calls = []
      sb.define_singleton_method(:render) { calls << :render }
      stub_method(CodeReload, :real_bin, ->(*) { calls << :real_bin; nil }) do
        stub_method(CodeReload, :preflight, ->(*, **) { calls << :preflight; :failed }) do
          stub_method(CodeReload, :flag_failed_reload, ->(*) { calls << :flag }) { sb.send(:reexec) }
        end
      end
      assert_empty calls
      assert_nil reloader(sb).reexec_wait, "nothing left pending"
    end

    # Value: protects=a failed exec whose re-tag also failed still reports the failure after the
    # retry lands (old code is still running); fails_when=a retry clears the flag; seam=none
    def test_a_retried_re_tag_after_a_failed_exec_keeps_the_failure_flag
      @tag_lands = false
      sb, = exec_sidebar { raise Errno::ENOENT, "gone" }
      assert_equal Process.pid, reloader(sb).instance_variable_get(:@tag_pending), "the re-tag didn't land: owed"
      calls = []
      stub_method(CodeReload, :tag_sidebar_pane, ->(_p, v, clear_failed: true) { calls << [v, clear_failed]; true }) { reloader(sb).send(:retry_tag) }
      assert_equal [[Process.pid, false]], calls
      assert_nil reloader(sb).instance_variable_get(:@tag_pending)
    end

    # Value: protects=a startup tag that didn't land is retried on later ticks, so later reloads
    # can reach this sidebar, and stops once it lands; fails_when=the result is ignored again;
    # seam=none
    def test_a_startup_tag_that_fails_is_retried_until_it_lands
      sb = sidebar(nodes: [proj("app")])
      calls = []
      results = [false, false, true]
      stub_method(CodeReload, :tag_sidebar_pane, ->(_p, v, clear_failed: true) { calls << [v, clear_failed]; results.shift }) do
        refute reloader(sb).send(:tag_pane)
        2.times { reloader(sb).send(:retry_tag) }
        reloader(sb).send(:retry_tag) # landed: nothing owed
      end
      assert_equal [[Process.pid, true], [Process.pid, true], [Process.pid, true]], calls,
                   "a new image's first tag, retried, may still clear a failure flag"
      assert_nil reloader(sb).instance_variable_get(:@tag_pending)
    end

    # Value: protects=a boot tag still owed can't erase a failure flag a later failed reload
    # wrote; fails_when=reload_failed leaves the owed retry's clear right; seam=none
    def test_a_failed_reload_revokes_an_owed_boot_tags_clear
      @tag_lands = true
      sb = sidebar(nodes: [proj("app"), ws("a"), ws("b")], cursor: 2)
      stub_method(CodeReload, :tag_sidebar_pane, ->(*, **) { false }) { reloader(sb).send(:tag_pane) } # boot tag owed, may clear
      exec_sidebar(preflight: :failed, sb: sb) { flunk "no exec" }
      calls = []
      stub_method(CodeReload, :tag_sidebar_pane, ->(_p, v, clear_failed: true) { calls << [v, clear_failed]; true }) { reloader(sb).send(:retry_tag) }
      assert_equal [[Process.pid, false]], calls, "the flag the failed check just wrote stands"
    end

    # Value: protects=a fleet asked again after a failed reload still spreads out; fails_when=reexec
    # keeps the old deadline, which request_reload's min would then honor; seam=none
    def test_a_failed_reloads_old_deadline_cant_shorten_the_next_spread
      sb = sidebar(nodes: [proj("app"), ws("a")])
      reloader(sb).request_reload(visible: true) # due now, then it fails
      exec_sidebar(preflight: :failed, sb: sb) { flunk "no exec" }
      stub_method(CodeReload, :spread_delay, ->(*) { 25.0 }) { reloader(sb).request_reload(visible: false) }
      assert_operator reloader(sb).reexec_wait, :>, 20
      refute reloader(sb).reexec_due?(visible: false, allowed: true)
    end

    # Value: protects=the failure flag and an owed tag land on this pane, so doctor can report them;
    # fails_when=a call stops passing TMUX_PANE (both no-op quietly on nil); seam=none;
    # no_claim=tmux storing them (the failed-reload smoke test reads the flag back)
    def test_the_failure_flag_and_an_owed_tag_name_this_pane
      ENV["TMUX_PANE"] = "%9"
      sb = sidebar(nodes: [proj("app")])
      panes = []
      stub_method(CodeReload, :tag_sidebar_pane, ->(pane, *, **) { panes << pane; false }) do
        reloader(sb).tag_pane
        reloader(sb).retry_tag
      end
      stub_method(CodeReload, :flag_failed_reload, ->(pane, _root) { panes << pane }) { reloader(sb).send(:reload_failed, "/Cellar/x") }
      assert_equal %w[%9 %9 %9], panes
    end

    # Value: protects=an owed tag keeps the clear right it was asked with; fails_when=a tag that
    # didn't land always retries with the clear; seam=none
    def test_an_owed_tag_that_may_not_clear_retries_without_the_clear
      sb = sidebar(nodes: [proj("app")])
      stub_method(CodeReload, :tag_sidebar_pane, ->(*, **) { false }) { reloader(sb).tag_pane(clear_failed: false) }
      calls = []
      stub_method(CodeReload, :tag_sidebar_pane, ->(_p, v, clear_failed: true) { calls << [v, clear_failed]; true }) { reloader(sb).retry_tag }
      assert_equal [[Process.pid, false]], calls
    end

    def test_a_mid_exec_tag_that_fails_owes_nothing
      sb = sidebar(nodes: [proj("app")])
      stub_method(CodeReload, :tag_sidebar_pane, ->(*, **) { false }) { reloader(sb).send(:tag_pane, 0) }
      assert_nil reloader(sb).instance_variable_get(:@tag_pending), "exec replaces us right after"
    end

    def test_a_failed_preflight_never_execs_and_blocks_that_root
      sb, = exec_sidebar(preflight: :failed) { flunk "a binary that won't load is never exec'd" }
      assert_equal "/Cellar/new", reloader(sb).instance_variable_get(:@reexec_blocked_root)
      assert_equal ["/Cellar/new"], @failure_flags, "the pane says so, for doctor and the next reload"
    end

    # Value: protects=a slow disk right after brew upgrade doesn't strand a sidebar on old code;
    # fails_when=a timeout blocks the root for good; seam=none
    # Value: protects=a timed-out check is handled like a failure: no exec, flagged, the
    # backstop stays off that root, and an explicit reload still asks again; fails_when=a
    # timeout is exec'd, silently dropped, or blocks signals too; seam=none
    def test_a_preflight_timeout_is_handled_like_a_failure
      sb, = exec_sidebar(preflight: :timeout) { flunk "never exec on a timeout" }
      assert_equal "/Cellar/new", reloader(sb).instance_variable_get(:@reexec_blocked_root)
      refute reloader(sb).instance_variable_get(:@reload_requested), "no clock of its own: nothing is left pending"
      assert_equal ["/Cellar/new"], @failure_flags
      assert_equal 1, @preflight_calls.size
      exec_sidebar(preflight: :ok, sb: sb) { |_argv| raise Errno::ENOENT, "stop" }
      assert_equal 1, @preflight_calls.size, "a signal (reload-sidebars) tries again despite the blocked root"
    end

    # Value: protects=a check that fails while opt/ moves blocks and flags the keg it checked, so
    # the newer keg still gets its own try; fails_when=the failure path re-resolves the link;
    # seam=none
    def test_a_failed_check_blocks_the_keg_it_checked_when_opt_moves_mid_check
      dir = Dir.mktmpdir
      %w[old new].each { |k| FileUtils.mkdir_p(File.join(dir, k, "bin")); FileUtils.touch(File.join(dir, k, "bin", "switchboard")) }
      opt = File.join(dir, "opt")
      File.symlink(File.join(dir, "old"), opt)
      ENV["SWITCHBOARD_BIN"] = File.join(opt, "bin", "switchboard")
      sb = sidebar(nodes: [proj("app"), ws("a")])
      reloader(sb).instance_variable_set(:@reload_requested, true)
      flags = []
      repoint = lambda do |*, **|
        File.unlink(opt)
        File.symlink(File.join(dir, "new"), opt)
        :failed
      end
      stub_method(CodeReload, :preflight, repoint) do
        stub_method(CodeReload, :flag_failed_reload, ->(_pane, value) { flags << value }) { sb.send(:reexec) }
      end
      old_root = File.realpath(File.join(dir, "old"))
      assert_equal old_root, reloader(sb).instance_variable_get(:@reexec_blocked_root)
      assert_equal [old_root], flags
      assert_equal File.realpath(File.join(dir, "new")), CodeReload.current_root, "the newer keg isn't the blocked one"
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    # Value: protects=a `brew upgrade` repointing opt/ during the check can't make the reload
    # exec a keg the check never ran; fails_when=the check or the exec re-resolves the link;
    # seam=none
    def test_the_check_and_the_exec_run_the_same_keg_when_opt_moves_mid_check
      dir = Dir.mktmpdir
      %w[old new].each { |k| FileUtils.mkdir_p(File.join(dir, k, "bin")); FileUtils.touch(File.join(dir, k, "bin", "switchboard")) }
      opt = File.join(dir, "opt")
      File.symlink(File.join(dir, "old"), opt)
      ENV["SWITCHBOARD_BIN"] = File.join(opt, "bin", "switchboard")
      sb = sidebar(nodes: [proj("app"), ws("a")])
      reloader(sb).instance_variable_set(:@reload_requested, true)
      checked = ran = nil
      reloader(sb).define_singleton_method(:exec) { |path, *| ran = path; raise Errno::ENOENT, "stop" }
      repoint = lambda do |path, *, **|
        checked = path
        File.unlink(opt)
        File.symlink(File.join(dir, "new"), opt) # brew upgrade lands mid-check
        :ok
      end
      stub_method(CodeReload, :preflight, repoint) do
        stub_method(CodeReload, :flag_failed_reload, ->(*) {}) do
          stub_method(CodeReload, :tag_sidebar_pane, ->(*, **) { true }) { capture_stdout { sb.send(:reexec) } }
        end
      end
      old = File.realpath(File.join(dir, "old", "bin", "switchboard"))
      assert_equal old, checked
      assert_equal old, ran, "exec'd what was checked, not the keg opt/ points at now"
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    # Value: protects=an install that won't resolve runs nothing unchecked, still shows in doctor
    # (a deleted checkout must not fail silently), and doesn't unblock a release already known
    # broken; fails_when=it guesses the link, skips the flag, or overwrites the blocked root;
    # seam=none
    def test_an_install_that_will_not_resolve_fails_the_reload_without_a_check
      sb = sidebar(nodes: [proj("app"), ws("a")])
      reloader(sb).instance_variable_set(:@reexec_blocked_root, "/Cellar/broken")
      sb, = exec_sidebar(root: nil, sb: sb) { flunk "never exec a path nobody checked" }
      assert_empty @preflight_calls, "no check either: there's nothing pinned to check"
      assert_equal ["/opt/sb/bin/switchboard"], @failure_flags, "never an empty flag"
      assert_equal "/Cellar/broken", reloader(sb).instance_variable_get(:@reexec_blocked_root)
      refute reloader(sb).instance_variable_get(:@reload_requested), "no clock of its own: a signal retries"
    end

    # Value: protects=the preflight proves the new code can build a sidebar and take its payload, not just load
    # (Red Team); fails_when=the exec preflight goes back to `version`; seam=none
    def test_the_exec_preflight_checks_the_sidebar_with_its_payload
      payload = nil
      exec_sidebar { |_argv| payload = ENV[CodeReload::RESUME_ENV]; raise Errno::ENOENT, "stop" }
      args, kw = @preflight_calls.first
      assert_equal ["/Cellar/new/bin/switchboard", "sidebar", "--check"], args, "the same file the exec runs"
      assert_equal payload, kw[:env][CodeReload::RESUME_ENV], "the same payload the exec hands over"
    end

    def test_the_payload_announces_only_after_a_recent_on_screen_scan
      sb = sidebar(nodes: [proj("app"), ws("a")])
      now = sb.send(:monotonic)
      sb.instance_variable_set(:@visible, true)
      reloader(sb).instance_variable_set(:@last_announce_scan, now)
      assert CodeReload.decode(sb.send(:resume_payload))[:announce]
      reloader(sb).instance_variable_set(:@last_announce_scan, now - 60)
      refute CodeReload.decode(sb.send(:resume_payload))[:announce], "a stale baseline owes a catch-up"
      reloader(sb).instance_variable_set(:@last_announce_scan, now)
      sb.instance_variable_set(:@visible, false)
      refute CodeReload.decode(sb.send(:resume_payload))[:announce], "off screen: silent"
    end

    # Value: protects=building the payload never raises out of reexec (that would close the
    # pane); fails_when=the rescue is dropped; seam=none
    def test_the_payload_never_raises
      sb = sidebar(nodes: [proj("app"), ws("a", path: "/wt/a")])
      sb.instance_variable_get(:@edges).define_singleton_method(:baseline) { raise "boom" }
      refute_nil CodeReload.decode(sb.send(:resume_payload)), "a minimal payload, not an exception"
    end

    # Value: protects=a pane reloaded twice before its first rebuild (off screen, inside the
    # spread) passes on the cursor and baseline it was handed; fails_when=the payload is built
    # from the still-empty tree; seam=none
    def test_a_reload_before_the_first_rebuild_passes_its_state_on
      sb = sidebar(nodes: [])
      cursor = { "kind" => "ws", "project" => "app", "path" => "/wt/a", "branch" => "x" }
      sb.instance_variable_set(:@resume_cursor, cursor)
      sb.instance_variable_get(:@edges).restore_baseline(hook_states: { "/wt/a" => :done }, notify: {})
      got = CodeReload.decode(sb.send(:resume_payload))
      assert_equal "/wt/a", got[:cursor]["path"]
      assert_equal({ "/wt/a" => :done }, got[:hook_states])
    end

    def test_an_unreadable_payload_still_starts_as_a_reload
      out, = run_sidebar(visible: false, resume: "{garbage")
      refute_includes out, "\e[2J", "handed a payload, so no clear even if it won't decode"
    end

    # --- the trap -----------------------------------------------------------------

    # Value: protects=a reload asked mid-prompt waits for the prompt (a half-typed task survives);
    # fails_when=the handler does more than flag + wake; seam=none; no_claim=real pty timing
    def test_the_signal_only_flags_and_wakes
      sb = sidebar(nodes: [proj("app"), ws("a")])
      reloader(sb).define_singleton_method(:reexec) { |**| flunk "nothing runs inside the handler" } # the handler's self
      reloader(sb).send(:install_reload_trap)
      Process.kill(CodeReload::SIGNAL, Process.pid)
      installed = trap(CodeReload::SIGNAL, "DEFAULT")
      trap(CodeReload::SIGNAL, installed)
      assert_kind_of Proc, installed, "a handler is installed (else USR1's default would kill the test run)"
      deadline = Time.now + 2
      sleep 0.05 until reloader(sb).instance_variable_get(:@reload_signal) || Time.now > deadline
      assert reloader(sb).instance_variable_get(:@reload_signal), "the handler set the flag"
      assert IO.select([reloader(sb).instance_variable_get(:@wake_r)], nil, nil, 1), "the loop's select wakes"
      refute reloader(sb).instance_variable_get(:@reload_requested), "turned into a request only at the loop top"
    ensure
      reloader(sb).restore_reload_trap if sb
    end

    # --- sidebar --check (the exec preflight) and the zombie sweep -----------------

    # Value: protects=the deep preflight passes for a sidebar that builds and takes its payload, and fails
    # for one that can't (Red Team); fails_when=check swallows nothing or everything; seam=none
    def test_sidebar_check_builds_and_resumes_a_sidebar
      File.write(ENV["SWITCHBOARD_CONFIG"], "projects: []\n")
      ENV[CodeReload::RESUME_ENV] = CodeReload.encode(hook_states: { "/wt/a" => :done })
      assert Sidebar.check
      refute ENV.key?(CodeReload::RESUME_ENV)
      ENV[CodeReload::RESUME_ENV] = "{garbage"
      assert Sidebar.check, "an unreadable payload is a blank resume, not a failure"
      stub_new(->(*) { raise NameError, "boom" }) { refute Sidebar.check }
      broken = Sidebar.new
      broken.define_singleton_method(:apply_resume) { |_p| raise ArgumentError, "resume broke" }
      ENV[CodeReload::RESUME_ENV] = CodeReload.encode
      stub_new(->(*) { broken }) { refute Sidebar.check, "a release that can't take its payload fails" }
    end

    # Value: protects=a reload never swaps a working sidebar for one with no config (the pane
    # closes) or a malformed one (the tree blanks); fails_when=check ignores the config; seam=none
    def test_sidebar_check_refuses_a_missing_or_malformed_config
      File.delete(ENV["SWITCHBOARD_CONFIG"]) if File.exist?(ENV["SWITCHBOARD_CONFIG"])
      refute Sidebar.check, "no config: the new image would exit and close the pane"
      File.write(ENV["SWITCHBOARD_CONFIG"], "projects: [\n  - name: : :\n")
      refute Sidebar.check, "malformed: this image keeps its last-good config, the new one wouldn't"
      File.write(ENV["SWITCHBOARD_CONFIG"], "projects: []\n")
      assert Sidebar.check
    end

    # Sidebar.new stubbed, then REMOVED (stub_method would leave a singleton `new` behind,
    # which the class-surface pin in sidebar_test then sees).
    def stub_new(impl)
      Sidebar.define_singleton_method(:new, impl)
      yield
    ensure
      Sidebar.singleton_class.send(:remove_method, :new)
    end

    def test_the_cli_exits_with_the_check_result
      stub_method(Sidebar, :check, -> { true }) do
        assert_equal 0, assert_raises(SystemExit) { CLI.run(%w[sidebar --check]) }.status
      end
      stub_method(Sidebar, :check, -> { false }) do
        assert_equal 1, assert_raises(SystemExit) { CLI.run(%w[sidebar --check]) }.status
      end
    end

    # Value: protects=children the old image left behind are reaped, not left as zombies
    # (Red Team); fails_when=the resumed tick never sweeps; seam=none
    def zombie
      pid = Process.spawn("true")
      deadline = Time.now + 2
      sleep 0.05 until `ps -o stat= -p #{pid}`.include?("Z") || Time.now > deadline
      assert_includes `ps -o stat= -p #{pid}`, "Z", "the child exited unreaped"
      pid
    end

    def idle_tick(sb)
      sb.instance_variable_get(:@config).define_singleton_method(:prewarm?) { false }
      stub_method(Tmux, :visible?, ->(*) { false }) do
        stub_method(Tmux, :window_panes, ->(*) { 2 }) { sb.send(:tick) }
      end
    end

    # Value: protects=children the old image left behind are reaped, not left as zombies, and a
    # cold start never sweeps (Red Team); fails_when=the tick's `if @resume` gate changes; seam=none
    def test_only_a_resumed_tick_reaps_inherited_children
      pid = zombie
      cold = sidebar(nodes: [proj("app"), ws("a")])
      idle_tick(cold)
      assert_equal pid, Process.wait(pid), "a cold start leaves its children to their waiters"
      pid = zombie
      resumed = sidebar(nodes: [proj("app"), ws("a")])
      reloader(resumed).instance_variable_set(:@resume, { cursor: nil })
      idle_tick(resumed)
      assert_raises(Errno::ECHILD) { Process.wait(pid) }
    end

    # Kills only a child a wait shows is still running: a reaped child's pid may be someone else's now.
    def finish_child(pid)
      Process.kill("KILL", pid) unless Process.wait(pid, Process::WNOHANG)
      Process.wait(pid)
    rescue Errno::ECHILD
      nil
    end

    # Value: protects=a resumed sidebar never freezes on a child still running (a PR refresh, a
    # sound), and clears every zombie in one sweep; fails_when=the sweep blocks or stops after
    # one; why_new=only a lone zombie was swept; seam=none
    def test_the_sweep_leaves_a_live_child_running_and_clears_every_zombie
      live = Process.spawn("sleep", "30")
      zombies = []
      2.times { zombies << zombie }
      resumed = sidebar(nodes: [proj("app"), ws("a")])
      reloader(resumed).instance_variable_set(:@resume, { cursor: nil })
      Timeout.timeout(5) { idle_tick(resumed) }
      zombies.each { |pid| assert_raises(Errno::ECHILD) { Process.wait(pid) } }
      assert_nil Process.wait(live, Process::WNOHANG), "still running, and still its own waiter's"
    ensure
      [live, *zombies].compact.each { |pid| finish_child(pid) }
    end

    # --- the carried baseline (D1) ------------------------------------------------

    def edges_scan(edges, now)
      edges.on_scan(now, monitoring: Set.new, nodes: [], config: Config.new, current_path: nil,
                         announce_sounds: false, refresh_prs: false)
    end

    # Value: protects=a long-quiet agent's completion still rings after a reload (D1);
    # fails_when=the baseline isn't seeded before the first scan; seam=none
    def test_a_carried_thinking_still_gets_its_done_edge
      edges = Sidebar::Edges.new
      edges.restore_baseline(hook_states: { "/wt/a" => :thinking }, notify: {})
      assert_equal ["/wt/a"], edges_scan(edges, { "/wt/a" => :done })
    end

    # Value: protects=an on-screen reload never replays a "come look" alert already heard (D1);
    # fails_when=the notify cursor is lost or rounded in the payload (Notify.pending yields File.mtime
    # Times, with nanoseconds); why_new=red at HEAD in the ship coverage audit; seam=none
    def test_a_carried_notify_cursor_survives_the_payload
      t = Time.at(1_000, 123_456_789, :nsec)
      old = Sidebar::Edges.new
      old.instance_variable_set(:@prev_hook_states, { "/wt/a" => :thinking }) # a scanned pane, not a first scan
      old.instance_variable_get(:@prev_notify)["/wt/a"] = t
      got = CodeReload.decode(CodeReload.encode(**old.baseline))
      edges = Sidebar::Edges.new
      edges.restore_baseline(hook_states: got[:hook_states], notify: got[:notify])
      sounds = []
      edges.define_singleton_method(:maybe_refresh_prs) { |_p| }
      stub_method(Sound, :play, ->(spec, **) { sounds << spec }) do
        edges.on_scan({ "/wt/a" => :thinking }, monitoring: Set.new(["/wt/a"]), nodes: [ws("a", path: "/wt/a")],
                                                config: Config.new, current_path: nil, notify_pending: { "/wt/a" => t },
                                                announce_sounds: true, refresh_prs: false)
      end
      assert_empty sounds, "the alert was heard before the reload"
    end

    # Value: protects=a "come look" alert that lands mid-reload rings on the new image even with
    # no hooked worktree; fails_when=apply_resume drops announce, or restore_baseline ignores
    # scanned; why_new=the test above fakes a non-empty baseline;
    # seam=none; no_claim=a real exec (Sound stubbed; unit only)
    def test_an_empty_baseline_that_scanned_still_rings_a_new_alert
      a = real_dir("a")
      t = Time.at(1_000, 123_456_789, :nsec)
      scan = lambda do |sb, notify|
        as = Struct.new(:last_hook_states, :stale_waiting, :last_hook_reports).new({}, {}, {}) # nothing hooked: the baseline stays {}
        as.define_singleton_method(:scan) { |_paths, hooks_only: false| {} }
        sb.instance_variable_set(:@agent_state, as)
        sb.instance_variable_set(:@visible, true)
        stub_method(Notify, :pending, ->(_paths) { notify }) do
          sb.send(:refresh_agents, refresh_prs: false)
        end
      end
      old = sidebar(nodes: [ws("a", path: a)])
      sounds = []
      stub_method(Sound, :play, ->(spec, **) { sounds << spec }) do
        scan.call(old, { a => t })
        payload = CodeReload.decode(old.send(:resume_payload))
        assert payload[:announce], "an announcing scan ran"
        { t => 0, t + 1 => 1 }.each do |mtime, rings|
          sounds.clear
          fresh = sidebar(nodes: [ws("a", path: a)])
          fresh.send(:apply_resume, payload)
          scan.call(fresh, { a => mtime })
          assert_equal rings, sounds.size, "an alert at #{mtime == t ? 'the carried cursor' : 'a newer mtime'}"
        end
      end
    end

    def test_an_empty_baseline_is_a_first_scan
      edges = Sidebar::Edges.new
      edges.restore_baseline(hook_states: {}, notify: {})
      assert_empty edges_scan(edges, { "/wt/a" => :done }), "no baseline, no edge — as for a fresh process"
      assert_equal({ hook_states: { "/wt/a" => :done }, notify: {} }, edges.baseline)
    end

    # Value: protects=the tree's keys come back after a paste whose end marker was lost; fails_when=run's
    # timeout branch stops calling PasteFrame#expire, so the tree reads every later key as paste text
    # forever; why_new=the frame tests call expire by hand, never through run; seam=none; no_claim=real select timing
    def test_the_run_loop_ends_a_lost_paste_on_a_quiet_timeout
      now = 0
      states = []
      frame = nil
      frame_open = -> { frame.open? }
      script = [
        ->(w) { w.write("\e[200~j"); [[$stdin]] },
        ->(_) { states << :open_before_quiet if frame_open.call; now = 10; nil },
        ->(w) { states << (frame_open.call ? :still_open : :expired); w.close; [[$stdin]] }
      ]
      writer = nil
      held = lambda do |sb, w|
        frame = sb.instance_variable_get(:@paste_frame)
        writer = w
      end
      real = IO.method(:select)
      select = lambda do |reads, *rest|
        next real.call(reads, *rest) unless writer && reads.include?($stdin) # only run's own wait is scripted

        (script.shift || ->(w) { w.close unless w.closed?; [[$stdin]] }).call(writer)
      end
      stub_method(Tmux, :notify, ->(*) {}) do
        stub_method(Sidebar::PasteFrame, :clock, -> { now }) do
          stub_method(IO, :select, select) { run_sidebar(visible: false, held_stdin: held) }
        end
      end
      assert_equal %i[open_before_quiet expired], states
    end
  end
end
