# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # What the tank draws: changed rows only, layering, the size rules, light-theme-safe
  # SGR and the night light.
  class TankRendererTest < Minitest::Test
    NOW = 1_000_000.0

    def model(w: 100, h: 30, fish: [], selected: nil)
      m = Tank::Model.new(w: w, h: h, rng: Random.new(3))
      m.apply({ status: :ok, written_at: NOW, selected: selected, fish: fish }, now: NOW)
      m
    end

    def fish(id, state = nil, look: 0, unviewed: false)
      { id: id, state: state, sparkling: false, unviewed: unviewed, look: look }
    end

    def cells(m, hour: 12, **opts) = Tank::Renderer.new.cells(m, hour: hour, now: NOW, **opts)

    def text(grid) = grid.map { |row| row.map(&:ch).join }

    def sgrs(grid) = grid.flatten.map(&:sgr).compact.uniq

    def test_every_sprite_character_is_one_column_wide
      wide = Tank::Sprites.all_lines.join.each_char.reject { |ch| ch.match?(/[\x20-\x7e°‾╷╵·∘˙◖═◗¦]/) }
      assert_empty wide.uniq, "a wider character would break each line's size = width"
    end

    def test_only_changed_rows_are_emitted
      r = Tank::Renderer.new
      m = model(fish: [fish("a", :done)])
      first = r.frame(m, hour: 12, now: NOW)
      assert_equal m.layout.h, first.scan(/\e\[\d+;1H/).size, "the first frame draws every row"
      assert_empty r.frame(m, hour: 12, now: NOW), "an identical frame writes nothing"
    end

    def test_a_waiting_creature_and_its_tap_mark_are_never_covered
      m = model(fish: [fish("w", :waiting, look: 0), fish("t", :thinking, look: 1)])
      w = m.creatures.find { |c| c.id == "w" }
      t = m.creatures.find { |c| c.id == "t" }
      t.x = w.x
      t.y = w.y
      grid = cells(m)
      sprite = m.sprite(w).first
      row = grid[w.y.round].map(&:ch).join
      assert_equal sprite.strip, row[w.x.round, sprite.size].strip, "the waiting creature is on top"
    end

    def test_short_and_narrow_tanks_draw_scenery_only
      [[0, 0], [10, 1], [10, 2], [80, 5], [19, 30]].each do |w, h|
        m = model(w: w, h: h, fish: [fish("a", :done)])
        grid = cells(m)
        joined = text(grid).join
        refute_match(/[<>]/, joined, "#{w}x#{h}: no creatures")
      end
    end

    def test_width_thresholds_drop_ship_then_rock_and_weed
      { 59 => [false, true], 60 => [true, true], 35 => [false, false], 36 => [false, true] }.each do |w, (ship, rock)|
        joined = text(cells(model(w: w, h: 20))).join
        assert_equal ship, joined.include?("|>"), "#{w} columns: ship #{ship}"
        assert_equal rock, joined.include?("______"), "#{w} columns: rock #{rock}"
      end
    end

    def test_no_frame_writes_past_the_pane
      [20, 35, 36, 59, 60, 133].each do |w|
        m = model(w: w, h: 12, fish: (0..9).map { |i| fish("c#{i}", %i[waiting thinking done monitoring offstage][i % 5], look: i * 5) })
        r = Tank::Renderer.new
        20.times do
          m.step(now: NOW)
          grid = r.cells(m, hour: 12, now: NOW)
          assert(grid.all? { |row| row.size == w }, "#{w}: every row is the pane's width")
        end
      end
    end

    def test_light_themes_never_get_white_and_creatures_use_the_palette
      m = model(fish: (0..9).map { |i| fish("c#{i}", [:done, nil, :thinking][i % 3], look: i * 5, unviewed: i.even?) })
      10.times { m.step(now: NOW) }
      all = sgrs(cells(m))
      refute(all.any? { |s| s.split(";").intersect?(%w[37 97]) }, "no white: it vanishes on a light theme")
      m.creatures.each { |c| assert_includes TankSnapshot::COLORS, c.color }
    end

    def test_the_night_light_dims_scenery_but_never_creatures
      m = model(fish: [fish("a", :done, look: 0)])
      c = m.creatures.first
      {19 => true, 6 => true, 7 => false, 18 => false}.each do |hour, night|
        grid = cells(m, hour: hour)
        assert_equal night, grid[m.layout.sand].first.sgr.start_with?("2;"), "#{hour}:00 sand dim=#{night}"
        sprite_cell = grid[c.y.round][c.x.round + m.sprite(c).first.index(/\S/)]
        refute sprite_cell.sgr.start_with?("2;"), "#{hour}:00: a creature never dims by the hour"
      end
    end

    def test_every_state_renders_by_day_and_by_night
      states = TankSnapshot::STATES.map(&:to_sym) + [nil]
      [12, 23].each do |hour|
        m = model(fish: states.each_with_index.map { |s, i| fish("s#{i}", s, look: i * 7) })
        5.times { m.step(now: NOW) }
        refute_empty cells(m, hour: hour)
      end
    end

    def test_the_still_frame_banner_and_the_shell_hint
      m = model
      assert_includes text(cells(m, banner: true)).join, "tank paused after an error"
      assert_includes text(cells(m, hint: "↵ shell")).first, "↵ shell"
    end

    def test_the_bubbler_sign_hangs_from_the_surface_with_the_population
      m = model(w: 110, h: 30, fish: [fish("a", :done), fish("b", :thinking), fish("f", :failed)])
      30.times { m.step(now: NOW) }
      rows = text(cells(m))
      x, top = m.layout.sign
      assert_includes rows[top + 1], "◖═◗ Switchboard"
      assert_includes rows[top + 2], "pop. 2", "the live workspaces; a failed one has left the tank"
      tx = m.layout.tube_x
      (1...top).each { |y| assert_equal "¦¦", rows[y][tx, 2], "row #{y}: a dashed tube comes down from the surface" }
      assert_operator tx, :>, x + Tank::Sprites::SIGN_WIDTH / 2, "it enters the top toward the sign's right end"
      assert_operator tx + 2, :<, x + Tank::Sprites::SIGN_WIDTH, "...inside the sign"
      assert_operator x, :>, m.layout.w / 2 - Tank::Sprites::SIGN_WIDTH / 2, "the bubbler sits right of center"
      rising = m.bubbles.count { |b| b.y < top && b.x.between?(x, x + Tank::Sprites::SIGN_WIDTH) }
      assert_operator rising, :>=, 10, "a steady stream of bubbles rises off the sign"
    end

    def test_the_sign_is_the_first_scenery_to_go
      refute_nil model(w: 74, h: 20).layout.sign
      assert_nil model(w: 73, h: 20).layout.sign, "too narrow to fit between the ship and the rock"
      (36..59).each { |w| assert_nil model(w: w, h: 20).layout.sign, "#{w} columns: no ship, so no sign" }
      assert_nil model(w: 110, h: 13).layout.sign, "too short"
      assert_nil model(w: 110, h: 1).layout.sign, "never under the e waterline"
      [74, 80, 110, 200].each do |w|
        l = model(w: w, h: 20).layout
        spot = l.sign or next
        x = spot.first
        assert_operator x + Tank::Sprites::BUBBLER_WIDTH, :<=, l.rock_x - 2, "#{w}: clear of the rock"
        assert_operator x, :>=, l.ship_x + Tank::Sprites::SHIP_WIDTH, "#{w}: clear of the ship"
      end
    end

    def test_the_sign_dims_at_night
      m = model(w: 110, h: 30)
      x, top = m.layout.sign
      day = cells(m, hour: 12)[top + 1][x + 3].sgr
      night = cells(m, hour: 23)[top + 1][x + 3].sgr
      assert_equal "1;36", day
      assert_equal "2;36", night
    end

    def test_the_waterline_says_how_to_get_back
      m = model(w: 80, h: 1)
      row = text(cells(m, waterline: "quit the editor to come back")).first
      assert_includes row, "quit the editor to come back"
      assert_equal 80, row.size
      assert_includes text(cells(model(w: 12, h: 1), waterline: "quit the editor to come back")).first, "quit the"
    end

    # Value: protects=an arriving or hatching crab draws (its fry sprite is a list of lines);
    # fails_when=CRAB_FRY nests an extra array and the renderer raises into the still frame;
    # why_new=only first readings (no fry) drew crabs; seam=none; no_claim=none beyond protects
    def test_an_arriving_crab_draws
      crab = TankSnapshot::COLORS.size * Tank::Sprites::SPECIES.index(:crab)
      m = model(fish: [fish("a", :done)])
      m.apply({ status: :ok, written_at: NOW, selected: nil, fish: [fish("a", :done), fish("c", :done, look: crab),
                                                                      fish("e", :building, look: crab + 1)] }, now: NOW)
      m.apply({ status: :ok, written_at: NOW, selected: nil, fish: [fish("a", :done), fish("c", :done, look: crab),
                                                                      fish("e", :done, look: crab + 1)] }, now: NOW)
      assert(m.creatures.select { |c| m.crab?(c) }.all? { |c| c.fry.positive? }, "a crab fry and a hatched crab")
      assert_includes text(cells(m)).join, "(°°)"
    end

    def test_an_out_of_range_look_draws_without_raising
      m = model(fish: [fish("a", :done, look: 9999)])
      refute_empty cells(m)
    end

    def test_hour_override
      assert Tank::Renderer.night?(23)
      refute Tank::Renderer.night?(12)
    end
  end
end
