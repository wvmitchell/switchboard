# frozen_string_literal: true

require_relative "support/sidebar_case"

module Switchboard
  # How a frame reaches the pane: one sync-output batch, every row written before the rest of
  # it is erased, nothing erased that is about to be drawn. tmux forwards a repaint in pieces,
  # and over SSH the moments between an erase and its text showed as the sidebar tearing.
  class SidebarPaintTest < SidebarCase
    # A $stdout that records writes and flushes, and can fail one write.
    class Tty
      attr_reader :writes, :flushes

      def initialize(fail_on: nil)
        @writes = []
        @flushes = 0
        @fail_on = fail_on
      end

      def write(str)
        @writes << str
        raise Errno::EIO, "pane gone" if @fail_on && @writes.size == @fail_on

        str.bytesize
      end

      def flush = @flushes += 1
      def winsize = [24, 40]
    end

    def with_tty(tty)
      orig = $stdout
      $stdout = tty
      yield
    ensure
      $stdout = orig
    end

    def render_out(sb, rows: 12, cols: 40)
      stub_method(sb, :winsize, ->(*) { [rows, cols] }) { capture_stdout { sb.send(:render) } }
    end

    # The rows of one paint as [row, raw bytes after its cursor address].
    def segments(out)
      out.scan(/\e\[(\d+);1H((?:(?!\e\[\d+;\d+H).)*)/m).map { |row, raw| [row.to_i, raw.delete_suffix(Sidebar::SYNC_END)] }
    end

    # Value: protects=a frame is one sync-output batch, so tmux 3.8 hands it to the terminal
    # whole; fails_when=render writes outside the pair or in more than one batch; why_new=no test
    # looked at how a frame is framed; seam=none; no_claim=tmux honouring the mode (smoke)
    def test_a_frame_goes_out_as_one_sync_batch
      out = render_out(sidebar(nodes: [proj("app"), ws("a"), ws("b")]))
      assert out.start_with?(Sidebar::SYNC_BEGIN), "opens the batch first"
      assert out.end_with?(Sidebar::SYNC_END), "closes it last"
      assert_equal 1, out.scan(Sidebar::SYNC_BEGIN).size
      assert_equal 1, out.scan(Sidebar::SYNC_END).size
    end

    # Value: protects=no row is blank between its erase and its text; fails_when=a row is erased
    # and then written (the old order); why_new=the order is new; seam=none; no_claim=a real
    # terminal's timing
    def test_rows_are_written_before_the_rest_is_erased
      out = render_out(sidebar(nodes: [proj("app"), ws("a"), br("main", last: true), ws("b")], focused: false))
      segments(out).each do |row, raw|
        next if raw == "\e[K" # a blanked row

        refute raw.start_with?("\e[K"), "row #{row} erased before it was drawn: #{raw.inspect}"
      end
    end

    # Value: protects=a row exactly as wide as the pane keeps its last cell; fails_when=the erase
    # after it is unconditional (the cursor waits to wrap on the last column, so \e[K clears that
    # cell); why_new=erase-after is new; seam=none; no_claim=tmux's pending-wrap handling (smoke)
    def test_a_full_width_row_is_not_erased_after
      sb = sidebar(nodes: [proj("app"), ws("a")], cursor: 0, focused: true)
      rows = segments(render_out(sb)).to_h
      bar_row = rows.find { |_, raw| raw.include?("\e[7m") }
      refute_nil bar_row, "the cursor bar was drawn"
      refute bar_row.last.end_with?("\e[K"), "the full-width bar keeps its last cell"
      short = rows.find { |_, raw| strip_ansi(raw).include?("a") && !raw.include?("\e[7m") }
      assert short.last.end_with?("\e[K"), "a shorter row still clears its tail"
    end

    # Value: protects=the footer is never erased before it is drawn again, and leftover rows
    # still clear; fails_when=a \e[0J returns (it blanks the footer too) or an unused row is
    # skipped; why_new=the clear used to be one \e[0J; seam=none; no_claim=none beyond protects
    def test_unused_rows_are_cleared_one_by_one_and_the_footer_drawn_after
      out = render_out(sidebar(nodes: [proj("app"), ws("a")], focused: false), rows: 10)
      refute_includes out, "\e[0J"
      segs = segments(out)
      rows = segs.map(&:first)
      assert_equal (1..10).to_a, rows, "every row written or cleared, once, top to bottom"
      tree_end = segs.rindex { |_, raw| raw != "\e[K" && !strip_ansi(raw).include?("help") }
      (tree_end + 1...segs.size - 1).each { |i| assert_equal "\e[K", segs[i].last, "row #{segs[i].first} cleared" }
      assert_includes strip_ansi(segs.last.last), "? help", "the footer is drawn last"
    end

    # Value: protects=no diff-tracked row runs past the pane and wraps into the next;
    # fails_when=branch rows go back to a character count (a CJK char is two columns);
    # why_new=branch rows never had a columns test; seam=none; no_claim=none beyond protects
    def test_a_wide_branch_name_stays_inside_the_pane
      sb = sidebar(nodes: [proj("app"), expanded_ws("multi", path: "/wt/m", branch: "x"), br("界" * 30, last: true)])
      text = sb.send(:fit_plain, rows_of(sb).last, 20)
      assert_operator sb.send(:columns, text), :<=, 20
      assert text.end_with?("…")

      # ...and in a frame: a changed wide branch rewrites its own row, not the one below it.
      wide = br("界" * 30)
      sb = sidebar(nodes: [proj("app"), expanded_ws("multi", path: "/wt/m", branch: "x"), wide, ws("below")], focused: false)
      below = row_of(render_out(sb, cols: 20), "below")
      wide[:branch] = "x#{"界" * 29}" # the visible start changes
      sb.send(:recompute_rows)
      rows = segments(render_out(sb, cols: 20)).map(&:first)
      assert_equal [below - 1], rows, "only the branch row, inside the pane"
    end

    # Value: protects=an open overlay neither spends a resize flag nor skips its own stamp: the size
    # and 60 s checks are the tree frame's, and an overlay counts as a whole repaint; fails_when=the
    # overlay path consumes @paint_stale (the tree would then diff against a reflowed grid) or stops
    # stamping @last_full_paint; why_new=the plan named both, no test held them; seam=none;
    # no_claim=none beyond protects
    def test_an_open_overlay_leaves_the_resize_flag_and_stamps_a_whole_repaint
      sb = sidebar(nodes: tree, focused: false)
      render_out(sb)
      sb.instance_variable_set(:@help, true)
      sb.instance_variable_set(:@help_page, 0)
      sb.instance_variable_set(:@paint_stale, true)
      sb.instance_variable_set(:@last_full_paint, sb.send(:monotonic) - 1_000)
      stub_method(sb, :help_sections, ->(*) { [["help"]] }) { render_out(sb) }
      assert sb.instance_variable_get(:@paint_stale), "the flag waits for the tree frame"
      assert_operator sb.send(:monotonic) - sb.instance_variable_get(:@last_full_paint), :<, 5, "the overlay stamped it"
    end

    # Value: protects=the help and link overlays blank every row between their content and the
    # hint, once each, top to bottom, in one batch; fails_when=clear_rows' range is off by one (a
    # tree row survives under the overlay) or a \e[0J returns; why_new=the overlay tests read
    # content only; seam=none; no_claim=none beyond protects
    def test_overlays_blank_every_row_between_their_content_and_the_hint
      sb = sidebar(nodes: [proj("app"), ws("alpha", path: "/wt/a")])
      sb.instance_variable_set(:@pane_switch_keys, [])
      sb.instance_variable_set(:@help, true)
      help = render_out(sb, rows: 80)
      assert_includes strip_ansi(help), "any key to close", "the help overlay painted"
      link = RemoteLink::Link.new(pid: 7, bridge_id: "session_01AbCdEfGhJkMnPqRsTuVwXy", kind: "interactive",
                                  started_at: 0, stale: false)
      sb.instance_variable_set(:@links, { "/wt/a" => [link] })
      sb.instance_variable_set(:@help, false)
      sb.instance_variable_set(:@cursor, 1)
      sb.send(:dispatch, "p")
      refute_nil sb.instance_variable_get(:@link_view), "the link overlay opened"
      qr = render_out(sb, rows: 80)
      { "help" => help, "link" => qr }.each do |name, out|
        assert out.start_with?(Sidebar::SYNC_BEGIN) && out.end_with?(Sidebar::SYNC_END), "#{name}: one batch"
        refute_includes out, "\e[0J", name
        segs = segments(out)
        assert_equal (1..80).to_a, segs.map(&:first), "#{name}: every row written or blanked, once, in order"
        last = segs[0...-1].rindex { |_, raw| raw != "\e[K" }
        assert_operator last, :<, 78, "#{name}: a tall pane leaves rows to blank"
        (last + 1...79).each { |i| assert_equal "\e[K", segs[i].last, "#{name}: row #{i + 1} blanked" }
        refute_equal "\e[K", segs.last.last, "#{name}: the hint is drawn on the bottom row"
      end
    end

    # Value: protects=a write that fails part-way can't leave the pane held in an open batch,
    # and the failure still surfaces; fails_when=the rescue swallows the error or skips SYNC_END;
    # why_new=the failure path is new; seam=none (a fake $stdout); no_claim=real pty timing
    def test_a_failed_write_closes_the_batch_and_raises
      tty = Tty.new(fail_on: 1)
      with_tty(tty) do
        assert_raises(Errno::EIO) { sidebar.send(:paint_frame, { 1 => "\e[1;1Hx" }, [24, 40]) }
      end
      assert_equal Sidebar::SYNC_END, tty.writes.last, "the batch is closed after the failure"
    end

    # Value: protects=a paint is on the pty before the next one starts; fails_when=the helpers
    # leave bytes in Ruby's buffer; why_new=flushing used to be per call site; seam=none;
    # no_claim=none beyond protects
    def test_every_paint_helper_flushes
      tty = Tty.new
      sb = sidebar
      with_tty(tty) do
        sb.send(:paint_frame, { 1 => "a" }, [24, 40])
        sb.send(:paint_untracked, "b")
        sb.send(:write_modes, "\e[?25l")
      end
      assert_equal 3, tty.flushes
      assert_equal ["#{Sidebar::SYNC_BEGIN}a#{Sidebar::SYNC_END}", "#{Sidebar::SYNC_BEGIN}b#{Sidebar::SYNC_END}", "\e[?25l"], tty.writes
    end

    # Value: protects=a prompt's caret and visible cursor land inside its batch, in one write;
    # fails_when=the caret move goes out as a second write after the batch closes;
    # why_new=draw_prompt used two writes; seam=none; no_claim=none beyond protects
    def test_a_prompt_caret_lands_inside_the_batch
      tty = Tty.new
      with_tty(tty) { sidebar.send(:draw_prompt, "name", "abc") }
      assert_equal 1, tty.writes.size, "one write"
      out = tty.writes.first
      caret = out =~ /\e\[24;\d+H\e\[\?25h/
      refute_nil caret, "the caret is placed and the cursor shown"
      assert_operator out.rindex("\e[K"), :<, caret, "after the row's erase"
      assert out.end_with?(Sidebar::SYNC_END), "and before the batch closes"
    end

    # Value: protects=an image that died or exec'd mid-frame can't leave the pane (or the shell
    # after it) held; fails_when=setup or teardown stops closing a batch first; why_new=the pair
    # is new; seam=none; no_claim=tmux's own timeout for a held pane
    def test_setup_and_teardown_close_any_open_batch
      sb = sidebar
      stdin = Object.new
      def stdin.raw! = nil
      def stdin.cooked! = nil
      orig = $stdin
      $stdin = stdin
      tty = Tty.new
      stub_method(sb, :sync_mouse, ->(*) {}) do
        with_tty(tty) { sb.send(:setup) }
      end
      assert tty.writes.first.start_with?(Sidebar::SYNC_END), "setup closes a batch before anything else"
      tty = Tty.new
      stub_method(sb.instance_variable_get(:@reloader), :restore_reload_trap, -> {}) do
        with_tty(tty) { sb.send(:teardown) }
      end
      assert_includes tty.writes, Sidebar::SYNC_END, "teardown closes one too"
    ensure
      $stdin = orig
    end

    # Value: protects=the context rows above a confirm go out whole; fails_when=they're written
    # outside a batch; why_new=paint_above_prompt printed raw; seam=none; no_claim=none beyond protects
    def test_context_above_a_confirm_is_one_batch
      tty = Tty.new
      with_tty(tty) { sidebar.send(:paint_above_prompt, %w[one two]) }
      assert_equal 1, tty.writes.size
      assert tty.writes.first.start_with?(Sidebar::SYNC_BEGIN)
      assert tty.writes.first.end_with?(Sidebar::SYNC_END)
    end

    # --- the line diff ---------------------------------------------------------------------

    def tree = [proj("app"), ws("a"), ws("b"), ws("c")]

    # The screen row a paint drew `text` on (ANSI stripped, trimmed).
    def row_of(out, text) = segments(out).find { |_, raw| strip_ansi(raw.delete_suffix("\e[K")).strip == text }&.first

    # Value: protects=an unchanged frame (on screen or an off-screen warm) sends nothing;
    # fails_when=render always writes, or writes an empty batch; why_new=the diff is new;
    # seam=none; no_claim=tmux forwarding (unit, StringIO stdout)
    def test_a_second_render_with_nothing_changed_writes_nothing
      sb = sidebar(nodes: tree, focused: false)
      refute_empty render_out(sb)
      assert_equal "", render_out(sb), "no bytes, not even an empty batch"
      sb.instance_variable_set(:@visible, false) # an off-screen warm render takes the same path
      assert_equal "", render_out(sb)
    end

    # Value: protects=only the rows that changed go out; fails_when=the diff compares the wrong
    # key or resends the frame; why_new=the diff is new; seam=none; no_claim=none beyond protects
    def test_one_changed_row_rewrites_only_that_row
      sb = sidebar(nodes: tree, focused: false)
      a_row = row_of(render_out(sb), "a")
      sb.instance_variable_set(:@agents, { rows_of(sb)[1].path => :done })
      assert_equal [a_row], segments(render_out(sb)).map(&:first), "just the a row"
    end

    # Value: protects=a shrink clears exactly the rows that lost content; fails_when=leftover
    # rows keep old text under a diff; why_new=the old frame cleared with one \e[0J; seam=none;
    # no_claim=none beyond protects
    def test_a_shrink_clears_exactly_the_rows_that_lost_content
      sb = sidebar(nodes: tree, focused: false)
      p_row = row_of(render_out(sb), "▾ app")
      sb.instance_variable_set(:@collapsed, Set["app"])
      sb.send(:recompute_rows)
      segs = segments(render_out(sb)).to_h
      assert_includes strip_ansi(segs[p_row]), "app", "the project row redraws folded"
      (1..3).each { |i| assert_equal "\e[K", segs[p_row + i], "the row that held ws #{i} is cleared" }
      assert_empty segs.keys - [p_row, p_row + 1, p_row + 2, p_row + 3, 12], "nothing else changed but maybe the footer"
    end

    # Value: protects=a new size, a resize flagged by SIGWINCH, and the 60 s backstop each send a
    # whole frame; fails_when=any of the three stops forcing one; why_new=the diff is new; seam=a
    # stubbed clock; no_claim=tmux reflow itself
    def test_size_changes_resizes_and_the_backstop_repaint_whole
      sb = sidebar(nodes: tree, focused: false)
      render_out(sb)
      assert_equal (1..14).to_a, segments(render_out(sb, rows: 14)).map(&:first), "a new size"
      render_out(sb, rows: 14)
      sb.instance_variable_set(:@paint_stale, true)
      assert_equal (1..14).to_a, segments(render_out(sb, rows: 14)).map(&:first), "a resize at the same size"
      assert_equal "", render_out(sb, rows: 14), "and the flag is spent"
      sb.instance_variable_set(:@last_full_paint, sb.send(:monotonic) - Sidebar::FULL_EVERY - 1)
      assert_equal (1..14).to_a, segments(render_out(sb, rows: 14)).map(&:first), "the backstop"
    end

    # Value: protects=anything drawn over the tree makes the next tree frame whole; fails_when=an
    # overlay, prompt or error line leaves the diff trusting a screen it drew over; why_new=the
    # diff is new; seam=none; no_claim=none beyond protects
    def test_drawing_over_the_tree_makes_the_next_frame_whole
      sb = sidebar(nodes: tree, focused: false)
      render_out(sb)
      capture_stdout { sb.send(:paint_untracked, "\e[12;1Hsomething") }
      assert_equal (1..12).to_a, segments(render_out(sb)).map(&:first)
    end

    # Value: protects=a write that landed part-way can't hide behind an empty diff; fails_when=the
    # painted frame is kept after a failed write; why_new=the failure path is new; seam=none (a fake
    # $stdout); no_claim=real pty timing
    def test_a_failed_write_makes_the_next_frame_whole
      sb = sidebar(nodes: tree, focused: false)
      render_out(sb)
      sb.instance_variable_set(:@agents, { rows_of(sb)[1].path => :done })
      with_tty(Tty.new(fail_on: 1)) do
        stub_method(sb, :winsize, ->(*) { [12, 40] }) { assert_raises(Errno::EIO) { sb.send(:render) } }
      end
      sb.instance_variable_set(:@agents, {})
      assert_equal (1..12).to_a, segments(render_out(sb)).map(&:first), "back to the original, sent whole"
    end

    # Value: protects=pulsing and click hit tests still see what is on screen when nothing was
    # written; fails_when=the empty-diff return moves above the bookkeeping; why_new=the early
    # return is new; seam=none; no_claim=none beyond protects
    def test_an_empty_diff_still_records_what_is_on_screen
      sb = sidebar(nodes: tree, focused: true, cursor: 1)
      render_out(sb)
      top = sb.instance_variable_get(:@painted_top)
      %i[@visible_rows @painted_top @painted_bar].each { |v| sb.instance_variable_set(v, nil) }
      assert_equal "", render_out(sb)
      refute_nil sb.instance_variable_get(:@visible_rows)
      assert_equal top, sb.instance_variable_get(:@painted_top)
      refute_nil sb.instance_variable_get(:@painted_bar)
    end

    # Value: protects=every way onto the screen repaints whole: set_visible's edge (tick's
    # catch-up, focus_in) and any visible poke, coalesced or with @visible never going false (a
    # quick switch back, C-l); fails_when=a path is missed and stale rows survive a switch-in;
    # why_new=the diff is new; seam=Tmux.visible? stubbed; no_claim=tmux hooks (smoke)
    def test_every_way_onto_the_screen_repaints_whole
      sb = sidebar(nodes: tree, focused: false)
      render_out(sb)
      sb.send(:set_visible, false)
      sb.send(:set_visible, true)
      assert_equal (1..12).to_a, segments(render_out(sb)).map(&:first), "set_visible's off-to-on edge"

      render_out(sb)
      sb.instance_variable_set(:@visible, true)
      stub_method(Tmux, :visible?, ->(*) { true }) do
        stub_method(sb, :reload_due?, -> { false }) do
          stub_method(sb, :locate, -> {}) do
            stub_method(sb, :republish_tank, -> {}) { sb.send(:reload_and_refresh) }
          end
        end
      end
      assert_equal (1..12).to_a, segments(render_out(sb)).map(&:first), "a coalesced poke while already visible"

      # Value: protects=only the off-to-on edge resets; fails_when=set_visible drops its
      # `!@visible` guard, so every tick's re-sample repaints whole and the diff never runs;
      # why_new=no test set an on-screen pane visible again; seam=none; no_claim=none beyond protects
      render_out(sb)
      sb.send(:set_visible, true)
      assert_equal "", render_out(sb), "a tick re-sampling an on-screen pane keeps the diff"
    end

    # Value: protects=a resize flags the frame without touching the width logic, wakes the loop,
    # and the trap is installed once and put back; fails_when=it reuses @resized (commits a width),
    # installs twice, or leaks on teardown; why_new=the trap is new; seam=none (a real WINCH to
    # self); no_claim=none beyond protects
    def test_the_resize_trap_flags_a_repaint_and_is_installed_once
      sb = sidebar
      calls = 0
      prev = trap("WINCH", ->(_signo) { calls += 1 }) # strict arity: the chain passes signo
      reloader = sb.instance_variable_get(:@reloader)
      reloader.install_reload_trap
      sb.send(:install_resize_trap)
      sb.send(:install_resize_trap) # a second install is a no-op
      Process.kill("WINCH", Process.pid)
      sleep 0.05
      assert sb.instance_variable_get(:@paint_stale)
      refute sb.instance_variable_get(:@resized), "no width change pending"
      assert_equal 1, calls, "the previous handler ran once"
      assert IO.select([reloader.wake_r], nil, nil, 0), "the loop is woken"
      sb.send(:restore_resize_trap)
      Process.kill("WINCH", Process.pid)
      sleep 0.05
      assert_equal 2, calls, "teardown put the previous handler back"
    ensure
      reloader&.restore_reload_trap
      trap("WINCH", prev || "DEFAULT")
    end

    # Value: protects=no tree-frame row ever writes past the pane, so a changed row can't wrap
    # onto an unchanged one the diff skips; fails_when=a header, tree or footer row is sent
    # wider than cols (character-based trunc, a badged row at a narrow width); why_new=the diff
    # made overflow stick; seam=stubbed row text; no_claim=the overlays, which repaint whole
    def test_no_frame_row_is_wider_than_the_pane
      sb = sidebar(nodes: [proj("app"), ws("a")], focused: false)
      stub_method(sb, :header, ->(*) { ["\e[2m#{'名' * 30}\e[0m"] }) do
        stub_method(sb, :line, ->(*) { "\e[1m#{'x' * 50}\e[0m" }) do
          painted_rows(render_out(sb, cols: 20)).each_value do |text|
            assert_operator sb.send(:columns, strip_ansi(text)), :<=, 20, "row #{text.inspect}"
          end
        end
      end
      assert_equal "ab", sb.send(:clip_columns, "ab", 2), "a row that fits is untouched"
      assert_equal "\e[1mab…", sb.send(:clip_columns, "\e[1mabcd", 3), "escapes are kept, cells counted"
    end

    # Value: protects=the pokes that repaint whole still do while a search is being typed,
    # and a sidebar switch drops the diff (tmux's children write to this pane); fails_when=
    # search_key swallows C-l, or switch keeps @painted; why_new=the diff made both stick;
    # seam=stubbed Tmux.go; no_claim=tmux's own output (smoke)
    def test_a_search_poke_and_a_switch_repaint_whole
      sb = sidebar(nodes: tree, focused: false)
      render_out(sb)
      sb.instance_variable_get(:@search).start(nil)
      sb.send(:dispatch, "\f")
      assert_nil sb.instance_variable_get(:@painted), "C-l while typing a search"
      assert sb.instance_variable_get(:@search).typing?, "the search stays open"

      render_out(sb)
      stub_method(Tmux, :session_for, ->(*) { "sb/x" }) do
        stub_method(Tmux, :go, ->(*, **) {}) { sb.send(:switch, sb.instance_variable_get(:@rows).last) }
      end
      assert_nil sb.instance_variable_get(:@painted), "a switch"
    end

    # Value: protects=a resize's wake repaints even after a read of only ignored reports;
    # fails_when=render_due? ignores @paint_stale; why_new=the trap is new; seam=ivars;
    # no_claim=the run loop itself
    def test_a_pending_resize_overrides_an_idle_read
      sb = sidebar
      sb.instance_variable_set(:@visible, true)
      sb.instance_variable_set(:@idle_read, true)
      refute sb.send(:render_due?)
      sb.instance_variable_set(:@paint_stale, true)
      assert sb.send(:render_due?)
      sb.instance_variable_set(:@visible, false)
      refute sb.send(:render_due?), "never a hidden pane"
    end

    # Value: protects=no tree frame is drawn while a prompt is open (resets rely on it);
    # fails_when=a C-l poke mid-prompt renders over the prompt; why_new=the invariant was
    # implicit; seam=scripted reads; no_claim=none beyond protects
    def test_a_poke_during_a_prompt_does_not_render
      sb = sidebar(nodes: tree)
      rendered = false
      stub_method(sb, :render, -> { rendered = true }) do
        with_reads(sb, "\f", "\e") { sb.send(:prompt_line, "name") }
      end
      refute rendered
    end

    # Value: protects=the resume payload (a cross-version contract) never carries paint state: a
    # new image never knows the screen; fails_when=someone adds @painted to the payload;
    # why_new=paint state is new; seam=none; no_claim=none beyond protects
    def test_the_resume_payload_carries_no_paint_state
      sb = sidebar(nodes: tree, focused: false)
      render_out(sb)
      sb.instance_variable_set(:@paint_stale, true)
      keys = JSON.parse(sb.send(:resume_payload)).keys
      assert_equal %w[announce answered cursor hook_states notify offset v], keys.sort
    end
  end
end
