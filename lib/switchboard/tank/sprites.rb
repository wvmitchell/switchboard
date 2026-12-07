# frozen_string_literal: true

module Switchboard
  module Tank
    # The tank's art, from the approved audition. Original sprites (nothing borrowed from
    # asciiquarium). Every character is one column wide in the terminal, so a line's
    # `size` is its display width (test/tank_renderer_test.rb holds that).
    #
    # A creature is drawn as a pose: rows of [character, key] cells. The key is nil for a
    # see-through cell, :blank for an opaque space, :base for the body colour, or an
    # accent's letter. Building never raises on odd art; the sprite tests check the raw
    # tables instead, so a typo fails CI rather than a running tank.
    module Sprites
      SPECIES = %i[classic angel round long crab].freeze
      SWAP = { ">" => "<", "<" => ">", "(" => ")", ")" => "(", "{" => "}", "}" => "{", "[" => "]", "]" => "[",
               "/" => "\\", "\\" => "/" }.freeze

      # Big creatures, facing right: each pose is [lines, mask]. In a mask "." is the
      # body colour and a letter is an accent from ACCENTS; spaces mirror the line's.
      BIG_RAW = {
        classic: [
          [["       _.-|\\-._", "|\\   .'(((((( '.", "| >=<(((((((( ° >", "|/   '.((((((_.'", "       ‾'-|/-'‾"],
           ["       ffffffff", "ff   ........ ..", "f f.......... e .", "ff   ...........", "       ffffffff"]],
          [["       _.-/|-._", " \\   .'(((((( '.", " )>=<(((((((( ° >", " /   '.((((((_.'", "       ‾'-\\|-'‾"],
           ["       ffffffff", " f   ........ ..", " ff.......... e .", " f   ...........", "       ffffffff"]],
          [["       _.-/\\-._", "(\\   .'(((((( '.", "( >=<(((((((( ° >", "(/   '.((((((_.'", "       ‾'-\\/-'‾"],
           ["       ffffffff", "ff   ........ ..", "f f.......... e .", "ff   ...........", "       ffffffff"]],
        ],
        angel: [
          [["      _.-/|", "|\\  .' | | '.", "| >=:  | |  °>", "|/  '._| |_.'", "        ‾\\|"],
           ["      .....", "..  .. s s ..", ". ...  s s  e.", "..  ...s s...", "        ..."]],
          [["     __.-/|", " \\  .' | | '.", " )>=:  | |  °>", " /  '._| |_.'", "       ‾‾\\|"],
           ["     ......", " .  .. s s ..", " ....  s s  e.", " .  ...s s...", "       ...."]],
          [["    ___.-/|", "(\\  .' | | '.", "( >=:  | |  °>", "(/  '._| |_.'", "      ‾‾‾\\|"],
           ["    .......", "..  .. s s ..", ". ...  s s  e.", "..  ...s s...", "      ....."]],
        ],
        round: [
          [["     .^-^-^.", "\\\\ .' · · · '.", " }=(  · · ·  °)", "// '. · · · .'", "     'v-v-v'"],
           ["     .y.y.y.", ".. .. d d d ..", " ...  d d d  ..", ".. .. d d d ..", "     .y.y.y."]],
          [["     .-^-^-.", " \\ .' · · · '.", " }=(  · · ·  °)", " / '. · · · .'", "     '-v-v-'"],
           ["     ..y.y..", " . .. d d d ..", " ...  d d d  ..", " . .. d d d ..", "     ..y.y.."]],
          [["     .^-^-^.", " , .' · · · '.", " }=(  · · ·  °)", " ' '. · · · .'", "     'v-v-v'"],
           ["     .y.y.y.", " . .. d d d ..", " ...  d d d  ..", " . .. d d d ..", "     .y.y.y."]],
        ],
        long: [
          [["|\\   __|\\____|\\__", "| >=-{{{{{{{{{{  °‾=-", "|/   ‾‾‾‾|/‾‾‾‾‾‾‾‾‾'"],
           ["ff   ..ff....ff..", "f f............  e...", "ff   ....ff.........."]],
          [[" \\   __/|____/|__", " )>=-{{{{{{{{{{  °‾=-", " /   ‾‾‾‾\\|‾‾‾‾‾‾‾‾‾'"],
           [" f   ..ff....ff..", " ff............  e...", " f   ....ff.........."]],
          [["(\\   __/\\____/\\__", "( >=-{{{{{{{{{{  °‾=-", "(/   ‾‾‾‾\\/‾‾‾‾‾‾‾‾‾'"],
           ["ff   ..ff....ff..", "f f............  e...", "ff   ....ff.........."]],
        ],
        crab: [
          [["(\\/)   °   °   (||)", " \\\\   _|___|_   //", "  \\\\.' ·   · './/", "   (   '._.'   )", "  //'-._____.-'\\\\", " //  //     \\\\  \\\\"],
           ["cccc   e   e   cccc", " ..   .......   ..", "  .... .   . ....", "   .   .....   .", "  ...............", " ..  ..     ..  .."]],
          [["(||)   °   °   (\\/)", " \\\\   _|___|_   //", "  \\\\.' ·   · './/", "   (   '._.'   )", "  //'-._____.-'\\\\", "  ||  ||   ||  ||"],
           ["cccc   e   e   cccc", " ..   .......   ..", "  .... .   . ....", "   .   .....   .", "  ...............", "  ..  ..   ..  .."]],
          [["(||)   °   °   (||)", " \\\\   _|___|_   //", "  \\\\.' ·   · './/", "   (   '._.'   )", "  //'-._____.-'\\\\", "   \\\\  \\\\ //  //"],
           ["cccc   e   e   cccc", " ..   .......   ..", "  .... .   . ....", "   .   .....   .", "  ...............", "   ..  .. ..  .."]],
        ]
      }.freeze

      # Accent letter → [colour, fallback when it would match the body or its twin].
      # The round fish's spots (d) are always its own body colour, dimmed.
      ACCENTS = {
        classic: { "f" => [31, 35], "e" => [36, 33] },
        angel: { "s" => [36, 32], "e" => [33, 31] },
        round: { "y" => [33, 35], "d" => [:dim, :dim] },
        long: { "f" => [36, 33], "e" => [31, 35] },
        crab: { "c" => [35, 36], "e" => [33, 32] }
      }.freeze

      # Today's small creatures: the fallback for crowded or small tanks, one colour.
      SMALL_RAW = {
        classic: [["><(((°>"]],
        angel: [["  _", "><_°>", "  ‾"]],
        round: [["><(°)"]],
        long: [[">=={°>"]],
        crab: [[" ╷  ╷ ", "(°__°)", "/╵‾‾╵\\"], ["╷    ╷", "(°__°)", "/╵‾‾╵\\"]] # two claw poses
      }.freeze

      FRY_RAW = [">°"].freeze
      CRAB_FRY_RAW = ["(°°)"].freeze
      EGG_RAW = ["o"].freeze

      # Play order as pose indexes: a fish's tail swings out and back, a crab loops.
      CYCLES = { big_fish: [0, 1, 2, 1], big_crab: [0, 1, 2], small_fish: [0], small_crab: [0, 1] }.freeze

      module_function

      def mirror_line(line, width) = line.ljust(width).reverse.gsub(/./) { |ch| SWAP.fetch(ch, ch) }

      # Cells for one pose. Blanks that reach the outside through other blanks stay
      # see-through (the gap between a tail and a body); enclosed ones are opaque.
      # floor: the bottom edge sits on the sand, so it closes the shape (the rock).
      def cells(lines, mask = nil, floor: false)
        h = lines.size
        w = lines.map(&:size).max || 0
        grid = lines.map { |l| l.ljust(w).chars }
        keys = (0...h).map do |y|
          m = mask ? mask[y].to_s : ""
          (0...w).map { |x| grid[y][x] == " " ? nil : (m[x].nil? || m[x] == "." || m[x] == " " ? :base : m[x]) }
        end
        outside = see_through(floor ? grid + [Array.new(w, "#")] : grid)
        (0...h).map do |y|
          (0...w).map { |x| grid[y][x] == " " ? [" ", outside[y][x] ? nil : :blank] : [grid[y][x], keys[y][x]] }
        end
      end

      def see_through(grid)
        h = grid.size
        w = grid.first&.size || 0
        seen = Array.new(h) { Array.new(w, false) }
        queue = []
        h.times { |y| w.times { |x| queue << [y, x] if (y.zero? || x.zero? || y == h - 1 || x == w - 1) && grid[y][x] == " " } }
        until queue.empty?
          y, x = queue.pop
          next if seen[y][x]

          seen[y][x] = true
          [[y - 1, x], [y + 1, x], [y, x - 1], [y, x + 1]].each do |ny, nx|
            queue << [ny, nx] if ny.between?(0, h - 1) && nx.between?(0, w - 1) && !seen[ny][nx] && grid[ny][nx] == " "
          end
        end
        seen
      end

      # Mirrors within the species' full width, so every pose turns about the same axis.
      def mirror_pose((lines, mask), w = lines.map(&:size).max || 0)
        [lines.map { |l| mirror_line(l, w).rstrip }, mask&.map { |m| m.ljust(w).reverse }]
      end

      # [[right poses], [left poses]]; a crab isn't mirrored, it walks sideways.
      def build(poses, mirror:)
        right = poses.map { |lines, mask| cells(lines, mask) }
        w = poses.map { |lines, _| lines.map(&:size).max || 0 }.max || 0
        left = mirror ? poses.map { |p| cells(*mirror_pose(p, w)) } : right
        [right, left].map(&:freeze).freeze
      end

      BIG = BIG_RAW.to_h { |s, poses| [s, build(poses, mirror: s != :crab)] }.freeze
      SMALL = SMALL_RAW.to_h do |s, poses|
        [s, build(poses.map { [_1, nil] }, mirror: s != :crab)]
      end.freeze
      FRY = build([[FRY_RAW, nil]], mirror: true)
      CRAB_FRY = build([[CRAB_FRY_RAW, nil]], mirror: false)
      EGG = build([[EGG_RAW, nil]], mirror: false)

      def size(pose) = [pose.map(&:size).max || 0, pose.size]

      BIG_SIZE = BIG.transform_values { |sides| size(sides[0][0]) }.freeze
      SMALL_SIZE = SMALL.transform_values { |sides| size(sides[0][0]) }.freeze
      BIG_MAX_W = BIG_SIZE.values.map(&:first).max
      BIG_MAX_H = BIG_SIZE.values.map(&:last).max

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
      def self.ship_list(row) = row < 5 ? row / 2 : 2
      # Solid hull and sails; the water shows only around the rigging.
      SHIP_CELLS = cells(SHIP.each_with_index.map { |(line, _), i| (" " * ship_list(i)) + line }, nil, floor: true)

      ROCK = ["  ______", " /      \\__", "/          \\"].freeze
      ROCK_WIDTH = ROCK.map(&:size).max
      ROCK_CELLS = cells(ROCK, nil, floor: true) # solid: nothing behind it shows through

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
        poses = [*BIG.values, *SMALL.values, FRY, CRAB_FRY, EGG].flat_map { |sides| sides.flatten(1) }
        poses.map { |pose| pose.map { |row| row.map(&:first).join } }.flatten + SHIP.map(&:first) + ROCK + sign(999) +
          %w[~ - _ . · ° o O ∘ ˙ ( ) ¦]
      end
    end
  end
end
