# frozen_string_literal: true

require_relative "sprites"
require_relative "layout"

module Switchboard
  module Tank
    # The tank's pure core: snapshot readings in, creatures and bubbles out. No IO, no
    # ENV, no clock of its own (callers pass `now`), and an injectable Random, so tests
    # drive it frame by frame.
    #
    # Reading rules: a first valid reading (start, or after a missing, unreadable or
    # mismatched snapshot) places everyone silently; later readings bring arrivals (an
    # egg for a building workspace, otherwise a fry), departures (swim off), sparkle
    # leaps (on the false-to-true edge only) and the selected creature's wiggle. A
    # failed workspace has no creature: it swims off, and comes back as an egg or fry
    # when a retry rebuilds it. A snapshot older than STALE_AFTER calms every creature.
    #
    # Words: a tick is one `step` (movement), a draw is one rendered frame, a pose is one
    # sprite frame. `animate` runs once per draw and moves each creature's `beat` through
    # its poses at a tempo set by what it's doing. Animation draws from its own Random,
    # so a seed moves creatures exactly as it would without animation.
    class Model
      FPS = 8
      STALE_AFTER = 60
      LEAP_FRAMES = 2 * FPS
      WIGGLE_FRAMES = 8 # faces the other way and back, twice
      FRY_FRAMES = 4 * FPS

      # render_state → behavior, the same for every species (a crab acts each one out on
      # the sand). Unviewed turns a resting :done into a bubbler.
      BEHAVIORS = { thinking: :laps, waiting: :tap, done: :cruise, monitoring: :patrol, offstage: :weed,
                    building: :egg, failed: :absent, nil => :drift }.freeze

      # Draws per pose: busy creatures beat fast, resting ones slowly. Laps stays above 1
      # so even the quickest swimmer (jitter 1.2) never skips a pose.
      DRAWS_PER_POSE = { laps: 1.25, tap: 2, bubbler: 2, patrol: 3, cruise: 4, weed: 6, drift: 8 }.freeze
      CALM = %i[cruise weed drift].freeze
      BUSY = %i[laps tap].freeze # working or waiting on you; an unread turn can sit for days
      NIGHT_SLOW = 1.5
      GLIDE_CHANCE = 1.0 / 6 # a resting fish sometimes coasts on its first pose

      # Big creatures need about three times their area in water, and room for two of the
      # widest side by side; once big, a little less keeps them big.
      SCALE_ROOM = 3
      SCALE_HYSTERESIS = 0.8
      BIG_MIN_W = Sprites::BIG_MAX_W * 2 + 4
      BIG_MIN_WATER = Sprites::BIG_MAX_H + 2

      # Depth: 0 is the back, 1 the front glass. A creature drifts around its home depth;
      # a waiting or selected one comes to the glass, in front of every piece of scenery.
      GLASS_Z = 1.2
      GLASS_LIFT = 4 # waiting creatures stack this far above the sand
      Z_SPEED = 0.0125 # a full swim nearer and back takes about a minute
      Z_DRIFT = 0.35
      Z_EASE = 0.04

      Creature = Struct.new(:id, :look, :species, :color, :accents, :state, :unviewed, :x, :y, :dir, :depth, :base,
                            :phase, :jitter, :leap, :wiggle, :fry, :egg, :leaving, :beat, :glide, :z, :zhome, :zoff,
                            :draw_dx, keyword_init: true)
      Bubble = Struct.new(:x, :y, :ch, :ttl, :z, keyword_init: true)

      attr_reader :creatures, :bubbles, :frame, :layout, :mode, :population, :scale

      def self.behavior(state, unviewed: false)
        b = BEHAVIORS.fetch(state, :drift)
        b == :cruise && unviewed ? :bubbler : b
      end

      # The two colours an accent can't take on a body of `color`: itself and its twin.
      def self.twins(color) = [color, color < 90 ? color + 60 : color - 60]

      # scale: "big" or "small" forces it (SWITCHBOARD_TANK_SCALE); anything else is auto.
      def initialize(w: 80, h: 24, rng: Random.new, scale: nil)
        @rng = rng
        @anim = Random.new((rng.respond_to?(:seed) ? rng.seed : 0) ^ 0xA11)
        @force = %w[big small].include?(scale.to_s) ? scale.to_sym : nil
        @layout = Layout.new(w, h)
        @creatures = []
        @bubbles = []
        @frame = 0
        @scale = :small
        @mode = :empty # :live, :empty (missing/unreadable) or :scenery (a version we don't know)
        @sparkling = {}
        @selected = nil
        @written_at = nil
      end

      # Keeps each creature at the same fraction of the width: a pane born at tmux's
      # 80-column default would otherwise strand them all on the left when it grows.
      def resize(w, h)
        old = @layout.w
        fraction = @creatures.to_h { |c| [c, c.x / [old - width(c), 1].max] }.compare_by_identity # at the old size
        @layout = Layout.new(w, h)
        rescale(grown_species, clamp: false)
        @creatures.each do |c|
          c.x = fraction[c] * (w - width(c))
          clamp(c)
        end
      end

      def apply(reading, now:)
        unless reading[:status] == :ok
          @creatures.clear
          @bubbles.clear
          @mode = reading[:status] == :mismatch ? :scenery : :empty
          @written_at = nil
          @population = nil
          return
        end

        first = @mode != :live
        @mode = :live
        @population = reading[:fish].count { |e| e[:state] != :failed }
        @written_at = reading[:written_at]
        entries = reading[:fish].to_h { |e| [e[:id], e] }
        first ? place_all(entries) : update(entries)
        if !first && reading[:selected] && reading[:selected] != @selected
          c = live(reading[:selected])
          start_wiggle(c) if c
        end
        @selected = reading[:selected]
        @sparkling = entries.transform_values { |e| e[:sparkling] }
      end

      def stale?(now) = @mode == :live && @written_at && now - @written_at > STALE_AFTER

      def step(now:)
        @frame += 1
        stale = stale?(now)
        slots = glass_slots(now)
        @creatures.each { |c| step_creature(c, stale, slots[c]) }
        @creatures.reject! { |c| c.leaving && off_glass?(c) }
        rescale(grown_species)
        sign_bubble
        @bubbles.each do |b|
          b.y -= 0.35
          b.ttl -= 1
        end
        @bubbles.reject! { |b| b.ttl <= 0 || b.y < 1 }
      end

      # Once per draw: moves each creature through its poses. `steps` is how many ticks
      # this draw covers; a batched idle draw advances at most one pose, so a slow tank
      # never lands on the same pose every time.
      def animate(now:, night: false, steps: 1)
        stale = stale?(now)
        @creatures.each do |c|
          next if c.egg || c.leaving

          b = stale ? :drift : doing(c)
          calm = CALM.include?(b) && @scale == :big
          c.glide = 0 unless calm
          if c.glide.positive?
            c.glide -= steps
            next
          end
          advance = steps * c.jitter / (DRAWS_PER_POSE.fetch(b, 8) * (night && CALM.include?(b) ? NIGHT_SLOW : 1))
          advance = [advance, 1.0].min if steps > 1
          before = c.beat.floor
          c.beat += advance
          next unless calm && c.beat.floor != before && (c.beat.floor % cycle(c).size).zero?

          c.glide = @anim.rand(4..12) if @anim.rand < GLIDE_CHANCE
        end
      end

      # Something is working or waiting on you: the runner keeps the full frame rate.
      def busy?(now) = @creatures.any? { |c| !c.leaving && !c.egg && BUSY.include?(doing(c, now: now)) }

      # What a creature is doing right now.
      def doing(c, now: nil)
        return :leaving if c.leaving
        return :egg if c.egg
        return :drift if now && stale?(now)

        b = self.class.behavior(c.state, unviewed: c.unviewed)
        b == :egg ? :drift : b # a grown creature whose workspace rebuilds just drifts
      end

      # Back to front, by depth.
      def draw_order(now: nil) = @creatures.each_with_index.sort_by { |c, i| [c.z, c.wiggle.positive? ? 1 : 0, i] }.map(&:first)

      # The pose to draw: rows of [character, key] cells (see Sprites).
      def pose(c)
        return Sprites::EGG[0][0] if c.egg
        return (crab?(c) ? Sprites::CRAB_FRY : Sprites::FRY)[facing(c)][0] if c.fry.positive?

        poses = art(c)[facing(c)]
        poses[cycle(c)[c.beat.floor % cycle(c).size] % poses.size]
      end

      def sprite(c) = pose(c).map { |row| row.map(&:first).join.rstrip }

      def width(c) = box(c)[0]

      def height(c) = box(c)[1]

      # Where the `·tap·` mark goes while a creature is at the glass, or nil.
      def tap_mark(c, now: nil)
        return nil unless doing(c, now: now) == :tap && (@frame / 4).even?
        return nil unless (c.x - wall_target(c)).abs <= 1

        left = wall_target(c).zero?
        [left ? c.x + width(c) + 1 : c.x - 6, c.y + height(c) / 2]
      end

      def crab?(c) = c.species == :crab

      private

      def facing(c) = c.dir.positive? ? 0 : 1

      def art(c) = (@scale == :big ? Sprites::BIG : Sprites::SMALL).fetch(c.species)

      def cycle(c) = Sprites::CYCLES.fetch(:"#{@scale}_#{crab?(c) ? 'crab' : 'fish'}")

      # A species' bounding box at the current scale; eggs and fry stay tiny.
      def box(c)
        return [1, 1] if c.egg
        return [crab?(c) ? 4 : 2, 1] if c.fry.positive?

        (@scale == :big ? Sprites::BIG_SIZE : Sprites::SMALL_SIZE).fetch(c.species)
      end

      def live(id) = @creatures.find { |c| c.id == id && !c.leaving }

      def species_of(e) = Sprites::SPECIES[TankSnapshot.drawable_look(e[:id], e[:look]) / TankSnapshot::COLORS.size]

      # The species decide the scale before anyone is placed, so nobody is born at a
      # width the tank is about to change.
      def place_all(entries)
        grown = entries.values.reject { |e| %i[failed building].include?(e[:state]) }
        @scale = decide_scale(grown.map { |e| species_of(e) })
        @creatures = entries.values.reject { |e| e[:state] == :failed }.map { |e| born(e) }
      end

      def update(entries)
        @creatures.each do |c|
          next if c.leaving

          e = entries[c.id]
          c.leaving = true if e.nil? || e[:state] == :failed
        end
        entries.each_value do |e|
          next if e[:state] == :failed

          c = live(e[:id])
          unless c
            @creatures << born(e, arriving: true)
            next
          end
          dress(c, e)
          if c.egg && e[:state] != :building
            c.egg = false
            c.fry = FRY_FRAMES
          end
          c.leap = LEAP_FRAMES if e[:sparkling] && !@sparkling[e[:id]]
        end
      end

      def born(e, arriving: false)
        c = Creature.new(id: e[:id], dir: @rng.rand < 0.5 ? 1 : -1, phase: @rng.rand * 6.28,
                         jitter: 0.8 + @rng.rand * 0.4, leap: 0, wiggle: 0, fry: 0, egg: false, leaving: false,
                         beat: @anim.rand * 4, glide: 0, zhome: @anim.rand, zoff: @anim.rand * 6.28, draw_dx: 0)
        dress(c, e)
        c.x = @rng.rand([layout.w - width(c), 1].max).to_f
        c.depth = @rng.rand # a fraction of the water, so a resize never strands it
        c.base = lane(c)
        c.y = c.base
        c.egg = e[:state] == :building # a building workspace is an egg, arriving or not
        if arriving
          c.fry = c.egg ? 0 : FRY_FRAMES
          c.y = layout.water_top.to_f # drops in from the surface
        end
        c.z = z_target(c)
        clamp(c)
        c
      end

      def dress(c, e)
        look = TankSnapshot.drawable_look(e[:id], e[:look])
        c.look = look
        c.species = Sprites::SPECIES[look / TankSnapshot::COLORS.size]
        c.color = TankSnapshot::COLORS[look % TankSnapshot::COLORS.size]
        c.accents = Sprites::ACCENTS.fetch(c.species).transform_values do |(color, fallback)|
          next color if color == :dim

          self.class.twins(c.color).include?(color) ? fallback : color
        end
        c.state = e[:state]
        c.unviewed = e[:unviewed]
      end

      def grown_species = @creatures.reject { |c| c.leaving || c.egg || c.fry.positive? }.map(&:species)

      def decide_scale(species)
        return :small unless layout.creatures?

        water = layout.sand - 1
        big = @scale == :big
        fits = big ? layout.w >= BIG_MIN_W - 2 && water >= BIG_MIN_WATER - 1 : layout.w >= BIG_MIN_W && water >= BIG_MIN_WATER
        return :small unless fits
        return @force if @force

        need = SCALE_ROOM * species.sum { |s| Sprites::BIG_SIZE.fetch(s).inject(:*) }
        layout.w * water >= need * (big ? SCALE_HYSTERESIS : 1) ? :big : :small
      end

      # A flip keeps every creature centred where it was.
      def rescale(species, clamp: true)
        new_scale = decide_scale(species)
        return if new_scale == @scale

        centres = @creatures.to_h { |c| [c, c.x + width(c) / 2.0] }.compare_by_identity
        @scale = new_scale
        @creatures.each do |c|
          c.x = centres[c] - width(c) / 2.0
          clamp(c) if clamp
        end
      end

      # Where a creature swims for the pane as it is now: its depth, as a fraction of the
      # water it may use. Blank creatures keep to the lower half; crabs live on the sand.
      def lane(c)
        return (layout.sand - height(c)).to_f if crab?(c)

        top = c.state.nil? ? layout.h / 2 : layout.water_top + 1
        room = [layout.sand - height(c) - 1 - top, 0].max
        top + (c.depth || 0.5) * room
      end

      # The swimming height eases toward the lane, so a state change or a resize glides.
      def ease_base(c)
        c.base += (lane(c) - c.base).clamp(-0.6, 0.6)
      end

      def z_target(c)
        return GLASS_Z if c.wiggle.positive? || (!c.egg && doing(c) == :tap)

        (c.zhome + Z_DRIFT * Math.sin(c.zoff)).clamp(0.0, 1.0)
      end

      def start_wiggle(c)
        c.wiggle = WIGGLE_FRAMES
        c.z = GLASS_Z # straight to the front, so you see which one it is
        bubble(c)
      end

      # Waiting creatures sharing a wall take their own rows, top to bottom by id, so
      # neither hides the other or its mark: crab → the row it climbs to, fish → its row.
      def glass_slots(now)
        slots = {}
        waiting = @creatures.select { |c| !c.leaving && !c.egg && c.fry.zero? && doing(c, now: now) == :tap }
        waiting.group_by { |c| wall_target(c).zero? }.each_value do |side|
          stack = side.sort_by(&:id)
          tall = stack.sum { |c| height(c) + 1 } - 1
          top = [layout.sand - GLASS_LIFT - tall, 1].max
          stack.each do |c|
            slots[c] = top.to_f
            top += height(c) + 1
          end
        end
        slots
      end

      def step_creature(c, stale, slot)
        c.draw_dx = 0
        c.leap -= 1 if c.leap.positive?
        hatch(c) if c.fry.positive?
        c.zoff += Z_SPEED
        c.z += (z_target(c) - c.z).clamp(-Z_EASE, Z_EASE)
        if c.wiggle.positive?
          c.wiggle -= 1
          c.dir = -c.dir if c.wiggle.even? # in place: the other way and back, twice
          clamp(c) # its size may have changed (a hatch, a scale flip)
          return
        end
        return step_leaving(c) if c.leaving
        return step_egg(c) if c.egg

        b = stale ? :drift : doing(c)
        ease_base(c)
        crab?(c) ? step_crab(c, b, slot) : step_fish(c, b, slot)
        clamp(c)
      end

      # A fry grows up around its centre, inside the glass, even mid-wiggle.
      def hatch(c)
        before = width(c)
        c.fry -= 1
        return unless c.fry.zero?

        c.x += (before - width(c)) / 2.0
        clamp(c)
      end

      def step_leaving(c)
        c.dir = c.x + width(c) / 2.0 < layout.w / 2.0 ? -1 : 1 if c.leaving == true
        c.leaving = :away
        c.x += c.dir * (crab?(c) ? 0.7 : 1.0)
      end

      def step_egg(c)
        c.y += 0.08 if c.y < lane(c)
      end

      def off_glass?(c) = c.x + width(c) < 0 || c.x > layout.w

      def weed_y(c, s) = layout.sand - height(c) - 4 + s * 2

      # Where a waiting crab climbs to on its own: GLASS_LIFT above the sand.
      def climb_top(c) = layout.sand - GLASS_LIFT - height(c)

      def step_fish(c, b, slot)
        c.phase += 0.05
        if c.leap.positive?
          c.y = c.base - (c.leap > FPS ? 1 : 0)
          c.dir = -c.dir if c.leap == FPS
          return
        end
        case b
        when :laps
          bounce(c, 0.9)
          c.y = c.base + Math.sin(c.phase * 3) * 1.2
          bubble(c) if (@frame % 3).zero?
        when :tap
          go_to_glass(c, 0.8)
          c.y += ((slot || c.base) - c.y).clamp(-0.5, 0.5)
        when :bubbler, :cruise
          bounce(c, 0.25)
          c.y = c.base + Math.sin(c.phase) * 1.5
          big_bubble(c) if b == :bubbler && (@frame % (3 * FPS)).zero?
        when :patrol
          bounce(c, 0.5)
          c.y = c.base
        when :weed
          c.x = layout.weed_center - width(c) / 2 + Math.cos(c.phase * 0.6) * 8
          c.dir = Math.sin(c.phase * 0.6).positive? ? -1 : 1
          c.y = weed_y(c, Math.sin(c.phase * 0.6)) # among the weed tops
          bubble(c) if (@frame % (2 * FPS)).zero?
        else # :drift
          bounce(c, 0.15)
          c.y = c.base + Math.sin(c.phase)
        end
      end

      def step_crab(c, b, slot)
        base = (layout.sand - height(c)).to_f
        if c.leap.positive?
          c.y = base - (c.leap > FPS ? 1 : 0)
          return
        end
        case b
        when :laps
          bounce(c, 0.7)
          c.y = base
          toss(c) if (@frame % 3).zero?
        when :tap
          t = wall_target(c)
          if (c.x - t).abs > 0.6
            c.dir = t > c.x ? 1 : -1
            c.x += c.dir * 0.6
            c.y = base
          elsif c.y > (top = slot || [climb_top(c), 1].max)
            c.x = t
            c.y = [c.y - 0.25, top].max # climbs the glass
          else
            c.x = t
            c.draw_dx = (@frame / 2).even? ? 0 : (t.zero? ? 1 : -1) # taps without leaving its spot
          end
        when :patrol
          bounce(c, 0.35)
          c.y = base
        when :weed
          c.phase += 0.05
          c.x = layout.weed_center - width(c) / 2 + Math.sin(c.phase) * 3
          c.y = base
          puff(c) if (@frame % FPS).zero?
        else
          bounce(c, b == :drift ? 0.1 : 0.18)
          c.y = base
          big_bubble(c) if b == :bubbler && (@frame % (3 * FPS)).zero?
        end
      end

      def go_to_glass(c, speed)
        t = wall_target(c)
        if (c.x - t).abs > 0.6
          c.dir = t > c.x ? 1 : -1
          c.x += c.dir * speed
        else
          c.x = t
          c.draw_dx = (@frame / 2).even? ? 0 : -c.dir # taps without leaving its spot
        end
      end

      def wall_target(c) = c.x + width(c) / 2.0 < layout.w / 2.0 ? 0 : layout.w - width(c)

      def bounce(c, speed)
        c.x += c.dir * speed * c.jitter
        if c.x <= 0
          c.dir = 1
        elsif c.x >= layout.w - width(c)
          c.dir = -1
        end
      end

      def clamp(c)
        c.x = c.x.clamp(0, [layout.w - width(c), 0].max)
        c.y = c.y.clamp(1, [layout.sand - height(c), 1].max)
      end

      def bubble(c)
        bx = c.dir.positive? ? c.x - 1 : c.x + width(c)
        @bubbles << Bubble.new(x: bx, y: c.y + height(c) / 2, ch: %w[° o ·].sample(random: @rng), ttl: 14, z: c.z)
      end

      # The bubbler: a steady stream off the top of the sign, a bubble or two every frame,
      # anywhere along its width.
      def sign_bubble
        spot = layout.sign or return
        x, top = spot
        (@rng.rand < 0.5 ? 2 : 1).times do
          @bubbles << Bubble.new(x: x + 1 + @rng.rand(Sprites::SIGN_INNER), y: top - 1,
                                 ch: %w[∘ · o ° ·].sample(random: @rng), ttl: top + 2, z: Layout::SIGN_Z - 0.01) # behind its board and air line
        end
      end

      def big_bubble(c) = @bubbles << Bubble.new(x: c.x + width(c) / 2, y: c.y - 1, ch: "O", ttl: 30, z: c.z)

      # A thinking crab's version of a fish's trailing bubbles: sand kicked up behind it.
      def toss(c)
        bx = c.dir.positive? ? c.x - 1 : c.x + width(c)
        @bubbles << Bubble.new(x: bx, y: layout.sand - 2, ch: %w[· ˙ ∘ .].sample(random: @rng), ttl: 7, z: c.z)
      end

      def puff(c) = @bubbles << Bubble.new(x: c.x + @rng.rand([width(c), 1].max), y: layout.sand - 1,
                                           ch: %w[· ∘ ˙].sample(random: @rng), ttl: 4, z: c.z)
    end
  end
end
