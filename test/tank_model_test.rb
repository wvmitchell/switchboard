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

    def test_draw_order_puts_what_needs_you_on_top
      m = model
      m.apply(ok(fish("tap", :waiting), fish("lap", :thinking), fish("rest", :done), fish("blank")), now: NOW)
      assert_equal %w[blank rest lap tap], m.draw_order.map(&:id)
    end

    def test_an_out_of_range_look_draws_safely
      m = model
      m.apply(ok(fish("a", :done, look: 999)), now: NOW)
      c = creature(m, "a")
      assert_includes Tank::Sprites::SPECIES, c.species
      assert_includes TankSnapshot::COLORS, c.color
    end
  end
end
