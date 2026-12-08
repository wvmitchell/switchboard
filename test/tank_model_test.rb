# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # The tank's pure core, driven reading by reading and frame by frame. No IO.
  class TankModelTest < Minitest::Test
    NOW = 1_000_000.0

    def model(w: 100, h: 30) = Tank::Model.new(w: w, h: h, rng: Random.new(7))

    def fish(id, state = nil, look: 0, sparkling: false, unviewed: false)
      { id: id, state: state, sparkling: sparkling, unviewed: unviewed, look: look }
    end

    def ok(*entries, selected: nil, at: NOW) = { status: :ok, written_at: at, selected: selected, fish: entries }

    def ids(m) = m.creatures.reject(&:leaving).map(&:id)

    def creature(m, id) = m.creatures.find { |c| c.id == id && !c.leaving }

    def test_every_state_has_a_behavior_for_every_species
      (TankSnapshot::STATES.map(&:to_sym) + [nil]).each do |state|
        [false, true].each do |unviewed|
          b = Tank::Model.behavior(state, unviewed: unviewed)
          assert Tank::Model::BEHAVIORS.value?(b) || b == :bubbler, "#{state.inspect} has a behavior"
        end
      end
      assert_equal :bubbler, Tank::Model.behavior(:done, unviewed: true)
      assert_equal :cruise, Tank::Model.behavior(:done)
      assert_equal :tap, Tank::Model.behavior(:waiting)
      assert_equal :patrol, Tank::Model.behavior(:monitoring)
      assert_equal :absent, Tank::Model.behavior(:failed)
      assert_equal :drift, Tank::Model.behavior(nil)
      assert_equal :drift, Tank::Model.behavior(:something_new), "an unknown state fails calm"

      Tank::Sprites::SPECIES.each_with_index do |_, s|
        m = model
        looks = (0...TankSnapshot::COLORS.size).map { |c| s * TankSnapshot::COLORS.size + c }
        m.apply(ok(*(TankSnapshot::STATES.map(&:to_sym) + [nil]).each_with_index.map { |st, i| fish("id#{i}", st, look: looks[i % looks.size]) }), now: NOW)
        30.times { m.step(now: NOW) } # every behavior steps without raising, for this species
      end
    end

    def test_a_first_reading_places_everyone_silently
      m = model
      m.apply(ok(fish("a", :done), fish("b", :building)), now: NOW)

      assert_equal %w[a b], ids(m)
      assert(m.creatures.none? { |c| c.fry.positive? }, "no fry on a first reading")
      egg = creature(m, "b")
      assert egg.egg, "a building workspace is an egg already"
      assert_in_delta egg.base, egg.y, 0.01, "placed at its depth, not dropping in"
    end

    def test_consecutive_readings_bring_a_fry_an_egg_and_a_swim_off
      m = model
      m.apply(ok(fish("a", :done), fish("gone", :done)), now: NOW)
      m.apply(ok(fish("a", :done), fish("new", :done), fish("egg", :building)), now: NOW)

      assert_operator creature(m, "new").fry, :>, 0
      assert creature(m, "egg").egg
      leaving = m.creatures.find { |c| c.id == "gone" }
      assert leaving.leaving, "a missing id swims off"

      200.times { m.step(now: NOW) }
      refute(m.creatures.any? { |c| c.id == "gone" }, "it's gone once off the glass")
    end

    def test_an_egg_hatches_in_place_when_building_ends
      m = model
      m.apply(ok(fish("a")), now: NOW)
      m.apply(ok(fish("a"), fish("egg", :building)), now: NOW)
      egg = creature(m, "egg")
      m.apply(ok(fish("a"), fish("egg", :thinking)), now: NOW)

      assert_same egg, creature(m, "egg"), "the same creature, not a swim-off and a new arrival"
      refute egg.egg
      assert_operator egg.fry, :>, 0
    end

    def test_a_failed_workspace_has_no_creature
      m = model
      m.apply(ok(fish("a", :done), fish("f", :failed)), now: NOW)
      assert_equal ["a"], ids(m), "a failed entry is never placed on a first reading"

      m.apply(ok(fish("a", :failed)), now: NOW)
      assert m.creatures.find { |c| c.id == "a" }.leaving, "turning failed swims off"

      m.apply(ok(fish("a", :building, look: 4)), now: NOW)
      back = creature(m, "a")
      assert back.egg, "a retry brings it back as an egg"
      assert_equal 4, back.look, "with the same look"
    end

    def test_selecting_a_failed_workspace_wiggles_nothing
      m = model
      m.apply(ok(fish("a"), fish("f", :failed)), now: NOW)
      m.apply(ok(fish("a"), fish("f", :failed), selected: "f"), now: NOW)
      assert(m.creatures.all? { |c| c.wiggle.zero? })
    end

    def test_a_sparkle_leaps_on_the_edge_only
      m = model
      m.apply(ok(fish("a", :done, sparkling: true)), now: NOW)
      assert_equal 0, creature(m, "a").leap, "a sparkle already on at the first reading is no edge"

      m.apply(ok(fish("a", :done)), now: NOW)
      m.apply(ok(fish("a", :done, sparkling: true)), now: NOW)
      assert_equal Tank::Model::LEAP_FRAMES, creature(m, "a").leap

      creature(m, "a").leap = 0
      m.apply(ok(fish("a", :done, sparkling: true)), now: NOW)
      assert_equal 0, creature(m, "a").leap, "a flag that stays true does nothing"
    end

    def test_a_new_selection_wiggles_once_and_never_leaps
      m = model
      m.apply(ok(fish("a"), fish("b"), selected: "a"), now: NOW)
      assert(m.creatures.all? { |c| c.wiggle.zero? }, "a first reading never answers")

      m.apply(ok(fish("a"), fish("b"), selected: "b"), now: NOW)
      b = creature(m, "b")
      assert_equal Tank::Model::WIGGLE_FRAMES, b.wiggle
      assert_equal 0, b.leap
      assert_equal b, m.draw_order.last, "the wiggling creature is drawn on top"

      b.wiggle = 0
      m.apply(ok(fish("a"), fish("b"), selected: "b"), now: NOW)
      assert_equal 0, b.wiggle, "holding the cursor still does nothing more"

      m.apply(ok(fish("a"), fish("b"), selected: "unknown"), now: NOW)
      assert(m.creatures.all? { |c| c.wiggle.zero? }, "an id with no creature does nothing")
    end

    def test_the_wiggle_stays_in_place_and_ends_facing_the_same_way
      m = model
      m.apply(ok(fish("a", :thinking)), now: NOW)
      m.apply(ok(fish("a", :thinking), selected: "a"), now: NOW)
      c = creature(m, "a")
      x = c.x
      dir = c.dir
      Tank::Model::WIGGLE_FRAMES.times { m.step(now: NOW) }
      assert_equal x, c.x
      assert_equal dir, c.dir
    end

    def test_a_stale_snapshot_calms_everyone_and_keeps_them
      m = model
      m.apply(ok(fish("a", :thinking), at: NOW - 61), now: NOW)
      assert m.stale?(NOW)
      assert_equal :drift, m.doing(creature(m, "a"), now: NOW)
      assert_equal ["a"], ids(m)
      refute m.stale?(NOW - 30)
    end

    def test_missing_unreadable_and_mismatch_empty_the_tank_and_the_next_reading_is_first
      m = model
      m.apply(ok(fish("a")), now: NOW)
      m.apply({ status: :mismatch, fish: [] }, now: NOW)
      assert_empty m.creatures
      assert_equal :scenery, m.mode

      m.apply(ok(fish("a"), fish("b")), now: NOW)
      assert(m.creatures.none? { |c| c.fry.positive? }, "after a mismatch, the next valid reading is a first reading")

      m.apply({ status: :unreadable, fish: [] }, now: NOW)
      assert_equal :empty, m.mode
    end

    def test_a_waiting_creature_heads_for_the_nearer_glass
      [[5.0, 0], [80.0, 1]].each do |start, side|
        m = model
        m.apply(ok(fish("w", :waiting, look: 0)), now: NOW)
        c = creature(m, "w")
        c.x = start
        200.times { m.step(now: NOW) }
        if side.zero?
          assert_operator c.x, :<=, 1, "left half taps the left glass"
        else
          assert_operator c.x, :>=, m.layout.w - m.width(c) - 1, "right half taps the right glass"
        end
      end
    end

    def test_creatures_stay_inside_the_glass_at_any_size
      [[20, 6], [35, 8], [60, 12], [200, 50]].each do |w, h|
        m = model(w: w, h: h)
        m.apply(ok(*(0...12).map { |i| fish("c#{i}", TankSnapshot::STATES[i % 6].to_sym, look: i * 4) }), now: NOW)
        40.times { m.step(now: NOW) }
        m.creatures.each do |c|
          assert_operator c.x, :>=, 0
          assert_operator c.x + m.width(c), :<=, w, "#{w}x#{h}: inside the right glass"
        end
      end
    end

    def test_creatures_spread_through_the_water_and_keep_their_depth_across_a_squeeze
      m = model(w: 120, h: 50)
      m.apply(ok(*(0...30).map { |i| fish("c#{i}", :done, look: (i % 8) * TankSnapshot::COLORS.size) }), now: NOW)
      fish_only = -> { m.creatures.reject { |c| m.crab?(c) } }
      spread = ->(cs) { ys = cs.map(&:y); ys.max - ys.min }
      assert_operator spread.(fish_only.()), :>, 25, "fish use the whole depth of a tall tank, not its top"

      m.resize(120, 1) # `e` squeezes the tank to a waterline
      5.times { m.step(now: NOW) }
      m.resize(120, 50) # ...and the editor closes
      200.times { m.step(now: NOW) }
      assert_operator spread.(fish_only.()), :>, 25, "after the squeeze they spread back out"
    end

    def test_a_growing_pane_spreads_creatures_across_the_new_width
      m = model(w: 80, h: 30) # tmux's default size, before the pane settles
      m.apply(ok(*(0...12).map { |i| fish("c#{i}", :idle, look: i) }), now: NOW)
      m.resize(200, 50)
      assert_operator m.creatures.map(&:x).max, :>, 120, "creatures reach past the old 80 columns"

      m.resize(80, 30)
      xs = m.creatures.map(&:x)
      assert_operator xs.uniq.size, :>, 6, "a shrink keeps them spread, not piled on the right edge"
    end

    def test_a_thinking_crab_kicks_up_sand_and_a_resting_one_does_not
      crab = TankSnapshot::COLORS.size * Tank::Sprites::SPECIES.index(:crab)
      kicked = lambda do |state|
        m = model
        m.apply(ok(fish("c", state, look: crab)), now: NOW)
        30.times.sum { m.step(now: NOW); m.bubbles.count { |b| b.y >= m.layout.sand - 4 } }
      end
      assert_operator kicked.(:thinking), :>, 0, "a working crab leaves a trail, as a working fish does"
      assert_equal 0, kicked.(:done)
    end

    # Value: protects=depth decides who covers whom, and a waiting creature is at the glass;
    # fails_when=the order ignores z, or a waiter can be hidden; why_new=the urgency order is
    # gone; seam=none; no_claim=how it looks (judged in the sandbox)
    def test_draw_order_is_back_to_front_and_a_waiting_creature_is_at_the_glass
      m = model
      m.apply(ok(fish("tap", :waiting), fish("lap", :thinking), fish("rest", :done), fish("blank")), now: NOW)
      order = m.draw_order
      assert_equal order.map(&:z), order.map(&:z).sort, "painted back to front"
      assert_equal "tap", order.last.id, "the waiting creature is in front of everything"
      assert_operator creature(m, "tap").z, :>, Tank::Layout::WEED_Z.max, "...scenery included"
    end

    def test_creatures_drift_through_depth
      m = model
      m.apply(ok(*(0...6).map { |i| fish("c#{i}", :done, look: i) }), now: NOW)
      seen = m.creatures.to_h { |c| [c.id, [c.z, c.z]] }
      600.times do
        m.step(now: NOW)
        m.creatures.each { |c| lo, hi = seen[c.id]; seen[c.id] = [[lo, c.z].min, [hi, c.z].max] }
      end
      moved = seen.values.count { |lo, hi| hi - lo > 0.3 }
      assert_operator moved, :>=, 4, "most creatures swim nearer and farther, not at a fixed depth"
      crosses = ->(z) { seen.values.count { |lo, hi| lo < z && hi > z } }
      assert_operator crosses.(Tank::Layout::ROCK_Z), :>=, 1, "one passes from behind the rock to in front of it"
      assert_operator crosses.(Tank::Layout::SHIP_Z), :>=, 1, "...and one from behind the ship to in front of it"
    end

    def test_an_out_of_range_look_draws_safely
      m = model
      m.apply(ok(fish("a", :done, look: 999)), now: NOW)
      c = creature(m, "a")
      assert_includes Tank::Sprites::SPECIES, c.species
      assert_includes TankSnapshot::COLORS, c.color
    end

    # --- big creatures, animation and depth ------------------------------------------

    CRAB = TankSnapshot::COLORS.size * Tank::Sprites::SPECIES.index(:crab)

    # A Random stand-in for the animation draws: never glides, starts every beat at 0.
    class NoGlide
      def rand(arg = nil) = arg.is_a?(Range) ? arg.first : (arg ? 0 : 0.999)
    end

    def still(m) = m.instance_variable_set(:@anim, NoGlide.new)

    def beats_after(m, id, draws, **opts)
      c = creature(m, id)
      start = c.beat
      draws.times { m.animate(now: NOW, **opts) }
      c.beat - start
    end

    def test_busier_creatures_beat_faster
      m = model(w: 224, h: 67)
      m.apply(ok(fish("t", :thinking), fish("d", :done), fish("b")), now: NOW)
      still(m)
      %w[t d b].each { |id| creature(m, id).jitter = 1.0 }
      lap, cruise, drift = %w[t d b].map { |id| beats_after(m, id, 40) }
      assert_in_delta 40 / 1.25, lap, 0.01
      assert_in_delta 10, cruise, 0.01
      assert_in_delta 5, drift, 0.01

      # Value: protects=a stale snapshot calms the beat as well as the swim; fails_when=animate
      # ignores stale? and a frozen thinker keeps beating fast; why_new=only busy? covered stale;
      # seam=none; no_claim=none beyond protects
      t = creature(m, "t")
      before = t.beat
      40.times { m.animate(now: NOW + Tank::Model::STALE_AFTER + 1) }
      assert_in_delta 5, t.beat - before, 0.01, "a stale thinker beats at the drift tempo"
    end

    # Value: protects=a coasting fish holds its pose for its glide, then swims on;
    # fails_when=the glide never counts down (frozen forever) or counts draws, not ticks;
    # why_new=only glide onset was tested; seam=none; no_claim=how it looks (sandbox)
    def test_a_glide_holds_the_pose_then_ends
      m = model(w: 224, h: 67)
      m.apply(ok(fish("d", :done)), now: NOW)
      still(m)
      c = creature(m, "d")
      c.glide = 3
      beat = c.beat
      3.times { m.animate(now: NOW) }
      assert_equal beat, c.beat, "coasting: the same pose"
      assert_equal 0, c.glide
      m.animate(now: NOW)
      assert_operator c.beat, :>, beat, "the glide over, it swims again"

      c.glide = 3
      m.animate(now: NOW, steps: 4)
      refute_predicate c.glide, :positive?, "a batched idle draw spends four ticks of glide"
    end

    # Value: protects=a fry grows up around its own centre; fails_when=the hatch drops the
    # recentring and the grown fish jumps right by half its width; why_new=only the clamp at
    # the glass was tested; seam=none; no_claim=none beyond protects
    def test_a_fry_grows_up_around_its_centre
      m = model(w: 224, h: 67)
      m.apply(ok(fish("a", :done)), now: NOW)
      m.apply(ok(fish("a", :done), fish("f", :done, look: 1)), now: NOW)
      f = creature(m, "f")
      f.fry = 1
      f.x = 100.0
      centre = f.x + m.width(f) / 2.0
      m.apply(ok(fish("a", :done), fish("f", :done, look: 1), selected: "f"), now: NOW) # a wiggle holds x still
      m.step(now: NOW)
      assert_equal 0, f.fry
      assert_operator m.width(f), :>, 2, "grown to full size"
      assert_in_delta centre, f.x + m.width(f) / 2.0, 0.01
    end

    def test_creatures_born_together_never_beat_in_step
      m = model(w: 224, h: 67)
      m.apply(ok(*(0...8).map { |i| fish("c#{i}", :done, look: i) }), now: NOW)
      poses = m.creatures.map { |c| m.pose(c) }
      assert_operator poses.uniq.size, :>, 1, "random phases: not every tail at the same point"
    end

    def test_two_quick_thinkers_drift_apart
      m = model(w: 224, h: 67)
      m.apply(ok(fish("a", :thinking), fish("b", :thinking)), now: NOW)
      a, b = creature(m, "a"), creature(m, "b")
      a.jitter, b.jitter = 1.05, 1.15
      a.beat = b.beat = 0.0
      still(m)
      20.times { m.animate(now: NOW) }
      refute_equal a.beat.floor, b.beat.floor, "each keeps its own tempo; nothing caps them into step"
    end

    def test_only_resting_creatures_coast_and_never_when_small
      m = model(w: 224, h: 67)
      m.apply(ok(fish("t", :thinking), fish("w", :waiting), fish("d", :done)), now: NOW)
      glided = Hash.new(false)
      400.times { m.animate(now: NOW); m.creatures.each { |c| glided[c.id] ||= c.glide.positive? } }
      refute glided["t"], "a thinking creature never pauses"
      refute glided["w"]
      assert glided["d"], "a done one sometimes coasts"

      small = model(w: 40, h: 14)
      small.apply(ok(fish("d", :done)), now: NOW)
      400.times { small.animate(now: NOW) }
      assert_equal :small, small.scale
      assert_equal 0, creature(small, "d").glide
    end

    # Value: protects=a slow idle tank still swishes and keeps real-time tempo; fails_when=
    # animate counts draws not ticks, or the 4-tick batch lands on the same pose; why_new=
    # new clock; seam=none; no_claim=none beyond protects
    def test_idle_draws_keep_tempo_without_landing_on_one_pose
      m = model(w: 224, h: 67)
      m.apply(ok(fish("t", :thinking), fish("d", :done), fish("p", :monitoring)), now: NOW)
      still(m)
      creature(m, "d").jitter = 1.0
      creature(m, "p").jitter = 1.2
      assert_in_delta 1.0, beats_after(m, "p", 1, steps: 4), 0.001, "a batched draw never skips a pose (1.6 capped)"
      assert_in_delta 1.0, beats_after(m, "d", 1, steps: 4), 0.001, "four ticks of cruising is one pose"
      assert_in_delta 0.25, beats_after(m, "d", 1, steps: 1), 0.001
      poses = 8.times.map { m.animate(now: NOW, steps: 4); m.pose(creature(m, "t")) }
      assert_operator poses.uniq.size, :>=, 2, "a thinking fish never freezes on one pose"
    end

    def test_resting_creatures_slow_down_at_night
      m = model(w: 224, h: 67)
      m.apply(ok(fish("d"), fish("t", :thinking)), now: NOW)
      still(m)
      day_drift, day_lap = beats_after(m, "d", 30), beats_after(m, "t", 30)
      night_drift = beats_after(m, "d", 30, night: true)
      night_lap = beats_after(m, "t", 30, night: true)
      assert_in_delta day_drift / Tank::Model::NIGHT_SLOW, night_drift, 0.001
      assert_in_delta day_lap, night_lap, 0.001, "a busy creature keeps its pace"
    end

    def test_animation_never_moves_anyone
      plain = model(w: 224, h: 67)
      lively = model(w: 224, h: 67)
      entries = (0...10).map { |i| fish("c#{i}", TankSnapshot::STATES[i % 6].to_sym, look: i * 5) }
      [plain, lively].each { |m| m.apply(ok(*entries), now: NOW) }
      50.times do
        plain.step(now: NOW)
        lively.step(now: NOW)
        lively.animate(now: NOW)
      end
      assert_equal plain.creatures.map { |c| [c.x, c.y] }, lively.creatures.map { |c| [c.x, c.y] }
      assert_equal plain.bubbles.map { |b| [b.x, b.y, b.ch] }, lively.bubbles.map { |b| [b.x, b.y, b.ch] },
                   "animation draws nothing from the movement Random"
    end

    def test_busy_means_working_or_waiting_and_a_stale_tank_is_not
      m = model
      m.apply(ok(fish("d", :done)), now: NOW)
      refute m.busy?(NOW)
      m.apply(ok(fish("d", :done), fish("t", :thinking)), now: NOW)
      assert m.busy?(NOW)
      refute m.busy?(NOW + Tank::Model::STALE_AFTER + 1), "a stale tank calms, so it may idle"
    end

    def test_the_scale_follows_the_room
      big = model(w: 224, h: 67)
      big.apply(ok(*(0...24).map { |i| fish("c#{i}", :done, look: i * 2) }), now: NOW)
      assert_equal :big, big.scale, "24 creatures in a wide home pane"

      crowded = model(w: 80, h: 24)
      crowded.apply(ok(*(0...24).map { |i| fish("c#{i}", :done, look: i * 2) }), now: NOW)
      assert_equal :small, crowded.scale
      crowded.creatures.each { |c| assert_operator c.x + crowded.width(c), :<=, 80, "placed at the small width" }

      narrow = model(w: 22, h: 10)
      narrow.apply(ok(fish("a", :done)), now: NOW)
      assert_equal :small, narrow.scale, "room for one, but not two side by side"
    end

    def test_one_arrival_at_the_edge_does_not_flip_the_size
      m = model(w: 100, h: 30) # 2800 cells of water: ten classic fish fill it at 3x
      entries = (0...10).map { |i| fish("c#{i}", :done, look: i) }
      m.apply(ok(*entries), now: NOW)
      assert_equal :big, m.scale
      m.apply(ok(*entries, fish("new", :done, look: 3)), now: NOW)
      (Tank::Model::FRY_FRAMES + 2).times { m.step(now: NOW) }
      assert_equal :big, m.scale, "just past the line, a big tank stays big"
    end

    def test_a_flip_keeps_each_creature_centred
      m = model(w: 224, h: 67)
      m.apply(ok(*(0...4).map { |i| fish("c#{i}", :done, look: i * 3) }), now: NOW)
      centres = m.creatures.map { |c| c.x + m.width(c) / 2.0 }
      m.send(:rescale, Array.new(100, :long))
      assert_equal :small, m.scale
      m.creatures.zip(centres).each { |c, was| assert_in_delta was, c.x + m.width(c) / 2.0, 0.51 }
    end

    def test_the_dimension_guards_hold_a_little_slack
      m = model(w: 46, h: 30)
      m.apply(ok(fish("a", :done)), now: NOW)
      assert_equal :big, m.scale
      m.resize(45, 30)
      assert_equal :big, m.scale, "a column less doesn't flicker it"
      m.resize(43, 30)
      assert_equal :small, m.scale
    end

    def test_the_scale_override_never_breaks_the_glass
      forced = Tank::Model.new(w: 80, h: 24, rng: Random.new(7), scale: "big")
      forced.apply(ok(*(0...24).map { |i| fish("c#{i}", :done, look: i * 2) }), now: NOW)
      assert_equal :big, forced.scale, "big: crowding doesn't matter"
      forced.resize(20, 6)
      assert_equal :small, forced.scale, "...but the glass still does"
      forced.creatures.each { |c| assert_operator c.x + forced.width(c), :<=, 20 }
      forced.resize(224, 67)
      assert_equal :big, forced.scale

      small = Tank::Model.new(w: 224, h: 67, rng: Random.new(7), scale: "small")
      small.apply(ok(fish("a", :done)), now: NOW)
      assert_equal :small, small.scale
      auto = Tank::Model.new(w: 224, h: 67, rng: Random.new(7), scale: "huge")
      auto.apply(ok(fish("a", :done)), now: NOW)
      assert_equal :big, auto.scale, "anything else is auto"
    end

    def test_eggs_and_fry_stay_tiny_in_a_big_tank
      m = model(w: 224, h: 67)
      m.apply(ok(fish("a", :done)), now: NOW)
      m.apply(ok(fish("a", :done), fish("e", :building), fish("f", :done, look: 1)), now: NOW)
      assert_equal [1, 1], [m.width(creature(m, "e")), m.height(creature(m, "e"))]
      assert_equal 2, m.width(creature(m, "f"))
      assert_equal 17, m.width(creature(m, "a"))
    end

    # Value: protects=a fry grows up inside the glass; fails_when=the wiggle's early return
    # skips the clamp; why_new=reproduced x=77.8 in an 80-wide pane; seam=none; no_claim=none
    def test_a_fry_growing_up_mid_wiggle_stays_inside_the_glass
      m = model(w: 120, h: 40)
      m.apply(ok(fish("a", :done)), now: NOW)
      m.apply(ok(fish("a", :done), fish("f", :done, look: 1)), now: NOW)
      f = creature(m, "f")
      f.fry = 1
      f.x = 117.5
      m.apply(ok(fish("a", :done), fish("f", :done, look: 1), selected: "f"), now: NOW)
      m.step(now: NOW)
      assert_operator f.wiggle, :>, 0
      assert_operator f.x + m.width(f), :<=, 120
    end

    def test_crabs_stand_on_the_sand_at_either_size
      [[224, 67, :big], [40, 14, :small]].each do |w, h, scale|
        m = model(w: w, h: h)
        m.apply(ok(fish("c", :done, look: CRAB)), now: NOW)
        5.times { m.step(now: NOW) }
        c = creature(m, "c")
        assert_equal scale, m.scale
        assert_equal m.layout.sand, c.y + m.height(c), "#{scale}: legs on the row above the sand"
      end
    end

    # Value: protects=two waiting crabs stay readable at the glass; fails_when=the tap moves x
    # and the approach branch drops it to the sand; why_new=reproduced row 21 → 26 in a tick;
    # seam=none; no_claim=none beyond protects
    def test_waiting_crabs_on_one_wall_keep_their_own_rows
      m = model(w: 224, h: 67)
      m.apply(ok(fish("a", :waiting, look: CRAB), fish("b", :waiting, look: CRAB + 1)), now: NOW)
      a, b = creature(m, "a"), creature(m, "b")
      a.x, b.x = 3.0, 6.0
      200.times { m.step(now: NOW) }
      rows = 24.times.map { m.step(now: NOW); [a.y, b.y] }
      assert_equal 1, rows.uniq.size, "settled: neither falls back to the sand between taps"
      assert_operator (a.y - b.y).abs, :>=, m.height(a), "stacked, not overlapping"
      assert(rows.size.times.any? { m.step(now: NOW); a.draw_dx != 0 }, "it still taps, as a drawing offset")
      m.step(now: NOW) until (m.frame / 4).even?
      marks = Tank::Renderer.new.cells(m, hour: 12, now: NOW).sum { |row| row.map(&:ch).join.scan("·tap·").size }
      assert_equal 2, marks, "both crabs' marks show on a blink-on draw"

      short = model(w: 224, h: 14) # too short to stack two big crabs
      short.apply(ok(fish("a", :waiting, look: CRAB), fish("b", :waiting, look: CRAB + 1)), now: NOW)
      sa, sb = creature(short, "a"), creature(short, "b")
      sa.x, sb.x = 3.0, 6.0
      200.times { short.step(now: NOW) }
      assert_equal :big, short.scale
      upper, lower = [sa, sb].sort_by(&:y)
      assert_equal 1.0, upper.y, "a tall stack starts at the top row, never above it"
      assert_operator upper.y + short.height(upper), :<=, lower.y, "...and still doesn't overlap when it fits"
      assert_operator lower.y + short.height(lower), :<=, short.layout.sand
    end

    def test_waiting_fish_on_one_wall_take_separate_rows
      m = model(w: 224, h: 67)
      m.apply(ok(fish("a", :waiting, look: 0), fish("b", :waiting, look: 1)), now: NOW)
      a, b = creature(m, "a"), creature(m, "b")
      a.x, b.x = 4.0, 8.0
      a.base = b.base = a.y = b.y = 20.0
      a.depth = b.depth = nil
      300.times { m.step(now: NOW) }
      assert_operator (a.y - b.y).abs, :>=, m.height(a) + 1
      assert_equal [0, 0], [a.x, b.x], "both at the left glass"
    end

    def test_the_tap_mark_sits_on_the_middle_row
      m = model(w: 224, h: 67)
      m.apply(ok(fish("w", :waiting)), now: NOW)
      c = creature(m, "w")
      c.x = 0.0
      m.step(now: NOW) until (m.frame / 4).even? && m.tap_mark(c)
      assert_equal c.y + m.height(c) / 2, m.tap_mark(c)[1]
    end

    def test_the_selected_creature_comes_to_the_front_then_drifts_back
      m = model(w: 224, h: 67)
      m.apply(ok(fish("a", :done), fish("b", :done, look: 1)), now: NOW)
      m.apply(ok(fish("a", :done), fish("b", :done, look: 1), selected: "b"), now: NOW)
      b = creature(m, "b")
      assert_equal b, m.draw_order.last
      assert_operator b.z, :>, Tank::Layout::WEED_Z.max
      100.times { m.step(now: NOW) }
      assert_operator b.z, :<=, 1.0, "after the wiggle it swims back into the tank"
    end

    # Value: protects=bounds and readability under a real load with resizes across the size
    # line; fails_when=any width, flip or stagger rule breaks; why_new=no multi-creature stress
    # test; seam=none; no_claim=how it looks (judged in the sandbox)
    def test_a_busy_tank_through_resizes_stays_inside_the_glass
      m = Tank::Model.new(w: 224, h: 67, rng: Random.new(5))
      r = Tank::Renderer.new
      states = TankSnapshot::STATES.map(&:to_sym) + [nil]
      m.apply(ok(*(0...24).map { |i| fish("c#{i}", states[i % states.size], look: (i * 7) % 50) }), now: NOW)
      sizes = [[224, 67], [80, 24], [140, 40], [46, 20], [224, 67]]
      100.times do |t|
        m.resize(*sizes[(t / 10) % sizes.size]) if (t % 10).zero?
        m.step(now: NOW)
        m.animate(now: NOW)
        grid = r.cells(m, hour: 12, now: NOW)
        assert_equal m.layout.h, grid.size
        m.creatures.reject(&:leaving).each do |c|
          assert_operator c.x, :>=, 0, "tick #{t}"
          assert_operator c.x + m.width(c), :<=, m.layout.w, "tick #{t}: #{c.id} at #{m.scale}"
          assert_operator c.y + m.height(c), :<=, m.layout.sand, "tick #{t}: #{c.id} above the sand"
        end
        rows = grid.map { |row| row.map(&:ch).join }
        if m.creatures.any? { |c| m.tap_mark(c, now: NOW) }
          assert(rows.any? { _1.include?("·tap·") }, "tick #{t}: a waiting creature at the glass shows its mark")
        end
        rows.each { |row| refute_match(/·ta(?!p·)|(?<!·t)ap·/, row, "tick #{t}: no torn mark") }
      end
    end

    # Value: protects=the fixes from the pre-landing review stay fixed; fails_when=any of the
    # six regresses (busy unviewed, resize piling, wall overlap, hidden selection, still crabs,
    # wiggle past the glass); why_new=each was reproduced in review; seam=none; no_claim=none
    def test_an_unread_finished_turn_lets_the_tank_idle
      m = model
      m.apply(ok(fish("d", :done, unviewed: true)), now: NOW)
      assert_equal :bubbler, m.doing(creature(m, "d"))
      refute m.busy?(NOW), "an unread turn can sit for days; the tank still idles"
    end

    def test_a_resize_that_flips_the_size_keeps_creatures_spread
      m = model(w: 30, h: 24)
      m.apply(ok(*(0...6).map { |i| fish("c#{i}", :done, look: i * 3) }), now: NOW)
      assert_equal :small, m.scale
      before = m.creatures.map { |c| c.x / (30 - m.width(c)) }
      m.resize(224, 60)
      assert_equal :big, m.scale
      after = m.creatures.map { |c| c.x / (224 - m.width(c)) }
      before.zip(after).each { |b, a| assert_in_delta b, a, 0.01, "each keeps its place across the width" }
    end

    def test_waiting_fish_and_crabs_on_one_wall_never_overlap
      m = model(w: 120, h: 24)
      m.apply(ok(fish("a", :waiting, look: 0), fish("b", :waiting, look: 1), fish("c", :waiting, look: CRAB)), now: NOW)
      m.creatures.each { |c| c.x = 2.0 }
      300.times { m.step(now: NOW) }
      rows = m.creatures.map { |c| (c.y.round...(c.y.round + m.height(c))) }.sort_by(&:first)
      rows.each_cons(2) { |a, b| assert_operator a.last, :<=, b.first, "rows #{a} and #{b} overlap" }
    end

    def test_overlapping_marks_take_turns
      m = model
      m.apply(ok(fish("a", :waiting, look: 0), fish("b", :waiting, look: 1)), now: NOW)
      r = Tank::Renderer.new
      spots = { "a" => [10, 5], "b" => [12, 5] }
      shown = []
      stub_method(m, :tap_mark, ->(c, now: nil) { spots[c.id] }) do
        3.times do
          Tank::Model::FPS.times { m.step(now: NOW) }
          row = r.cells(m, hour: 12, now: NOW)[5].map(&:ch).join
          shown << row.index("·tap·")
        end
      end
      assert_equal [10, 12], shown.uniq.sort, "neither mark is lost for good"
    end

    def test_the_creature_being_identified_is_never_behind_a_waiter
      m = model
      m.apply(ok(fish("s", :done, look: 1), fish("w", :waiting)), now: NOW) # the waiter comes later
      m.apply(ok(fish("s", :done, look: 1), fish("w", :waiting), selected: "s"), now: NOW)
      assert_equal creature(m, "w").z, creature(m, "s").z
      assert_equal "s", m.draw_order.last.id
    end

    def test_crabs_drift_through_depth_too
      m = model
      m.apply(ok(fish("c", :done, look: CRAB)), now: NOW)
      c = creature(m, "c")
      zs = 600.times.map { m.step(now: NOW); c.z }
      assert_operator zs.max - zs.min, :>, 0.3, "a resting crab passes nearer and farther"
    end

    def test_a_creature_that_grows_mid_wiggle_stays_inside_the_glass
      m = model(w: 120, h: 40)
      m.apply(ok(fish("a", :done, look: 0)), now: NOW)
      m.apply(ok(fish("a", :done, look: 0), selected: "a"), now: NOW)
      a = creature(m, "a")
      a.x = 120.0 - m.width(a)
      m.apply(ok(fish("a", :done, look: Tank::Sprites::SPECIES.index(:long) * 10), selected: "a"), now: NOW)
      m.step(now: NOW)
      assert_operator a.wiggle, :>, 0
      assert_operator a.x + m.width(a), :<=, 120, "a bigger body mid-wiggle is pulled back inside"
    end

    def test_overlapping_marks_take_turns_among_many_creatures
      m = model
      m.apply(ok(fish("a", :waiting, look: 0), fish("b", :waiting, look: 1),
                 *(0...8).map { |i| fish("r#{i}", :done, look: 10 + i) }), now: NOW)
      spots = { "a" => [10, 5], "b" => [12, 5] }
      shown = []
      stub_method(m, :tap_mark, ->(c, now: nil) { spots[c.id] }) do
        6.times do
          Tank::Model::FPS.times { m.step(now: NOW) }
          shown << Tank::Renderer.new.cells(m, hour: 12, now: NOW)[5].map(&:ch).join.index("·tap·")
        end
      end
      assert_equal 3, shown.count(10), "each overlapping mark shows half the time: #{shown}"
      assert_equal 3, shown.count(12)
    end
  end
end
