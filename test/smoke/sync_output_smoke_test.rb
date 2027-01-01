# frozen_string_literal: true

require_relative "smoke_helper"
require "shellwords"

module Switchboard
  # The sidebar's frames against a REAL tmux server, with a real, animating sidebar.
  #
  # What it proves, from the pane's own bytes (pipe-pane): every row the sidebar draws sits
  # inside a sync-output batch, every row is written before the rest of it is erased, and
  # after the first frame only the rows that changed are sent (a median of at most 2).
  # Those two are the fix for the tearing seen over SSH, where tmux forwarded a repaint in
  # pieces and the gaps between an erase and its text showed.
  #
  # What it can't: reproduce the tearing itself. tmux splits a frame only when one of its
  # reads ends between a row's erase and its text, and this harness's frames don't land on
  # such a boundary (measured: the old code passes the client check here). The client check
  # stays as a sanity check on the sync branch; the SSH release gate in
  # docs/howto-release.md is the check against the real terminal.
  #
  # The sync branch needs a tmux that honours a pane's sync mode (3.8 does); CI's stock tmux
  # may not, and takes the fallback (pane checks only). The branch is printed, and
  # SMOKE_REQUIRE_SYNC=1 fails the fallback.
  class SyncOutputSmokeTest < SmokeCase
    GLYPHS = /[◆◇]/
    BATCH = /\e\[\?2026h.*?\e\[\?2026l/m
    CSI = /\e\[[0-9;?]*[ -\/]*[@-~]/
    TREES = 40                          # rows enough to fill the pane, like a busy sidebar
    NAME = "sync-output-smoke-tree-"    # near the pane width, like a real row with its columns

    # Forty worktrees, straight from git (the tree reads git, so each is a row).
    def write_project_and_config
      super
      TREES.times { |i| git(@project, "worktree", "add", "-q", "-b", "#{NAME}#{i}", path("worktrees", "#{NAME}#{i}")) }
    end

    # The harness client is TERM=xterm-256color, which tmux doesn't credit with sync output
    # by default; say it has it, before the client attaches. No status line: its clock would
    # redraw outside the sidebar.
    def boot_server
      super
      tmux!("set-option", "-as", "terminal-features", ",xterm*:sync")
      tmux!("set-option", "-g", "status", "off")
    end

    def test_each_sidebar_frame_is_one_batch_written_before_erased
      pane = sidebar_pane_ids(HOME).first or flunk "no home sidebar"
      blink_a_row(pane)

      log = path("pane.out")
      tmux!("pipe-pane", "-O", "-t", pane, "cat >> #{Shellwords.escape(log)}")
      client = record_client do
        # Positive evidence first: the dot blinked while we watched, so a silent recording
        # can't pass.
        wait_until("at least 6 blinks in the pane's own output", timeout: 25, interval: 0.5) do
          blinks(read(log)) >= 6
        end
      end
      tmux!("pipe-pane", "-t", pane)
      pane_out = read(log)

      assert_rows_inside_batches(pane_out)
      assert_written_before_erased(pane_out)
      assert_only_changed_rows_sent(pane_out)

      branch = sync_branch?(pane) ? "sync" : "fallback"
      warn "[sync-output smoke] branch=#{branch} #{tmux_version}"
      if branch == "sync"
        assert_nothing_drawn_outside_batches(client, pane_out)
      elsif ENV["SMOKE_REQUIRE_SYNC"] == "1"
        flunk "SMOKE_REQUIRE_SYNC=1, but this tmux took the fallback: #{diag(client, pane_out)}"
      end
    end

    private

    # One row that blinks: a `waiting` report on a worktree's folder. Its ◆ blinks every
    # BLINK_PERIOD pulses and, unlike a `thinking` dot over an idle pane, is never
    # downgraded to resting. The client stays on home, where the rows are drawn.
    def blink_a_row(pane)
      wait_until("the home sidebar lists the worktrees", timeout: 30, interval: 0.3) do
        capture(pane).include?("#{NAME}#{TREES - 1}")
      end
      wt = File.realpath(path("worktrees", "#{NAME}0"))
      FileUtils.mkdir_p(AgentState.state_dir)
      File.write(File.join(AgentState.state_dir, "smoke"), "waiting\t#{wt}\t#{Time.now.to_i}\n")
      wait_until("the ◆ shows on the home sidebar", timeout: 30, interval: 0.3) { capture(pane).match?(GLYPHS) }
    end

    # Both the pane (tmux 3.8's synchronized_output_flag format; an older tmux prints
    # nothing for it) and the client (its terminal features) must support sync output.
    def sync_branch?(pane)
      flag = tmux("display-message", "-p", "-t", pane, fmt("synchronized_output_flag")).strip
      %w[0 1].include?(flag) && client_features.split(",").include?("sync")
    end

    # Every row write (a cursor address to column 1) sits inside a batch; outside the
    # batches there are only terminal modes.
    def assert_rows_inside_batches(pane_out)
      assert_operator pane_out.scan(BATCH).size, :>=, 6, "the frames went out as batches: #{diag('', pane_out)}"
      outside = pane_out.gsub(BATCH, "")
      refute_match(/\e\[\d+;1H/, outside, "a row was drawn outside a batch: #{diag('', pane_out)}")
    end

    # Every row is written, then only the rest of it erased, so no row shows blank between
    # the two (a cleared row is just the erase).
    def assert_written_before_erased(pane_out)
      rows = pane_out.scan(/\e\[(\d+);1H((?:(?!\e\[\d+;\d+H).)*)/m)
      bad = rows.find { |_, raw| raw.start_with?("\e[K") && raw.delete_suffix("\e[?2026l") != "\e[K" }
      assert_nil bad, "row #{bad&.first} was erased before it was drawn: #{diag('', pane_out)}"
    end

    # The line diff: after the first frame, a blink frame sends the row that changed, not the
    # whole pane (a 3 s scan can touch a few more rows on one frame, hence the median).
    def assert_only_changed_rows_sent(pane_out)
      counts = pane_out.scan(BATCH).drop(1).map { |b| b.scan(/\e\[\d+;1H/).size }
      median = counts.sort[counts.size / 2]
      assert_operator median.to_i, :<=, 2, "rows per frame #{counts.inspect}: #{diag("", pane_out)}"
    end

    # The client stream: no text reaches the client outside a batch (modes and cursor
    # moves may).
    def assert_nothing_drawn_outside_batches(client, pane_out)
      drawn = client.gsub(BATCH, "").gsub(CSI, "").gsub(/[\x00-\x1f]/, "")
      assert_operator drawn.bytesize, :<=, 8, "text reached the client outside a batch: #{diag(client, pane_out)}"
    end

    # Changes between ◆ and ◇, in the order the frames drew them.
    def blinks(bytes)
      bytes.dup.force_encoding(Encoding::UTF_8).scrub.scan(GLYPHS).each_cons(2).count { |a, b| a != b }
    end

    def read(file) = File.exist?(file) ? File.binread(file) : "".b

    def tmux_version = tmux("-V").strip

    def client_features = tmux("display-message", "-p", fmt("client_termfeatures")).strip

    def diag(client, pane_out)
      stray = pane_out.gsub(BATCH, "")
      at = stray =~ /\e\[\d+;1H/ || 0
      "#{tmux_version}; client features=#{client_features}; pane batches=#{pane_out.scan(BATCH).size}; " \
        "client batches=#{client.scan(BATCH).size}; blinks=#{blinks(pane_out)}; " \
        "first stray pane bytes=#{stray[[at - 100, 0].max, 200].inspect}"
    end
  end
end
