# frozen_string_literal: true

module Switchboard
  class Sidebar
    # Input (#57): everything between raw stdin bytes and an action — the
    # nonblocking read, the terminal-grammar tokenizer, dispatch (structural
    # sequences first, then the #108 keymap), the / search and ? help key
    # modes, focus handling, and keymap resolution. A concern module on
    # Sidebar (see CLAUDE.md conventions); the input-grammar constants live
    # here WITH their consumers — POKE_BYTES references the poke
    # bytes at require time, so splitting them across files would be a
    # load-order crash (the #57 same-file rule for constant initializers).
    module Input
      RELOAD_CONFIG_BYTE = "\x12"  # C-r: the dedicated post-edit "re-read config" poke (Tmux.poke_sidebar_of)
      WARM_POKE_BYTE = "\x17"      # C-w: "shared view-state changed elsewhere — repaint NOW" broadcast
                                   # (Tmux.broadcast_warm). Lets a collapse/fold/header toggle in one
                                   # sidebar reach every other (off-screen) sidebar's buffer instantly,
                                   # instead of waiting for its lazy warm tick — so a switch right after
                                   # a toggle shows the new view-state with no flash.
      WIDTH_STEP = 2               # cols per ←/→ press; bounds live in Width (issue #78)
      COUNT_MAX_DIGITS = 3         # a vim-style count (3j) stops growing here; move clamps anyway
      READ_BYTES = 1024            # per read: large enough that a normal input burst (a held
                                   # key-repeat, a switch's focus-event flurry) is never capped
                                   # mid-sequence — so the tokenizer only ever carries a genuine
                                   # producer-fragmented tail, not one we sliced ourselves
      ESCAPE_WAIT = 0.05           # a read ending in the start of an escape waits this long for
                                   # the rest (escape_tail?)
      CSI_MAX = 32                 # longest partial CSI tokenize will carry across reads; real
                                   # CSIs are short, so a longer param run is garbage — drop it
                                   # rather than let @pending grow unbounded on a junk byte stream

      # Synthetic byte sequences that arrive on stdin without a keypress — the C-l
      # switch/background-refresh poke, the C-r config poke, and tmux focus in/out.
      # While the ? overlay is open these are IGNORED (a background poke must not dismiss
      # it); every other byte is a real keystroke that closes it. Dropping their side
      # effects is safe here: C-l's reload/visibility self-heals via the tick backstop
      # within REFRESH (tick runs while help is open); C-r can't coincide with help (you
      # can't open the editor while help is up — `e` dismisses it first — and C-r isn't
      # broadcast, it targets the just-focused pane); focus is cosmetic under the overlay.
      # If C-r ever becomes broadcast, revisit this (it'd then need honoring). (issue #62)
      # The p overlay is different: there these bytes run their handlers (`poke`, which
      # must have an arm for every one), so a switch-in reload re-checks its link. A one-key
      # prompt holds them until it closes (read_char).
      POKE_BYTES = ["\f", RELOAD_CONFIG_BYTE, WARM_POKE_BYTE, "\e[I", "\e[O"].freeze

      # The keys a committed search takes ahead of the keymap. n and N are literal, not actions:
      # new_workspace owns n, and they mean next and previous only while a search is on.
      SEARCH_KEYS = ["n", "N", "\e", "\r", "\n"].freeze

      PASTE_STALL_NOTICE = "switchboard: paste still open: stop typing, keys work again about 5s after the last one"

      # The keys that turn the ? overlay's pages (→ / Space forward, ← back) when it
      # spans more than one; every other real key closes it.
      HELP_PAGE_STEPS = { "\e[C" => 1, " " => 1, "\e[D" => -1 }.freeze

      # Pure terminal-input tokenizer: returns [complete tokens, trailing incomplete
      # sequence]. The grammar it recognizes (the only escapes a tmux pane delivers):
      #
      #   \e [ <param/intermediate 0x20-0x3F>* <final 0x40-0x7E>   CSI: arrows, focus (\e[I/\e[O)
      #   \e O <final 0x40-0x7E>                                   SS3: F1-F4 (3-byte token)
      #   \e <any other byte>                                      Alt (2-byte token)
      #   \e        (alone at the end of the buffer)               the Esc key
      #   <byte>                                                   a plain key
      #
      # An incomplete CSI (`\e[…` with no final byte yet) is returned as the remainder
      # rather than emitted, so its final byte can never be read alone as a key. `\e`
      # plus any other byte is consumed TOGETHER (a 2-byte token), so the `O` in an
      # SS3 `\eO…` can't escape alone either. A trailing `\eO` is carried only when the
      # read was `full` (its final byte may be in the next read); otherwise it is Alt-Shift-O,
      # and carrying it would swallow the next key. A lone trailing `\e` is emitted as the
      # Esc key, not carried: terminals write a sequence's bytes as one unit, so a `\e`
      # with nothing after it is the key — and carrying it would stall Esc (search /
      # prompt cancel) waiting for bytes that never come. The one case this leaves open
      # is a CSI split BEFORE its `[` (a read ending on a lone `\e`, the next starting
      # `[O`): the `\e` flushes as Esc and the `O` could re-orphan. tmux writes each
      # sequence in one go, so only a full READ_BYTES read can split one (a wheel flood
      # can); read_key then waits briefly for the rest (escape_tail?).
      def self.tokenize(buf, full: false)
        tokens = []
        i = 0
        n = buf.bytesize
        while i < n
          if buf.getbyte(i) != 0x1b            # plain key byte
            tokens << buf.byteslice(i, 1)
            i += 1
          elsif i + 1 >= n                      # lone trailing \e -> the Esc key
            tokens << buf.byteslice(i, 1)
            i += 1
          elsif buf.getbyte(i + 1) == 0x4f && i + 2 >= n && full # \eO cut off by a full read
            return [tokens, buf.byteslice(i, 2)]
          elsif buf.getbyte(i + 1) == 0x4f && i + 2 < n && (0x40..0x7e).cover?(buf.getbyte(i + 2))
            tokens << buf.byteslice(i, 3)       # SS3: F1-F4, kept whole
            i += 3
          elsif buf.getbyte(i + 1) != 0x5b      # \e + non-'[' -> Alt, kept whole
            tokens << buf.byteslice(i, 2)
            i += 2
          else                                  # CSI: \e[ params/intermediates, then a final byte
            j = i + 2
            j += 1 while j < n && (0x20..0x3f).cover?(buf.getbyte(j))
            if j >= n # final byte not here yet -> carry the partial, but cap it: no real
              partial = buf.byteslice(i, n - i) # CSI runs long, so an unterminated param run
              return [tokens, partial.bytesize <= CSI_MAX ? partial : +""] # is garbage, drop+resync
            elsif (0x40..0x7e).cover?(buf.getbyte(j)) # a valid final byte: emit the whole CSI
              tokens << buf.byteslice(i, j - i + 1)
              i = j + 1
            else # byte j is neither param nor final -> malformed: emit \e[… WITHOUT it and
              tokens << buf.byteslice(i, j - i) # resume on byte j, so a real key (a control
              i = j                             # byte like \r/\f after a split \e[) still fires
            end
          end
        end
        [tokens, +""]
      end

      # A buffer ending in what could begin an escape sequence: a lone \e, \e[, or a mouse
      # report's \e[<digits;. tmux writes each sequence in one go, so when a read stops there
      # (a wheel flood filling READ_BYTES) the rest is already queued; read it rather than
      # firing \e as Esc and the rest as keys.
      def self.escape_tail?(buf)
        i = buf.b.rindex("\e") or return false
        tail = buf.b.byteslice(i..)
        tail == "\e" || tail == "\e[" || tail.match?(/\A\e\[<[\d;]*\z/n)
      end

      private

      # --- input ---------------------------------------------------------------

      # :eof when our pane closed (read past end-of-stream) so the loop can exit
      # cleanly instead of busy-spinning forever on a dead pty; nil when select woke
      # us spuriously with nothing to read (treated as no key).
      def read_key
        buf = $stdin.read_nonblock(READ_BYTES)
        while Input.escape_tail?(buf) && (more = escape_rest)
          buf += more
        end
        buf
      rescue EOFError
        :eof
      rescue IO::WaitReadable
        nil
      end

      # The rest of an escape a read stopped inside, already queued by tmux; nil if nothing
      # comes within ESCAPE_WAIT (a real lone Esc), on EOF or a spurious wake.
      def escape_rest
        return nil unless IO.select([$stdin], nil, nil, ESCAPE_WAIT)

        more = $stdin.read_nonblock(READ_BYTES, exception: false)
        more if more.is_a?(String)
      end

      # Split a read into whole key tokens and dispatch each. A read can deliver many
      # keys at once (a held key-repeat, or the flurry of focus events tmux sends the
      # sidebar pane as it loses focus during a session switch). The original bug was
      # read_key's fixed 8-byte read (not a multiple of 3) slicing a multi-event
      # buffer: three focus events = 9 bytes, capped at 8, left a bare `O` (the tail
      # of focus-out `\e[O`) that dispatched as the open-repo key — you'd land on
      # GitHub right after creating a workspace. READ_BYTES (1024) removes that cap
      # for any realistic burst; tokenize is the structural backstop, parsing by the
      # real terminal grammar and carrying any sequence that still straddles a read
      # boundary in @pending so a final byte is never read alone as a key.
      #
      # A stop-token (quit ⇒ dispatch returns false) ends the loop NOW: never dispatch
      # the rest of the buffer past it, so a key buffered after a confirmed `q` can't
      # fall through into another action.
      #
      # Keys read in the same batch AFTER one that closes an overlay (the QR or `?`) were
      # aimed at the overlay, not at whatever row the tree is on, so they're dropped —
      # however it closed, a dismissing key or a scan finding the link ended. The tmux
      # pokes among them still run: they're not keys.
      #
      # Keys read in the same batch AFTER one that opens a prompt (`n` then the start of
      # its task, typed during a busy tick) are the prompt's, not the tree's: it takes
      # them from @typeahead, so they neither vanish from the task nor fire as commands.
      # They only fill it: a newline among them doesn't submit (Prompt#take_typeahead).
      #
      # A paste arrives as PasteFrame::Text items among the keys, never as keys (`pasted`).
      def handle(buf)
        @typeahead = input_items(buf.to_s)
        @idle_read = !@typeahead.empty? && @typeahead.all? { |t| ignored_report?(t) }
        while (t = @typeahead.shift)
          was_open = overlay_open?
          return false unless dispatch(t)

          @typeahead.select! { |k| POKE_BYTES.include?(k) } if was_open && !overlay_open?
        end
        true
      ensure
        @typeahead = nil
      end

      # Every reader's view of a read: key tokens and PasteFrame::Text items, in order. A Text
      # drops a partial sequence a paste start cut off, so it can't rejoin the first key after
      # the paste. Only the key string that ends the read may carry a split `\eO` (D12).
      def input_items(bytes, full: bytes.bytesize >= READ_BYTES)
        frame = @paste_frame.feed(bytes, full: full)
        frame.each_with_index.flat_map do |item, i|
          if item.is_a?(PasteFrame::Text)
            @pending = +""
            next [item]
          end
          tokens, @pending = Input.tokenize(@pending + item, full: full && i == frame.size - 1)
          tokens
        end
      end

      def dispatch(key)
        return pasted(key) if key.is_a?(PasteFrame::Text) # before any overlay: a paste is never a key
        return mouse(key) if Mouse.report?(key) # never a key: can't close an overlay or reach a search
        @mouse_open = nil unless POKE_BYTES.include?(key) # a key after a click is the newer intent
        return link_view_key(key) if @link_view # p overlay is open: Tab/←/→ act, pokes run, other keys close
        return help_key(key) if @help     # ? overlay is open: a real key closes it, pokes pass through
        return search_key(key) if @search.typing? # typing a / search swallows the normal bindings

        # Pokes aren't keystrokes, so they never touch a pending count: a switch-in C-l
        # can land between the 3 and the j.
        return poke(key) if POKE_BYTES.include?(key)
        return count_digit(key) if count_digit?(key)

        # Every other key uses up the count, so none can leave a stale one behind.
        count = take_count
        return search_command(key, count) if @search.committed? && SEARCH_KEYS.include?(key)

        # Structural sequences first: reserved keys with their own control flow that
        # are NOT user-remappable (issue #108) — the resize arrows and the ↵ context-
        # action. They're non-printable, so a printable sidebar_keys override
        # (Config#valid_sidebar_key?) can never shadow them; checking them up front
        # keeps that explicit.
        case key
        when "\e[C"             then resize(WIDTH_STEP)  # → widen the pane (issue #78)
        when "\e[D"             then resize(-WIDTH_STEP) # ← narrow the pane
        when "\r", "\n"         then enter
        else                         return dispatch_action(key, count)
        end
        true
      end

      # A paste into a `/` search being typed is query text, its newlines dropped (one would
      # commit). Anywhere else in the tree it's dropped, and a notice says what to do instead.
      def pasted(text)
        @count = nil
        if @search.typing?
          query = text.bytes.each_char.select { |c| printable?(c) }.join
          edit_search { @search.append(query) } unless query.empty?
          return paste_notice(text, nil)
        end
        paste_notice(text, paste_hint)
      end

      def paste_hint
        key = key_hint(:new_workspace)
        if overlay_open? then "switchboard: paste ignored — close this view, then press #{key} to paste a task"
        elsif @search.committed? then "switchboard: paste ignored — clear the search (Esc), then press #{key} to paste a task"
        else "switchboard: paste ignored — press #{key} first to paste a task"
        end
      end

      # Once per paste: the drop notice (`message`, nil where the paste is welcome text), or
      # the stall notice once the paste has stayed open, which replaces it.
      def paste_notice(text, message)
        if text.stalled
          return true if @paste_stalled == text.paste

          @paste_stalled = @paste_noticed = text.paste
          Tmux.notify(PASTE_STALL_NOTICE)
        elsif message && @paste_noticed != text.paste
          @paste_noticed = text.paste
          Tmux.notify(message)
        end
        true
      end

      # A vim-style count before a move (3j). Only an unbound digit counts: a digit
      # remapped in sidebar_keys keeps firing its action. A leading 0 isn't a count.
      def count_digit?(key)
        key.bytesize == 1 && key.getbyte(0).between?(0x30, 0x39) && @keymap[key].nil? && (key != "0" || @count)
      end

      # Always true, even past the cap: a false here would end the run loop.
      def count_digit(key)
        @count = "#{@count}#{key}" if @count.to_s.size < COUNT_MAX_DIGITS
        true
      end

      def take_count
        count = @count&.to_i || 1
        @count = nil
        count
      end

      # The tmux pokes and focus reports: never keystrokes, so they keep doing their job
      # under the p overlay too (a switch-in reload is what re-checks its link).
      def poke(key)
        case key
        when "\f"               then reload_and_refresh # Ctrl-L (hook poke on switch)
        when WARM_POKE_BYTE     then warm_poke # Ctrl-W (peer broadcast: shared view-state changed)
        when RELOAD_CONFIG_BYTE then reload_config_and_rebuild # Ctrl-R (post-edit reload)
        when "\e[I"             then return false if focus_in # focus-in: light cursor; #64 fast reap may exit the loop
        when "\e[O" # tmux focus-out: drop it, and any half-typed count (you've left the pane)
          @focused = false
          @count = nil
          @mouse_press = nil # a release now would be from a drag that left the pane
          @mouse_open = nil  # you left before the click's open ran
        end
        true
      end

      # The configurable arm of dispatch (issue #108): resolve the key to an action
      # via @keymap (its default, a sidebar_keys override, or a fixed alias like
      # ↓/^N/^O), then fire it. An unbound key is a no-op. `count` (a typed 3j) applies
      # to the moves only. Returns false only when quit tears everything down (so the
      # run loop exits); true otherwise.
      def dispatch_action(key, count = 1)
        case @keymap[key]
        when :down               then move(count)
        when :up                 then move(-count)
        when :top                then @cursor = 0
        when :bottom             then @cursor = [@rows.size - 1, 0].max # clamp: empty tree → 0, not -1
        when :filter             then start_search
        when :add_project        then add
        when :new_workspace      then create
        when :open_pr            then open_pr # open the PR in the browser
        when :open_repo          then open_repo # open the row's repo (branch if it has an open PR, else default)
        when :rename             then rename
        when :delete             then remove
        when :edit_config        then edit_config
        when :refresh_prs        then refresh_prs_now # force a PR-badge refresh (external merge/close)
        when :toggle_branch_fold then toggle_branch_fold # fold/unfold every workspace's branches (#107)
        when :toggle_full_header then toggle_full_header # seat the full header on every session
        when :help               then show_help # the full key map overlay (issue #62)
        when :phone_link         then open_link_view # the row's /rc link as a QR
        when :move_row_down      then move_row(count)
        when :move_row_up        then move_row(-count)
        when :go_home            then Tmux.go_home unless @home # home is where the tank is; a no-op there
        when :quit               then return quit # q: tear down ALL switchboard sessions
        end
        true
      end

      # tmux focus-in: this pane is now the active one, so it's on screen. Light the
      # cursor bar and mark visible. If we were HIDDEN, do the same silent catch-up
      # reload tick would on an off->on edge — because marking @visible here consumes
      # the edge tick detects (`visible && !@visible`), so without this an un-poked
      # reappearance (bare attach, a stale window-switch hook) that lands focus on the
      # sidebar would render a stale tree until the next TREE_TICKS reload. A real
      # poked switch-in already set @visible=true, so reappeared is false — no double.
      def focus_in
        @focused = true
        @focused_at = monotonic
        reappeared = !@visible
        set_visible(true)
        reload_in_place(announce_sounds: false) if reappeared
        sync_mouse(throttle: true) # a `mouse off` reaches this pane now, not at the next rebuild
        # Going back to the sidebar selects the workspace you're in; under the p overlay or a
        # search, keep the row you were on, so you land where you left.
        cursor_to_current unless @link_view || @search.committed?
        # #64 fast reap: we may have just gained focus BECAUSE our work sibling closed and
        # we became the lone (active) pane. Check now so the wedge is caught within a frame
        # instead of up to one REFRESH tick. Returns true (=> dispatch exits the loop) only
        # in the workspace fall-home case; a normal focus-in (work pane still there) is false.
        lone_pane_handled
      end

      def move(delta)
        return if @rows.empty?

        @cursor = (@cursor + delta).clamp(0, @rows.size - 1)
      end

      # ↵: collapse/expand a project header, or switch to a workspace/branch.
      def enter(node = current)
        return unless node
        return toggle_collapse(node.project) if node.kind == "proj"
        return enter_dispatch(node) if dispatch_pending?(node)

        switch(node)
      end

      # A dispatch you can't switch into yet: a synthetic row (git hasn't listed the
      # worktree), or a real one whose session the worker hasn't opened.
      def dispatch_pending?(node)
        # A synthetic row is never switchable, even if its record vanished from the index
        # (another pane's GC dropped it): it has no dir, so a switch would open the agent
        # wherever tmux falls back to.
        return true if node.creation

        rec = @creation_for[node.path] or return false
        Creation::PRE_READY.include?(rec["state"]) &&
          !Tmux.session_for(Worktree.new(project: node.project, path: node.path))
      end

      # ↵ on such a row: a ✘ shows why (and counts as seen); a build in flight says so;
      # a record that's gone since the last rebuild just reloads the row away.
      def enter_dispatch(node)
        rec = @creation_for[node.path] or return reload_in_place
        return flash("still creating…") unless rec["state"] == "failed"

        flash(Creation.long_reason(rec))
        Creation.ack(rec["id"])
        reload_in_place
      end

      # Resolve the configurable in-sidebar keys (issue #108) from @config into the
      # two views the rest of the sidebar reads: @keymap (key -> action, what
      # dispatch keys off) and @bindings (action -> key, what the ? overlay and
      # footer show). Re-run on every rebuild so an `e` config edit re-binds live.
      def resolve_keymap
        @keymap, @bindings = Keymap.resolve(@config) # single pass: key->action + action->key
      end

      # --- ? help overlay (issue #62) ------------------------------------------
      #
      # `?` opens the full key map over the tree (render_help). While it's open,
      # dispatch routes every key here: a real keystroke closes it, but a synthetic
      # tmux byte (POKE_BYTES — the C-l/C-r pokes, focus in/out) is ignored so a
      # background PR-refresh poke or a focus change can't dismiss it out from under
      # the reader — the same robustness search_key has. `?` can't open while typing a search
      # (there it's a query char), so @help and a typing search are never both on.

      # `?`: open the overlay on its first page. No recompute — the overlay doesn't
      # read @rows.
      def show_help
        @help = true
        @help_page = 0
        @help_paged = false
      end

      # When help spans several pages, →/Space turn forward and ← back, clamped at
      # both ends (a double-tap on the last page can't close it). Any other real key
      # dismisses; a poke/focus byte passes through untouched. The page count is
      # computed here, not cached from render: handle dispatches a whole read before
      # the next render, so a fast `?→` would otherwise see no count and close. Once
      # this overlay has paged (here or painted, render_help), the paging keys stay
      # paging keys until it closes: the pane can grow to one page between a paint
      # and a key, and a → that dismissed would hand the rest of a held-arrow burst
      # to the tree's resize (a persisted width). A never-paged single page keeps
      # "any key closes", Space included. Always returns true (the loop lives on,
      # and the dismissing key only closes the overlay — no passthrough into an
      # action, even a typed q).
      def help_key(key)
        return true if POKE_BYTES.include?(key)

        count = help_pages(*winsize).size
        @help_paged ||= count > 1
        step = @help_paged ? HELP_PAGE_STEPS[key] : nil
        if step
          @help_page = (@help_page + step).clamp(0, count - 1)
        else
          dismiss_help
        end
        true
      end

      def dismiss_help
        @help = false
        @help_page = 0
        @help_paged = false
      end

      # --- p phone-link overlay ------------------------------------------------
      #
      # `p` on a workspace (or one of its branch rows) with a live /remote-control link
      # draws that session's URL as a QR code (render_link_view), so a phone camera opens
      # that exact session. Tab steps through several links, ←/→ resize, the pokes run as
      # usual, and any other key closes. Every scan re-checks the link (revalidate).

      # A row without a link does nothing: the missing ⇅ already says there's none.
      def open_link_view
        node = current
        return unless node && node.kind != "proj"

        links = @links[node.path]
        return if links.nil? || links.empty?

        @link_view = { path: node.path, qr: {} }
        hold_link(links.first)
      end

      def link_view_key(key)
        case key
        when "\t"   then cycle_link
        when "\e[C" then resize(WIDTH_STEP)
        when "\e[D" then resize(-WIDTH_STEP)
        when *POKE_BYTES then return poke(key)
        else @link_view = nil
        end
        true
      end

      def cycle_link
        links = view_links
        return if links.size < 2

        at = links.index { |l| held?(l) } || -1
        hold_link(links[(at + 1) % links.size])
      end

      # After every scan: keep the same session if it's still linked (through a reconnect
      # too), following it if its workspace was renamed (another workspace renamed onto
      # the old path must not take over the QR), else show the newest remaining one; with
      # none left, close back to the tree. Never a flash — this runs inside the scan, and a flash would block it on a
      # keypress.
      def revalidate_link_view
        return unless @link_view

        follow_held_link
        links = view_links
        if links.empty?
          @link_view = nil
        else
          hold_link(links.first) unless links.any? { |l| held?(l) }
          urls = links.map(&:url)
          @link_view[:qr].select! { |url, _| urls.include?(url) } # reconnects mint new URLs
        end
      rescue StandardError
        @link_view = nil # this runs in refresh_agents' ensure, outside its rescue
      end

      # Where the held session is now: the same link, or the same pid with the new
      # bridge a reconnect minted, wherever its workspace was renamed to.
      def follow_held_link
        all = @links.flat_map { |path, ls| ls.map { |l| [path, l] } }
        path, link = all.find { |_, l| held?(l) } || all.find { |_, l| l.pid == @link_view[:pid] }
        return unless link

        @link_view[:path] = path
        hold_link(link)
      end

      # A link is its session (pid) AND its bridge: a crash leftover beside its resumed
      # session can carry the same bridge id, and Tab must still reach every link.
      def hold_link(link)
        @link_view[:pid] = link.pid
        @link_view[:bridge_id] = link.bridge_id
      end

      def held?(link)
        link.pid == @link_view[:pid] && link.bridge_id == @link_view[:bridge_id]
      end

      def overlay_open?
        @link_view || @help
      end

      def view_links
        @links[@link_view[:path]] || []
      end

      # The link the overlay is showing (nil only mid-revalidate).
      def view_link
        view_links.find { |l| held?(l) }
      end

      # --- / search --------------------------------------------------------------
      #
      # Vim's search over the tree: / types a query, each edit previews the next match from
      # where you started, ↵ or Tab commits, and then the normal keys work with the matches
      # highlighted and n/N stepping through them. With one workspace to go to, ↵ opens it instead.
      # Nothing is hidden. Only a key you press ends a search on screen, because the prompt n opens
      # accepts an empty task: a search ending by itself between your n and your ↵ would build a
      # real workspace.

      # /: from a committed search this is a new search, starting from the row you're on.
      def start_search
        end_search if @search.committed?
        @search.start(current && [row_key(current), current.project])
      end

      # Key handling while typing. Always true: a typed q is a query character, not a teardown.
      def search_key(key)
        case key
        when *POKE_BYTES then @painted = nil # C-l and switch-in pokes still repaint whole
        when "\e"       then end_search(to_origin: true)
        when "\r", "\n" then enter_search
        when "\t"       then commit_search
        when "\x7F", "\b" then erase_search
        else edit_search { @search.append(key) } if printable?(key)
        end
        true
      end

      # A single printable ASCII byte (the only thing that extends the query). Tested
      # at the BYTE level — read_nonblock hands us ASCII-8BIT, so a stray high byte
      # from a non-ASCII keypress is one out-of-range byte we ignore, never a decode
      # that raises. UTF-8 in workspace names isn't typeable into the query (yet).
      def printable?(key)
        key.bytesize == 1 && key.getbyte(0).between?(0x20, 0x7E)
      end

      # Each query previews from the fixed origin, so typing more can't drift through matches.
      def edit_search
        yield
        recompute_rows
        restore_cursor(*@search.origin) if @search.origin
        @cursor = @search_hits.find { |i| i >= @cursor } || @search_hits.first || @cursor
      end

      # Backspacing past the start is the same gesture as Esc.
      def erase_search
        return end_search(to_origin: true) if @search.query.empty?

        edit_search { @search.erase }
      end

      def commit_search
        return end_search(to_origin: true) if @search_hits.empty?

        @search.commit
      end

      # ↵ with only one place to go opens it. Commit first: a row that can't open yet keeps the
      # search on. Otherwise ↵ stops on the matches, as Tab always does.
      def enter_search
        return commit_search unless one_press_open?

        @search.commit
        open_from_search
      end

      # The cursor is on the only match, and it's a workspace. A rebuild can add a match while you
      # type without moving the cursor ([-/1]), and ↵ must never open a row the footer doesn't point at.
      def sole_workspace_match? = @search_hits == [@cursor] && current.kind == "ws"

      # Not a row waiting on you: a habitual second ↵ would land on the prompt, and a blind ↵ there
      # approves it. The scan's waiting set outlives both the ◆'s TTL and a failed scan.
      def one_press_open?
        sole_workspace_match? && @agents[current.path] != :waiting && !@agent_state.last_waiting.include?(current.path)
      end

      def search_command(key, count)
        case key
        when "n"  then step_search(count)
        when "N"  then step_search(-count)
        when "\e" then end_search
        else open_from_search
        end
        true
      end

      def step_search(delta)
        return if @search_hits.empty?

        delta.abs.times do
          @cursor = if delta.positive? then @search_hits.find { |i| i > @cursor } || @search_hits.first
                    else @search_hits.reverse_each.find { |i| i < @cursor } || @search_hits.last
                    end
        end
      end

      # ↵ on a row. A header only ends the search, so ↵↵ on a match can't write a shared fold.
      # A dispatch you can't switch into yet goes nowhere, so the search stays.
      def open_from_search
        node = current
        return enter(node) if node && node.kind != "proj" && dispatch_pending?(node)

        end_search
        enter(node) if node && node.kind != "proj"
      end

      # The one way a search ends. It never changes which rows are drawn, and nothing here
      # writes the shared fold store.
      def end_search(to_origin: false)
        restore_cursor(*@search.origin) if to_origin && @search.origin
        @search.clear
        recompute_rows
      end
    end
    include Input
  end
end
