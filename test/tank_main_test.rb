# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # `switchboard tank`'s entry point: everything is refused before the tty is touched,
  # and every way out restores the terminal.
  class TankMainTest < SandboxTest
    def main(*argv)
      out = StringIO.new
      err = StringIO.new
      code = Tank.main(argv, stdin: StringIO.new, stdout: out, stderr: err)
      [code, out.string, err.string]
    end

    def test_unknown_arguments_exit_2_with_usage
      code, _, err = main("--bogus")
      assert_equal 2, code
      assert_equal "switchboard tank: unknown argument '--bogus' (usage: switchboard tank [--check])\n", err
      assert_equal 2, main("--check", "extra").first
    end

    def test_help
      code, out, = main("--help")
      assert_equal 0, code
      assert_includes out, "usage: switchboard tank"
    end

    def test_check_passes_on_a_missing_snapshot_and_fails_on_an_unreadable_one
      assert_equal 0, main("--check").first
      File.write(TankSnapshot.path, "{")
      code, _, err = main("--check")
      assert_equal 1, code
      assert_match(/tank --check: snapshot unreadable at /, err)
    end

    def test_running_needs_a_tmux_pane_in_home
      ENV.delete("TMUX_PANE")
      code, _, err = main
      assert_equal 2, code
      assert_match(/needs a tmux pane/, err)

      ENV["TMUX_PANE"] = "%5"
      stub_method(Tmux, :session_of, ->(*) { "sb/app/x" }) do
        code, _, err = main
        assert_equal 2, code
        assert_equal "switchboard tank: runs in home's work pane (sb/home); this pane is %5 in sb/app/x. Try: switchboard home\n", err
      end
    ensure
      ENV.delete("TMUX_PANE")
    end

    def test_running_needs_a_foreground_tty
      ENV["TMUX_PANE"] = "%5"
      stub_method(Tmux, :session_of, ->(*) { Tmux::HOME }) do
        code, _, err = main
        assert_equal 2, code, "a non-tty stdin never tags a pane"
        assert_match(/foreground/, err)
      end
    ensure
      ENV.delete("TMUX_PANE")
    end

    def test_restore_emits_the_full_reset
      out = StringIO.new
      Tank::Terminal.restore(StringIO.new, out)
      assert_equal "\e[?2004l\e[0m\e[?25h\e[?1049l", out.string
    end

    def test_enter_hands_over_and_a_paste_never_does
      r, w = IO.pipe
      out = StringIO.new
      runner = Tank::Runner.new(pane: "%1", bin: nil, stdin: r, stdout: out)
      untagged = []
      stub_method(Tmux, :pane_option, ->(*) { nil }) do
        stub_method(Tmux, :untag_tank, ->(pane) { untagged << pane }) do
          w.write("\e[200~echo hi\r\e[201~")
          assert_nil runner.send(:read_input, 0.1), "a framed paste with a newline runs nothing"
          w.write("x")
          assert_nil runner.send(:read_input, 0.1), "another key only shows the hint"
          w.write("\r")
          assert_equal Tank::Runner::HANDOFF, runner.send(:read_input, 0.1)
        end
      end
      assert_equal ["%1"], untagged, "the pane is untagged before the shell starts"
      assert_includes out.string, Tank::Terminal::RESTORE
    ensure
      r&.close
      w&.close
    end

    # Value: protects=in the still frame a paste still never runs, even when its marker is split
    # across reads; fails_when=still() feeds without full: and releases the marker's Esc;
    # why_new=only the live loop was tested; seam=none; no_claim=a real terminal
    def test_a_split_paste_in_the_still_frame_opens_no_shell
      r, w = IO.pipe
      runner = Tank::Runner.new(pane: "%1", bin: nil, stdin: r, stdout: StringIO.new)
      result = nil
      handed = []
      stub_method(TankLog, :write, ->(*, **) {}) do
        stub_method(Tmux, :set_pane_option, ->(*) {}) do
          stub_method(Tmux, :pane_option, ->(*) { nil }) do
            stub_method(Tmux, :untag_tank, ->(pane) { handed << pane }) do
              stub_method(runner, :draw, ->(**) {}) do
                # Already buffered, so one 256-byte read ends on the paste marker's first byte.
                w.write("x" * 255 + "\e[200~echo hi\r\e[201~")
                t = Thread.new { result = runner.send(:still, RuntimeError.new("boom")) }
                sleep 0.3
                runner.instance_variable_set(:@stop, true)
                w.write("y")
                t.join(3)
              end
            end
          end
        end
      end
      assert_empty handed, "a pasted Enter never hands the pane to a shell"
      assert_equal 0, result, "the still frame ends on the stop"
    ensure
      r&.close
      w&.close
    end

    def test_enter_during_a_respawn_handshake_defers
      r, w = IO.pipe
      runner = Tank::Runner.new(pane: "%1", bin: nil, stdin: r, stdout: StringIO.new)
      stub_method(Tmux, :pane_option, ->(_pane, name) { name == "@sb_tank_respawn" ? "tok" : nil }) do
        stub_method(Tmux, :untag_tank, ->(*) { flunk "a pane about to respawn is never handed over" }) do
          w.write("\r")
          assert_nil runner.send(:read_input, 0.1)
        end
      end
    ensure
      r&.close
      w&.close
    end
  end
end
