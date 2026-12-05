# frozen_string_literal: true

require_relative "support/sidebar_case"

module Switchboard
  # The home sidebar feeds the home tank: one snapshot, written only by a visible home
  # sidebar, from the last clean scan, with `selected` owned by the loop-top check.
  class SidebarTankTest < SidebarCase
    def feeding(nodes, home: true, visible: true, agents: {}, attention: [], cursor: 0, config: {})
      File.write(Config.path, YAML.dump(config))
      sb = sidebar(nodes: nodes, agents: agents, attention: attention, cursor: cursor)
      sb.instance_variable_set(:@config, Config.new)
      sb.instance_variable_set(:@home, home)
      sb.instance_variable_set(:@visible, visible)
      sb
    end

    def snapshot = TankSnapshot.read

    def ids_of(snap) = snap[:fish].map { |f| f[:id] }

    def test_only_a_visible_home_sidebar_writes
      nodes = [proj("app"), ws("a")]
      feeding(nodes, home: false).send(:publish_tank)
      feeding(nodes, visible: false).send(:publish_tank)
      assert_equal :missing, snapshot[:status], "off-screen and workspace sidebars never write"

      feeding(nodes).send(:publish_tank)
      assert_equal :ok, snapshot[:status]
    end

    def test_home_tank_off_stops_writes
      feeding([proj("app"), ws("a")], config: { "home_tank" => false }).send(:publish_tank)
      assert_equal :missing, snapshot[:status]
    end

    def test_entries_cover_every_workspace_folded_or_not_and_skip_project_and_branch_rows
      a = ws("a")
      b = ws("b", project: "other")
      sb = feeding([proj("app"), a, br("feat"), proj("other"), b], agents: { a.path => :waiting }, attention: [b.path])
      sb.instance_variable_set(:@collapsed, Set.new(["other"]))
      sb.send(:recompute_rows)
      sb.send(:publish_tank)

      snap = snapshot
      assert_equal [TankSnapshot.id_for(a.path), TankSnapshot.id_for(b.path)], ids_of(snap)
      assert_equal %i[waiting] + [nil], snap[:fish].map { |f| f[:state] }
      assert_equal [false, true], snap[:fish].map { |f| f[:unviewed] }
    end

    def test_a_workspace_being_deleted_leaves_the_tank
      a = ws("a")
      b = ws("b")
      sb = feeding([proj("app"), a, b])
      sb.instance_variable_set(:@pending_delete, Set.new([b.path]))
      sb.send(:publish_tank)
      assert_equal [TankSnapshot.id_for(a.path)], ids_of(snapshot)
    end

    def test_writes_only_on_a_change_plus_the_heartbeat
      a = ws("a")
      sb = feeding([proj("app"), a])
      sb.send(:publish_tank)
      first = File.mtime(TankSnapshot.path)
      File.utime(first - 100, first - 100, TankSnapshot.path)

      sb.send(:publish_tank)
      assert_equal first - 100, File.mtime(TankSnapshot.path), "an unchanged reading isn't rewritten"

      sb.instance_variable_set(:@agents, { a.path => :thinking })
      sb.send(:publish_tank)
      assert_equal :thinking, snapshot[:fish].first[:state], "a change is written"

      sb.instance_variable_set(:@tank_written, Time.now.to_f - Sidebar::TankFeed::HEARTBEAT - 1)
      File.utime(first - 100, first - 100, TankSnapshot.path)
      sb.send(:publish_tank)
      refute_equal first - 100, File.mtime(TankSnapshot.path), "the heartbeat rewrites an unchanged reading"
    end

    def test_a_raise_inside_the_feed_never_breaks_the_scan
      sb = feeding([proj("app"), ws("a")])
      stub_method(TankSnapshot, :write, ->(*, **) { raise IOError, "disk full" }) do
        assert_nil sb.send(:publish_tank)
      end
    end

    def test_a_rescued_scan_publishes_nothing_and_a_cursor_move_keeps_the_last_clean_states
      a = ws("a")
      b = ws("b")
      sb = feeding([proj("app"), a, b], agents: { a.path => :waiting }, cursor: 1)
      sb.send(:publish_tank)
      clean = snapshot

      stub_method(Presence, :scan, ->(*, **) { raise "scan blew up" }) { sb.send(:refresh_agents, announce_sounds: false) }
      assert_equal({}, sb.instance_variable_get(:@agents), "the rescue empties the states")

      sb.instance_variable_set(:@cursor, 2)
      sb.send(:publish_selection)
      after = snapshot
      assert_equal clean[:fish], after[:fish], "every state survives the failed scan"
      assert_in_delta clean[:written_at], after[:written_at], 0.001, "the observation time is the clean scan's"
      assert_equal TankSnapshot.id_for(b.path), after[:selected]
    end

    def test_the_coalesced_switch_in_republishes_the_last_clean_scan
      a = ws("a")
      sb = feeding([proj("app"), a], agents: { a.path => :done })
      sb.send(:publish_tank)
      old = File.mtime(TankSnapshot.path) - 100
      File.utime(old, old, TankSnapshot.path)

      sb.send(:republish_tank)
      assert_equal :done, snapshot[:fish].first[:state]
      refute_equal old, File.mtime(TankSnapshot.path), "an unchanged reading is still rewritten: its mtime wakes the tank"
    end

    def test_selected_follows_the_cursor_and_a_repeat_writes_nothing
      a = ws("a")
      b = ws("b")
      sb = feeding([proj("app"), a, b], cursor: 1)
      sb.send(:publish_tank)
      sb.send(:publish_selection)
      assert_equal TankSnapshot.id_for(a.path), snapshot[:selected]

      before = File.mtime(TankSnapshot.path)
      File.utime(before - 100, before - 100, TankSnapshot.path)
      sb.send(:publish_selection)
      assert_equal before - 100, File.mtime(TankSnapshot.path), "the same workspace writes nothing new"

      sb.instance_variable_set(:@cursor, 0)
      sb.send(:publish_selection)
      assert_nil snapshot[:selected], "a project row selects no creature"
    end

    def test_a_workspace_inserted_above_a_still_cursor_changes_nothing
      a = ws("a")
      b = ws("b")
      sb = feeding([proj("app"), a, b], cursor: 2)
      sb.send(:publish_tank)
      sb.send(:publish_selection)
      chosen = snapshot[:selected]

      # A rebuild splices a row above the cursor; keep_cursor restores the row after
      # the scan, and the scan-time write carries the published `selected` unchanged.
      sb.send(:keep_cursor) do
        sb.instance_variable_set(:@nodes, [proj("app"), ws("new"), a, b])
        sb.send(:recompute_rows)
        sb.send(:publish_tank)
        assert_equal chosen, snapshot[:selected], "a scan mid-rebuild never recomputes selected"
      end
      sb.send(:publish_selection)
      assert_equal chosen, snapshot[:selected]
    end

    def test_looks_survive_a_sidebar_restart
      nodes = [proj("app"), ws("a"), ws("b"), ws("c")]
      feeding(nodes).send(:publish_tank)
      looks = snapshot[:fish].to_h { |f| [f[:id], f[:look]] }

      feeding(nodes + [ws("d")]).send(:publish_tank)
      after = snapshot[:fish].to_h { |f| [f[:id], f[:look]] }
      looks.each { |id, look| assert_equal look, after[id] }
      assert_equal 4, after.values.uniq.size
    end

    def test_a_building_rows_id_is_its_finished_rows_id
      root = real_dir("wt")
      path = File.join(root, "fresh")
      rec = { "path" => path, "project" => "app", "name" => "fresh", "state" => "building", "created_at" => 1 }
      sb = feeding([proj("app")])
      sb.send(:inject_creations, [rec])
      sb.send(:recompute_rows)
      sb.send(:publish_tank)
      building = snapshot[:fish].first

      FileUtils.mkdir_p(path)
      later = feeding([proj("app"), ws("fresh", path: path)])
      later.send(:publish_tank)
      assert_equal building[:id], snapshot[:fish].first[:id], "the egg hatches in place"
      assert_equal :building, building[:state]
    end
  end
end
