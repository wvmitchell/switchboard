# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # The home tank's snapshot: the one file the visible home sidebar writes and the tank
  # reads. Round trips run against the real file in the sandbox.
  class TankSnapshotTest < SandboxTest
    def entry(id, state: nil, look: 0, **flags)
      { id: id, state: state, sparkling: flags[:sparkling], unviewed: flags[:unviewed], look: look }
    end

    def test_round_trip
      TankSnapshot.write([entry("a" * 16, state: :waiting, unviewed: true, look: 7)], written_at: 12.5, selected: "a" * 16)
      r = TankSnapshot.read

      assert_equal :ok, r[:status]
      assert_in_delta 12.5, r[:written_at]
      assert_equal "a" * 16, r[:selected]
      assert_equal [{ id: "a" * 16, state: :waiting, sparkling: false, unviewed: true, look: 7 }], r[:fish]
    end

    def test_missing_unreadable_and_mismatch
      assert_equal :missing, TankSnapshot.read[:status]

      File.write(TankSnapshot.path, "{not json")
      assert_equal :unreadable, TankSnapshot.read[:status]

      File.write(TankSnapshot.path, JSON.generate("version" => 2, "fish" => []))
      r = TankSnapshot.read
      assert_equal :mismatch, r[:status]
      assert_empty r[:fish], "a version we don't know shows scenery only"

      File.write(TankSnapshot.path, JSON.generate("version" => 0, "fish" => []))
      assert_equal :mismatch, TankSnapshot.read[:status]
    end

    def test_an_oversized_file_is_unreadable
      File.write(TankSnapshot.path, " " * (TankSnapshot::READ_CAP + 1))
      assert_equal :unreadable, TankSnapshot.read[:status]
    end

    def test_an_unknown_state_is_written_and_read_as_nil
      TankSnapshot.write([entry("b" * 16, state: :idle)], written_at: 1)
      assert_nil TankSnapshot.read[:fish].first[:state]

      File.write(TankSnapshot.path, JSON.generate("version" => 1, "written_at" => 1,
                                                  "fish" => [{ "id" => "c" * 16, "state" => "dancing" }, { "id" => "" }, 5]))
      fish = TankSnapshot.read[:fish]
      assert_equal 1, fish.size, "entries without an id are dropped"
      assert_nil fish.first[:state]
    end

    def test_the_write_is_atomic
      TankSnapshot.write([entry("d" * 16)], written_at: 1)
      leftovers = Dir.children(File.dirname(TankSnapshot.path)).grep(/sb-tmp/)
      assert_empty leftovers, "temp+rename leaves no half-step beside the file"
    end

    def test_the_file_is_per_tmux_server
      ENV.delete("SWITCHBOARD_TANK_FILE")
      a = with_tmux("/tmp/tmux-501/default,1,0") { TankSnapshot.path }
      b = with_tmux("/tmp/tmux-501/other,1,0") { TankSnapshot.path }

      refute_equal a, b
      assert_match(/tank-\h{8}\.json\z/, a)
    end

    def test_the_id_is_the_same_before_and_after_the_folder_exists_under_a_symlinked_root
      real = path("real-root")
      FileUtils.mkdir_p(real)
      File.symlink(real, path("link-root"))
      ws = File.join(path("link-root"), "ws")

      before = TankSnapshot.id_for(ws)
      FileUtils.mkdir_p(ws)
      after = TankSnapshot.id_for(ws)

      assert_equal before, after
      assert_equal TankSnapshot.id_for(File.join(File.realpath(real), "ws")), after
    end

    def test_looks_are_unique_and_kept_by_incumbents
      ids = %w[a b c d].map { |c| c * 16 }
      first = TankSnapshot.assign_looks(ids)
      assert_equal ids.size, first.values.uniq.size

      later = TankSnapshot.assign_looks(ids + ["e" * 16], previous: first)
      ids.each { |id| assert_equal first[id], later[id], "an incumbent keeps its look" }
      assert_equal ids.size + 1, later.values.uniq.size
    end

    def test_arrival_order_decides_a_shared_pick_and_incumbents_keep_theirs
      # Two ids whose crc32 picks collide in a range of 2: whoever arrives first keeps it.
      a, b = "a" * 16, "b" * 16
      a_first = TankSnapshot.assign_looks([b, a], previous: TankSnapshot.assign_looks([a], range: 2), range: 2)
      b_first = TankSnapshot.assign_looks([a, b], previous: TankSnapshot.assign_looks([b], range: 2), range: 2)

      assert_equal TankSnapshot.assign_looks([a], range: 2)[a], a_first[a]
      assert_equal TankSnapshot.assign_looks([b], range: 2)[b], b_first[b]
      assert_equal 2, a_first.values.uniq.size
      assert_equal 2, b_first.values.uniq.size
    end

    def test_past_the_range_looks_repeat_and_are_reassigned_when_the_count_drops
      ids = (1..4).map { |i| "id#{i}".ljust(16, "x") }
      crowded = TankSnapshot.assign_looks(ids, range: 3)
      assert_equal 3, crowded.values.uniq.size, "four ids over three looks repeat one"

      survivors = ids.first(3)
      back = TankSnapshot.assign_looks(survivors, previous: crowded, range: 3)
      assert_equal 3, back.values.uniq.size, "at or under the range every look is unique again"
    end

    def test_a_restart_keeps_looks
      ids = %w[p q r].map { |c| c * 16 }
      looks = TankSnapshot.assign_looks(ids)
      TankSnapshot.write(ids.map { |id| entry(id, look: looks[id]) }, written_at: 1)
      previous = TankSnapshot.read[:fish].to_h { |f| [f[:id], f[:look]] }

      assert_equal looks, TankSnapshot.assign_looks(ids, previous: previous)
    end

    def test_an_out_of_range_look_is_reassigned_and_drawn_safely
      id = "z" * 16
      fresh = TankSnapshot.assign_looks([id], previous: { id => 59 }, range: 50)
      assert_operator fresh[id], :<, 50, "the writer treats it as a newcomer"
      assert_operator TankSnapshot.drawable_look(id, 59, range: 50), :<, 50, "the renderer never indexes past the palette"
      assert_equal 7, TankSnapshot.drawable_look(id, 7, range: 50)
    end

    private

    def with_tmux(value)
      old = ENV["TMUX"]
      ENV["TMUX"] = value
      yield
    ensure
      old ? ENV["TMUX"] = old : ENV.delete("TMUX")
    end
  end
end
