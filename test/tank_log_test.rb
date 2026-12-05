# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # tank.log: one line per event kind per process, bounded, scrubbed, and read back by
  # pane and boot for doctor's home tank row.
  class TankLogTest < SandboxTest
    def setup
      super
      TankLog.written.clear
    end

    def teardown
      TankLog.written.clear
      super
    end

    def log = TankSnapshot.log_path

    # Value: protects=doctor reading only the current tank's line, and one line per kind;
    # fails_when=last_for matches %1 inside %10, ignores boot, or a repeat error appends again;
    # why_new=TankLog had no test; seam=none; no_claim=the launcher's own printf lines (home_tank_test)
    def test_one_line_per_kind_read_back_by_exact_pane_and_boot
      TankLog.write(:error, code: "TANK_ERROR", pane: "%1", boot: 2, state: "still frame", cause: "boom")
      TankLog.write(:error, code: "TANK_ERROR", pane: "%1", boot: 2, state: "still frame", cause: "again")
      assert_equal 1, File.readlines(log).size, "a second error of the same kind writes nothing"

      TankLog.write(:preflight, code: "TANK_PREFLIGHT_FAILED", pane: "%10", boot: 2, state: "old code", cause: "rc=1")
      assert_includes TankLog.last_for("%1", 2), "cause=boom"
      assert_includes TankLog.last_for("%10", 2), "TANK_PREFLIGHT_FAILED"
      assert_nil TankLog.last_for("%1", 3), "an earlier boot's line is not this tank's"
      assert_nil TankLog.last_for("%2", 2)
    end

    # Value: protects=no home path or control bytes in the log, and the file staying bounded;
    # fails_when=clean stops mapping $HOME to ~ or stripping escapes, or the size cap is dropped;
    # why_new=TankLog had no test; seam=none; no_claim=concurrent writers
    def test_lines_are_scrubbed_and_the_file_is_bounded
      File.write(log, "x" * (TankLog::LIMIT + 1))
      TankLog.write(:error, code: "TANK_ERROR", pane: "%1", boot: 1, state: "s",
                            cause: "#{Dir.home}/x \e[31mred\n", detail: ["at #{Dir.home}/y.rb"])
      text = File.read(log)
      assert_operator text.bytesize, :<, 1024, "an oversized log is truncated before appending"
      refute_includes text, Dir.home
      refute_includes text, "\e"
      assert_includes text, "cause=~/x  [31mred"
      assert_includes text, "  at ~/y.rb"
      assert_equal TankLog::FIELD, TankLog.clean("a" * 1000).size
    end
  end
end
