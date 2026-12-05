# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # restart-stale's Remote Control layer: the RC menu parser (pinned by a real 2.1.336
  # capture), the off → restart → on cycle and its recovery rules, and how the worker orders
  # RC sessions. No real Claude: a FakeRCPane plays the pane, its sessions file and Claude's
  # answers (`/restart` refused while connected; `/remote-control` opening the menu on a
  # connected session and connecting a disconnected one at once).
  class RestartRcTest < SandboxTest
    FIXTURES = File.expand_path("fixtures/restart", __dir__)
    OLD = Gem::Version.new("2.1.335")
    NEW = Gem::Version.new("2.1.337")
    Menu = Restart::RemoteControl::Menu
    Pending = Restart::RemoteControl::Pending

    def setup
      super
      %w[CONFIRM RC_CONFIRM RC_OFF_CONFIRM].each { |k| ENV["SWITCHBOARD_RESTART_#{k}"] = "0" }
    end

    def teardown
      ENV.keys.grep(/\ASWITCHBOARD_RESTART_/).each { |k| ENV.delete(k) }
      super
    end

    def fixture = File.read(File.join(FIXTURES, "rc_menu_continue.txt"))

    # The real capture (as plain text) with the cursor on option `index`.
    def menu_at(index)
      Menu.plain(fixture).map do |l|
        name = l.sub(/\A {2}❯ /, "    ").strip.split(/\s{2,}/).first
        i = Menu::OPTIONS.index(name)
        i ? l.sub(/\A {2}(?:❯ | {2})/, i == index ? "  ❯ " : "    ") : l
      end.join("\n")
    end

    # --- the menu parser ---

    # Value: protects=keys go only to the known RC menu; fails_when=the parser misses the real
    # layout, or accepts a changed one (an extra or renamed option, two cursors, no footer);
    # why_new=new gate; seam=a real 2.1.336 capture; no_claim=other Claude versions
    def test_the_menu_reads_a_real_capture_and_refuses_any_change
      assert_equal({ options: Menu::OPTIONS, cursor: 2 }, Menu.parse(fixture))
      assert_equal 0, Menu.parse(menu_at(0))[:cursor]
      plain = Menu.plain(fixture).join("\n")
      {
        "extra option" => plain.sub("  ❯ Continue", "    Share session\n  ❯ Continue"),
        "renamed option" => plain.sub("Disconnect this session", "End this session"),
        "two disconnects" => plain.sub("    Show QR code", "    Disconnect this session"),
        "no cursor" => plain.sub("  ❯ Continue", "    Continue"),
        "no footer" => plain.sub("Esc to close", "")
      }.each { |what, screen| assert_equal :unrecognized, Menu.parse(screen), what }
      refute Menu.present?(plain.sub("  Remote Control\n", "  Something else\n")), "no heading"
    end

    def test_an_old_menu_above_a_live_dialog_authorizes_nothing
      screen = "#{fixture}\n  Do you want to allow this command?\n  ❯ 1. Yes\n    2. No\n"
      refute Menu.present?(screen)
      assert_equal :unrecognized, Menu.parse(screen)
    end

    def test_a_kept_capture_is_the_menu_alone_with_links_cut
      crop = Menu.crop(fixture)
      assert crop.start_with?("  Remote Control")
      refute_match(%r{https?://|session_}, crop)
      refute_includes crop, "Claude Code v", "nothing above the menu"
    end

    # --- one session's cycle ---

    # Claude in one pane, as RC sees it.
    class FakeRCPane
      attr_accessor :box, :status, :focused, :version, :bridge, :menu, :status_at, :connects, :alive, :keys, :menu_screen

      def initialize
        @box = ""
        @status = "idle"
        @focused = false
        @version = "2.1.335"
        @bridge = "bridge-1"
        @menu = nil # the cursor index while the RC menu is open
        @status_at = 0 # long ago: quiet
        @connects = true
        @alive = true
        @keys = []
      end

      def screen(test)
        return @menu_screen if @menu && @menu_screen
        return test.menu_at(@menu) if @menu

        rule = "─" * 60
        line = @box.empty? ? "❯ \e[2mTry \"refactor\"\e[0m" : "❯ #{@box}"
        auto = @box.start_with?("/") ? "  ❯ #{@box}          the command\n" : "\n"
        refusal = @refused ? "  Can't restart while Remote Control is connected.\n" : ""
        "older output\n#{refusal}#{auto}#{rule}\n#{line}\n#{rule}\n  ⏵⏵ auto mode on\n"
      end

      def type(text)
        @keys << [:literal, text]
        @box += text
        true
      end

      def press(*names)
        @keys << names
        names.each { |k| key(k) }
        true
      end

      def key(name)
        return menu_key(name) if @menu

        case name
        when "BSpace" then @box = @box[0...-1]
        when "Enter"
          case @box
          when "/restart" then @bridge ? (@refused = true) : (@version = "2.1.337")
          when "/remote-control"
            if @bridge
              @menu = 2
              @status = "waiting"
            elsif @connects
              @bridge = "bridge-2"
            end
          end
          @box = ""
        end
      end

      def menu_key(name)
        case name
        when "Up" then @menu = [@menu - 1, 0].max
        when "Escape" then close
        when "Enter"
          @bridge = nil if @menu.zero?
          close
        end
      end

      def close
        @menu = nil
        @status = "idle"
      end

      def entered = @keys.count { |k| k == ["Enter"] }

      def record
        { pid: 4242, proc_start: "start", status: @status, version: @version, bridge_id: @bridge,
          status_at: @status_at, kind: "interactive" }
      end
    end

    def entry
      Restart::Entry.new(pid: 4242, proc_start: "start", real: path("w"), label: "app/monitor", running: OLD,
                         target: NEW, pane: "%1", rc: true, binary: "/bin/claude")
    end

    def with_pane(fake, &blk)
      test = self
      current = ->(_) { fake.alive ? fake.record : nil }
      stubs = [
        [Restart::Claude, :current, current],
        [PaneKeys, :current, current],
        [Restart::Claude, :tty_of, ->(_) { "ttys001\n" }],
        [Restart::Claude, :foreground?, ->(*) { fake.alive }],
        [ProcessIdentity, :same?, ->(*) { fake.alive }],
        [ProcessIdentity, :identity, ->(*) { fake.alive ? :same : :different }],
        [Tmux, :panes_by_tty, lambda {
          { "ttys001" => { pane: "%1", focused: fake.focused, recent_input: false, last_input: 0, sessions: ["$0"],
                           in_mode: false, synchronized: false, width: 120 } }
        }],
        [Tmux, :capture_pane, ->(_) { fake.screen(test) }],
        [Tmux, :notify_everyone, ->(*, **) {}],
        [Tmux, :send_literal, ->(_, text) { fake.type(text) }],
        [Tmux, :send_keys, ->(_, *keys) { fake.press(*keys) }],
        [Restart, :pause, ->(_) {}]
      ]
      stubs.reverse.reduce(blk) { |inner, (recv, name, impl)| -> { stub_method(recv, name, impl, &inner) } }.call
    end

    # Visit until it settles (or n visits), the way the worker's passes would.
    def cycle(fake, n: 8, now: Time.now.to_i)
      result = nil
      with_pane(fake) do
        n.times do
          result = Restart::RemoteControl.visit(entry, now: now)
          break unless result == :waiting
        end
      end
      result
    end

    # Value: protects=an RC session ends restarted with RC back on, by the documented keys
    # only; fails_when=RC is left off, the restart never lands, or a key reaches the wrong
    # menu row; why_new=new layer; seam=FakeRCPane; no_claim=Claude's real timing
    def test_an_rc_session_is_turned_off_restarted_and_turned_back_on
      fake = FakeRCPane.new
      assert_equal :confirmed, cycle(fake)
      assert_equal "2.1.337", fake.version
      assert_equal "bridge-2", fake.bridge, "Remote Control is back, with a new bridge"
      assert_nil Pending.read(entry.key), "nothing left to recover"
      sequence = fake.keys.reject { |k| k.is_a?(Array) && k.first == :literal }
      assert_equal [["Enter"], ["Enter"], ["Up"], ["Up"], ["Enter"], ["Enter"], ["Enter"]], sequence,
                   "/restart refused, /remote-control, Up Up to Disconnect, Enter, /restart, /remote-control"
    end

    def test_a_session_used_remotely_just_now_is_left_alone
      fake = FakeRCPane.new
      fake.status_at = Time.now.to_i * 1000
      assert_equal :waiting, cycle(fake, n: 1)
      assert_empty fake.keys
    end

    # Value: protects=RC the owner turned off is never turned back on; fails_when=a session
    # whose RC went off before our Disconnect is reconnected after its restart; why_new=the
    # disconnect_sent rule; seam=FakeRCPane; no_claim=why the owner disconnected
    def test_rc_the_owner_turned_off_stays_off
      fake = FakeRCPane.new
      fake.bridge = nil
      with_pane(fake) { Pending.write(entry, "had_rc" => true, "disconnect_sent" => false) }
      assert_equal :confirmed, cycle(fake)
      assert_nil Pending.read(entry.key), "nothing of ours left to undo"
      assert_equal :confirmed, cycle(fake), "a later pass reconnects nothing"
      assert_nil fake.bridge
      refute(fake.keys.any? { |k| k == [:literal, "/remote-control"] })
    end

    def test_an_unrecognized_menu_gets_escape_only_and_keeps_a_cropped_capture
      fake = FakeRCPane.new
      fake.menu_screen = fixture.sub("Show QR code", "Share this session")
      result = nil
      with_pane(fake) do
        3.times do
          result = Restart::RemoteControl.visit(entry)
          break unless result == :waiting
        end
      end
      assert_equal :menu_unrecognized, result
      assert_includes fake.keys, ["Escape"]
      refute_includes fake.keys, ["Up"]
      assert_equal "bridge-1", fake.bridge, "RC was never touched"
      assert_nil Pending.read(entry.key)
      capture = File.join(Restart.dir, ".unrecognized", "#{entry.key}.txt")
      assert_equal 0o600, File.stat(capture).mode & 0o777
      refute_match(/session_|https?:/, File.read(capture))
    end

    def test_no_quiet_moment_after_rc_off_turns_it_back_on
      fake = FakeRCPane.new
      fake.bridge = nil
      now = Time.now.to_i
      with_pane(fake) { Pending.write(entry, "had_rc" => true, "disconnect_sent" => true, "rc_off_at" => now - 1900) }
      result = stub_method(Restart::Claude, :restart, ->(*, **) { :waiting }) { cycle(fake, n: 1, now: now) }
      assert_equal :restart_ceiling, result
      assert_equal "bridge-2", fake.bridge
    end

    def test_rc_that_wont_reconnect_is_reported_then_left_off_after_four_hours
      fake = FakeRCPane.new
      fake.bridge = nil
      fake.version = "2.1.337"
      fake.connects = false
      now = Time.now.to_i
      with_pane(fake) { Pending.write(entry, "had_rc" => true, "disconnect_sent" => true, "rc_off_at" => now - 1000) }
      assert_equal :rc_reconnect_failed, cycle(fake, n: 1, now: now)
      with_pane(fake) { Pending.write(entry, "rc_off_at" => now - 15_000) }
      assert_equal :rc_left_off, cycle(fake, n: 1, now: now)
    end

    def test_a_menu_a_crashed_run_left_open_is_closed_at_takeover
      fake = FakeRCPane.new
      fake.menu = 1
      fake.status = "waiting"
      with_pane(fake) do
        Pending.write(entry, "had_rc" => true, "disconnect_sent" => false)
        Restart::RemoteControl.take_over
      end
      assert_equal [["Escape"]], fake.keys
      assert_nil fake.menu
    end

    def test_an_interrupted_rc_off_is_named_only_while_no_worker_runs
      fake = FakeRCPane.new
      fake.bridge = nil
      with_pane(fake) do
        Pending.write(entry, "had_rc" => true, "disconnect_sent" => true)
        assert_equal ["app/monitor"], Restart::RemoteControl.orphans(false).map { |r| r["label"] }
        assert_empty Restart::RemoteControl.orphans(true)
        assert_match(/\[rc-off-interrupted\] app\/monitor .*type \/remote-control there/,
                     Restart::RemoteControl.orphan_line(Pending.all.first))
      end
    end

    # --- the worker's order ---

    def plain(pid, label) = Restart::Entry.new(pid: pid, proc_start: "s", label: label, running: OLD, target: NEW,
                                               pane: "%#{pid}", rc: false, binary: "/bin/claude")

    def rc(pid, label) = plain(pid, label).tap { |e| e.rc = true }

    # Value: protects=sessions without RC go first, RC ones one at a time, and a failed
    # reconnect stops touching other RC sessions; fails_when=two sessions are RC-off at once,
    # or RC work continues after a reconnect failed; why_new=new order; seam=stubbed visits;
    # no_claim=the RC keys themselves
    def test_rc_sessions_go_after_the_rest_one_at_a_time_and_stop_after_a_failed_reconnect
      left = [rc(1, "app/a-rc"), rc(2, "app/b-rc"), plain(3, "app/c")]
      visited = []
      Restart::Requests.write("sock", all: false)
      visit = lambda do |e, on_send: nil, **|
        visited << e.pid
        on_send&.call
        next :rc_reconnect_failed if e.pid == 1 && visited.count(1) == 1

        left.delete(e)
        :confirmed
      end
      t = 0.0
      result = stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        stub_method(Restart, :plan, ->(*, **) { Restart::Plan.new(stale: left.dup, skipped: [], current: 0, outside: 0, targets: [NEW]) }) do
          stub_method(Restart::Claude, :restart, visit) do
            stub_method(Restart::RemoteControl, :visit, visit) do
              Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 }, sleeper: ->(_) {})
            end
          end
        end
      end
      assert_equal :done, result
      assert_equal [3, 1, 1], visited, "plain first; then RC a; after its reconnect failed, only a again, b untouched"
      assert_empty Restart::Outcome.all, "its reconnect succeeded on the retry: nothing left to report"
    end
  end
end
