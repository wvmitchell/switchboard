# frozen_string_literal: true

require_relative "sprites"

module Switchboard
  module Tank
    # Where the scenery sits for a pane size, shared by the model (where creatures may
    # go) and the renderer (what to draw). Scenery drops before anything overlaps: a
    # narrow tank loses the ship, then the rock and weed, then the creatures, and a
    # short one keeps only its surface and sand.
    Layout = Struct.new(:w, :h)

    class Layout
      SHIP_MIN = 60
      ROCK_MIN = 36
      CREATURE_MIN_COLS = 20
      CREATURE_MIN_ROWS = 6
      SIGN_MIN_ROWS = 14

      def sand = h - 1

      def creatures? = w >= CREATURE_MIN_COLS && h >= CREATURE_MIN_ROWS

      def ship_x = w >= SHIP_MIN && creatures? ? (w * 0.16).to_i : nil

      def rock_x = w >= ROCK_MIN && creatures? ? w - 16 : nil

      # The bubbler (the sign, fed by its air tube) hangs right of center, between the ship
      # and the rock, a quarter of the way down: [x, top] of the board, or nil where there
      # isn't room (it's the first scenery to go).
      def sign
        return nil unless creatures? && h >= SIGN_MIN_ROWS && ship_x # the first scenery to go: never without the ship

        ship_end = ship_x + Sprites::SHIP_WIDTH
        right = (rock_x || w) - 2 - Sprites::BUBBLER_WIDTH
        x = [(w * 0.62).to_i - Sprites::SIGN_WIDTH / 2, right].min
        return nil if x < ship_end + 2

        [x, [3, (h * 0.25).round].max]
      end

      # The air tube's left column: it comes straight down from the surface into the top
      # of the sign, toward its right end.
      def tube_x
        spot = sign or return nil
        spot.first + Sprites::SIGN_WIDTH - Sprites::TUBE_INSET
      end

      def weeds
        return [] unless w >= ROCK_MIN && creatures?

        [6, 7, (w * 0.4).to_i, (w * 0.4).to_i + 1, (w * 0.72).to_i]
      end

      # Where `◷` creatures loop: the tall weed, or the same spot when the weed is gone.
      def weed_center = (w * 0.4).to_i

      # The rows a fish may use: below the surface, above the sand.
      def water_top = 1
    end
  end
end
