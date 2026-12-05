# frozen_string_literal: true

module Switchboard
  module Tank
    # The tank's art, from the approved audition. Original sprites (nothing borrowed from
    # asciiquarium). Every character is one column wide in the terminal, so a line's
    # `size` is its display width (test/tank_renderer_test.rb holds that).
    module Sprites
      # [facing right, facing left], each a list of lines.
      FISH = {
        classic: [["><(((°>"], ["<°)))><"]],
        angel: [["  _", "><_°>", "  ‾"], [" _", "<°_><", " ‾"]],
        round: [["><(°)"], ["(°)><"]],
        long: [[">=={°>"], ["<°}==<"]]
      }.freeze
      # Two claw frames; a crab faces both ways at once.
      CRAB = [[" ╷  ╷ ", "(°__°)", "/╵‾‾╵\\"], ["╷    ╷", "(°__°)", "/╵‾‾╵\\"]].freeze
      SPECIES = %i[classic angel round long crab].freeze

      FRY = [[">°"], ["°<"]].freeze
      CRAB_FRY = [["(°°)"]].freeze
      EGG = ["o"].freeze

      # A sunken pirate ship, settled into the sand and listing a little: [line, role].
      SHIP = [
        ["          |>", :pennant],
        ["          |", :wood],
        ["         /|\\", :rigging],
        ["        / | \\", :rigging],
        ["       /__|__\\", :rigging],
        ["  ____|___|___|____", :wood],
        ["  \\  o    o    o  /", :wood],
        ["   \\_____________/", :wood]
      ].freeze
      SHIP_WIDTH = SHIP.map { |l, _| l.size }.max + 2 # its listing shifts the top rows by up to 2
      PORTHOLE = [7, 6].freeze # [x, row] within the ship

      ROCK = ["  ______", " /      \\__", "/          \\"].freeze
      ROCK_WIDTH = ROCK.map(&:size).max

      # The tank's bubbler: a town-limits sign hung from the surface on its air line,
      # bubbles rising off its top. Its population is the live workspace count.
      WORDMARK = "◖═◗ Switchboard"
      SIGN_INNER = 20
      SIGN_WIDTH = SIGN_INNER + 2
      TUBE_INSET = 5 # the air tube enters the sign's top this far from its right end
      BUBBLER_WIDTH = SIGN_WIDTH

      def self.sign(population)
        pop = population ? "pop. #{population}" : ""
        [".#{'-' * SIGN_INNER}.", "|#{WORDMARK.center(SIGN_INNER)}|", "|#{pop.center(SIGN_INNER)}|", "'#{'-' * SIGN_INNER}'"]
      end

      WEED_HEIGHTS = [5, 4, 6, 3, 4].freeze

      # Every character any sprite or scenery line uses; all width 1.
      def self.all_lines
        FISH.values.flatten + CRAB.flatten + FRY.flatten + CRAB_FRY.flatten + EGG + SHIP.map(&:first) + ROCK + sign(999) +
          %w[~ - _ . · ° o O ∘ ˙ ( ) ¦]
      end
    end
  end
end
