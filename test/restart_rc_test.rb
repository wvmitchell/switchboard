# frozen_string_literal: true

require "timeout"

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
      %w[CONFIRM RC_CONFIRM RC_OFF_CONFIRM RC_MENU_APPEAR].each { |k| ENV["SWITCHBOARD_RESTART_#{k}"] = "0" }
    end

    def teardown
      ENV.keys.grep(/\ASWITCHBOARD_RESTART_/).each { |k| ENV.delete(k) }
      Menu.captures.clear
      super
    end

    def fixture = File.read(File.join(FIXTURES, "rc_menu_continue.txt"))
    def fixture_346 = File.read(File.join(FIXTURES, "rc_menu_continue_2_1_346.txt"))

    # The 2.1.346 menu with its footer line replaced.
    def with_footer(footer)
      Menu.plain(fixture_346).join("\n").sub("↑/↓ to navigate · enter to select · esc to close", "  #{footer}")
    end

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
      refute Menu.closable?(screen)
      assert_equal :unrecognized, Menu.parse(screen)
    end

    # Value: protects=RC sessions restart again on 2.1.341+, whose footer is lowercase;
    # fails_when=the footer is matched by case and every RC restart ends menu_unrecognized;
    # why_new=the footer changed; seam=a real 2.1.346 capture; no_claim=later versions
    def test_the_lowercase_footer_is_the_known_menu
      assert_equal({ options: Menu::OPTIONS, cursor: 2 }, Menu.parse(fixture_346))
      assert Menu.present?(fixture_346)
      crop = Menu.crop(fixture_346)
      assert crop.start_with?("  Remote Control")
      assert crop.end_with?("esc to close"), "heading, options and footer"
      refute_match(%r{https?://|session_}, crop)
    end

    # Value: protects=no key reaches a dialog drawn under an old menu, even one whose own footer
    # reads like ours; fails_when=the footer alone decides, so Esc cancels the user's dialog;
    # why_new=the shape check; seam=real captures; no_claim=every dialog Claude draws
    def test_an_old_menu_above_a_dialog_with_its_own_esc_footer_gets_no_key
      [fixture, fixture_346].each do |menu|
        ["enter to confirm · esc to cancel", "esc to close"].each do |footer|
          screen = "#{menu}\n  Do you want to proceed?\n  ❯ 1. Yes\n    2. No\n\n  #{footer}\n"
          refute Menu.present?(screen), footer
          refute Menu.closable?(screen), footer
          assert_equal :unrecognized, Menu.parse(screen)
        end
        # A dialog with no option rows of its own: only the lines between options and footer tell.
        screen = "#{menu}\n  Name this session:\n  > draft\n\n  esc to close\n"
        refute Menu.present?(screen)
        refute Menu.closable?(screen)
      end
    end

    # Value: protects=a footer reworded again can still be closed, but never chosen from;
    # fails_when=an unknown footer gets Up or Enter, or a footer without Esc gets any key;
    # why_new=closable?; seam=FakeRCPane; no_claim=what a future footer says
    def test_an_unknown_footer_gets_esc_only_and_only_if_it_mentions_esc
      screen = with_footer("↑/↓ navigate · ⏎ choose · Esc dismiss")
      assert Menu.closable?(screen)
      refute Menu.present?(screen)
      assert_equal :unrecognized, Menu.parse(screen)
      fake = FakeRCPane.new
      fake.menu = 0
      fake.status = "waiting"
      fake.menu_screen = screen
      with_pane(fake) do
        refute Menu.key(entry, "Up")
        refute Menu.key(entry, "Enter", disconnect: true)
        assert Menu.key(entry, "Escape")
      end
      assert_equal [["Escape"]], fake.keys

      quiet = with_footer("q to quit")
      refute Menu.closable?(quiet)
      refute Menu.closable?(with_footer("↑/↓ to describe · enter to pick")), "esc inside a word isn't Esc"
      fake = FakeRCPane.new
      fake.menu = 0
      fake.status = "waiting"
      fake.menu_screen = quiet
      with_pane(fake) { refute Menu.key(entry, "Escape") }
      assert_empty fake.keys
    end

    # Value: protects=every path that closes a menu honours the unknown-footer rule;
    # fails_when=late, take_over or disconnect_pending press Esc on a footer without it, or
    # leave a closable menu open; why_new=closable? at each Esc site; seam=FakeRCPane
    def test_late_take_over_and_disconnect_pending_close_an_unknown_footer_only_with_esc
      { "Esc dismiss" => true, "q to quit" => false }.each do |footer, closes|
        fake = FakeRCPane.new
        fake.menu_screen = with_footer(footer)
        result = with_pane(fake) do
          Restart::RemoteControl.visit(entry) # /restart refused
          Restart::RemoteControl.visit(entry) # /remote-control: the menu, but not the known one
        end
        assert_equal :menu_unrecognized, result
        assert_equal closes, fake.keys.include?(["Escape"]), "late: #{footer}"
        refute_includes fake.keys, ["Up"]
        assert_equal "bridge-1", fake.bridge
        assert_includes File.read(Menu.take_capture(entry.key)), footer, "late keeps the screen"
        assert_equal !closes, Pending.read(entry.key)&.[]("menu_late") == true, "an open menu is left for take_over"

        fake = FakeRCPane.new
        fake.menu = 1
        fake.status = "waiting"
        fake.menu_screen = with_footer(footer)
        with_pane(fake) do
          Pending.write(entry, "had_rc" => true, "disconnect_sent" => false)
          Restart::RemoteControl.take_over
        end
        assert_equal closes ? [["Escape"]] : [], fake.keys, "take_over: #{footer}"

        fake = FakeRCPane.new
        fake.menu = 1
        fake.status = "waiting"
        fake.menu_screen = with_footer(footer)
        with_pane(fake) do
          Pending.write(entry, "had_rc" => true, "disconnect_sent" => true, "disconnect_at" => 0)
          Restart::RemoteControl.visit(entry)
        end
        assert_equal closes ? [["Escape"]] : [], fake.keys, "disconnect_pending: #{footer}"
        Pending.delete(entry.key)
      end
    end

    # Value: protects=Esc never reaches a menu without the known shape, nor a dialog under an old
    # menu, from take_over or disconnect_pending; fails_when=either Esc site checks less than the
    # shape; why_new=the shape gate at both sites; seam=FakeRCPane; no_claim=real dialogs' layouts
    def test_take_over_and_disconnect_pending_press_nothing_without_the_shape
      under = "#{fixture}\n  Do you want to proceed?\n  ❯ 1. Yes\n    2. No\n\n  esc to cancel\n"
      { "changed options" => fixture.sub("Show QR code", "Share this session"), "dialog under an old menu" => under }.each do |what, screen|
        [{ "had_rc" => true, "disconnect_sent" => false }, { "had_rc" => true, "disconnect_sent" => true, "disconnect_at" => 0 }].each do |row|
          fake = FakeRCPane.new
          fake.menu = 1
          fake.status = "waiting"
          fake.menu_screen = screen
          with_pane(fake) do
            Pending.write(entry, row)
            row["disconnect_sent"] ? Restart::RemoteControl.visit(entry) : Restart::RemoteControl.take_over
          end
          assert_empty fake.keys, "#{what}, #{row['disconnect_sent'] ? 'disconnect_pending' : 'take_over'}"
          Pending.delete(entry.key)
        end
      end
    end

    def test_late_with_no_menu_keeps_no_capture
      fake = FakeRCPane.new
      with_pane(fake) { assert_equal :menu_unrecognized, Menu.late(entry) }
      assert_nil Menu.take_capture(entry.key)
      refute File.exist?(File.join(Restart.dir, ".unrecognized", "#{entry.key}.txt"))
    end

    def test_a_kept_capture_is_the_menu_alone_with_links_cut
      crop = Menu.crop(fixture)
      assert crop.start_with?("  Remote Control")
      refute_match(%r{https?://|session_}, crop)
      refute_includes crop, "Claude Code v", "nothing above the menu"
    end

    # Value: protects=a screen with no menu shape keeps only the heading down to its last known
    # option row, links cut, never a dialog or conversation below; fails_when=the fallback keeps
    # lines past the menu (a command, a pasted secret); why_new=the no-shape fallback is new;
    # seam=none; no_claim=what a real unknown screen looks like (synthetic lines)
    def test_a_capture_with_no_menu_shape_keeps_only_menu_lines
      changed = Menu.plain(fixture).join("\n").sub("Show QR code", "Share this session")
      dialog = "\n  Do you want to run this?\n    curl -H 'Authorization: secret' https://x.test\n  ❯ 1. Yes\n"
      crop = Menu.crop(changed + dialog)
      assert crop.start_with?("  Remote Control")
      assert crop.end_with?("Continue"), "ends at the last known option"
      assert_includes crop, "Share this session"
      refute_match(/Authorization|Do you want|1\. Yes|https?:|session_/, crop)

      prose = (["  Remote Control"] + (1..30).map { |i| "    note #{i}" }).join("\n")
      assert_nil Menu.crop(prose), "a bare heading over conversation keeps nothing"
      far = (["  Remote Control"] + Array.new(Menu::CROP_LINES, "") + ["    Continue"]).join("\n")
      assert_nil Menu.crop(far), "an option row past the window isn't the menu's"
    end

    # --- one session's cycle ---

    # Claude in one pane, as RC sees it.
    class FakeRCPane
      attr_accessor :box, :status, :focused, :version, :bridge, :menu, :status_at, :connects, :alive, :keys, :menu_screen,
                    :accepts_restart, :drift, :restarts, :talk, :lag, :menu_late, :renew

      def initialize
        @box = ""
        @status = "idle"
        @focused = false
        @version = "2.1.335"
        @bridge = "bridge-1"
        @menu = nil # the cursor index while the RC menu is open
        @status_at = 0 # long ago: quiet
        @connects = true
        @restarts = true
        @at_disconnect = 0
        @alive = true
        @keys = []
      end

      def screen(test)
        return @menu_screen if @menu && @menu_screen
        if @menu
          if @stale&.last&.positive? # Claude hasn't redrawn since the key
            @stale[1] -= 1
            return test.menu_at(@stale.first)
          end
          @at_disconnect += 1 if @menu.zero?
          return test.menu_at(2) if @drift && @menu.zero? && @at_disconnect >= 2 # the cursor moved under us

          return test.menu_at(@menu)
        end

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
          when "/restart"
            if @bridge && !@accepts_restart
              @refused = true
            elsif @restarts
              @talk = "talk-new" if @renew # an empty conversation comes back under a new id
              @version = "2.1.337"
              @bridge = nil # a restart never brings RC back
            end
          when "/remote-control"
            if @bridge && @menu_late
              @late_menu = true # opens after our wait
            elsif @bridge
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
        when "Up"
          @stale = [@menu, @lag.to_i]
          @menu = [@menu - 1, 0].max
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
          status_at: @status_at, kind: "interactive", session_id: @talk || "talk-1" }
      end
    end

    def entry
      Restart::Entry.new(pid: 4242, proc_start: "start", real: path("w"), label: "app/monitor", running: OLD,
                         target: NEW, pane: "%1", rc: true, binary: "/bin/claude", session_id: "talk-1")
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

    # A changed option set isn't the menu's shape: no key at all, the screen kept for a fixture.
    def test_an_unrecognized_menu_gets_no_key_and_keeps_a_cropped_capture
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
      assert_equal [[:literal, "/restart"], ["Enter"], [:literal, "/remote-control"], ["Enter"]], fake.keys
      assert_equal "bridge-1", fake.bridge, "RC was never touched"
      assert Pending.read(entry.key)["menu_late"], "left for take_over, which also won't press"
      capture = File.join(Restart.dir, ".unrecognized", "#{entry.key}.txt")
      assert_includes File.read(capture), "Share this session"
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
        assert_equal ["app/monitor"], Restart::RemoteControl.orphans.map { |r| r["label"] }
        stub_method(Restart::Worker, :running, ->(_) { { "pid" => 1 } }) do
          assert_empty Restart::RemoteControl.orphans, "a worker on its server is finishing it"
        end
        assert_match(/\[rc-off-interrupted\] app\/monitor .*type \/remote-control there/,
                     Restart::RemoteControl.orphan_line(Pending.all.first))
      end
    end

    # Value: protects=a Disconnect press that never took gets one retry, then an outcome, and
    # RC is never reported off; fails_when=the retry loops forever, drops silently, or presses
    # without the menu; why_new=disconnect_pending had no test; seam=FakeRCPane; no_claim=why the press failed
    def test_a_disconnect_press_that_never_lands_is_retried_once_then_reported
      fake = FakeRCPane.new
      with_pane(fake) do
        Pending.write(entry, "had_rc" => true, "disconnect_sent" => true)
        assert_equal :waiting, Restart::RemoteControl.visit(entry), "no menu on screen: the press didn't take"
        row = Pending.read(entry.key)
        assert_equal [false, 1], [row["disconnect_sent"], row["disconnect_tries"]]
        Pending.write(entry, "disconnect_sent" => true) # the second press, equally lost
        assert_equal :menu_unrecognized, Restart::RemoteControl.visit(entry)
        assert_nil Pending.read(entry.key)
      end
      assert_equal "bridge-1", fake.bridge
      refute_includes fake.keys, ["Enter"]
    end

    # Value: protects=Disconnect is pressed only with the cursor on it and every key gated;
    # fails_when=Enter goes to Continue or Show QR code after Up fails to move, or keys go to a
    # pane in a tmux mode; why_new=Menu.disconnect failure paths had no test; seam=FakeRCPane;
    # no_claim=Claude's real menu timing
    def test_disconnect_is_never_pressed_off_the_row_or_through_a_blocked_pane
      # No redraw wait here: this test's cursor never moves. (A setup-wide 0 would break
      # test_a_menu_that_redraws_late_still_reaches_disconnect, whose fake redraws late.)
      ENV["SWITCHBOARD_RESTART_RC_MENU_REDRAW"] = "0"
      stuck = FakeRCPane.new
      stuck.menu = 2
      stuck.status = "waiting"
      def stuck.menu_key(name) = (name == "Escape" ? close : nil) # Up never moves the cursor
      with_pane(stuck) { assert_equal :menu_unrecognized, Menu.disconnect(entry, Time.now.to_i) }
      assert_equal [["Up"], ["Escape"]], stuck.keys, "a cursor that didn't move ends it at once"
      assert_equal "bridge-1", stuck.bridge
      assert_nil Pending.read(entry.key)
      assert File.exist?(File.join(Restart.dir, ".unrecognized", "#{entry.key}.txt"))

      blocked = FakeRCPane.new
      blocked.menu = 2
      blocked.status = "waiting"
      with_pane(blocked) do
        row = { pane: "%1", focused: false, recent_input: false, last_input: 0, sessions: ["$0"], in_mode: true,
                synchronized: false, width: 120 }
        stub_method(Tmux, :panes_by_tty, ->(*) { { "ttys001" => row } }) do
          assert_equal :menu_unrecognized, Menu.disconnect(entry, Time.now.to_i)
        end
      end
      assert_empty blocked.keys, "a pane in copy mode gets no key, not even Escape"
      assert_equal "bridge-1", blocked.bridge
    end

    # Value: protects=RC that goes off between our typing and our Enter is the owner's, never
    # reconnected; fails_when=rc_off leaves had_rc true so the restart that follows turns RC
    # back on; why_new=the had_rc false branch of rc_off had no test; seam=FakeRCPane;
    # no_claim=the race's real window
    def test_rc_that_goes_off_before_our_enter_is_not_reconnected
      fake = FakeRCPane.new
      def fake.type(text)
        @bridge = nil if text == "/remote-control" # the owner disconnects while we type
        super
      end
      with_pane(fake) do
        assert_equal :waiting, Restart::RemoteControl.visit(entry), "/restart refused first"
        assert_equal :waiting, Restart::RemoteControl.visit(entry), "then /remote-control, RC gone before Enter"
      end
      assert_equal false, Pending.read(entry.key)["had_rc"]
      assert_equal :confirmed, cycle(fake)
      assert_nil fake.bridge, "never reconnected"
      assert_equal 1, fake.keys.count { |k| k == [:literal, "/remote-control"] }
      assert_equal "2.1.337", fake.version
    end

    # Value: protects=the one notice naming every session left RC-off; fails_when=the notice
    # fires per session, or not at all; why_new=notify_left_off had no test; seam=stubbed visit
    # and Tmux.notify_everyone; no_claim=the notice's on-screen look
    def test_sessions_left_with_rc_off_get_one_notice_naming_all
      left = [rc(1, "app/a"), rc(2, "app/b")]
      # Both already RC-off by our hand (a crashed run): halting RC after one never strands the other.
      with_pane(FakeRCPane.new) { left.each { |e| Pending.write(e, ours("rc_off_at" => Time.now.to_i)) } }
      Restart::Requests.write("sock", all: false)
      notices = []
      visit = lambda do |e, **|
        left.delete(e)
        Pending.delete(e.key)
        :rc_left_off
      end
      t = 0.0
      stub_method(Tmux, :notify_everyone, ->(msg, **) { notices << msg }) do
        stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
          stub_method(Restart, :plan, ->(*, **) { Restart::Plan.new(stale: left.dup, skipped: [], current: 0, outside: 0, targets: [NEW]) }) do
            stub_method(Restart::RemoteControl, :visit, visit) do
              Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 }, sleeper: ->(_) {})
            end
          end
        end
      end
      assert_equal 1, notices.size
      assert_match(%r{app/a, app/b|app/b, app/a}, notices.first)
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

    # Value: protects=a Claude that someday accepts /restart with RC on still ends with RC on;
    # fails_when=the accepted restart drops RC and nothing reconnects it; why_new=the plan's
    # accepted-restart rule; seam=FakeRCPane's accepts_restart; no_claim=what Claude will do
    def test_an_accepted_restart_that_drops_rc_turns_it_back_on
      fake = FakeRCPane.new
      fake.accepts_restart = true
      assert_equal :confirmed, cycle(fake)
      assert_equal "2.1.337", fake.version
      assert_equal "bridge-2", fake.bridge
      refute_includes fake.keys, ["Up"], "no menu: RC was never turned off by hand"
      assert_nil Pending.read(entry.key)
    end

    def ours(fields = {}) = { "had_rc" => true, "disconnect_sent" => true }.merge(fields)

    # Value: protects=RC an owner turned off stays off even after they restarted it themselves;
    # fails_when=a reached session with had_rc but no Disconnect of ours is reconnected; why_new=
    # the reached branch checked had_rc alone; seam=FakeRCPane; no_claim=the owner's reasons
    def test_rc_the_owner_turned_off_stays_off_after_their_own_restart
      fake = FakeRCPane.new
      fake.bridge = nil
      fake.version = "2.1.337"
      with_pane(fake) { Pending.write(entry, "had_rc" => true, "disconnect_sent" => false) }
      assert_equal :confirmed, cycle(fake)
      assert_nil fake.bridge
      refute(fake.keys.any? { |k| k == [:literal, "/remote-control"] })
      assert_empty Restart::RemoteControl.orphans, "and doctor doesn't call it ours"
    end

    # Value: protects=RC goes back on before a failed restart is reported; fails_when=two
    # unconfirmed restarts end the session with RC still off; why_new=the RC-off restart path;
    # seam=FakeRCPane that ignores /restart; no_claim=why the restart failed
    def test_restarts_that_never_confirm_turn_rc_back_on_before_reporting
      fake = FakeRCPane.new
      fake.bridge = nil
      fake.restarts = false
      now = Time.now.to_i
      with_pane(fake) { Pending.write(entry, ours("rc_off_at" => now)) }
      results = []
      with_pane(fake) { 3.times { results << Restart::RemoteControl.visit(entry, now: now) } }
      assert_equal %i[waiting waiting restart_unconfirmed], results
      assert_equal "bridge-2", fake.bridge
      assert_nil Pending.read(entry.key)
    end

    def test_a_menu_still_up_after_our_enter_is_closed_and_tried_again
      fake = FakeRCPane.new
      fake.menu = 0
      fake.status = "waiting"
      now = Time.now.to_i
      with_pane(fake) { Pending.write(entry, "had_rc" => true, "disconnect_sent" => true, "disconnect_at" => now - 120) }
      result = with_pane(fake) { Restart::RemoteControl.visit(entry, now: now) }
      assert_equal :waiting, result
      assert_includes fake.keys, ["Escape"]
      assert_equal false, Pending.read(entry.key)["disconnect_sent"], "free to try again"
    end

    # Value: protects=Enter goes to Disconnect only if the final capture still shows it there;
    # fails_when=the cursor moves between our last read and Enter and Continue (or worse) is
    # pressed; why_new=the final menu gate checked presence only; seam=FakeRCPane drift;
    # no_claim=tmux redraw timing
    def test_enter_waits_for_the_final_capture_to_show_disconnect
      fake = FakeRCPane.new
      fake.drift = true
      with_pane(fake) do
        Restart::RemoteControl.visit(entry) # /restart refused
        Restart::RemoteControl.visit(entry) # /remote-control, Up Up, then the cursor drifts
      end
      menu_enters = fake.keys.drop_while { |k| k != ["Up"] }.count { |k| k == ["Enter"] }
      assert_equal 0, menu_enters, "no Enter inside the menu"
      assert_equal "bridge-1", fake.bridge
      assert_equal false, Pending.read(entry.key)["disconnect_sent"]
    end

    def test_a_session_whose_rc_we_turned_off_goes_first_and_a_stuck_prompt_keeps_it_going
      off = rc(1, "app/z-off")
      plain_one = plain(2, "app/a")
      with_pane(FakeRCPane.new) { Pending.write(off, ours("rc_off_at" => Time.now.to_i)) }
      left = [off, plain_one]
      visited = []
      Restart::Requests.write("sock", all: false)
      visit = lambda do |e, on_send: nil, **|
        visited << e.pid
        on_send&.call
        next :failed_send if e.pid == 1 && visited.count(1) == 1

        left.delete(e)
        Pending.delete(e.key)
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
      assert_equal [1, 1, 2], visited, "RC-off first, kept on after its stuck prompt, then the rest"
    end

    def test_recovery_reaches_an_rc_off_session_outside_workspaces
      outside = path("elsewhere")
      FileUtils.mkdir_p(outside)
      rec = { pid: 7, proc_start: "s7", cwd: outside, version: "2.1.337", kind: "interactive", bridge_id: nil, status: "idle" }
      e = Restart::Entry.new(pid: 7, proc_start: "s7", label: "x", running: OLD, target: NEW)
      Pending.write(e, ours)
      stubs = [
        [ClaudeSessions, :records, -> { [rec] }], [ProcessIdentity, :alive?, ->(_) { true }],
        [ProcessIdentity, :same?, ->(*) { true }], [Tmux, :panes_by_tty, -> { { "ttys007" => { pane: "%7" } } }],
        [Agents, :cwds_of, ->(_) { { 7 => outside } }], [PaneKeys, :tty_of, ->(_) { "ttys007" }],
        [Restart, :binary_of, ->(*) { "/bin/claude" }], [Restart, :installed, ->(_) { NEW }]
      ]
      plan = stubs.reverse.reduce(-> { Restart.plan({}) }) { |inner, (recv, name, impl)| -> { stub_method(recv, name, impl, &inner) } }.call
      assert_equal [7], plan.owed.map(&:pid), "not --all, on its target, but its RC is ours to bring back"
    end

    # Value: protects=while one session's RC is off, no other RC session is touched, even when
    # the RC-off one is the asker, and sessions without RC keep going; fails_when=a second RC
    # session is disconnected, or a failing reconnect starves everything else; why_new=order's
    # asker and rc_failed cases; seam=rc_off? stubbed; no_claim=the RC keys
    def test_an_rc_off_asker_still_goes_first_with_plain_sessions_beside_it
      asker = rc(1, "app/monitor")
      other_rc = rc(2, "app/b-rc")
      plain_one = plain(3, "app/c")
      initiator = { "pid" => 1, "proc_start" => "s" }
      order = stub_method(Restart::RemoteControl, :rc_off?, ->(e) { e.pid == 1 }) do
        Restart::Worker.order([asker, other_rc, plain_one], initiator, {})
      end
      assert_equal [1, 3], order.map(&:pid), "the RC-off asker, then sessions without RC; never the other RC session"
    end

    # Value: protects=a menu that redraws a beat after each Up still gets Disconnect pressed;
    # fails_when=the capture right after the key reads the old cursor and the run aborts;
    # why_new=Menu.disconnect read the screen once per key; seam=FakeRCPane lag; no_claim=real ms
    def test_a_menu_that_redraws_late_still_reaches_disconnect
      fake = FakeRCPane.new
      fake.lag = 2
      assert_equal :confirmed, cycle(fake)
      assert_equal "bridge-2", fake.bridge
    end

    # Value: protects=a menu opening after our wait doesn't stay over the user's prompt;
    # fails_when=Pending is dropped and nothing ever closes it; why_new=late(); seam=FakeRCPane;
    # no_claim=how late a real menu can be
    def test_a_menu_that_opens_after_the_wait_is_closed_by_the_next_worker
      fake = FakeRCPane.new
      fake.menu_late = true
      result = with_pane(fake) do
        Restart::RemoteControl.visit(entry) # /restart refused
        Restart::RemoteControl.visit(entry) # /remote-control: no menu in time
      end
      assert_equal :menu_unrecognized, result
      assert Pending.read(entry.key)["menu_late"], "kept for take_over"
      refute Pending.ours?(Pending.read(entry.key))
      fake.menu = 2 # it opened after all
      fake.status = "waiting"
      with_pane(fake) { Restart::RemoteControl.take_over }
      assert_nil fake.menu
      assert_equal "bridge-1", fake.bridge
    end

    # Value: protects=a slow disconnect stays ours; fails_when=the press is reset once the menu
    # closes and a late landing reads as the owner's, so RC is never turned back on;
    # why_new=disconnect_pending's window; seam=FakeRCPane; no_claim=bridge timing
    def test_a_disconnect_that_lands_late_is_still_ours
      fake = FakeRCPane.new
      now = Time.now.to_i
      with_pane(fake) { Pending.write(entry, ours("disconnect_at" => now - 20)) } # pressed, menu closed, RC on
      assert_equal :waiting, with_pane(fake) { Restart::RemoteControl.visit(entry, now: now) }
      assert Pending.ours?(Pending.read(entry.key)), "still inside the window: ours"
      fake.bridge = nil # it lands
      assert_equal :confirmed, cycle(fake, now: now)
      assert_equal "bridge-2", fake.bridge
    end

    # Value: protects=RC is never turned on for a conversation that isn't the one we disconnected;
    # fails_when=an in-process /resume during the reconnect gets RC; why_new=same_talk?;
    # seam=FakeRCPane session id; no_claim=Claude's ids
    def test_rc_isnt_turned_on_for_another_conversation
      fake = FakeRCPane.new
      fake.bridge = nil
      fake.version = "2.1.337"
      fake.talk = "talk-2"
      with_pane(fake) { Pending.write(entry, ours("rc_off_at" => Time.now.to_i)) }
      assert_equal :rc_left_off, with_pane(fake) { Restart::RemoteControl.visit(entry) }
      assert_nil fake.bridge
      refute(fake.keys.any? { |k| k == [:literal, "/remote-control"] })
    end

    # Value: protects=the refused probe isn't counted as a try at the update (no canary from it);
    # fails_when=on_send fires for a /restart Claude refused; why_new=rc_off_step; seam=FakeRCPane
    def test_a_refused_restart_is_no_try
      fake = FakeRCPane.new
      tries = 0
      with_pane(fake) { Restart::RemoteControl.visit(entry, on_send: -> { tries += 1 }) }
      assert_equal 0, tries
      assert Pending.read(entry.key)["refused"]
    end

    def test_an_older_refusal_above_our_command_isnt_this_one
      fake = FakeRCPane.new
      fake.accepts_restart = true
      screen = "  Can't restart while Remote Control is connected.\n❯ /restart\n"
      stub_method(Tmux, :capture_pane, ->(_) { screen }) do
        refute Restart::Claude.refused_on_screen?(entry, { bridge_id: "b" })
      end
      stub_method(Tmux, :capture_pane, ->(_) { "❯ /restart\n  Can't restart while Remote Control is connected.\n" }) do
        assert Restart::Claude.refused_on_screen?(entry, { bridge_id: "b" })
      end
    end

    # Value: protects=discovery failing never drops a session whose RC we turned off;
    # fails_when=no launcher or a failed probe skips it and RC stays off with no notice;
    # why_new=sort_into's skips came before the RC-off check
    def test_an_rc_off_session_is_owed_even_when_its_launcher_cant_be_probed
      ws = path("w")
      FileUtils.mkdir_p(ws)
      rec = { pid: 7, proc_start: "s7", cwd: ws, version: "2.1.335", kind: "interactive", bridge_id: nil, status: "idle" }
      e = Restart::Entry.new(pid: 7, proc_start: "s7", label: "x", running: OLD, target: NEW)
      Pending.write(e, ours)
      wt = Struct.new(:project, :display_name).new("app", "w")
      stubs = [
        [ClaudeSessions, :records, -> { [rec] }], [ProcessIdentity, :alive?, ->(_) { true }],
        [ProcessIdentity, :same?, ->(*) { true }], [Tmux, :panes_by_tty, -> { { "ttys007" => { pane: "%7" } } }],
        [Agents, :cwds_of, ->(_) { { 7 => ws } }], [PaneKeys, :tty_of, ->(_) { "ttys007" }],
        [Restart, :binary_of, ->(*) { "/bin/claude" }], [Restart, :installed, ->(_) {}]
      ]
      plan = stubs.reverse.reduce(-> { Restart.plan({ Paths.real_or_self(ws) => wt }) }) { |inner, (recv, name, impl)| -> { stub_method(recv, name, impl, &inner) } }.call
      assert_equal [7], plan.owed.map(&:pid)
      assert_equal NEW, plan.owed.first.target, "the target it was owed when RC went off, never its own version"
    end

    # Value: protects=an RC-off Outcome is reported while RC is off and cleared once it's back,
    # whatever the version; fails_when=holds? judges rc_left_off by version (cleared while RC is
    # still off) or keeps it after RC returns; why_new=holds?'s RC_OFF branch was only ever
    # stubbed; seam=none; no_claim=how RC came back
    def test_an_rc_off_outcome_holds_while_rc_is_off_whatever_the_version
      %i[rc_left_off rc_reconnect_failed].each do |kind|
        Restart::Outcome.record(entry, kind)
        row = Restart::Outcome.all.find { |o| o["kind"] == kind.to_s }
        stub_method(ProcessIdentity, :identity, ->(*) { :same }) do
          stub_method(PaneKeys, :current, ->(_) { { version: "2.1.337", bridge_id: nil } }) do
            assert Restart::Outcome.holds?(row), "#{kind}: on target, RC still off"
          end
          stub_method(PaneKeys, :current, ->(_) { { version: "2.1.335", bridge_id: "b" } }) do
            refute Restart::Outcome.holds?(row), "#{kind}: RC back on, even behind its target"
          end
        end
        stub_method(ProcessIdentity, :identity, ->(*) { :different }) { refute Restart::Outcome.holds?(row), "#{kind}: gone" }
        Restart::Outcome.forget(entry.key)
      end
    end

    # Value: protects=a refusal Claude doesn't print the way we expect still reads as refused
    # from the facts (RC on, version unmoved); fails_when=confirm's timeout returns :unconfirmed
    # with RC on, so the probe counts as a try and RC is never turned off; why_new=only the
    # on-screen refusal was tested; seam=none; no_claim=Claude's real refusal wording
    def test_a_refusal_without_its_line_on_screen_is_still_refused
      fake = FakeRCPane.new
      fake.accepts_restart = true # Enter on /restart prints nothing ...
      fake.restarts = false       # ... and changes nothing
      tries = 0
      result = with_pane(fake) { Restart::RemoteControl.visit(entry, on_send: -> { tries += 1 }) }
      assert_equal :waiting, result
      assert Pending.read(entry.key)["refused"]
      assert_equal 0, tries, "a refusal is no try at the update"
      assert_equal "bridge-1", fake.bridge
    end

    # Value: protects=RC turned back on is retried quietly before RECONNECT, not reported at the
    # first miss; fails_when=one slow reconnect reports rc_reconnect_failed and halts every other
    # RC session; why_new=only the past-RECONNECT branch was tested; seam=none; no_claim=bridge timing
    def test_a_young_reconnect_that_misses_waits_and_stays_ours
      fake = FakeRCPane.new
      fake.bridge = nil
      fake.version = "2.1.337"
      fake.connects = false
      now = Time.now.to_i
      with_pane(fake) { Pending.write(entry, ours("rc_off_at" => now - 100)) }
      assert_equal :waiting, cycle(fake, n: 1, now: now)
      assert Pending.ours?(Pending.read(entry.key)), "still ours to bring back"
    end

    # Value: protects=a crashed worker's successor finishes a session whose RC we turned off
    # even with no request waiting; fails_when=the idle guard ignores Pending and the successor
    # exits, leaving RC off; why_new=only the not-ours idle case was tested; seam=plan stubbed;
    # no_claim=who spawns the successor
    def test_a_worker_with_no_request_still_finishes_an_rc_off_session
      Pending.write(rc(1, "app/off"), ours("rc_off_at" => Time.now.to_i))
      planned = false
      plan = lambda do |*, **|
        planned = true
        Restart::Plan.new(stale: [], skipped: [], current: 0, outside: 0, targets: [NEW])
      end
      result = stub_method(Restart, :plan, plan) do
        Restart::Worker.run("sock", workspaces: -> { {} }, sleeper: ->(_) {})
      end
      assert planned, "it planned instead of exiting idle"
      assert_equal :done, result
    end

    # Value: protects=the start ceiling never abandons a session whose RC we turned off;
    # fails_when=the ceiling records start_ceiling and stops visiting it, so RC stays off;
    # why_new=pass's rc_off? exemption had no test; seam=stubbed visits; no_claim=RemoteControl's own clocks
    def test_the_start_ceiling_never_abandons_a_session_whose_rc_we_turned_off
      ENV["SWITCHBOARD_RESTART_CEILING"] = "3"
      off = rc(1, "app/off")
      Pending.write(off, ours("rc_off_at" => Time.now.to_i))
      left = [off]
      visits = 0
      Restart::Requests.write("sock", all: false)
      visit = lambda do |e, **|
        next :waiting if (visits += 1) < 6

        left.delete(e)
        Pending.delete(e.key)
        :confirmed
      end
      t = 0.0
      result = stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        stub_method(Restart, :plan, ->(*, **) { Restart::Plan.new(stale: left.dup, skipped: [], current: 0, outside: 0, targets: [NEW]) }) do
          stub_method(Restart::RemoteControl, :visit, visit) do
            Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 }, sleeper: ->(_) {})
          end
        end
      end
      assert_equal :done, result
      assert_equal 6, visits, "visited past the ceiling until RC was back"
      assert_empty Restart::Outcome.all
    end

    # Value: protects=a session left without RC stays reported as such whatever a later failure
    # records; fails_when=a give-up's worker_error overwrites rc_left_off and clears next run with
    # RC still off; why_new=Outcome.record overwrote; seam=none; no_claim=the notice text
    def test_rc_left_off_outranks_a_later_outcome_and_names_it
      e = rc(3, "app/monitor")
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do # RC still off
        Restart::Outcome.record(e, :rc_left_off)
        Restart::Outcome.record(e, :worker_error, "planning failed")
      end
      row = Restart::Outcome.read(e.key)
      assert_equal "rc_left_off", row["kind"]
      assert_equal "also: worker_error — planning failed", row["detail"]
      stub_method(Restart::Outcome, :holds?, ->(*) { false }) do # RC is back: the later kind stands
        Restart::Outcome.record(e, :worker_error)
      end
      assert_equal "worker_error", Restart::Outcome.read(e.key)["kind"]
    end

    def run_rc_worker(entries, result_for)
      visited = []
      Restart::Requests.write("sock", all: false)
      left = entries.dup
      visit = lambda do |e, on_send: nil, **|
        visited << e.pid
        r = result_for.call(e, visited)
        on_send&.call if %i[confirmed unconfirmed].include?(r)
        left.delete(e) if r == :confirmed
        r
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
      [result, visited]
    end

    # Value: protects=a menu_unrecognized line points at the screen this attempt kept, never an
    # older one; fails_when=the path is missing, or a session with no capture names another's;
    # why_new=Outcome capture key; seam=stubbed visits; no_claim=the capture's content
    def test_a_menu_unrecognized_outcome_names_only_its_own_capture
      a = rc(1, "app/a")
      b = rc(2, "app/b")
      kept = File.join(Restart.dir, ".unrecognized", "#{a.key}.txt")
      run_rc_worker([a, b], lambda { |e, visited|
        Menu.captures[e.key] = kept if e.pid == 1 && visited.count(1) == 1
        :menu_unrecognized
      })
      rows = Restart::Outcome.all.to_h { |o| [o["pid"], o] }
      assert_equal kept, rows[1]["capture"]
      assert kept.start_with?(Dir.home), "the sandbox keeps state under HOME"
      assert Restart::Outcome.line(rows[1]).end_with?("(its screen is in ~#{kept.delete_prefix(Dir.home)})"),
             "names the file it kept, home as ~"
      assert_nil rows[2]["capture"]
      refute_includes Restart::Outcome.line(rows[2]), "its screen is in"
      assert_empty Menu.captures, "taken once"
    end

    # Value: protects=with only RC sessions owed, the first one is the install's canary and the
    # rest wait for it; fails_when=a second RC session is touched before the first confirms;
    # why_new=canary tests used plain sessions only; seam=stubbed visits; no_claim=menu keys
    def test_an_all_rc_fleet_waits_on_its_first_rc_session
      a = rc(1, "app/a")
      b = rc(2, "app/b")
      result, visited = run_rc_worker([a, b], ->(e, v) { e.pid == 1 && v.count(1) < 3 ? :waiting : :confirmed })
      assert_equal :done, result
      assert_equal [1, 1, 1, 2], visited, "b only after a confirmed"
    end

    # Value: protects=a broken update on an RC canary stops the run before another phone session
    # loses RC; fails_when=the next RC session becomes the canary; why_new=canary rule on RC
    # sessions; seam=stubbed visits; no_claim=what RC does on failure (covered by the RC tests)
    def test_an_rc_canary_that_fails_stops_the_run
      a = rc(1, "app/a")
      b = rc(2, "app/b")
      result, visited = run_rc_worker([a, b], ->(*) { :unconfirmed })
      assert_equal :canary_failed, result
      refute_includes visited, 2
      assert_equal ["canary_failed"], Restart::Outcome.all.map { |o| o["kind"] }.uniq
    end

    # Value: protects=RC is never turned off where it couldn't be turned back on; fails_when=a
    # session whose sessions file lacks its conversation id is disconnected; why_new=rc_off's id
    # check; seam=FakeRCPane; no_claim=why the id is missing
    def test_rc_is_left_on_when_the_conversation_id_is_unknown
      fake = FakeRCPane.new
      fake.talk = ""
      with_pane(fake) { 3.times { Restart::RemoteControl.visit(entry) } }
      refute(fake.keys.any? { |k| k == [:literal, "/remote-control"] })
      assert_equal "bridge-1", fake.bridge
    end

    # Value: protects=an empty session restarted with RC gets RC back; fails_when=the new id
    # /restart gives an empty conversation reads as another conversation; why_new=restarted()
    def test_an_empty_conversation_restarted_under_a_new_id_gets_rc_back
      fake = FakeRCPane.new
      fake.renew = true
      assert_equal :confirmed, cycle(fake)
      assert_equal "bridge-2", fake.bridge
    end

    # Value: protects=a sessions file read that fails once doesn't give up on RC; fails_when=an
    # unreadable id reports rc_left_off and drops Pending; why_new=same_talk?'s nil
    def test_an_unreadable_session_waits_rather_than_leaving_rc_off
      fake = FakeRCPane.new
      fake.bridge = nil
      fake.version = "2.1.337"
      fake.talk = ""
      with_pane(fake) { Pending.write(entry, ours("rc_off_at" => Time.now.to_i, "session_id" => "talk-1")) }
      assert_equal :waiting, with_pane(fake) { Restart::RemoteControl.visit(entry) }
      assert Pending.ours?(Pending.read(entry.key))
      fake.talk = nil # readable again
      assert_equal :confirmed, with_pane(fake) { Restart::RemoteControl.visit(entry) }
      assert_equal "bridge-2", fake.bridge
    end

    # Value: protects=someone at the pane holds the reconnect without failing it (no RC halt);
    # fails_when=a held send past RECONNECT reports rc_reconnect_failed; why_new=rc_on's held case
    def test_a_held_reconnect_waits_instead_of_failing
      fake = FakeRCPane.new
      fake.bridge = nil
      fake.version = "2.1.337"
      now = Time.now.to_i
      with_pane(fake) { Pending.write(entry, ours("rc_off_at" => now - 1000, "session_id" => "talk-1")) }
      result = with_pane(fake) do
        stub_method(Restart::Claude, :send_command, ->(*, **) { :held }) { Restart::RemoteControl.visit(entry, now: now) }
      end
      assert_equal :held, result
    end

    def test_no_capture_is_kept_without_a_menu_on_screen
      fake = FakeRCPane.new
      with_pane(fake) { Menu.capture(entry, "older output\nsome of the conversation\n") }
      refute File.exist?(File.join(Restart.dir, ".unrecognized", "#{entry.key}.txt"))
    end

    # Value: protects=a left-off row lasts its day, and a failed read doesn't erase it; fails_when=
    # --check fails for the session's life, or one unreadable read deletes the notice; why_new=holds?
    def test_a_left_off_row_holds_a_day_and_through_an_unreadable_read
      row = { "kind" => "rc_left_off", "pid" => 1, "proc_start" => "s", "at" => Time.now.to_i }
      stub_method(ProcessIdentity, :identity, ->(*) { :same }) do
        stub_method(PaneKeys, :current, ->(_) { { bridge_id: nil } }) do
          assert Restart::Outcome.holds?(row)
          refute Restart::Outcome.holds?(row.merge("at" => Time.now.to_i - 90_000)), "a day on, the owner's choice"
        end
        stub_method(PaneKeys, :current, ->(_) {}) { assert Restart::Outcome.holds?(row), "alive, file unreadable: kept" }
      end
    end

    # Value: protects=a worker nobody asked for only finishes RC it turned off; fails_when=a late
    # worker restarts every stale session after the CLI said none would be; why_new=asked
    def test_a_worker_nobody_asked_for_only_finishes_rc_it_turned_off
      off = rc(1, "app/off")
      other = plain(2, "app/other")
      with_pane(FakeRCPane.new) { Pending.write(off, ours("rc_off_at" => Time.now.to_i)) }
      visited = []
      visit = lambda do |e, **|
        visited << e.pid
        Pending.delete(e.key)
        :confirmed
      end
      left = [off, other]
      t = 0.0
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        stub_method(Restart, :plan, ->(*, **) { Restart::Plan.new(stale: left.dup, skipped: [], current: 0, outside: 0, targets: [NEW]) }) do
          stub_method(Restart::Claude, :restart, visit) do
            stub_method(Restart::RemoteControl, :visit, visit) do
              Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 }, sleeper: ->(_) {})
            end
          end
        end
      end
      assert_equal [1], visited
    end

    # Value: protects=an install's canary in flight holds its install even after it gains RC;
    # fails_when=order leaves it out and a peer is sent /restart before it confirms; why_new=
    # trying from progress, inflight in order; seam=stubbed visits
    def test_a_canary_that_gains_rc_still_holds_its_install
      a = plain(1, "app/a")
      b = plain(2, "app/b")
      visited = []
      visit = lambda do |e, on_send: nil, **|
        visited << e.pid
        on_send&.call
        if e.pid == 1 && visited.count(1) == 1
          a.rc = true # RC came on after our first try
          next :unconfirmed
        end
        :confirmed
      end
      left = [a, b]
      Restart::Requests.write("sock", all: false)
      t = 0.0
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        stub_method(Restart, :plan, lambda { |*, **|
          Restart::Plan.new(stale: left.dup, skipped: [], current: 0, outside: 0, targets: [NEW]).tap { left.reject! { |e| visited.count(e.pid) >= (e.pid == 1 ? 2 : 1) } }
        }) do
          stub_method(Restart::Claude, :restart, visit) do
            stub_method(Restart::RemoteControl, :visit, visit) do
              Timeout.timeout(20) { Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 }, sleeper: ->(_) {}) } # a stall fails, not hangs
            end
          end
        end
      end
      assert_equal [1, 1, 2], visited, "b waits for a, which gained RC, to confirm"
    end

    # Value: protects=RC is never turned on for a conversation /resume'd into while RC was off;
    # fails_when=the restart adopts the other conversation's id and reconnects it; why_new=the
    # conversation check before /restart; seam=FakeRCPane; no_claim=Claude's ids
    def test_a_resume_while_rc_is_off_is_left_off_not_restarted
      fake = FakeRCPane.new
      fake.bridge = nil
      with_pane(fake) { Pending.write(entry, ours("rc_off_at" => Time.now.to_i, "session_id" => "talk-1")) }
      fake.talk = "talk-other"
      assert_equal :rc_left_off, with_pane(fake) { Restart::RemoteControl.visit(entry) }
      assert_nil fake.bridge
      refute(fake.keys.any? { |k| k.first == :literal })
    end

    def test_a_left_off_merge_keeps_its_day
      e = rc(3, "app/monitor")
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        Restart::Outcome.record(e, :rc_left_off)
        first = Restart::Outcome.read(e.key)["at"]
        sleep 1.1 # gstack-timing-ok: the merged row must keep the first "at", one second apart
        Restart::Outcome.record(e, :worker_error)
        assert_equal first, Restart::Outcome.read(e.key)["at"]
      end
    end

    # Value: protects=an install's canary left with RC off after its restart failed still stops the
    # run; fails_when=rc_left_off is exempt from the canary stop and the update spreads;
    # why_new=settle's rc_left_off case; seam=stubbed visits
    def test_a_canary_left_rc_off_short_of_its_target_stops_the_run
      a = rc(1, "app/a")
      b = rc(2, "app/b")
      stub_method(Restart::Claude, :reached?, ->(*) { false }) do
        result, visited = run_rc_worker([a, b], lambda { |e, v|
          next :unconfirmed if v.count(e.pid) == 1
          :rc_left_off
        })
        assert_equal :canary_failed, result
        refute_includes visited, 2
      end
    end

    # Value: protects=while one session's RC is off by our hand no other RC is touched, even a
    # canary that gained RC; fails_when=two sessions are left without RC at once; why_new=held
    def test_no_other_rc_is_touched_while_one_is_off
      off = rc(1, "app/off")
      canary = plain(2, "app/canary")
      with_pane(FakeRCPane.new) { Pending.write(off, ours("rc_off_at" => Time.now.to_i)) }
      visited = []
      visit = lambda do |e, on_send: nil, **|
        visited << e.pid
        on_send&.call if e.pid == 2 # the canary in flight is the other session
        if e.pid == 2 && visited.count(2) == 1
          canary.rc = true # RC came on while its restart is still in flight
          next :waiting
        end
        Pending.delete(e.key) if e.pid == 1 && visited.count(1) >= 2
        e.pid == 1 && visited.count(1) < 2 ? :waiting : :confirmed
      end
      left = [off, canary]
      Restart::Requests.write("sock", all: false)
      t = 0.0
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        stub_method(Restart, :plan, lambda { |*, **|
          Restart::Plan.new(stale: left.dup, skipped: [], current: 0, outside: 0, targets: [NEW]).tap { left.reject! { |e| visited.count(e.pid) >= 2 } }
        }) do
          stub_method(Restart::Claude, :restart, visit) do
            stub_method(Restart::RemoteControl, :visit, visit) do
              @run_result = Timeout.timeout(20) { Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 }, sleeper: ->(_) {}) }
            end
          end
        end
      end
      assert_equal :done, @run_result
      first_rc_canary = visited.each_index.find { |i| visited[i] == 2 && i.positive? && visited[0...i].count(2) >= 1 }
      off_done = visited.each_index.select { |i| visited[i] == 1 }.last
      assert first_rc_canary.nil? || first_rc_canary > off_done, "the canary's RC waits for the RC-off session: #{visited.inspect}"
    end

    def hold_worker(plan_for, visit)
      Restart::Requests.write("sock", all: false)
      t = 0.0
      stub_method(Restart::Requests, :socket, -> { "sock" }) do
        stub_method(ProcessIdentity, :identity, ->(*) { :same }) do
          stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
            stub_method(Restart, :plan, ->(*, **) { plan_for.call }) do
              stub_method(Restart::Claude, :restart, visit) do
                stub_method(Restart::RemoteControl, :visit, visit) do
                  Timeout.timeout(20) { Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 }, sleeper: ->(_) {}) }
                end
              end
            end
          end
        end
      end
    end

    def hold!(e) = stub_method(Restart::Requests, :socket, -> { "sock" }) { with_pane(FakeRCPane.new) { Pending.write(e, ours("rc_off_at" => Time.now.to_i)) } }

    # Value: protects=a run that has to stop first brings back RC it turned off; fails_when=
    # another install's failed canary ends the run with a phone session still disconnected;
    # why_new=the stop hold; seam=stubbed visits; no_claim=the RC keys themselves
    def test_a_failed_canary_elsewhere_still_brings_back_rc_first
      held = Restart::Entry.new(pid: 1, proc_start: "s", label: "app/phone", running: OLD, target: NEW, pane: "%1", rc: true,
                                binary: "/other/claude", session_id: "talk-1")
      canary = plain(2, "app/b")
      hold!(held)
      visited = []
      visit = lambda do |e, on_send: nil, **|
        visited << e.pid
        if e.pid == 2
          on_send&.call
          next :unconfirmed
        end
        next :waiting if visited.count(1) < 3

        Pending.delete(e.key)
        :confirmed
      end
      result = hold_worker(-> { Restart::Plan.new(stale: [held, canary], skipped: [], current: 0, outside: 0, targets: [NEW]) }, visit)
      assert_equal :canary_failed, result
      assert_equal 3, visited.count(1), "the RC-off session was finished before the run stopped"
      assert_nil Pending.read(held.key)
    end

    # Value: protects=RC we turned off stays owed when a plan can't place its session; fails_when=
    # one bad lsof or sessions-file read drops it and the worker exits :done; why_new=held_entries
    def test_rc_we_turned_off_stays_owed_when_the_plan_misses_it
      held = Restart::Entry.new(pid: 1, proc_start: "s", label: "app/phone", running: OLD, target: NEW, pane: "%1", rc: true,
                                session_id: "talk-1")
      hold!(held)
      visited = []
      visit = lambda do |e, **|
        visited << e.pid
        Pending.delete(e.key)
        :confirmed
      end
      result = hold_worker(-> { Restart::Plan.new(stale: [], skipped: [], current: 0, outside: 0, targets: [NEW]) }, visit)
      assert_equal :done, result
      assert_equal [1], visited
    end

    # Value: protects=giving up on one session's RC touches no other session's; fails_when=
    # rc_left_off lets the run go on to disconnect the next RC session; why_new=the halt
    def test_rc_given_up_on_halts_other_rc_work
      a = rc(1, "app/a")
      b = rc(2, "app/b")
      visited = []
      visit = lambda do |e, **|
        visited << e.pid
        :rc_left_off
      end
      result = hold_worker(-> { Restart::Plan.new(stale: [a, b].reject { |e| visited.include?(e.pid) }, skipped: [], current: 0, outside: 0, targets: [NEW]) }, visit)
      assert_equal :done, result
      assert_equal [1], visited, "b's RC is never touched"
    end

    def test_a_bare_claude_with_two_installs_is_skipped_by_name
      ws = path("w2")
      FileUtils.mkdir_p(ws)
      rec = { pid: 7, proc_start: "s7", cwd: ws, version: "2.1.335", kind: "interactive", bridge_id: nil, status: "idle" }
      wt = Struct.new(:project, :display_name).new("app", "w2")
      stubs = [
        [ClaudeSessions, :records, -> { [rec] }], [ProcessIdentity, :alive?, ->(_) { true }],
        [ProcessIdentity, :same?, ->(*) { true }], [Tmux, :panes_by_tty, -> { { "ttys007" => { pane: "%7" } } }],
        [Agents, :cwds_of, ->(_) { { 7 => ws } }], [PaneKeys, :tty_of, ->(_) { "ttys007" }],
        [Restart, :binary_of, ->(*) { :ambiguous }]
      ]
      plan = stubs.reverse.reduce(-> { Restart.plan({ Paths.real_or_self(ws) => wt }) }) { |inner, (recv, name, impl)| -> { stub_method(recv, name, impl, &inner) } }.call
      assert_equal [:skipped_ambiguous_launcher], plan.skipped.map(&:reason)
    end
  end
end
