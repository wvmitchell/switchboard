# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # The tank's art tables, checked raw (before the tolerant builders could hide a typo)
  # and as built: sizes, masks, mirroring and which blanks are see-through.
  class TankSpritesTest < Minitest::Test
    S = Tank::Sprites

    def chars(pose) = pose.map { |row| row.map(&:first).join.rstrip }

    def keys(pose) = pose.map { |row| row.map(&:last) }

    def test_every_species_keeps_one_box_across_its_poses
      S::BIG_RAW.each do |species, poses|
        sizes = poses.map { |lines, _| [lines.map(&:size).max, lines.size] }.uniq
        assert_equal 1, sizes.size, "#{species}: every pose is the same size, so it never jitters"
      end
      S::SMALL_RAW.each do |species, poses|
        assert_equal 1, poses.map { |lines| [lines.map(&:size).max, lines.size] }.uniq.size, "small #{species}"
      end
    end

    def test_masks_fit_their_lines_and_use_only_known_accents
      S::BIG_RAW.each do |species, poses|
        poses.each_with_index do |(lines, mask), i|
          assert_equal lines.size, mask.size, "#{species} pose #{i}: a mask row per line"
          lines.zip(mask).each do |line, m|
            assert_equal line.size, m.size, "#{species} pose #{i}: #{m.inspect} fits #{line.inspect}"
            line.chars.zip(m.chars).each do |ch, k|
              if ch == " "
                assert_equal " ", k, "#{species} pose #{i}: no colour on a blank in #{line.inspect}"
              else
                assert(k == "." || S::ACCENTS.fetch(species).key?(k), "#{species} pose #{i}: unknown key #{k.inspect}")
              end
            end
          end
        end
      end
    end

    def test_mirroring_twice_gives_back_the_art
      S::BIG_RAW.each do |species, poses|
        w = poses.map { |lines, _| lines.map(&:size).max }.max
        poses.each do |pose|
          back = S.mirror_pose(S.mirror_pose(pose, w), w)
          assert_equal pose[0].map { _1.ljust(w).rstrip }, back[0].map(&:rstrip), species.to_s
          assert_equal pose[1].map { _1.ljust(w) }, back[1], "#{species}: the mask mirrors with its line"
        end
      end
    end

    def test_a_crab_is_never_mirrored
      right, left = S::BIG.fetch(:crab)
      assert_same right, left, "it walks sideways, so both directions draw the same poses"
    end

    # Value: protects=bodies hide what's behind them but tail gaps don't; fails_when=the
    # flood fill leaks into a body or seals a gap; why_new=new opacity; seam=none; no_claim=none
    def test_enclosed_blanks_are_opaque_and_gaps_to_the_outside_are_not
      round = S::BIG.fetch(:round)[0][0]
      row = round[2] # " }=(  · · ·  °)"
      assert_equal :blank, row[4].last, "inside the puffer's body is solid"

      classic = S::BIG.fetch(:classic)[0][0]
      assert_nil classic[1][2].last, "the gap between a classic's tail and its body is see-through"
      assert_nil classic[0][0].last, "and so is everything outside the outline"

      crab = S::BIG.fetch(:crab)[0][0]
      assert_nil crab[0][5].last, "between the crab's pincer and its eye stalk is open water"
    end

    def test_the_builders_never_raise_on_odd_art
      assert_equal [[["a", :base], ["b", :base]]], S.cells(["ab"], [""]), "a short mask draws in the body colour"
      assert_equal [[["a", :base]]], S.cells(["a"], nil)
      assert_equal [[["a", "z"]]], S.cells(["a"], ["z"]), "an unknown key passes through; the renderer falls back"
      assert_equal [], S.cells([], nil)
    end

    def test_cycles_index_real_poses
      assert_equal 3, S::BIG.fetch(:classic)[0].size
      assert(S::CYCLES.fetch(:big_fish).all? { _1 < 3 })
      assert(S::CYCLES.fetch(:small_crab).all? { _1 < S::SMALL.fetch(:crab)[0].size })
    end
  end
end
