# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

module Switchboard
  # Boot: the headless start's order and outcomes, with tmux and the restore faked.
  # The real server is the smoke layer's (test/smoke/boot_smoke_test.rb).
  class BootTest < SandboxTest
    def setup
      super
      @home = false        # does sb/home exist
      @sidebar = true      # does home's sidebar come up
      @created = []
      @order = []
      @pending = false
      @locked = false
    end

    def fake
      s = self
      stub_method(Boot, :tmux_on_path?, -> { true }) do
        stub_method(Boot, :size_windows, -> { s.order << :size }) do
          stub_method(Tmux, :has_session?, ->(_n) { s.home? }) do
            stub_method(Tmux, :ensure_session, lambda { |name, _dir, command: nil, size: nil|
              s.created << [name, size]
              s.order << :home
              s.home!
              true
            }) do
              stub_method(Tmux, :ensure_sidebar, ->(_n) { s.order << :sidebar }) do
                stub_method(Tmux, :window_sidebar_pane, ->(_n) { s.sidebar? ? "%9" : nil }) do
                  stub_method(Tmux, :server_identity, -> { "1-2" }) do
                    stub_method(Restore, :previous, ->(*) { s.pending? ? ["f", {}] : nil }) do
                      stub_method(Restore, :lock_free?, -> { !s.locked? }) do
                        stub_method(Restore, :spawn, lambda { |mode|
                          s.order << [:restore, mode]
                          s.lock!
                        }) { yield }
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end

    attr_reader :created, :order

    def home? = @home
    def home! = (@home = true)
    def sidebar? = @sidebar
    def pending? = @pending
    def locked? = @locked
    def lock! = (@locked = true)

    def boot(origin = :login_item)
      out = StringIO.new
      err = StringIO.new
      code = Boot.run(origin: origin, out: out, err: err, sleeper: ->(_) {})
      [code, out.string, err.string]
    end

    # Value: protects=the restore is queued (and holds its lock) before home's sidebar starts, so the sidebar can't start a run that doesn't wait for the network (G4); fails_when=the sidebar is added first; why_new=new; seam=fake tmux and restore; no_claim=real process timing (smoke)
    def test_a_cold_boot_queues_the_restore_before_homes_sidebar
      @pending = true
      fake do
        code, out, = boot
        assert_equal 0, code
        assert_equal [:home, :size, [:restore, :boot], :sidebar], order
        assert_equal [[Tmux::HOME, Boot::SIZE]], created
        assert_match(/switchboard started; bringing back what was running/, out)
        assert_equal({ "origin" => "login_item", "outcome" => "started", "restore" => "queued", "server" => "1-2" },
                     BootStatus.read.slice("origin", "outcome", "restore", "server"))
      end
    end

    def test_nothing_pending_starts_home_alone
      fake do
        assert_equal 0, boot.first
        assert_equal %i[home size sidebar], order
        assert_equal "nothing_pending", BootStatus.read["restore"]
      end
    end

    # Value: protects=boot on a running switchboard leaves it alone but still queues a pending restore, so a manual boot after a timeout retries (D8); fails_when=already-running returns before checking; why_new=new; seam=fake; no_claim=none
    def test_already_running_still_queues_a_pending_restore
      @home = true
      @pending = true
      fake do
        code, out, = boot(:manual)
        assert_equal 0, code
        assert_equal [[:restore, :boot]], order
        assert_match(/already running/, out)
        assert_equal "already_running", BootStatus.read["outcome"]
      end
    end

    # Value: protects=a restore that started and finished between two looks at its lock still counts as queued (CI caught it); fails_when=boot only checks the lock; why_new=a fast run reported spawn_failed; seam=fake restore whose lock is never seen held; no_claim=none
    def test_a_restore_that_finished_before_boot_looked_still_counts
      @pending = true
      s = self
      fake do
        stub_method(Restore, :spawn, lambda { |_mode|
          s.order << :restore
          s.instance_variable_set(:@pending, false) # it ran: the earlier set is spent, the lock free again
        }) do
          code, out, = boot
          assert_equal 0, code
          assert_match(/bringing back what was running/, out)
        end
      end
    end

    def test_a_running_restore_is_left_to_finish
      @home = true
      @pending = true
      @locked = true
      fake do
        boot
        assert_empty order
        assert_equal "running", BootStatus.read["restore"]
      end
    end

    # Value: protects=home without its sidebar is a failed boot, not a green one (Codex high on D9); fails_when=only has-session is checked; why_new=new; seam=fake; no_claim=none
    def test_a_sidebar_that_never_comes_up_fails_the_boot
      @sidebar = false
      @pending = true
      fake do
        code, _, err = boot
        assert_equal 1, code
        assert_match(/\[boot-failed\] home's sidebar didn't start; changed: a restore was queued/, err)
        assert_equal "failed", BootStatus.read["outcome"]
      end
    end

    def test_no_tmux_fails_before_anything
      stub_method(Boot, :tmux_on_path?, -> { false }) do
        code, _, err = boot
        assert_equal 1, code
        assert_match(/\[boot-failed\] tmux isn't on PATH/, err)
      end
    end

    # Value: protects=a manual boot doesn't overwrite what the login item last did, the result nobody saw (G9); fails_when=boot.json is one flat record; why_new=new; seam=none; no_claim=none
    def test_a_manual_boot_keeps_the_login_items_result
      BootStatus.write("origin" => "login_item", "outcome" => "failed", "at" => 1)
      BootStatus.write("origin" => "manual", "outcome" => "started", "at" => 2)
      assert_equal "failed", BootStatus.last_login["outcome"]
      BootStatus.write("origin" => "manual", "outcome" => "started", "at" => 3)
      assert_equal 1, BootStatus.last_login["at"]
      BootStatus.write("origin" => "login_item", "outcome" => "started", "at" => 4)
      assert_equal 4, BootStatus.last_login["at"]
      assert_nil BootStatus.read["last_login"]
    end
  end
end
