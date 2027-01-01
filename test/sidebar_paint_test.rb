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
    end

    # Value: protects=a write that fails part-way can't leave the pane held in an open batch,
    # and the failure still surfaces; fails_when=the rescue swallows the error or skips SYNC_END;
    # why_new=the failure path is new; seam=none (a fake $stdout); no_claim=real pty timing
    def test_a_failed_write_closes_the_batch_and_raises
      tty = Tty.new(fail_on: 1)
      with_tty(tty) do
        assert_raises(Errno::EIO) { sidebar.send(:paint_frame, "\e[1;1Hx") }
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
        sb.send(:paint_frame, "a")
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
  end
end
