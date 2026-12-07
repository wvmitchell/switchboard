# frozen_string_literal: true

require_relative "sprites"

module Switchboard
  module Tank
    # Turns the model into ANSI, writing only the rows that changed since the last frame.
    #
    # Every SGR reads on a light theme as well as a dark one: theme colors only, and
    # theme-relative dim (`2`) where the audition had white, which vanishes on white.
    # From 19:00 to 07:00 the scenery dims (creatures never do, so states stay readable).
    class Renderer
      Cell = Struct.new(:ch, :sgr)
      BRIGHT = { 31 => 91, 32 => 92, 33 => 93, 34 => 94, 35 => 95, 36 => 96 }.freeze
      NIGHT = (19..23).to_a + (0..6).to_a
      BANNER = "tank paused after an error · switchboard doctor · ↵ shell"
      HINT = "↵ shell"

      def initialize
        reset
      end

      # Forget what's on screen (after a resize or the first frame), so every row is drawn.
      def reset
        @rows = []
      end

      def self.night?(hour) = NIGHT.include?(hour)

      # The escape string for this frame: changed rows only.
      # hint: a short text for the top-right corner, or nil.
      # waterline: what the one-row tank says while the config editor sits on it.
      def frame(model, hour:, now: nil, banner: false, hint: nil, waterline: nil)
        grid = cells(model, hour: hour, now: now, banner: banner, hint: hint, waterline: waterline)
        out = +""
        grid.each_with_index do |row, y|
          line = paint(row)
          next if @rows[y] == line

          out << "\e[#{y + 1};1H" << line
          @rows[y] = line
        end
        @rows = @rows.first(grid.size)
        out
      end

      def cells(model, hour:, now: nil, banner: false, hint: nil, waterline: nil)
        layout = model.layout
        w = layout.w
        h = layout.h
        return [] if w <= 0 || h <= 0

        @grid = Array.new(h) { Array.new(w) { Cell.new(" ", nil) } }
        @w = w
        @h = h
        night = self.class.night?(hour)
        scene = ->(sgr) { night ? "2;#{sgr}" : sgr }

        frame = model.frame
        put(0, 0, (frame / 6).even? ? "~" * w : ("~-" * (w / 2 + 1))[0, w], scene.("36"))
        put(0, layout.sand, ("_.-·" * w)[0, w], scene.("33")) if layout.sand.positive?
        # Everything with a depth is painted back to front, so a creature passes in front of
        # and behind the scenery and the other creatures; ties keep this order.
        items = []
        weed_items(layout, frame, scene, items)
        items << [Layout::SHIP_Z, -> { ship(layout, frame, scene) }] if layout.ship_x
        items << [Layout::SIGN_Z, -> { sign(layout, model.population, night) }] if layout.sign
        items << [Layout::ROCK_Z, -> { rock(layout, scene) }] if layout.rock_x
        model.bubbles.each { |b| items << [b.z, -> { put(b.x, b.y, b.ch, "2") }] }
        if layout.creatures?
          model.draw_order(now: now).each do |c|
            items << [c.z, -> { put_pose(c.x + c.draw_dx.to_i, c.y, model.pose(c), palette_for(c)) }]
          end
        end
        items.each_with_index.sort_by { |(z, _), i| [z, i] }.each { |(_, paint), _| paint.call }
        tap_marks(model, now) if layout.creatures?
        put(1, layout.sand, BANNER[0, [w - 2, 0].max], "2", opaque: true) if banner && layout.sand.positive?
        put(w - hint.size - 1, 0, hint, "2", opaque: true) if hint && w > hint.size + 2
        if waterline && w > 4
          text = " #{waterline} "[0, w - 2]
          put((w - text.size) / 2, 0, text, "36", opaque: true)
        end
        @grid
      end

      private

      # A creature colour per mask key. The body keeps every state rule: dim for a blank
      # workspace, bold-bright while unviewed. Accents dim with it but never go bold, so bold
      # still means unviewed; the round fish's spots are always its own colour, dimmed.
      def palette_for(c)
        color = c.color
        dim = c.state.nil? && !c.egg
        base = if dim then "2;#{color}"
               elsif c.unviewed then "1;#{TankSnapshot::COLORS.include?(BRIGHT[color]) ? BRIGHT[color] : color}"
               else color.to_s
               end
        (c.accents || {}).each_with_object({ base: base }) do |(key, accent), pal|
          pal[key] = accent == :dim ? "2;#{color}" : (dim ? "2;#{accent}" : accent.to_s)
        end
      end

      def weed_items(layout, frame, scene, items)
        layout.weeds.each_with_index do |x, k|
          items << [Layout::WEED_Z.fetch(k, 0.5), lambda {
            tall = [Sprites::WEED_HEIGHTS[k], layout.sand - 2].min
            tall.times do |t|
              sway = ((frame / 8) + t + k).even?
              put(x, layout.sand - 1 - t, sway ? ")" : "(", scene.("32"))
            end
          }]
        end
      end

      # `·tap·` marks go over everything, and never over each other: when two would overlap,
      # they take turns, a second at a time.
      def tap_marks(model, now)
        placed = []
        order = model.draw_order(now: now).reverse
        order.rotate(model.frame / Model::FPS % [order.size, 1].max).each do |c|
          x, y = model.tap_mark(c, now: now)
          next unless x

          x = x.round
          y = y.round
          next if placed.any? { |px, py| py == y && (px - x).abs < 6 }

          placed << [x, y]
          put(x, y, "·tap·", "2")
        end
      end

      def ship(layout, frame, scene)
        x = layout.ship_x or return
        rows = Sprites::SHIP.size
        top = layout.sand - rows + 1 # its keel sinks one row into the sand
        room = top - 2
        Sprites::SHIP.each_with_index do |(_line, role), i|
          next if room.negative? && i < -room # a short tank shows only the hull
          next if top + i < 1

          sgr = { pennant: "31", wood: "33", rigging: "2" }.fetch(role)
          put_pose(x, top + i, [Sprites::SHIP_CELLS[i]], { base: role == :rigging ? sgr : scene.(sgr) })
        end
        px, prow = Sprites::PORTHOLE
        return if top + prow < 1

        put(x + px, top + prow, "o", (frame / 20 % 7).zero? ? "1;33" : scene.("33")) # something lives inside
      end

      def sign(layout, population, night)
        spot = layout.sign or return
        x, top = spot
        wood = night ? "2;33" : "33"
        tube(layout.tube_x, top, "2") # the theme's own dim, like the rigging
        lines = Sprites.sign(population)
        lines.each_with_index do |line, i|
          put(x, top + i, line, wood, opaque: true)
        end
        word = Sprites::WORDMARK
        put(x + 1 + (Sprites::SIGN_INNER - word.size) / 2, top + 1, word, night ? "2;36" : "1;36")
        pop = lines[2][1, Sprites::SIGN_INNER].strip
        put(x + 1 + (Sprites::SIGN_INNER - pop.size) / 2, top + 2, pop, night ? "2;36" : "36") unless pop.empty?
      end

      # The air tube: two dashed lines from just under the surface into the sign's top.
      def tube(tx, top, sgr)
        (1...top).each { |y| put(tx, y, "¦¦", sgr) }
      end

      def rock(layout, scene)
        x = layout.rock_x or return
        Sprites::ROCK.each_index do |i|
          y = layout.sand - Sprites::ROCK.size + i
          put_pose(x, y, [Sprites::ROCK_CELLS[i]], { base: scene.("90") }) if y >= 1
        end
      end

      # A creature's pose: see-through cells are skipped, opaque blanks hide what's behind,
      # and an unknown key draws in the body colour.
      def put_pose(x, y, pose, palette)
        x = x.round
        y = y.round
        pose.each_with_index do |row, i|
          yy = y + i
          next unless yy.between?(0, @h - 1)

          row.each_with_index do |(ch, key), j|
            xx = x + j
            next if key.nil? || !xx.between?(0, @w - 1)

            @grid[yy][xx] = key == :blank ? Cell.new(" ", nil) : Cell.new(ch, palette.fetch(key) { palette[:base] })
          end
        end
      end

      # Blank characters are transparent, so sprites overlap without boxes; text is opaque.
      def put(x, y, str, sgr, opaque: false)
        y = y.round
        return unless y.between?(0, @h - 1)

        x = x.round
        str.each_char.with_index do |ch, i|
          xx = x + i
          @grid[y][xx] = Cell.new(ch, sgr) if (opaque || ch != " ") && xx.between?(0, @w - 1)
        end
      end

      def paint(row)
        line = +""
        sgr = nil
        row.each do |cell|
          if cell.sgr != sgr
            line << "\e[0m"
            line << "\e[#{cell.sgr}m" if cell.sgr
            sgr = cell.sgr
          end
          line << cell.ch
        end
        line << "\e[0m"
      end
    end
  end
end
