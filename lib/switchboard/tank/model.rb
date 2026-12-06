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
      # Drawing order: least urgent first, so what needs you is on top.
      URGENCY = { leaving: 0, drift: 1, egg: 1, cruise: 2, patrol: 3, weed: 3, laps: 4, bubbler: 5, tap: 6 }.freeze

      def self.behavior(state, unviewed: false)
        b = BEHAVIORS.fetch(state, :drift)
        b == :cruise && unviewed ? :bubbler : b
      end

      Creature = Struct.new(:id, :look, :species, :color, :state, :unviewed, :x, :y, :dir, :depth, :base, :phase,
                            :jitter, :leap, :wiggle, :fry, :egg, :leaving, keyword_init: true)
      Bubble = Struct.new(:x, :y, :ch, :ttl, keyword_init: true)

      attr_reader :creatures, :bubbles, :frame, :layout, :mode, :population

      def initialize(w: 80, h: 24, rng: Random.new)
        @rng = rng
        @layout = Layout.new(w, h)
        @creatures = []
        @bubbles = []
        @frame = 0
        @mode = :empty # :live, :empty (missing/unreadable) or :scenery (a version we don't know)
        @sparkling = {}
        @selected = nil
        @written_at = nil
      end

      # Keeps each creature at the same fraction of the width: a pane born at tmux's
      # 80-column default would otherwise strand them all on the left when it grows.
      def resize(w, h)
        old = @layout.w
        @layout = Layout.new(w, h)
        @creatures.each do |c|
          c.x *= (w - width(c)).to_f / [old - width(c), 1].max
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
        @creatures.each { |c| step_creature(c, stale) }
        @creatures.reject! { |c| c.leaving && off_glass?(c) }
        sign_bubble
        @bubbles.each do |b|
          b.y -= 0.35
          b.ttl -= 1
        end
        @bubbles.reject! { |b| b.ttl <= 0 || b.y < 1 }
      end

      # What a creature is doing right now.
      def doing(c, now: nil)
        return :leaving if c.leaving
        return :egg if c.egg
        return :drift if now && stale?(now)

        b = self.class.behavior(c.state, unviewed: c.unviewed)
        b == :egg ? :drift : b # a grown creature whose workspace rebuilds just drifts
      end

      # Least urgent first; a wiggling creature goes on top of everything.
      def draw_order(now: nil)
        @creatures.each_with_index.sort_by { |c, i| [c.wiggle.positive? ? 99 : URGENCY.fetch(doing(c, now: now), 1), i] }.map(&:first)
      end

      def sprite(c)
        return Sprites::EGG if c.egg
        return (crab?(c) ? Sprites::CRAB_FRY : Sprites::FRY[facing(c)]) if c.fry.positive?
        return Sprites::CRAB[(@frame / (c.state == :thinking ? 1 : 4)) % 2] if crab?(c)

        Sprites::FISH.fetch(c.species)[facing(c)]
      end

      def width(c) = sprite(c).map(&:size).max

      def height(c) = sprite(c).size

      # Where the `·tap·` mark goes while a creature is at the glass, or nil.
      def tap_mark(c, now: nil)
        return nil unless doing(c, now: now) == :tap && (@frame / 4).even?
        return nil unless (c.x - wall_target(c)).abs <= 1

        left = wall_target(c).zero?
        [left ? c.x + width(c) + 1 : c.x - 6, c.y + (height(c) > 1 ? 1 : 0)]
      end

      def crab?(c) = c.species == :crab

      private

      def facing(c) = c.dir.positive? ? 0 : 1

      def live(id) = @creatures.find { |c| c.id == id && !c.leaving }

      def place_all(entries)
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
                         jitter: 0.8 + @rng.rand * 0.4, leap: 0, wiggle: 0, fry: 0, egg: false, leaving: false)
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
        clamp(c)
        c
      end

      def dress(c, e)
        look = TankSnapshot.drawable_look(e[:id], e[:look])
        c.look = look
        c.species = Sprites::SPECIES[look / TankSnapshot::COLORS.size]
        c.color = TankSnapshot::COLORS[look % TankSnapshot::COLORS.size]
        c.state = e[:state]
        c.unviewed = e[:unviewed]
      end

      # Where a creature swims for the pane as it is now: its depth, as a fraction of the
      # water it may use. Blank creatures keep to the lower half; crabs live on the sand.
      def lane(c)
        return (layout.sand - 3).to_f if crab?(c)

        top = c.state.nil? ? layout.h / 2 : layout.water_top + 1
        room = [layout.sand - height(c) - 1 - top, 0].max
        top + (c.depth || 0.5) * room
      end

      # The swimming height eases toward the lane, so a state change or a resize glides.
      def ease_base(c)
        c.base += (lane(c) - c.base).clamp(-0.6, 0.6)
      end

      def start_wiggle(c)
        c.wiggle = WIGGLE_FRAMES
        bubble(c)
      end

      def step_creature(c, stale)
        c.leap -= 1 if c.leap.positive?
        c.fry -= 1 if c.fry.positive?
        if c.wiggle.positive?
          c.wiggle -= 1
          c.dir = -c.dir if c.wiggle.even? # in place: the other way and back, twice
          return
        end
        return step_leaving(c) if c.leaving
        return step_egg(c) if c.egg

        b = stale ? :drift : doing(c)
        ease_base(c)
        crab?(c) ? step_crab(c, b) : step_fish(c, b)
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

      def step_fish(c, b)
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
        when :tap then go_to_glass(c, 0.8)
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
          c.y = layout.sand - 5 + Math.sin(c.phase * 0.6) * 2
          bubble(c) if (@frame % (2 * FPS)).zero?
        else # :drift
          bounce(c, 0.15)
          c.y = c.base + Math.sin(c.phase)
        end
      end

      def step_crab(c, b)
        base = (layout.sand - 3).to_f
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
          elsif c.y > base - 5
            c.x = t
            c.y -= 0.25 # climbs the glass
          else
            c.x = t + ((@frame / 2).even? ? 0 : (t.zero? ? 1 : -1))
          end
        when :patrol
          bounce(c, 0.35)
          c.y = base
        when :weed
          c.phase += 0.05
          c.x = layout.weed_center - 3 + Math.sin(c.phase) * 3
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
          c.x = t + ((@frame / 2).even? ? 0 : -c.dir) # tapping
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
        @bubbles << Bubble.new(x: bx, y: c.y, ch: %w[° o ·].sample(random: @rng), ttl: 14)
      end

      # The bubbler: a steady stream off the top of the sign, a bubble or two every frame,
      # anywhere along its width.
      def sign_bubble
        spot = layout.sign or return
        x, top = spot
        (@rng.rand < 0.5 ? 2 : 1).times do
          @bubbles << Bubble.new(x: x + 1 + @rng.rand(Sprites::SIGN_INNER), y: top - 1,
                                 ch: %w[∘ · o ° ·].sample(random: @rng), ttl: top + 2)
        end
      end

      def big_bubble(c) = @bubbles << Bubble.new(x: c.x + width(c) / 2, y: c.y - 1, ch: "O", ttl: 30)

      # A thinking crab's version of a fish's trailing bubbles: sand kicked up behind it.
      def toss(c)
        bx = c.dir.positive? ? c.x - 1 : c.x + width(c)
        @bubbles << Bubble.new(x: bx, y: layout.sand - 2, ch: %w[· ˙ ∘ .].sample(random: @rng), ttl: 7)
      end

      def puff(c) = @bubbles << Bubble.new(x: c.x + @rng.rand([width(c), 1].max), y: layout.sand - 1,
                                           ch: %w[· ∘ ˙].sample(random: @rng), ttl: 4)
    end
  end
end
