# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # PaneKeys is shared by extending it, so a caller's hooks and stubs must reach every gate.
  # The gates themselves are covered through the rename worker in session_name_test.
  class PaneKeysTest < SandboxTest
    def test_a_caller_narrows_or_widens_the_statuses_a_key_may_go_to
      assert_equal %w[idle], PaneKeys.deliverable_statuses
      assert_equal %w[idle shell], SessionName::Claude.deliverable_statuses

      record = ->(status) { ->(_pid) { { status: status } } }
      stub_method(PaneKeys, :current, record.call("shell")) do
        refute PaneKeys.deliverable?(1), "a restart must never type into a session with a background shell"
      end
      stub_method(SessionName::Claude, :current, record.call("shell")) do
        assert SessionName::Claude.deliverable?(1), "a rename may"
      end
    end

    def test_a_stub_on_the_caller_reaches_the_shared_gates
      stub_method(SessionName::Claude, :foreground?, ->(_pid, _tty) { false }) do
        stub_method(ProcessIdentity, :same?, ->(_pid, _start) { true }) do
          refute SessionName::Claude.still_claude?(1, "start", "/dev/ttys001")
        end
      end
    end

    # Value: protects=every wait inside the shared settle loop goes through the caller's pause
    # hook, so the rename tests that stub SessionName.pause to inject a key mid-settle (and skip
    # real sleeps) still drive it; fails_when=Claude drops its pause override or poll_box calls
    # sleep directly; why_new=no existing test fails when the hook is removed (mutation-checked);
    # seam=none; no_claim=real sleep timing
    def test_the_shared_settle_loop_waits_through_the_callers_pause
      waits = []
      stub_method(Tmux, :capture_pane, ->(_pane) {}) do
        stub_method(SessionName, :pause, ->(secs) { waits << secs }) do
          assert_nil SessionName::Claude.settled_box("%1", "/rename x")
        end
      end
      assert_equal [PaneKeys::SETTLE] * PaneKeys::SETTLE_TRIES, waits
    end

    def test_every_caller_shares_one_lock_directory
      assert_equal PaneKeys.locks_dir, SessionName::Claude.locks_dir
      assert_equal File.join(SessionName::Outcome.dir, ".locks"), PaneKeys.locks_dir
    end
  end
end
