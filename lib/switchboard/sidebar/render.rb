# frozen_string_literal: true

module Switchboard
  class Sidebar
    # Rendering (#57): the model -> frame half of the sidebar — every paint
    # path (render/render_help), the row formatter and its fixed columns, the
    # glyph/dot state resolution, header/footer/console, and the ? overlay
    # lines. A concern module, not an object: a frame reads a dozen-plus ivars
    # of live view state, so the honest seam is one class in several files
    # (state ownership stays in Sidebar; see CLAUDE.md conventions).
    module Render
      # Agent-state icons. Idle (no agent) draws a blank slot, so the column only
      # lights up when something's there. Motion lives in the GLYPH (the spinner
      # cycles, the diamond blinks) — driven by @pulse on the PULSE repaint — so
      # each state needs only a single palette ANSI color that follows the
      # terminal's light/dark theme for free. No 256-color ramp, no bg detection.
      #
      # Two forms per animated state: a bare glyph (`glyph_for`, used on the
      # reverse-video selected row where color is stripped but shape survives) and
      # a pre-built colored string (`dot_for`, normal rows — built once, no
      # per-frame allocation). Thinking cycles a braille spinner; waiting blinks a
      # filled/hollow diamond; done is a steady dot.
      SPIN_FRAMES  = %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏].freeze              # thinking: bare spinner glyphs
      SPIN_COLORED = SPIN_FRAMES.map { |g| "\e[1;34m#{g}\e[0m" }.freeze # ...pre-built in blue
      WANTS_ON  = "\e[1;35m◆\e[0m"  # input needed: magenta diamond, lit
      WANTS_OFF = "\e[1;35m◇\e[0m"  # ...and hollow, the blink's off-beat
      DONE      = "\e[1;32m●\e[0m"  # green: replied, ready for you (not blocked)
      MONITORING = "\e[1;32m∞\e[0m" # a background monitor/loop runs continuously here. Shares DONE's green ON PURPOSE — the ∞ glyph (not a new color) distinguishes it from ●, so the palette stays tight. Steady, so it stays off the pulse cadence — dormancy preserved.
      OFFSTAGE = "\e[1;34m◷\e[0m" # the turn ended but work it started still runs (a background agent, shell or monitor): the spinner's exact blue says "work is happening", the steady clock says "not by the main agent". Steady (dormancy), picked by eye
      BUILDING = "\e[33m◌\e[0m"   # a dispatched workspace being built / set up: a hollow "not yet" slot. Steady (dormancy), yellow at normal weight so it reads on light themes too (DR4/DR10)
      FAILED   = "\e[1;31m✘\e[0m" # a dispatch whose build/setup/launch failed: the heavy ✘ keeps its shape in reverse video (DR5)
      LINK_GLYPH    = "⇅"        # a live /remote-control link: this workspace is reachable from your phone (picked by eye)
      LINK_LIVE_FG  = "\e[32m"    # ...green while live: the resting dots' green, normal weight (default fg read too close to the grey)
      LINK_LIVE_LABEL = "phone link on" # the legend entry the p hint attaches to
      LINK_STALE_FG = "\e[90m"    # ...and grey when idle past remote_link_stale_after (bold read identical; the theme-relative dim branch rows use)
      WS_PREFIX_COLS = 4          # a ws row's "<pointer> <dot> " before its name: fit_plain and colored must agree on it
      PROJ_PREFIX_COLS = 2        # ...and a project header's "▸ " / "▾ "
      NOTE_FG  = "\e[2m"          # the dim task label / failure reason in the right region (DR3/DR8)
      UPDATE_FG = "\e[33m"        # the update line's message: BUILDING's yellow at normal weight, so it reads on light themes (#47)
      UPDATE_HINT = " · switchboard upgrade" # the update line's dim tail, the first thing a narrow pane drops
      NAME_UNSAFE = /[\p{Cc}\p{Cf}]/ # dropped from a drawn name: controls and bidi/zero-width, not accents
      NOTE_INVISIBLE = /[\p{Cc}\p{Cf}\p{Mn}\p{Me}]/ # dropped from a task label: controls, bidi/zero-width, combining
      NOTE_ZERO = /[\p{Mn}\p{Me}]/ # combining marks draw on the char before them: no column of their own
      NOTE_WIDE = /[\p{Emoji_Presentation}ᄀ-ᅟ⺀-꓏가-힣豈-﫿︰-﹏＀-｠￠-￦\u{1F300}-\u{1FAFF}\u{20000}-\u{3FFFD}]/ # two columns wide
      BLINK_PERIOD = 4             # @pulse ticks per blink half-cycle (~0.5s at PULSE)

      # Completion twinkle — the visual twin of the sound: a brief ✦/✧ shimmer when a
      # hooked agent's turn lands (:done), settling to the steady DONE dot. Bright
      # green so it reads a touch louder than DONE for the moment it lasts. Two forms,
      # like the spinner: a bare glyph for the reverse-video selected row (shape
      # survives, color is stripped) and a pre-built colored string for normal rows.
      SPARKLE_GLYPHS  = %w[✦ ✧].freeze
      SPARKLE_COLORED = SPARKLE_GLYPHS.map { |g| "\e[1;92m#{g}\e[0m" }.freeze

      # The "you are here" pointer: marks the session's current workspace with SHAPE,
      # not just the cyan name, so it reads without relying on color. One column,
      # dropped into the otherwise-blank ws gutter, so the 4-col prefix — and name
      # alignment, and the badge math off it — is unchanged; blank on every other row.
      CURRENT_MARK = "»"

      BRANCH_FG = "\e[90m"         # branch rows: bright-black, a theme-relative dim (#23)
      SEARCH_MATCH = "\e[30;43m"   # a / search match: black on yellow, vim's usual look, and apart from the bold-yellow text of an unviewed row
      TAB_HINT_MIN_COLS = 35       # below this, the search footer's tab hint would crowd out the query

      MIN_NAME_COLS = 3            # below this many cols left for the name, drop the diff
                                   # badge so a row never overruns the pane (issue #79)

      # Key-hint legend, built by `footer` (below) and kept within the pin width.
      # Reload isn't shown — it's automatic; Ctrl-L triggers it internally (the
      # session-switch hook poke). The first line is the session label: in the home
      # session it's the "you are at the base" title (HOME_TITLE), otherwise the
      # navigation keys, which differ by row kind (a project opens/collapses).
      HOME_TITLE = "switchboard · home"
      # The home sidebar's brand header (crafted, home-only — see `header`). The
      # wordmark gives the name presence beyond the footer; the ◖═◗ motif reads as a
      # patch cable plugged between two jacks — the telephone switchboard the tool is
      # named for. Bold cyan is switchboard's signature accent (the "you are here" hue).
      BRAND    = "\e[1;36m"
      WORDMARK = "◖═◗ Switchboard"

      NAV_PROJ   = "↑↓ move · ↵ open/collapse"
      NAV_WS     = "↑↓ move · ↵ open"
      # No NAV_BR: a branch row's ↵ opens its workspace's session — the SAME session
      # as the ws row (one session per worktree, keyed on path not branch), never a
      # branch checkout (swapping branches under a working agent is a footgun). So it
      # shares NAV_WS's honest "open"; a "switch" label would imply a checkout it
      # never does — and shouldn't.

      # The `?` overlay's key map is built at render time from the resolved bindings
      # (Keymap.help_rows, issue #108) so the shown keys can never drift from what
      # dispatch honors — [key, description] rows, a blank key marking a section
      # heading. Top-loaded with navigation, so page 1 of a paged overlay is the part
      # you need most. The tmux-layer keys that operate the sidebar (prefix-toggle/home) are
      # appended from config (tmux_help_rows), resolved, not static.
      HELP_KEY_COLS = 6 # key column width; longer combos (move/prefix rows) overflow it

      # What the row glyphs mean (DR9) — nothing else teaches them. The first section
      # under the help wordmark, so it's on page 1.
      LEGEND_HEADING = "icons"
      # Labels fit the 40-col default beside the key column (32 cols; the live link's
      # carries the ` · p shows a QR` hint too).
      LEGEND = [[SPIN_COLORED.first, "⠋", "agent is working"], [WANTS_ON, "◆", "agent needs your input"],
                [DONE, "●", "agent is done"], [MONITORING, "∞", "agent running a monitor/loop"],
                [OFFSTAGE, "◷", "waiting on background work"], [BUILDING, "◌", "workspace being set up"],
                [FAILED, "✘", "workspace setup failed"], ["#{LINK_LIVE_FG}#{LINK_GLYPH}\e[0m", "⇅", LINK_LIVE_LABEL],
                ["#{LINK_STALE_FG}#{LINK_GLYPH}\e[0m", "⇅", "phone link, idle a while"]].freeze

      # Sync output (DECSET 2026): the terminal holds what arrives between these and shows it
      # at once. Without it tmux forwards a repaint in pieces, and over SSH the gaps show as
      # rows blinking out and back. Terminals and tmuxes that don't know the mode ignore it.
      SYNC_BEGIN = "\e[?2026h"
      SYNC_END   = "\e[?2026l"
      CSI = /\e\[[0-9;?]*[ -\/]*[@-~]/ # a control sequence: no width on screen
      FULL_EVERY = 60 # seconds between whole repaints, which heal anything drawn behind the painted frame's back

      private

      def winsize
        $stdout.winsize
      rescue StandardError
        [40, 40]
      end

      # The only three ways the sidebar writes to its pane (test/sidebar_writer_guard_test.rb
      # holds this). Glyphs go out as one sync-output batch, flushed, so a frame is on the
      # pty before we count it drawn; a write that fails part-way closes the batch it may have
      # opened before re-raising, so the pane can't stay held.
      #
      # The tree frame is diffed: `frame` maps every screen row to what it should show
      # (written or blanked), and only rows that differ from the last painted frame go out;
      # none differing writes nothing at all. A whole frame goes out when nothing is painted
      # yet (start, or a reset: anything else drew on the pane), the size changed, a resize
      # flagged the grid stale, or FULL_EVERY passed. @painted is cleared before the write
      # and set only once it lands, so a write that fails part-way leaves the next frame whole.
      def paint_frame(frame, size)
        stale = @paint_stale
        @paint_stale = false # read and cleared first: a resize landing mid-render flags the next frame
        full = stale || @painted.nil? || @painted[:size] != size || elapsed?(@last_full_paint, FULL_EVERY)
        rows = full ? frame : frame.reject { |row, seg| @painted[:frame][row] == seg }
        return if rows.empty?

        @painted = nil
        paint_glyphs(rows.sort.map(&:last).join)
        @painted = { size: size, frame: frame }
        @last_full_paint = monotonic if full
      end

      # Anything drawn outside the tree frame: overlays, prompts, menus, the error line.
      # `tail_modes` (a caret move, showing the cursor) lands after the last glyph and
      # before SYNC_END, so the caret shows where the batch leaves it. It draws over the
      # tree, so the next tree frame goes out whole.
      def paint_untracked(glyphs, tail_modes = "")
        @painted = nil
        @last_full_paint = monotonic
        paint_glyphs("#{glyphs}#{tail_modes}")
      end

      # Terminal modes only (cursor, focus, paste, mouse): no glyphs, so no batch.
      def write_modes(seq)
        $stdout.write(seq)
        $stdout.flush
      end

      def paint_glyphs(body)
        $stdout.write("#{SYNC_BEGIN}#{body}#{SYNC_END}")
        $stdout.flush
      rescue StandardError
        begin
          $stdout.write(SYNC_END)
        rescue StandardError
          nil # the pane is gone; the original error says so
        end
        raise
      end

      # One row at `row`, written over what's there and then erased to the end of the line,
      # so no row is ever blank between an erase and its text (a client without sync output
      # would show that gap). A row exactly `cols` wide skips the erase: after its last cell
      # the cursor waits to wrap, and an erase there would clear that cell.
      def paint_row(row, text, cols)
        full = columns(text.gsub(CSI, "")) >= cols
        "\e[#{row};1H#{text}\e[0m#{full ? '' : "\e[K"}"
      end

      # A tree-frame row, clipped to the pane: the diff assumes each row writes only its own
      # cells, and one a column too wide wraps onto the next row, which a diffed frame skips.
      def frame_row(row, text, cols) = paint_row(row, clip_columns(text, cols), cols)

      # `text` cut to `width` columns with its escapes kept (they take no cells).
      def clip_columns(text, width)
        return text if columns(text.gsub(CSI, "")) <= width
        return "" if width <= 0

        out = +""
        used = 0
        text.scrub.scan(Regexp.union(CSI, /./m)) do |tok|
          next out << tok if tok.start_with?("\e")

          w = columns(tok)
          break if used + w > width - 1

          out << tok
          used += w
        end
        "#{out}…"
      end

      # Blank the rows between the content and the footer one at a time: a `\e[0J` would
      # erase the footer too, and on a client without sync output it shows blank until
      # the footer is written again.
      def clear_rows(from, to)
        (from..to).map { |r| clear_row(r) }.join
      end

      def clear_row(row) = "\e[#{row};1H\e[K"

      # A SINGLE line: the context-sensitive nav verb + the `? help` gateway. The
      # action keys (a/n/o/O/r/d/e/R/H/q) used to be crammed into two more lines ONLY
      # because the footer was the sole place to teach them; the #62 overlay is now the
      # complete reference, so the footer sheds the tail and gives those two rows back
      # to the tree. `? help` is the always-on pointer to everything dropped — a help
      # you must already know `?` to find would be circular. One line for every row
      # kind, so the tree never reflows as the cursor moves (the nav verb swaps:
      # open/collapse/switch; the home session shows its title instead). The empty tree
      # (fresh install) shows the first-project invite in place of nav. A half-typed
      # count (the 3 of 3j) takes the nav verb's place until it's used, unless
      # count_indicator: false.
      def footer
        return [search_footer] if @search.active?
        # empty tree: invite the first project (the add key resolved live, #108)
        return ["#{key_hint(:add_project)} add a project · #{help_hint}"] unless current

        # ws AND br both open the worktree session, so they read alike (NAV_WS).
        nav = current.kind == "proj" ? NAV_PROJ : NAV_WS
        lead = @home ? HOME_TITLE : nav
        lead = "resuming #{@restore_progress[0] + 1} of #{@restore_progress[1]}" if @restore_progress # a restore after a restart
        lead = "#{@count}…" if @count && @config.count_indicator? # a pending 3j, like vim's showcmd
        ["#{lead} · #{help_hint}"]
      end

      # The persistent "? help" gateway, the ? resolved from the live bindings so a
      # remapped help key shows correctly (issue #108).
      def help_hint
        "#{key_hint(:help)} help"
      end

      # An action's resolved key for a footer hint, falling back to its default when
      # the binding was collision-dropped (doctor reports the clash) so the hint
      # never shows a blank. This DELIBERATELY diverges from the `?` overlay, which
      # shows a `—` for a dropped binding (Keymap.help_rows): the one-line footer
      # prefers a non-blank best-effort key, while the overlay + doctor are the
      # authoritative surfaces for the rare misconfigured-collision case.
      def key_hint(action)
        @bindings[action] || Keymap::DEFAULTS[action]
      end

      # The search's one line, so starting a search never moves the tree. A narrow pane shortens
      # the query and keeps the count. It has no ? help: the query is what this line is for,
      # and the overlay is one key away.
      def search_footer
        tail = search_footer_tail
        "/#{trunc(@search.query, [winsize.last - tail.length - 1, 1].max)}#{tail}"
      end

      def search_footer_tail
        return " · esc" if @search.query.empty?
        return @search.typing? ? " · no matches" : " · no matches · esc" if @search_hits.empty?

        at = @search_hits.index(@cursor)
        count = " [#{at ? at + 1 : '-'}/#{@search_hits.size}]"
        return "#{count} · #{typing_enter_hint}" if @search.typing?
        return "#{count} · #{@count}…" if @count && @config.count_indicator?
        return "#{count} · ↵ open · esc" if sole_workspace_match? && !dispatch_pending?(current)

        "#{count} · n/N · esc"
      end

      # ↵ open only when ↵ really will. A narrow pane drops the Tab hint so the query stays readable.
      def typing_enter_hint
        return "↵ · esc" unless one_press_open? && !dispatch_pending?(current)

        winsize.last < TAB_HINT_MIN_COLS ? "↵ open" : "↵ open · tab stay"
      end

      # The brand header above the tree. EVERY session leads with the wordmark, so the
      # name has presence beyond the footer in any pane — a minimal one-liner on a
      # focused worktree session. The HOME sidebar (switchboard's anchor, where the
      # tree is short and base-camp framing fits) additionally seats a time-of-day
      # greeting, a one-line console of what the board is handling, and a rule — and
      # the `H` toggle (@full_header, shared on disk) extends that same full header to
      # every other session. Each line carries its own ANSI and is fit to `cols`; only
      # the wordmark wears the accent. A newer release (#47) adds one line right under
      # the wordmark, on every session, while it's pending.
      def header(cols)
        top = ["#{BRAND}#{trunc(WORDMARK, cols)}\e[0m", *update_line(cols)]
        return top unless @home || @full_header

        [
          *top,
          "\e[2m#{trunc(greeting, cols)}\e[0m",
          "\e[2m#{trunc(console(cols), cols)}\e[0m",
          "\e[2m#{'─' * cols}\e[0m"
        ]
      end

      # `↑ 0.57.0 available · switchboard upgrade` (exactly 40 cols), or [] when there's
      # nothing newer. Fit on the plain text: a narrow pane drops the dim command half
      # first, then cuts the message, so an escape is never split.
      def update_line(cols)
        return [] unless @update.cue

        message = "↑ #{@update.cue} available"
        return ["#{UPDATE_FG}#{trunc(message, cols)}\e[0m"] if message.length + UPDATE_HINT.length > cols

        ["#{UPDATE_FG}#{message}\e[0m#{NOTE_FG}#{UPDATE_HINT}\e[0m"]
      end

      # First name for the home greeting, from git's global identity (falling back to
      # $USER), downcased to match the sidebar's lowercase voice. nil when we can't
      # tell — the greeting then drops the name. Called once, lazily, from greeting
      # (memoized there); degrades to nil on any failure, like every other shell-out here.
      def operator_name
        name = `git config user.name 2>/dev/null`.strip
        name = ENV["USER"].to_s if name.empty?
        first = name.split.first
        first = shown(first).downcase if first
        first && !first.empty? ? first : nil
      rescue StandardError
        nil
      end

      # Time-of-day greeting for the home header, by name when we know the operator.
      # The name is resolved once here (lazy + memoized; nil is a valid result, so the
      # uncomputed sentinel is `false`) — only a home pane that renders a greeting ever
      # shells out. The time part is recomputed each paint (cheap), tracking the clock.
      def greeting
        @operator = operator_name if @operator == false
        part = case Time.now.hour
               when 0...12  then "morning"
               when 12...18 then "afternoon"
               else              "evening"
               end
        @operator ? "good #{part}, #{@operator}" : "good #{part}"
      end

      # One-line operator console for the home header: how many workspaces the board
      # is patching, how many agents are working right now, how many PRs are open.
      # Counts the whole tree (@nodes) so a collapsed project still tallies; the
      # active/PR clauses drop when zero to keep the line calm. Terse to fit the pane.
      # Remote links add two: idle links (likely forgotten — the one that matters) and
      # the total linked. Given `cols`, whole clauses drop before the line would be cut,
      # least important first (linked, PRs, active); the count and idle links stay.
      def console(cols = nil)
        trees  = @nodes.count { |n| n.kind == "ws" }
        active = @agents.values.count(:thinking)
        prs    = @nodes.count { |n| View.pr_open?(n.pr) }
        links  = @links.values.flatten
        idle   = links.count(&:stale)
        parts  = { trees: "#{trees} #{trees == 1 ? 'worktree' : 'worktrees'}" }
        parts[:idle]   = "#{idle} idle #{idle == 1 ? 'link' : 'links'}" if idle.positive?
        parts[:active] = "#{active} active"                       if active.positive?
        parts[:prs]    = "#{prs} #{prs == 1 ? 'PR' : 'PRs'} open" if prs.positive?
        parts[:linked] = "#{links.size} linked"                   if links.any?
        %i[linked prs active].each do |k|
          break if cols.nil? || parts.values.join(" · ").length <= cols

          parts.delete(k)
        end
        parts.values.join(" · ")
      end

      def render
        return render_help if @help # the ? overlay replaces the tree (issue #62)
        return render_link_view if @link_view

        rows, cols = winsize
        head = header(cols)
        foot = footer
        head = [] if rows - foot.size - head.size < 1 # too short to seat both — tree first
        top = head.size
        height = rows - foot.size - top
        scroll(height)

        visible = @rows[@offset, height].to_a
        @visible_rows = visible # the on-screen slice — pulsing? animates only for these
        @painted_top = top      # rows sit on lines top+1.. (a click's hit test)
        @painted_bar = (row_key(current) if @focused && current) # a click here opens it
        adds_w, dels_w, pr_w = column_widths(@rows) # fixed columns, measured once (#118)
        frame = {}
        head.each_with_index do |text, i|
          frame[i + 1] = frame_row(i + 1, text, cols) # header lines carry (and reset) their own ANSI
        end
        visible.each_with_index do |node, i|
          active = @offset + i == @cursor
          frame[top + i + 1] = frame_row(top + i + 1, line(node, active, cols, adds_w: adds_w, dels_w: dels_w, pr_w: pr_w), cols)
        end
        # Blank rows left over from a previous, longer state (e.g. after a collapse),
        # then draw the footer hints on the bottom rows.
        foot_top = rows - foot.size + 1
        (top + visible.size + 1...foot_top).each { |r| frame[r] = clear_row(r) }
        foot.each_with_index do |text, i|
          frame[foot_top + i] = frame_row(foot_top + i, "\e[2m#{trunc(text, cols)}", cols)
        end
        paint_frame(frame, [rows, cols])
      end

      # The ? help overlay (issue #62). Paints one page of the key map the same way as
      # render (every row written in place or blanked, one sync-output batch, no full
      # \e[2J, so the per-tick repaint while it's open doesn't flicker), with a dim hint pinned to
      # the bottom row. The page index is clamped here because the pane can shrink
      # while help is open, leaving fewer pages than the one we were on. Painting more
      # than one page makes the paging keys sticky (help_key): a resize between this
      # paint and the next key can't turn the → you aimed at "2/2" into a dismiss.
      def render_help
        rows, cols = winsize
        pages = help_pages(rows, cols)
        @help_paged ||= pages.size > 1
        @help_page = @help_page.clamp(0, pages.size - 1)
        lines = pages[@help_page]
        out = +""
        lines.each_with_index do |text, i|
          out << paint_row(i + 1, text, cols) # each line carries (and resets) its own ANSI
        end
        out << clear_rows(lines.size + 1, rows - 1) # below the last line (incl. any old footer)
        out << paint_row(rows, "\e[2m#{trunc(help_page_hint(@help_page, pages.size, @help_paged), cols)}", cols)
        paint_untracked(out)
      end

      # The overlay split into pages of rows-1 lines (the hint keeps the bottom row),
      # so nothing is ever cut off a short pane. Whole sections go on a page; a
      # section moves to the next page rather than split, unless it alone is taller
      # than a page. A separator landing at a page top is dropped. A pane too short
      # for any body line gets one empty page (hint only) — a 0-line page would never
      # fill. Pure given winsize + @config, so it's unit-testable without raw I/O.
      def help_pages(rows, cols)
        return [[]] if rows < 2

        height = rows - 1
        pages = [[]]
        help_sections(cols).each do |section|
          pages << [] if pages.last.any? && pages.last.size + section.size > height
          section = section.drop(1) if pages.last.empty? && section.first == ""
          section.each do |text|
            pages << [] if pages.last.size == height
            pages.last << text
          end
        end
        pages
      end

      # One page: the original "any key to close". Several: where you are and which
      # way the rest is (the last page points back). "Other" keys, because →/Space/←
      # only page — at an end they stay put rather than close. A paged overlay the
      # pane grew to fit on one page keeps its paging keys, so it says "other" too.
      def help_page_hint(page, count, paged = false)
        return "any key to close" if count < 2 && !paged
        return "1/1 · other keys close" if count < 2

        "#{page + 1}/#{count} · #{page < count - 1 ? '→ more' : '← back'} · other keys close"
      end

      # The whole overlay as one flat list of lines (the pages, before splitting) —
      # the view the tests check content and width against; rendering goes through
      # help_pages.
      def help_lines(cols)
        help_sections(cols).flatten
      end

      # The p overlay (layout picked by eye, design review D2): the tree's own header, which
      # workspace, the code, the URL as a readable backup, and the way out on the bottom
      # row. No session name: Claude's default is the workspace's first name, stale once
      # it's renamed. Painted like render_help (cursor-addressed, no full clear).
      # The overlay draws text from Claude's undocumented session file and git, and this runs
      # in the unrescued run loop: input nobody foresaw closes the QR and repaints the tree
      # rather than killing the pane. Only building the frame is rescued; a write error to a
      # dead pane still propagates as before.
      def render_link_view
        frame = link_view_frame
        return paint_untracked(frame) if frame

        @link_view = nil # close BEFORE repainting, or render would route straight back here
        # Say why, non-blocking, but only on screen: a hidden pane's warm repaint can land
        # here too, and an untargeted display-message would flash in whatever session you're in.
        Tmux.notify("switchboard: couldn't draw this link's QR (#{@link_view_error})") if @visible
        render
      end

      # The overlay's whole frame as one string, or nil when building it raised.
      def link_view_frame
        rows, cols = winsize
        lines, hint = link_view_lines(rows, cols)
        lines = lines.first([rows - 1, 0].max) # a fallback's wrapped URL can outgrow a short pane
        out = +""
        lines.each_with_index { |text, i| out << paint_row(i + 1, text, cols) }
        out << clear_rows(lines.size + 1, rows - 1)
        out << paint_row(rows, "#{NOTE_FG}#{trunc(hint, cols)}", cols)
      rescue StandardError => e
        @link_view_error = e.class
        nil
      end

      QR_MIN_QUIET = 2 # the margin a code needs before it's drawn at all
      QR_MAX_QUIET = 4 # the spec's full quiet zone, used when the pane has room
      QR_DARK  = 0     # the theme's own black and bright white (design review D3), so
      QR_LIGHT = 15    # the code matches the theme; dark stays darker in any sane palette

      # [body lines, bottom hint] for a rows×cols pane. Reads @link_view/@links/@nodes and
      # only writes the matrix memo, so layout and fallbacks are testable without raw I/O.
      # The tree's own header leads, but the code and the URL come first: when the full
      # header (home, or H) would cost either, the overlay keeps only the wordmark.
      def link_view_lines(rows, cols)
        full = header(cols)
        return link_view_body(rows, cols, full).first(2) if full.size == 1

        [full, full.first(1)].map { |top| link_view_body(rows, cols, top) }
                             .each_with_index.max_by { |r, i| [*link_view_score(r, rows), -i] }.first.first(2)
      end

      # [shows the code, fits the pane]: a code beats a fallback; either beats a cut URL.
      def link_view_score((body, _, drawn), rows)
        [drawn ? 1 : 0, body.size <= rows - 1 ? 1 : 0]
      end

      def link_view_body(rows, cols, top)
        link = view_link
        return [[], "any key closes"] unless link

        links = view_links
        head = top + [link_view_header(links, link, cols), ""]
        url = link.url.scan(/.{1,#{[cols, 1].max}}/).map { |l| "#{NOTE_FG}#{l}\e[0m" }
        keys = links.size > 1 ? "tab next · any key closes" : "any key closes"
        matrix = (@link_view[:qr][link.url] ||= QR.matrix(link.url))
        return link_view_fallback(head, url, "no QR for this link", keys, cols) unless matrix

        n = matrix.size
        return link_view_fallback(head, url, "too narrow for the QR", "→ widen · #{keys}", cols) if cols < n + (2 * QR_MIN_QUIET)

        room = rows - head.size - 1 - url.size - 1 # a blank under the code, the hint row
        vert = [QR_MAX_QUIET, QR_MIN_QUIET].find { |q| (n + (2 * q) + 1) / 2 <= room }
        return link_view_fallback(head, url, "pane too short for the QR", "pane too short · #{keys}", cols) unless vert

        side = ((cols - n) / 2).clamp(QR_MIN_QUIET, QR_MAX_QUIET) # as wide as fits, up to 4 (eng D5)
        indent = " " * ((cols - n - (2 * side)) / 2) # centered in a wider pane (design review D5)
        [head + qr_rows(matrix, side, vert).map { |row| indent + row } + [""] + url, keys, true]
      end

      def link_view_fallback(head, url, why, hint, cols)
        [head + ["#{NOTE_FG}#{trunc(why, cols)}\e[0m", ""] + url, hint]
      end

      # `<project>/<leaf>` in the brand color, with `1/2` flush right when there are several.
      def link_view_header(links, link, cols)
        node = @nodes.find { |n| n.kind == "ws" && n.path == @link_view[:path] }
        name = node ? "#{node.project}/#{node.name}" : File.basename(@link_view[:path].to_s)
        name = shown(name)
        count = links.size > 1 ? "#{links.index(link) + 1}/#{links.size}" : ""
        room = count.empty? ? cols : cols - count.size - 1
        fit = fit_columns(name, [room, 1].max)
        pad = " " * [cols - columns(fit) - count.size, 0].max
        "#{BRAND}#{fit}\e[0m#{pad}#{NOTE_FG}#{count}\e[0m"
      end

      # Two modules per text row: `▀` paints the top module in the foreground color and
      # the bottom one in the background. Colors change only where the run changes.
      def qr_rows(matrix, side, vert)
        width = matrix.size + (2 * side)
        light = Array.new(width, false)
        grid = Array.new(vert) { light } +
               matrix.map { |r| Array.new(side, false) + r + Array.new(side, false) } +
               Array.new(vert) { light }
        grid << light if grid.size.odd?
        grid.each_slice(2).map do |top, bottom|
          last = nil
          top.zip(bottom).map do |t, b|
            pair = [t ? QR_DARK : QR_LIGHT, b ? QR_DARK : QR_LIGHT]
            cell = pair == last ? "▀" : "\e[38;5;#{pair[0]};48;5;#{pair[1]}m▀"
            last = pair
            cell
          end.join << "\e[0m"
        end
      end

      # Format the key map (Keymap.help_rows, built from the live @bindings so the
      # shown keys never drift — issue #108) plus the resolved tmux rows into
      # sections: the head (wordmark), the icon legend, then one per heading row — a blank
      # separator, the bold heading, and each key row as `key.ljust(HELP_KEY_COLS)
      # desc`. Grouped from the rows themselves (a blank key starts a section), so
      # paging never has to re-split drawn text. trunc runs on the PLAIN string BEFORE
      # the ANSI is wrapped on, so truncation can never cut an escape (line()).
      def help_sections(cols)
        sections = [["#{BRAND}#{trunc(WORDMARK, cols)}\e[0m"], ["", "#{BRAND}#{trunc(LEGEND_HEADING, cols)}\e[0m", *legend_lines(cols)]]
        (help_key_rows + tmux_help_rows).each do |key, desc|
          if key.empty?
            sections << ["", "#{BRAND}#{trunc(desc, cols)}\e[0m"] # blank separator, then the heading
          else
            sections.last << trunc("#{key.ljust(HELP_KEY_COLS)}  #{desc}", cols)
          end
        end
        sections
      end

      # The in-pane keys, plus a click row right after ↵'s while clicks are live (appended, it
      # would land under the last heading).
      def help_key_rows
        rows = Keymap.help_rows(@bindings)
        return rows unless @mouse

        at = rows.index { |key, _| key == "↵" }
        at ? rows.dup.insert(at + 1, ["click", "select; again = ↵"]) : rows
      end

      # Help's glyph legend: one row per glyph, laid out like the key rows (glyph in the
      # key column, in its row color), under its own heading.
      def legend_lines(cols)
        qr_key = @bindings && @bindings[:phone_link]
        width = [cols - HELP_KEY_COLS - 2, 1].max
        LEGEND.map do |colored, glyph, label|
          label = "#{label} · #{qr_key} shows a QR" if label == LINK_LIVE_LABEL && qr_key # the live key, or no hint
          "#{colored}#{" " * (HELP_KEY_COLS - glyph.length)}  #{trunc(label, width)}"
        end
      end

      # The tmux-layer keys that operate the sidebar itself, resolved at render time
      # (the prefix is needed first, unlike the in-pane keys — the heading says so).
      # `show / hide` answers "how do I hide this whole thing?" (no in-sidebar key does
      # — q quits everything); `move between panes` surfaces the user's OWN select-pane
      # keys (Tmux.pane_switch_keys, memoized), the implicit step switchboard never
      # binds. toggle defaults to "s"; home + pane-switch rows drop when unbound/undetected.
      def tmux_help_rows
        toggle = @config.tmux_key("toggle")
        home   = @config.tmux_key("home")
        switch = (@pane_switch_keys ||= Tmux.pane_switch_keys)
        rows = [["", "tmux (operate the sidebar)"]]
        rows << ["prefix #{toggle}", "show / hide the sidebar"] if toggle
        rows << ["prefix #{switch.join(' ')}", "move between panes"] if switch.any?
        rows << ["prefix #{home}", "jump to the home session"] if home
        rows
      end

      def scroll(height)
        @offset = @cursor if @cursor < @offset
        @offset = @cursor - height + 1 if @cursor >= @offset + height
        @offset = 0 if @offset.negative?
      end

      # The three right-hand columns are a property of the whole visible row set,
      # not a single row (#118), so they're measured once here and threaded into
      # every line — letting the +adds, −dels, and #n numbers each stack into a
      # straight column. Measured over the full @rows (collapse-aware), NOT
      # the on-screen slice, so the columns stay put while you scroll instead of
      # reflowing each keypress; folding a noisy project naturally tightens them.
      # Projects carry no cells and so don't size the columns. Returns the adds /
      # dels sub-column widths and the PR column width.
      def column_widths(rows)
        adds_w = dels_w = pr_w = 0
        rows.each do |node|
          next if node.kind == "proj"

          pr_w = [pr_w, View.pr_identifier(node.pr).length].max
          adds, dels = View.diff_parts(diff_visible?(node) ? diff_for(node) : nil)
          adds_w = [adds_w, adds.to_s.length].max
          dels_w = [dels_w, dels.to_s.length].max
        end
        [adds_w, dels_w, pr_w]
      end

      # The plain width the right region reserves: the diff column (the two sub-
      # columns plus their separator, when both seat) then the PR column, with a
      # 2-col gap between them only when both are present.
      def region_width(diff_w, pr_w)
        w = diff_w + pr_w
        w += 2 if diff_w.positive? && pr_w.positive?
        w
      end

      def line(node, active, cols, adds_w: nil, dels_w: nil, pr_w: nil)
        # The flush-right region is the diff count then the PR identifier ("+22 −333
        # #12"), each right-justified into a fixed column so they stack down the
        # tree (#118). Reserve its plain width (plus a gap) so the name truncates to
        # fit rather than overrunning.
        id = node.kind == "proj" ? "" : View.pr_identifier(node.pr)
        counts = diff_visible?(node) ? diff_for(node) : nil
        adds, dels = View.diff_parts(counts) # plain "+22" / "−333", nil where zero
        note = row_note(node)
        return note_line(node, active, cols, note) if note && id.empty? && adds.nil? && dels.nil?

        # Column widths are threaded from render; single-row callers (and tests)
        # fall back to this row's own widths — a one-row column equals the row, so
        # the output is unchanged. Projects carry neither, so they get the full width.
        adds_w ||= adds.to_s.length
        dels_w ||= dels.to_s.length
        pr_w   ||= id.length
        adds_w = dels_w = pr_w = 0 if node.kind == "proj"
        diff_w = adds_w + dels_w + (adds_w.positive? && dels_w.positive? ? 1 : 0)

        # Too narrow to seat name + diff + badge? Drop the whole diff column first —
        # uniformly across rows, since cols/widths are shared, so the columns never
        # split (the badge is the more essential signal). Reachable only on a hand-
        # narrowed pane with a huge diff AND a long PR number.
        region_w = region_width(diff_w, pr_w)
        if diff_w.positive? && cols - region_w - 1 < MIN_NAME_COLS
          adds_w = dels_w = diff_w = 0
          region_w = region_width(diff_w, pr_w)
        end
        left_cols = region_w.zero? ? cols : [cols - region_w - 1, 1].max
        text = fit_plain(node, left_cols)

        # The reverse-video cursor bar only when the sidebar is the focused pane;
        # off-focus the cursor row renders like any other, so the bright bar never
        # tugs at your eye while you're working in the pane beside it. The diff/badge
        # go plain here so they read under the inverted bar.
        if active && @focused
          right = right_region(counts, node.pr, adds_w, dels_w, pr_w, with_color: false)
          bar = region_w.zero? ? text : "#{ljust_columns(text, left_cols)} #{right}"
          return cursor_bar(ljust_columns(bar, cols), name_spans(node, text))
        end

        body = colored(node, text, current: node.kind == "ws" && node.path == @current_path)
        return body if region_w.zero?

        # `colored` preserves `text`'s visible width, so pad off the plain region
        # width (right_region pads each cell off its plain length, then wraps ANSI).
        right_colored = right_region(counts, node.pr, adds_w, dels_w, pr_w, with_color: true)
        pad = [cols - columns(text) - region_w, 1].max
        "#{body}#{' ' * pad}#{right_colored}"
      end

      # The dispatch label for a row with no diff/PR cells: the failure reason on a ✘,
      # else the task while the row is still building or still wears its placeholder
      # name (DR3) — the only meaningful label until the agent names the workspace.
      def row_note(node)
        rec = node.kind == "ws" && @creation_for[node.path] or return nil
        return Creation.row_reason(rec) if rec["state"] == "failed"

        task = rec["task"].to_s.gsub(/\s+/, " ").gsub(NOTE_INVISIBLE, "").strip
        return nil if task.empty?

        task if node.creation || Creation::PRE_READY.include?(rec["state"]) || Placeholder.generated?(node.name.to_s)
      end

      # A row whose right region is the note. The name keeps its full width; the note
      # takes what's left and drops entirely below a few columns (#79's order: the
      # extra label goes before the name does).
      def note_line(node, active, cols, note)
        text = fit_plain(node, cols)
        room = cols - columns(text) - 1
        return line_without_note(node, active, cols, text) if room < 4

        fitted = fit_columns(note, room)
        fitted = (" " * (room - columns(fitted))) + fitted
        if active && @focused
          body = "#{text} #{fitted}"
          return cursor_bar("#{body}#{' ' * [cols - columns(body), 0].max}", name_spans(node, text)) # padded in COLUMNS, like the note
        end

        body = colored(node, text, current: node.kind == "ws" && node.path == @current_path)
        "#{body} #{NOTE_FG}#{fitted}\e[0m"
      end

      # The task note, and ws/proj names, are measured in terminal COLUMNS, not
      # characters: a CJK char or an emoji takes two, and counting it as one would push
      # the row past the pane edge. Invisible characters (controls, bidi and
      # zero-width marks, combining marks) are dropped before it's drawn.
      def columns(str)
        str.to_s.scrub.each_char.sum { |c| c.match?(NOTE_WIDE) ? 2 : (c.match?(NOTE_ZERO) ? 0 : 1) }
      end

      # Scrubbed first: a worktree name from git may hold bytes that aren't UTF-8, and
      # the width regex raises on them.
      def fit_columns(str, width)
        str = str.to_s.scrub
        return "" if width <= 0
        return str if columns(str) <= width

        out = +""
        used = 0
        str.each_char do |c|
          w = columns(c)
          break if used + w > width - 1

          out << c
          used += w
        end
        "#{out}…"
      end

      # ljust in terminal columns: a wide name is fewer chars than columns, so a plain
      # ljust would over-pad it past the pane.
      def ljust_columns(str, width)
        "#{str}#{' ' * [width - columns(str), 0].max}"
      end

      def line_without_note(node, active, cols, text)
        return cursor_bar(ljust_columns(text, cols), name_spans(node, text)) if active && @focused

        colored(node, text, current: node.kind == "ws" && node.path == @current_path)
      end

      # The fixed-width right region: [+adds][ ][−dels]  [#pr], each (sub)cell
      # right-justified into its column so the numbers stack vertically (#118). An
      # absent cell renders as aligned blanks, not a gap that shifts its neighbor.
      # The plain cell text is re-derived from counts/pr here (not threaded) so the
      # call sites pass only the source + the cross-row widths. with_color: false
      # gives the plain form (width math / the reverse-video bar); true wraps ANSI —
      # width math stays on the plain strings either way.
      def right_region(counts, pr, adds_w, dels_w, pr_w, with_color:)
        id = View.pr_identifier(pr)
        cells = []
        cells << diff_cell(counts, adds_w, dels_w, with_color: with_color) if adds_w.positive? || dels_w.positive?
        cells << pad_cell(id, with_color ? View.pr_tag(pr) : id, pr_w) if pr_w.positive?
        cells.join("  ")
      end

      # The diff column: the adds sub-cell and dels sub-cell, each right-justified
      # into its sub-column (so +adds stack and −dels stack), joined by one space.
      def diff_cell(counts, adds_w, dels_w, with_color:)
        adds, dels = View.diff_parts(counts)
        styled_adds, styled_dels = with_color ? View.diff_tag_parts(counts) : [adds, dels]
        parts = []
        parts << pad_cell(adds, styled_adds, adds_w) if adds_w.positive?
        parts << pad_cell(dels, styled_dels, dels_w) if dels_w.positive?
        parts.join(" ")
      end

      # Right-justify one cell into its column: pad off the PLAIN string's width,
      # then emit the (possibly ANSI-wrapped) content — so color never throws the
      # width off. An empty cell becomes width spaces (the aligned blank).
      def pad_cell(text, styled, width)
        (" " * [width - text.to_s.length, 0].max) + styled.to_s
      end

      # Plain (no color) — used for the highlighted row and as the base text. The
      # ws prefix is always 4 cols ("  X ") so names line up whether or not a dot is
      # present; idle leaves the dot slot blank. The dot carries the live, uncolored
      # state glyph (`glyph_for`): under the reverse-video cursor bar color is
      # stripped but the spinner/diamond/dot SHAPE survives, so the selected row
      # still shows what its agent is doing.
      def plain(node)
        case node.kind
        when "proj" then proj_parts(node).join
        when "ws"   then ws_parts(node).join
        else             "     #{node.last ? '└' : '├'}#{node.active ? '●' : ' '}#{shown(node.branch)}"
        end
      end

      # The " ▸N" cue trailing a folded multi-branch workspace's name — N branch rows
      # tucked away by the global `z` fold (issue #107). "" for every other row (folded
      # is only set on a fold_ws clone). Plain here for width math; colored() wraps it
      # in the dim SGR, reserving this same width off the name budget so the two paths
      # stay the same visible width (the line()/right-region alignment depends on it).
      def fold_cue(node)
        node.folded ? " ▸#{node.folded}" : ""
      end

      # The dim " (N)" trailing a folded project's name: the N workspace rows its fold
      # hides (`folded` on the visible_tree clone). Nothing for an empty fold, nor for
      # an expanded header (no clone there).
      def proj_cue(node)
        node.folded.to_i.positive? ? " (#{node.folded})" : ""
      end

      # The steady glyph after a folded project's count: the strongest state among the
      # workspaces the fold hides, worked out every frame like a row's own dot, so it
      # comes and goes with them. ◆ (a row waits on you) > ✘ (an unseen failure) > ●
      # (an unviewed finish); working and resting rows add nothing. Bare here, colored
      # by FOLD_COLORED.
      FOLD_GLYPHS = { waiting: "◆", failed: "✘", attention: "●" }.freeze
      FOLD_COLORED = { waiting: WANTS_ON, failed: FAILED, attention: DONE }.freeze

      def fold_glyph_cue(node)
        state = fold_state(node)
        state ? " #{FOLD_GLYPHS[state]}" : ""
      end

      def fold_state(node)
        return nil unless node.folded.to_i.positive?

        best = nil
        @nodes.each do |n|
          next unless n.kind == "ws" && n.project == node.project && !@pending_delete.include?(n.path)

          state = render_state(n.path)
          return :waiting if state == :waiting

          bold = n.path != @current_path && @attention.include?(n.path) # rows never bold the current workspace
          if unseen_failure?(n.path) || (state == :failed && bold)
            best = :failed
          elsif best.nil? && bold
            best = :attention
          end
        end
        best
      end

      # The header cues fit_plain kept in `text`: the count and glyph, the glyph alone (a
      # narrow pane drops the count first: the glyph is the reason to unfold), or none.
      def proj_kept(node, text)
        glyph = fold_glyph_cue(node)
        full = kept_cues(text, proj_cue(node) + glyph)
        return full unless full.empty?

        glyph.empty? ? "" : kept_cues(text, glyph)
      end

      # " ⇅" on a workspace with a live /remote-control link (" ⇅2" for several), right
      # after the name and before any ▸N, folded or expanded. Workspace rows only: the
      # link belongs to the worktree, so a branch row never carries it.
      def link_cue(node)
        links = node.kind == "ws" && @links[node.path]
        return "" unless links && !links.empty?

        " #{LINK_GLYPH}#{links.size > 1 ? links.size : ''}"
      end

      # Any interactive link here idle past the threshold (a likely-forgotten door).
      def link_stale?(path)
        @links[path]&.any?(&:stale)
      end

      # A row's plain parts: [prefix, name, trailing cues]. ws: pointer + glyph, then the
      # link and fold cues; proj: the ▸/▾ fold mark, then the (N) count and fold glyph.
      def ws_parts(node, name = shown(node.name))
        ["#{pointer(node.path)} #{ws_glyph(node.path)} ", name, link_cue(node) + fold_cue(node)]
      end

      def proj_parts(node, name = shown(node.project))
        ["#{folded?(node.project) ? '▸' : '▾'} ", name, proj_cue(node) + fold_glyph_cue(node)]
      end

      # The one rule both draw paths (fit_plain, colored) and both cue-bearing row kinds
      # share, so plain and colored stay the same visible width (#118's columns depend
      # on it): the cues' width comes off the NAME budget, so a long name gives up name
      # columns, never its cues; only when not even one name column would remain do the
      # cues drop. Returns [name columns, cues kept]. Measured in terminal COLUMNS, so a
      # wide (CJK) name can't push the row past the pane.
      def cue_budget(width, prefix_cols, cues)
        budget = width - prefix_cols - columns(cues)
        budget < 1 ? [width - prefix_cols, ""] : [budget, cues]
      end

      # The cues fit_plain kept in `text`: colored reads the decision back off the text
      # rather than re-deriving it from text's width, which a name with no columns of its
      # own (only combining marks) would get wrong, dropping cues fit_plain kept.
      def kept_cues(text, cues)
        !cues.empty? && text.end_with?(cues) ? cues : ""
      end

      # The row's plain text fit to `width` columns. ws and proj rows go through
      # cue_budget (truncating the whole string from the right cut the cues first, so
      # they vanished under the cursor bar on a long name); branch rows stay a plain cut,
      # in columns like the rest, so a wide name can't run past the pane and wrap.
      def fit_plain(node, width)
        parts = case node.kind
                when "ws"   then ws_parts(node)
                when "proj" then proj_parts(node)
                end
        return fit_columns(plain(node), width) unless parts

        prefix, name, cues = parts
        name_cols, kept = cue_budget(width, columns(prefix), cues)
        if kept.empty? && node.kind == "proj" && !(glyph = fold_glyph_cue(node)).empty?
          name_cols, kept = cue_budget(width, columns(prefix), glyph) # the count goes first
        end
        return fit_columns(prefix + name, width) if name_cols < 1 || kept.empty?

        "#{prefix}#{fit_columns(name, name_cols)}#{kept}"
      end

      def styled_link(path, link)
        return "" if link.empty?

        "#{link_stale?(path) ? LINK_STALE_FG : LINK_LIVE_FG}#{link}\e[0m"
      end

      # The bare (uncolored) "you are here" gutter pointer for a workspace path —
      # CURRENT_MARK for the session's current workspace, a blank otherwise. Shared by
      # plain (so the marker survives under the reverse-video cursor bar, where color
      # is stripped but shape isn't); colored builds its own bold-cyan form.
      def pointer(path)
        path == @current_path ? CURRENT_MARK : " "
      end

      def colored(node, text, current: false)
        case node.kind
        when "proj"
          # The bold name, then the dim (N) and the fold glyph, each only if fit_plain kept it.
          kept = proj_kept(node, text)
          state = fold_state(node)
          glyph = state && kept.end_with?(" #{FOLD_GLYPHS[state]}") ? " #{FOLD_GLYPHS[state]}" : ""
          count = kept.delete_suffix(glyph)
          cue = (count.empty? ? "" : "\e[2m#{count}\e[0m") + (glyph.empty? ? "" : " #{FOLD_COLORED[state]}")
          "\e[1m#{mark_search(text.delete_suffix(kept), name_spans(node, text), "\e[1m")}\e[0m#{cue}"
        when "ws"
          dot = sparkling?(node.path) ? SPARKLE_COLORED[(@pulse / 2) % SPARKLE_COLORED.size] : dot_for(render_state(node.path))
          # The trailing cues (the " ⇅" link, then the " ▸N" fold) are appended ONLY when
          # fit_plain kept them in `text` (cue_budget's rule). At a very narrow pane there's
          # no room: both drop so colored's visible width matches `text` instead of
          # overrunning and staircasing the #118 diff/PR columns.
          link = link_cue(node)
          cue = fold_cue(node)
          link = cue = "" if kept_cues(text, link + cue).empty?
          name_cols = columns(text) - WS_PREFIX_COLS - columns(link + cue)
          name = fit_columns(shown(node.name), [name_cols, 1].max)
          ptr = " "
          name_fg = nil
          if current
            ptr  = "#{BRAND}#{CURRENT_MARK}\e[0m"  # "you are here" pointer — bold-cyan, switchboard's signature accent
            name_fg = "\e[36m"                     # ...and the name cyan, matching the prompt's directory color
          elsif @attention.include?(node.path) || unseen_failure?(node.path)
            name_fg = "\e[1;33m"                   # unviewed completion — bold yellow until you look (the current row is never marked)
          end
          name = mark_search(name, @search.spans(name), name_fg.to_s)
          name = "#{name_fg}#{name}\e[0m" if name_fg
          "#{ptr} #{dot} #{name}#{styled_link(node.path, link)}#{cue.empty? ? '' : "\e[2m#{cue}\e[0m"}" # cues last (link, then dim ▸N), widths already reserved
        else "#{BRANCH_FG}#{text}\e[0m"
        end
      end

      # The focused cursor row, its matches still marked. `plain` is already padded: marking
      # comes last, because `columns` would count the escapes as width.
      def cursor_bar(plain, spans)
        "\e[7m#{mark_search(plain, spans, "\e[7m")}\e[0m"
      end

      # The search's matches within a row's name in `text`, as character ranges over `text`.
      # The name is what's left between the row's prefix and the cues fit_plain kept, so a query
      # can't mark a glyph, a ▸3 or a note. A search doesn't read branch rows (search_text).
      def name_spans(node, text)
        return [] if node.kind == "br"

        parts = node.kind == "ws" ? ws_parts(node) : proj_parts(node)
        prefix = parts.first
        kept = node.kind == "proj" ? proj_kept(node, text) : kept_cues(text, parts.last)
        name = text[prefix.length...(text.length - kept.length)].to_s
        @search.spans(name).map { |at, length| [at + prefix.length, length] }
      end

      # `str` with each span in the match style, then back to the row's own `base` style.
      def mark_search(str, spans, base)
        return str if spans.empty?

        out = +""
        from = 0
        spans.each do |at, length|
          out << str[from...at] << "\e[0m#{SEARCH_MATCH}" << str[at, length] << "\e[0m#{base}"
          from = at + length
        end
        out << str[from..]
      end

      # A ✘ you haven't viewed yet. Attention bolds real rows; this covers the pre-worktree
      # failure, whose dir never existed for Attention to mark.
      def unseen_failure?(path)
        rec = @creation_for[path]
        rec && rec["state"] == "failed" && !rec["acked"]
      end

      # Bare state glyph for a workspace row, twinkling briefly right after the
      # agent's turn lands before it settles to the steady dot. Bare (uncolored) so
      # the shape survives under the reverse-video selected row, mirroring glyph_for.
      def ws_glyph(path)
        return SPARKLE_GLYPHS[(@pulse / 2) % SPARKLE_GLYPHS.size] if sparkling?(path)

        glyph_for(render_state(path))
      end

      # Bare state glyph (no color), the single source for both render paths. The
      # spinner cycles through SPIN_FRAMES on @pulse; the diamond blinks filled/
      # hollow every BLINK_PERIOD ticks; done is steady; idle is a blank slot.
      def glyph_for(state)
        case state
        when :thinking   then SPIN_FRAMES[@pulse % SPIN_FRAMES.size]
        when :waiting    then (@pulse / BLINK_PERIOD).even? ? "◆" : "◇"
        when :monitoring then "∞"
        when :offstage   then "◷"
        when :done       then "●"
        when :building   then "◌"
        when :failed     then "✘"
        else " "
        end
      end

      # Colored state glyph for a normal (non-selected) row. Mirrors glyph_for in
      # palette ANSI; thinking indexes the pre-built SPIN_COLORED so there's no
      # per-frame string allocation.
      def dot_for(state)
        case state
        when :thinking   then SPIN_COLORED[@pulse % SPIN_COLORED.size]
        when :waiting    then (@pulse / BLINK_PERIOD).even? ? WANTS_ON : WANTS_OFF
        when :monitoring then MONITORING
        when :offstage   then OFFSTAGE
        when :done       then DONE
        when :building   then BUILDING
        when :failed     then FAILED
        else " "
        end
      end

      # The state to DRAW for a ws row: the live agent state, except a monitored worktree
      # AT REST (done, or idle/nil after its hooks aged out) shows :monitoring instead — so
      # idle-between-ticks reads as "watching", not "finished". Active states win, so you
      # still see live work (thinking) and input requests (waiting). Sparkle is handled by
      # the callers, ahead of this. The single source both paint paths (glyph_for/dot_for)
      # resolve through, so precedence can't drift between plain and colored.
      #
      # A background dispatch outranks the agent: ✘ until you've seen it (or, when setup
      # never succeeded, until the workspace is deleted — Creation.unfinished?), ◌
      # while it's queued / building / running setup (DR6: one pending state). Once
      # you've seen a ✘, live work and input requests show over it — a tree you fixed by
      # hand keeps its ✘ at rest but never hides a ◆.
      #
      # Below ∞, a resting row whose session still runs work it started shows :offstage
      # (◷; settled_offstage decides which rows qualify — hooked ones only) — the declared monitor is the more specific cue, and
      # a monitor always reads as background work.
      def render_state(path)
        state = @agents[path]
        if (rec = @creation_for[path])
          return state if rec["acked"] && %i[thinking waiting].include?(state)
          return :failed if rec["state"] == "failed"
          return :building if Creation::PRE_READY.include?(rec["state"])
        end
        return state if %i[thinking waiting].include?(state)
        return :monitoring if @monitoring.include?(path)

        @offstage.include?(path) ? :offstage : state
      end

      # A git or folder name as drawn: UTF-8 whatever the locale, with no bytes that could
      # drive the terminal. Combining marks stay (a decomposed é is still é).
      def shown(str)
        str.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/[\t\n\v\f\r]+/, " ").gsub(NAME_UNSAFE, "")
      end

      def trunc(str, width)
        str = str.to_s
        return "" if width <= 0

        str.length > width ? "#{str[0, width - 1]}…" : str
      end
    end
    include Render
  end
end
