# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # restart-stale: discovery (which sessions are behind, against which launcher), the typing
  # rule (PaneKeys' gates plus the highlighted autocomplete row), the worker's ordering and
  # Outcomes, and the CLI's exit contract. No real Claude or tmux: a FakePane stands in for
  # the pane and its sessions file, and the autocomplete row is pinned by a real capture.
  class RestartTest < SandboxTest
    FIXTURES = File.expand_path("fixtures/restart", __dir__)
    OLD = Gem::Version.new("2.1.335")
    NEW = Gem::Version.new("2.1.337")

    def setup
      super
      ENV["SWITCHBOARD_RESTART_CONFIRM"] = "0"
    end

    def teardown
      ENV.delete("SWITCHBOARD_RESTART_CONFIRM")
      ENV.delete("SWITCHBOARD_RESTART_CEILING")
      super
    end

    # One Claude pane and its sessions file. Typing a `/` command opens the autocomplete
    # above the box with `highlight` on its first row; Enter on `/restart` re-execs it
    # (`restarts`: the version moves) unless `restarts` is false.
    class FakePane
      attr_accessor :box, :status, :focused, :version, :bridge, :highlight, :restarts, :alive, :keys

      def initialize(pid: 4242)
        @pid = pid
        @box = ""
        @status = "idle"
        @focused = false
        @version = "2.1.335"
        @bridge = nil
        @highlight = nil
        @restarts = true
        @alive = true
        @keys = []
      end

      def screen
        rule = "\e[38;2;136;136;136m#{'─' * 60}"
        line = @box.empty? ? "\e[39m❯ \e[2mTry \"refactor <filepath>\"\e[0m" : "\e[39m❯ #{@box}"
        menu = if @box.start_with?("/")
                 top = @highlight || @box
                 "  ❯ #{top}          Restart on 2.1.337 and keep this session\n    /deep-research   research\n"
               else
                 "\n"
               end
        "older output\n#{menu}#{rule}\n#{line}\n#{rule}\n  ⏵⏵ auto mode on\n"
      end

      def type(text)
        @keys << [:literal, text]
        @box += text
        true
      end

      def press(*keys)
        @keys << keys
        keys.each do |k|
          case k
          when "BSpace" then @box = @box[0...-1]
          when "Enter"
            @version = "2.1.337" if @box == "/restart" && (@highlight.nil? || @highlight == "/restart") && @restarts
            @box = ""
          end
        end
        true
      end

      def entered? = @keys.any? { |k| k == ["Enter"] }

      def record
        { pid: @pid, proc_start: "start", status: @status, version: @version, bridge_id: @bridge, kind: "interactive" }
      end
    end

    def entry(pid: 4242, label: "app/one")
      Restart::Entry.new(pid: pid, proc_start: "start", real: path("worktrees", "app", label.split("/").last),
                         label: label, running: OLD, target: NEW, pane: "%1", rc: false)
    end

    def with_pane(fake, &blk)
      stubs = [
        [Restart::Claude, :current, ->(_) { fake.alive ? fake.record : nil }],
        [PaneKeys, :current, ->(_) { fake.alive ? fake.record : nil }],
        [Restart::Claude, :tty_of, ->(_) { "ttys001\n" }],
        [Restart::Claude, :foreground?, ->(*) { fake.alive }],
        [ProcessIdentity, :same?, ->(*) { fake.alive }],
        [ProcessIdentity, :identity, ->(*) { fake.alive ? :same : :different }],
        [Tmux, :panes_by_tty, lambda {
          { "ttys001" => { pane: "%1", focused: fake.focused, recent_input: false, last_input: 0, sessions: ["$0"],
                           in_mode: false, synchronized: false, width: 120 } }
        }],
        [Tmux, :capture_pane, ->(_) { fake.screen }],
        [Tmux, :notify_everyone, ->(*, **) {}],
        [Tmux, :send_literal, ->(_, text) { fake.type(text) }],
        [Tmux, :send_keys, ->(_, *keys) { fake.press(*keys) }],
        [Restart, :pause, ->(_) {}]
      ]
      stubs.reverse.reduce(blk) { |inner, (recv, name, impl)| -> { stub_method(recv, name, impl, &inner) } }.call
    end

    # --- the highlighted autocomplete row ---

    # Value: protects=Enter only runs our command; fails_when=the row reader misses the real
    # layout (Enter would never go) or reads a non-highlighted row; why_new=new gate;
    # seam=a real 2.1.336 capture; no_claim=other Claude versions
    def test_the_highlighted_row_reads_a_real_capture
      screen = File.read(File.join(FIXTURES, "box_restart_autocomplete.txt"))
      assert_equal "/restart", Restart::Claude.highlighted(screen)
      assert_equal [:text, "/restart"], PaneKeys::Box.parse(screen), "the box still reads with the menu open"
    end

    def test_no_highlighted_row_or_two_of_them_is_no_answer
      fake = FakePane.new
      assert_nil Restart::Claude.highlighted(fake.screen), "no menu"
      fake.box = "/restart"
      two = fake.screen.sub("    /deep-research", "  ❯ /deep-research")
      assert_nil Restart::Claude.highlighted(two)
    end

    # --- one session ---

    def test_an_idle_session_gets_restart_and_confirms_by_its_version
      fake = FakePane.new
      sent = false
      result = with_pane(fake) { Restart::Claude.restart(entry, on_send: -> { sent = true }) }
      assert_equal :confirmed, result
      assert_equal [[:literal, "/restart"], ["Enter"]], fake.keys
      assert sent, "the attempt is counted before Enter"
    end

    # Value: protects=Enter never runs a different command; fails_when=a competing prefix
    # command ranks first and Enter runs it; why_new=the plan's autocomplete gate;
    # seam=FakePane's menu; no_claim=Claude's ranking
    def test_another_highlighted_command_backs_out_without_enter
      fake = FakePane.new
      fake.highlight = "/restart-foo"
      result = with_pane(fake) { Restart::Claude.restart(entry) }
      assert_equal :waiting, result
      refute fake.entered?
      assert_equal "", fake.box, "our text came back out"
    end

    def test_busy_shell_or_a_dialog_types_nothing
      %w[busy shell waiting].each do |status|
        fake = FakePane.new
        fake.status = status
        assert_equal :waiting, with_pane(fake) { Restart::Claude.restart(entry) }, status
        assert_empty fake.keys, status
      end
    end

    def test_remote_control_on_or_someone_at_the_pane_types_nothing
      fake = FakePane.new
      fake.bridge = "bridge-1"
      assert_equal :rc, with_pane(fake) { Restart::Claude.restart(entry) }
      fake = FakePane.new
      fake.focused = true
      assert_equal :held, with_pane(fake) { Restart::Claude.restart(entry) }
      assert_empty fake.keys
    end

    def test_a_draft_in_the_box_is_never_touched
      fake = FakePane.new
      fake.box = "half a thought"
      assert_equal :waiting, with_pane(fake) { Restart::Claude.restart(entry) }
      assert_empty fake.keys
    end

    def test_a_version_that_never_moves_is_unconfirmed_and_one_that_already_moved_is_done
      fake = FakePane.new
      fake.restarts = false
      assert_equal :unconfirmed, with_pane(fake) { Restart::Claude.restart(entry) }
      fake = FakePane.new
      fake.version = "2.1.337"
      assert_equal :confirmed, with_pane(fake) { Restart::Claude.restart(entry) }
      assert_empty fake.keys, "restarted by hand meanwhile: no keys"
    end

    def test_a_session_that_exits_after_enter_is_lost
      fake = FakePane.new
      fake.restarts = false
      with_pane(fake) do
        stub_method(Tmux, :send_keys, lambda { |_, *keys|
          fake.press(*keys)
          fake.alive = false if keys == ["Enter"]
          true
        }) { assert_equal :lost, Restart::Claude.restart(entry) }
      end
    end

    # --- discovery ---

    def workspace(name)
      dir = path("worktrees", "app", name)
      FileUtils.mkdir_p(dir)
      real = File.realpath(dir)
      [real, Worktree.new(project: "app", path: real, primary: false)]
    end

    def with_sessions(records, cwds:, ttys:, binary: "/bin/claude", target: NEW, panes: :default, tmux_elsewhere: false, &blk)
      panes = ttys.values.uniq.to_h { |t| [t, { pane: "%#{t[-1]}" }] } if panes == :default
      stubs = [
        [ClaudeSessions, :records, -> { records }],
        [ProcessIdentity, :alive?, ->(_) { true }],
        [ProcessIdentity, :same?, ->(*) { true }],
        [Tmux, :panes_by_tty, -> { panes }],
        [Agents, :cwds_of, ->(_) { cwds }],
        [PaneKeys, :tty_of, ->(pid) { ttys[pid] }],
        [Restart, :binary_of, ->(pid, *) { binary.respond_to?(:call) ? binary.call(pid) : binary }],
        [Restart, :installed, ->(_) { target }],
        [Restart, :under_tmux?, ->(_) { tmux_elsewhere }]
      ]
      stubs.reverse.reduce(blk) { |inner, (recv, name, impl)| -> { stub_method(recv, name, impl, &inner) } }.call
    end

    def rec(pid, cwd, version: "2.1.335", kind: "interactive", bridge: nil)
      { pid: pid, proc_start: "s#{pid}", cwd: cwd, version: version, kind: kind, bridge_id: bridge, status: "idle" }
    end

    # Value: protects=the plan restarts exactly the behind, reachable, in-scope sessions;
    # fails_when=a background session, a current one, one outside workspaces or one with RC
    # is typed into, or a skip goes unreported; why_new=new op; seam=stubbed sessions/tmux/lsof;
    # no_claim=the real launcher probe (below)
    def test_the_plan_sorts_every_session
      one, w1 = workspace("one")
      two, w2 = workspace("two")
      outside = path("elsewhere")
      FileUtils.mkdir_p(outside)
      records = [rec(1, one), rec(2, two, version: "2.1.337"), rec(3, one, kind: "bg"), rec(4, two, bridge: "b"),
                 rec(5, outside), rec(6, one, version: "garbage"), rec(7, two)]
      cwds = { 1 => one, 2 => two, 3 => one, 4 => two, 5 => outside, 6 => one, 7 => two }
      ttys = { 1 => "ttys001", 2 => "ttys002", 4 => "ttys004", 5 => "ttys005", 6 => "ttys006", 7 => "ttys009" }
      panes = { "ttys001" => { pane: "%1" }, "ttys004" => { pane: "%4" }, "ttys005" => { pane: "%5" } }
      plan = with_sessions(records, cwds: cwds, ttys: ttys, panes: panes) { Restart.plan({ one => w1, two => w2 }) }
      assert_equal [1, 4], plan.owed.map(&:pid), "Remote Control sessions are owed too"
      assert_equal [4], plan.rc.map(&:pid)
      assert_equal 1, plan.current
      assert_equal 1, plan.outside
      assert_equal({ 6 => :skipped_unknown_version, 7 => :skipped_not_in_tmux }, plan.skipped.to_h { |e| [e.pid, e.reason] })
      assert_equal "app/one", plan.owed.first.label

      all = with_sessions(records, cwds: cwds, ttys: ttys, panes: panes) { Restart.plan({ one => w1, two => w2 }, all: true) }
      assert_includes all.owed.map(&:pid), 5, "--all adds sessions outside workspaces"
    end

    def test_the_kernel_cwd_places_a_session_and_an_unplaced_one_is_unknown
      one, w1 = workspace("one")
      two, w2 = workspace("two")
      ws = { one => w1, two => w2 }
      moved = with_sessions([rec(1, one)], cwds: { 1 => two }, ttys: { 1 => "ttys001" }) { Restart.plan(ws) }
      assert_equal "app/two", moved.owed.first.label, "the recorded cwd is only a startup stamp"
      unplaced = with_sessions([rec(1, one)], cwds: {}, ttys: { 1 => "ttys001" }) { Restart.plan(ws) }
      assert_equal [:skipped_unknown_cwd], unplaced.skipped.map(&:reason), "unknown is never nothing stale"
    end

    def test_a_session_in_another_servers_pane_is_that_servers_business
      one, w1 = workspace("one")
      plan = with_sessions([rec(1, one)], cwds: { 1 => one }, ttys: { 1 => "ttys001" }, panes: {}, tmux_elsewhere: true) do
        Restart.plan({ one => w1 })
      end
      assert_empty plan.skipped, "never [skipped-not-in-tmux] for a pane on another server"
      assert_empty plan.stale
    end

    def test_no_launcher_and_an_unreadable_pane_list
      one, w1 = workspace("one")
      plan = with_sessions([rec(1, one)], cwds: { 1 => one }, ttys: { 1 => "ttys001" }, binary: nil) { Restart.plan({ one => w1 }) }
      assert_equal [:skipped_no_binary], plan.skipped.map(&:reason)
      plan = with_sessions([rec(1, one)], cwds: { 1 => one }, ttys: {}, panes: nil) { Restart.plan({ one => w1 }) }
      assert_equal :tmux_unreadable, plan.error
    end

    # Value: protects=only an owner-trusted launcher outside every workspace is ever run;
    # fails_when=a repo's own `claude` wrapper or a writable file is executed; why_new=the
    # probe runs a program; seam=a tmp "install" dir passed as known; no_claim=real installs
    def test_only_a_trusted_launcher_is_probed
      install = path("install", "bin")
      FileUtils.mkdir_p(install)
      good = File.join(install, "claude")
      File.write(good, "#!/bin/sh\necho '2.1.337 (Claude Code)'\n")
      File.chmod(0o755, good)
      known = [File.realpath(path("install")), path("install")]
      assert Restart.trusted?(good, [], known: known)
      assert_equal NEW, Restart.installed(good)
      refute Restart.trusted?(good, [File.realpath(path("install"))], known: known), "inside a workspace"
      File.chmod(0o775, good)
      refute Restart.trusted?(good, [], known: known), "group-writable"
      File.chmod(0o755, good)
      refute Restart.trusted?(good, [], known: [path("other")]), "not a known install location"
    end

    def test_a_launcher_that_hangs_is_cut_off
      slow = path("slow")
      File.write(slow, "#!/bin/sh\nsleep 5\n")
      File.chmod(0o755, slow)
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_nil Restart.capture([slow, "--version"], timeout: 0.3)
      # gstack-timing-ok: the cut-off is the behavior; 3 s is ten times the timeout and under the 5 s sleep
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :<, 3
    end

    def test_the_launcher_is_the_claude_word_never_its_symlink_target
      install = path("bin")
      FileUtils.mkdir_p(install)
      target = path("versions", "2.1.335")
      FileUtils.mkdir_p(File.dirname(target))
      File.write(target, "#!/bin/sh\n")
      File.chmod(0o755, target)
      File.symlink(target, File.join(install, "claude"))
      stub_method(IO, :popen, ->(*, **) { "node #{File.join(install, 'claude')} --resume x\n" }) do
        stub_method(Restart, :trusted?, ->(p, *) { p == File.join(install, "claude") }) do
          assert_equal File.join(install, "claude"), Restart.binary_of(1)
        end
      end
    end

    # Value: protects=a /restart we couldn't take back out of a prompt is announced, so
    # Enter isn't pressed on it with someone's own words around it; fails_when=warn_leftover
    # needs the command plus a trailing space (a bare /restart has none) and stays silent
    # when words precede it; why_new=session_name_test covers only `/rename x`, the argument
    # form; seam=none; no_claim=the notice's wording beyond naming the command
    def test_a_restart_stuck_in_the_prompt_is_announced
      fake = FakePane.new
      fake.define_singleton_method(:type) { |text| (@box = "hi #{@box}#{text}") && true } # their words land first
      notices = []
      with_pane(fake) do
        stub_method(Tmux, :notify_everyone, ->(msg, **) { notices << msg }) do
          assert_equal :failed_send, Restart::Claude.restart(entry)
        end
      end
      refute fake.entered?
      assert_equal "hi /restart", fake.box, "never touched: it isn't only ours"
      assert_equal ["switchboard: '/restart' is still in a Claude prompt; clear it before you send"], notices
    end

    # --- Outcomes ---

    def test_an_outcome_holds_until_the_session_catches_up_or_goes
      e = entry
      Restart::Outcome.record(e, :restart_unconfirmed)
      row = Restart::Outcome.all.first
      assert_match(/\A\[restart-unconfirmed\] app\/one \(pane %1\): on 2\.1\.335, target 2\.1\.337 — /, Restart::Outcome.line(row))
      stub_method(ProcessIdentity, :identity, ->(*) { :same }) do
        stub_method(PaneKeys, :current, ->(_) { { version: "2.1.335" } }) { assert Restart::Outcome.holds?(row) }
        stub_method(PaneKeys, :current, ->(_) { { version: "2.1.337" } }) { refute Restart::Outcome.holds?(row) }
        stub_method(PaneKeys, :current, ->(_) {}) { assert Restart::Outcome.holds?(row), "unreadable keeps it" }
      end
      stub_method(ProcessIdentity, :identity, ->(*) { :unknown }) { assert Restart::Outcome.holds?(row), "ps failing keeps it" }
      stub_method(ProcessIdentity, :identity, ->(*) { :different }) { refute Restart::Outcome.holds?(row) }
    end

    def test_a_lost_session_is_reported_for_a_day_with_its_resume_command
      e = entry
      e.session_id = "abc-123"
      Restart::Outcome.record(e, :lost_after_restart)
      row = Restart::Outcome.all.first
      assert_includes Restart::Outcome.line(row), "claude --resume abc-123"
      stub_method(ProcessIdentity, :identity, ->(*) { :different }) do
        assert Restart::Outcome.holds?(row)
        refute Restart::Outcome.holds?(row, Time.now + Restart::Outcome::LOST_FOR)
      end
    end

    def test_a_skip_is_written_once_and_never_in_the_sandbox
      e = entry
      Restart::Outcome.record(e, :skipped_no_binary)
      file = Dir.glob(File.join(Restart::Outcome.dir, "*")).first
      File.utime(Time.now - 600, Time.now - 600, file)
      Restart::Outcome.record(e, :skipped_no_binary)
      assert_operator File.mtime(file), :<, Time.now - 300, "the same skip again rewrites nothing"
      FileUtils.rm_f(file)
      ENV["SWITCHBOARD_SANDBOX"] = "1"
      Restart::Outcome.record(e, :skipped_no_binary)
      assert_empty Restart::Outcome.all
    ensure
      ENV.delete("SWITCHBOARD_SANDBOX")
    end

    # Value: protects=only known kinds are kept and read back; fails_when=a typo'd kind is
    # written (doctor would print a KeyError) or a torn/foreign row in the store is listed;
    # why_new=the kind table is new; seam=none; no_claim=row contents
    def test_an_unknown_kind_is_refused_and_a_torn_row_is_not_listed
      Restart::Outcome.record(entry, :typo_kind)
      assert_empty Restart::Outcome.all
      Restart::Outcome.record(entry, :failed_send)
      FileUtils.mkdir_p(Restart::Outcome.dir)
      File.write(File.join(Restart::Outcome.dir, "torn"), "{\"kind\":")
      File.write(File.join(Restart::Outcome.dir, "foreign"), JSON.generate("kind" => "nope"))
      File.write(File.join(Restart::Outcome.dir, "array"), "[1]")
      assert_equal ["failed_send"], Restart::Outcome.all.map { |o| o["kind"] }
    end

    # --- the worker ---

    def plan_of(*entries)
      Restart::Plan.new(stale: entries, skipped: [], current: 0, outside: 0, targets: [NEW])
    end

    def run_worker(plan, results, initiator: nil, clock: nil)
      visited = []
      Restart::Requests.write("sock", all: false, initiator: initiator) # a worker runs only for a request
      t = 0.0
      clock ||= -> { t += 1 }
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        stub_method(Restart, :plan, ->(*, **) { plan.call }) do
          stub_method(Restart::Claude, :restart, lambda { |e, on_send: nil|
            r = results.call(e, visited)
            on_send&.call if %i[confirmed unconfirmed lost].include?(r)
            visited << e.pid
            r
          }) do
            return [Restart::Worker.run("sock", workspaces: -> { {} }, clock: clock, sleeper: ->(_) {}), visited]
          end
        end
      end
    end

    # Value: protects=a bad update can't sweep the fleet; fails_when=a second session is
    # typed into before the first restart confirms, or after it fails; why_new=the canary
    # rule; seam=stubbed plan and typing; no_claim=what makes a restart fail
    def test_a_canary_that_never_confirms_stops_the_run
      a = entry(pid: 1, label: "app/a")
      b = entry(pid: 2, label: "app/b")
      result, visited = run_worker(-> { plan_of(a, b) }, ->(*) { :unconfirmed })
      assert_equal :canary_failed, result
      assert_equal [1, 1], visited, "one retry on the canary, nothing else touched"
      assert_equal ["canary_failed"], Restart::Outcome.all.map { |o| o["kind"] }
    end

    def test_a_busy_session_yields_and_the_asker_goes_last
      a = entry(pid: 1, label: "app/a")
      b = entry(pid: 2, label: "app/b")
      me = entry(pid: 3, label: "app/aa-monitor")
      left = [a, b, me]
      results = lambda do |e, visited|
        next :waiting if e.pid == 1 && visited.count(1).zero? # busy on the first visit

        left.delete(e)
        :confirmed
      end
      result, visited = run_worker(-> { plan_of(*left) }, results, initiator: { pid: 3, proc_start: "start" })
      assert_equal :done, result
      assert_equal [1, 2, 1, 3], visited
    end

    def test_a_session_quiet_for_an_hour_gets_an_outcome
      ENV["SWITCHBOARD_RESTART_CEILING"] = "3"
      a = entry(pid: 1)
      result, = run_worker(-> { plan_of(a) }, ->(*) { :held })
      assert_equal :done, result
      assert_equal ["start_ceiling"], Restart::Outcome.all.map { |o| o["kind"] }
    end

    def test_a_second_worker_on_the_same_server_leaves
      lock = Restart::Worker.try_lock("sock")
      assert_equal :busy, Restart::Worker.run("sock", workspaces: -> { {} })
    ensure
      lock&.close
    end

    def test_a_crash_logs_and_reports_every_session_owed
      a = entry(pid: 1)
      result, = run_worker(-> { plan_of(a) }, ->(*) { raise "boom" })
      assert_equal :error, result
      assert_includes File.read(Restart::Worker.error_log), "RuntimeError: boom"
      assert_equal 0o600, File.stat(Restart::Worker.error_log).mode & 0o777
      assert_equal ["worker_error"], Restart::Outcome.all.map { |o| o["kind"] }
      refute File.exist?(Restart::Worker.state_file("sock")), "no live state left"
    end

    # Value: protects=a request is never lost between a worker's last look and its exit;
    # fails_when=the closing re-check is skipped; why_new=the hand-off protocol; seam=a
    # request written during the closing pass; no_claim=real process timing
    def test_a_request_arriving_as_the_worker_closes_is_served
      a = entry(pid: 1)
      calls = 0
      plan = lambda do
        calls += 1
        Restart::Requests.write("sock", all: false) if calls == 1 # lands while the first pass finds nothing
        calls >= 2 && calls < 3 ? plan_of(a) : plan_of
      end
      result, visited = run_worker(plan, ->(*) { :confirmed })
      assert_equal :done, result
      assert_equal [1], visited
    end

    def test_hand_off_starts_joins_or_fails
      req = Restart::Requests.write("sock", all: false)
      spawned = 0
      started = Restart::Worker.hand_off("sock", req, spawn: lambda {
        spawned += 1
        File.delete(req) # the new worker took it
        true
      })
      assert_equal [:started], started
      assert_equal 1, spawned

      req = Restart::Requests.write("sock", all: false)
      lock = Restart::Worker.try_lock("sock")
      stub_method(Restart::Worker, :running, ->(_) { { "pid" => 1, "closing" => false } }) do
        assert_equal [:joined], Restart::Worker.hand_off("sock", req, spawn: -> { flunk "no second worker" })
      end
      stub_method(Restart::Worker, :running, ->(_) { { "pid" => 1, "closing" => true } }) do
        result = Restart::Worker.hand_off("sock", req, spawn: -> { flunk "locked" }, wait: 0.2, sleeper: ->(_) {})
        assert_equal :failed, result.first, "a closing worker that never lets go"
      end
      lock.close
      assert_equal :failed, Restart::Worker.hand_off("sock", req, spawn: -> { false }).first
    end

    # Value: protects=a torn request never wedges the worker and a good one is served once;
    # fails_when=take raises on a corrupt file or leaves it to be re-read forever, or serves a
    # request twice; why_new=the hand-off protocol is new; seam=none; no_claim=other sockets
    def test_a_corrupt_request_is_dropped_and_a_good_one_served_once
      good = Restart::Requests.write("sock", all: true)
      bad = File.join(Restart::Requests.dir, "#{Restart::Requests.prefix('sock')}-torn")
      File.write(bad, "{\"all\":")
      other = Restart::Requests.write("other-sock", all: false)
      assert_equal [{ "all" => true, "initiator" => nil, "socket" => "sock" }], Restart::Requests.take("sock")
      refute File.exist?(bad), "the torn file is gone"
      refute File.exist?(good)
      assert File.exist?(other), "another server's request is not ours to take"
      assert_empty Restart::Requests.take("sock")
      refute Restart::Requests.pending?("sock")
    end

    # --- the CLI's contract ---

    def cli(*args)
      code = nil
      out, err = capture_io { code = CLI.send(:restart_stale, args) }
      [code, out, err]
    end

    def test_usage_errors_exit_2
      [%w[--bogus], %w[--check], %w[--status -n], %w[--stop --all], %w[--status --stop]].each do |args|
        assert_equal 2, cli(*args).first, args.join(" ")
      end
    end

    def test_planning_failures_exit_3_and_name_their_token
      stub_method(Restart, :plan, ->(*, **) { Restart::Plan.new(error: :tmux_unreadable) }) do
        code, _, err = cli
        assert_equal 3, code
        assert_includes err, "[tmux-unreadable]"
      end
    end

    def test_nothing_stale_exits_0_and_a_worker_that_wont_start_exits_4
      none = plan_of
      one = plan_of(entry)
      stub_method(Restart, :plan, ->(*, **) { none }) do
        code, out, = cli
        assert_equal 0, code
        assert_includes out, "nothing to restart (0 session(s) on 2.1.337)"
      end
      stub_method(Restart, :plan, ->(*, **) { one }) do
        stub_method(ClaudeSessions, :ancestor, ->(*) {}) do
          stub_method(CLI, :spawn_restart_worker, -> { false }) do
            code, _, err = cli
            assert_equal 4, code
            assert_includes err, "[worker-failed]"
          end
          code, out, = cli("-n")
          assert_equal 0, code
          assert_includes out, "would restart 1 session(s)"
        end
      end
    end

    def test_status_check_exits_1_while_an_outcome_holds
      Restart::Outcome.record(entry, :failed_send)
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do
        code, out, = cli("--status", "--check")
        assert_equal 1, code
        assert_includes out, "[failed-send]"
      end
      stub_method(Restart::Outcome, :holds?, ->(*) { false }) { assert_equal 0, cli("--status", "--check").first }
    end

    # Value: protects=--stop signals only the worker it can prove is still itself;
    # fails_when=a reused pid gets TERM, or a worker that already exited is an error;
    # why_new=restart_stop is new; seam=Process.kill and the worker state stubbed;
    # no_claim=the worker's TERM handling
    def test_stop_signals_only_a_verified_worker
      state = { "pid" => 31_337, "proc_start" => "w" }
      killed = []
      stub_method(Process, :kill, ->(sig, pid) { killed << [sig, pid] }) do
        stub_method(Restart::Worker, :running, ->(_) { state }) do
          stub_method(ProcessIdentity, :same?, ->(*) { false }) do
            code, out, = cli("--stop")
            assert_equal 1, code
            assert_includes out, "nothing signalled"
            assert_empty killed, "a reused pid is never signalled"
          end
          stub_method(ProcessIdentity, :same?, ->(*) { true }) do
            assert_equal 0, cli("--stop").first
            assert_equal [["TERM", 31_337]], killed
          end
          stub_method(Process, :kill, ->(*) { raise Errno::ESRCH }) do
            stub_method(ProcessIdentity, :same?, ->(*) { true }) { assert_equal 0, cli("--stop").first }
          end
        end
        stub_method(Restart::Worker, :running, ->(_) {}) do
          code, out, = cli("--stop")
          assert_equal 0, code
          assert_includes out, "no restart running"
        end
      end
    end

    # Value: protects=the listing and --status say what's owed, what's by hand and why;
    # fails_when=an rc session reads as restarted, a skip loses its token or fix, or --status
    # hides a running worker's queue; why_new=output is new; seam=plan and worker state
    # stubbed; no_claim=exact spacing
    def test_listing_and_status_name_each_session_and_its_fix
      rc = entry(pid: 2, label: "app/rc")
      rc.rc = true
      skipped = entry(pid: 3, label: "app/lost-cwd")
      skipped.reason = :skipped_unknown_cwd
      plan = Restart::Plan.new(stale: [entry, rc], skipped: [skipped], current: 0, outside: 2, targets: [NEW])
      lines = CLI.send(:restart_listing, plan, all: false)
      assert_includes lines, "  app/one (pane %1): 2.1.335 → 2.1.337"
      assert(lines.any? { |l| l.include?("app/rc") && l.include?("Remote Control on: turned off for its restart, then back on") })
      assert(lines.any? { |l| l.include?("app/lost-cwd: [skipped-unknown-cwd]") && l.include?(Restart::BY_HAND) })
      assert_includes lines, "  2 more Claude session(s) outside workspaces (use --all)"
      refute(CLI.send(:restart_listing, plan, all: true).any? { |l| l.include?("outside workspaces") })

      now = Time.now.to_i
      row = { "label" => "app/one", "pane" => "%1", "running" => "2.1.335", "target" => "2.1.337", "step" => "waiting",
              "since" => now - 30, "deadline" => now + 3570 }
      st = { "pid" => 99, "version" => "9.9.9", "sessions" => [row] }
      stub_method(Restart::Worker, :running, ->(_) { st }) do
        code, out, = cli("--status")
        assert_equal 0, code
        assert_includes out, "restarting 1 session(s) (worker 99, switchboard 9.9.9)"
        assert_match(/app\/one \(pane %1\): 2\.1\.335 → 2\.1\.337 — waiting, \d+s so far, gives up in 59m/, out)
      end
    end

    # Value: protects=doctor names every session a run couldn't restart, with its fix, and a
    # reader never deletes a row (only the worker does); fails_when=doctor drops the line, shows
    # one fixed by hand, or deletes a row it hides; why_new=doctor_restarts is new; seam=holds?
    # stubbed; no_claim=doctor's other lines
    def test_doctor_lists_rows_that_hold_and_never_deletes_one
      Restart::Outcome.record(entry, :restart_unconfirmed)
      out = nil
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) { out, = capture_io { Doctor.doctor_restarts } }
      assert_match(/agent restart: \[restart-unconfirmed\] app\/one \(pane %1\).*type \/restart there/, out)
      stub_method(Restart::Outcome, :holds?, ->(*) { false }) { out, = capture_io { Doctor.doctor_restarts } }
      assert_equal "", out, "fixed by hand: not shown"
      assert_equal 1, Restart::Outcome.all.size, "and not deleted by a reader"
    end

    # Value: protects=a Remote Control bridge id never reaches the listing, a row or the log;
    # fails_when=a plan field or Outcome copies the session's bridgeSessionId; why_new=the plan
    # requires it (session URLs are private); seam=stubbed sessions; no_claim=Claude's own output
    def test_no_bridge_id_reaches_the_listing_or_an_outcome
      one, w1 = workspace("one")
      bridge = "bridge-under-test"
      plan = with_sessions([rec(1, one, bridge: bridge), rec(2, one)], cwds: { 1 => one, 2 => one },
                           ttys: { 1 => "ttys001", 2 => "ttys002" }) { Restart.plan({ one => w1 }) }
      plan.stale.each { |e| Restart::Outcome.record(e, :restart_unconfirmed) }
      text = CLI.send(:restart_listing, plan, all: false).join("\n") +
             Dir.glob(File.join(Restart::Outcome.dir, "*")).map { |f| File.read(f) }.join
      refute_includes text, bridge
      assert_includes text, "Remote Control on"
    end

    def test_a_worker_state_file_from_a_dead_or_reused_process_is_no_worker
      MarkerBlock.atomic_write(Restart::Worker.state_file("sock"), JSON.generate("pid" => 4242, "proc_start" => "x"), follow: false)
      stub_method(ProcessIdentity, :identity, ->(*) { :different }) { assert_nil Restart::Worker.running("sock") }
      stub_method(ProcessIdentity, :identity, ->(*) { :unknown }) { refute_nil Restart::Worker.running("sock"), "ps failing is no proof" }
      File.write(Restart::Worker.state_file("sock"), "{torn")
      assert_nil Restart::Worker.running("sock")
    end

    # Value: protects=a handed-off run exits 0 and says how it was taken, and an unreadable
    # sessions folder is exit 3, never "nothing to restart"; fails_when=the success line loses
    # its [started]/[joined] token or a read failure plans nothing silently; why_new=the exit
    # contract's other rows were covered; seam=hand_off stubbed; no_claim=a real spawn
    def test_a_handed_off_run_exits_0_and_an_unreadable_sessions_folder_exits_3
      one = plan_of(entry)
      stub_method(Restart, :plan, ->(*, **) { one }) do
        stub_method(ClaudeSessions, :ancestor, ->(*) {}) do
          stub_method(Restart::Worker, :hand_off, ->(*, **) { [:joined] }) do
            code, out, = cli
            assert_equal 0, code
            assert_includes out, "restarting 1 session(s) in the background [joined]"
          end
        end
      end
      dir = ClaudeSessions.sessions_dir # the sandbox already points it into the test dir
      FileUtils.mkdir_p(dir)
      File.chmod(0o000, dir)
      code, _, err = cli
      assert_equal 3, code
      assert_includes err, "[sessions-unreadable]"
    ensure
      File.chmod(0o755, dir) if dir
    end

    # Value: protects=a broken update costs one session, not the fleet; fails_when=a canary that
    # exits, or sticks /restart in its prompt, lets the next session become the canary;
    # why_new=only an unconfirmed canary stopped the run; seam=stubbed typing; no_claim=why it died
    def test_a_canary_that_dies_or_sticks_stops_the_run
      %i[lost failed_send].each do |r|
        FileUtils.rm_rf(Restart::Outcome.dir)
        result, visited = run_worker(-> { plan_of(entry(pid: 1, label: "app/a"), entry(pid: 2, label: "app/b")) }, ->(*) { r })
        assert_equal :canary_failed, result, r
        assert_equal [1], visited, r
      end
    end

    # Value: protects=until one restart confirms, only one session is ever sent /restart;
    # fails_when=a busy canary's retry lets the next session in first; why_new=the retry pass
    # walked every session; seam=stubbed typing; no_claim=timing between passes
    def test_a_canary_awaiting_its_retry_is_the_only_one_visited
      a = entry(pid: 1, label: "app/a")
      b = entry(pid: 2, label: "app/b")
      left = [a, b]
      results = lambda do |e, visited|
        next :unconfirmed if e.pid == 1 && visited.count(1).zero?

        left.delete(e)
        :confirmed
      end
      result, visited = run_worker(-> { plan_of(*left) }, results)
      assert_equal :done, result
      assert_equal [1, 1, 2], visited
    end

    def test_a_worker_that_cannot_plan_still_reports_in
      ENV["SWITCHBOARD_RESTART_CEILING"] = "3"
      seen = nil
      Restart::Requests.write("sock", all: false)
      stub_method(Restart, :plan, ->(*, **) { Restart::Plan.new(error: :tmux_unreadable) }) do
        t = 0.0
        result = Restart::Worker.run("sock", workspaces: -> { {} }, clock: -> { t += 1 },
                                             sleeper: ->(_) { seen ||= Restart::Worker.running("sock") })
        assert_equal :unreadable, result
      end
      refute_nil seen, "--status and --stop see a worker waiting to plan"
    end

    # Value: protects=a skip clears once the session is restarted by hand, and an up-to-date
    # session from an untrusted launcher is never flagged; fails_when=a skip row (no target)
    # holds while the process lives; why_new=holds? needed a target; seam=identity and file
    # stubbed; no_claim=launcher trust
    def test_skips_clear_when_the_version_moves_and_an_up_to_date_session_is_listed_unverified
      e = entry
      e.target = nil
      Restart::Outcome.record(e, :skipped_no_binary)
      row = Restart::Outcome.all.first
      stub_method(ProcessIdentity, :identity, ->(*) { :same }) do
        stub_method(PaneKeys, :current, ->(_) { { version: "2.1.335" } }) { assert Restart::Outcome.holds?(row) }
        stub_method(PaneKeys, :current, ->(_) { { version: "2.1.337" } }) { refute Restart::Outcome.holds?(row) }
      end
      one, w1 = workspace("one")
      plan = with_sessions([rec(1, one), rec(2, one, version: "2.1.337")], cwds: { 1 => one, 2 => one },
                           ttys: { 1 => "ttys001", 2 => "ttys002" }, binary: ->(pid) { pid == 1 ? "/bin/claude" : nil }) do
        Restart.plan({ one => w1 })
      end
      assert_empty plan.skipped, "no row that could never clear"
      assert_equal 0, plan.current, "never counted current: its own install may be newer"
      assert_equal [2], plan.unverified.map(&:pid)
      assert(CLI.send(:restart_listing, plan, all: false).any? { |l| l.include?("its own launcher couldn't be checked") })
    end

    def test_a_request_whose_worker_never_started_is_not_left_for_later
      one = plan_of(entry)
      stub_method(Restart, :plan, ->(*, **) { one }) do
        stub_method(ClaudeSessions, :ancestor, ->(*) {}) do
          stub_method(CLI, :spawn_restart_worker, -> { false }) { assert_equal 4, cli("--all").first }
        end
      end
      assert_empty Restart::Requests.files(Restart::Requests.socket), "an --all from a failed run never widens a later one"
    end

    def test_a_launcher_that_closes_its_output_and_hangs_is_cut_off
      slow = path("slow-eof")
      File.write(slow, "#!/bin/sh\necho 2.1.337\nexec 1>&-\nsleep 5\n")
      File.chmod(0o755, slow)
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_nil Restart.capture([slow, "--version"], timeout: 0.3)
      # gstack-timing-ok: the cut-off is the behavior; 3 s is ten times the timeout and under the 5 s sleep
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :<, 3
    end

    # Value: protects=--stop never lets a pending Enter through; fails_when=TERM during the
    # settle wait still restarts the session; why_new=stopping? was checked only between
    # sessions; seam=FakePane; no_claim=the signal trap itself
    def test_a_stop_while_typing_takes_the_text_back_out
      fake = FakePane.new
      with_pane(fake) do
        stub_method(Tmux, :send_literal, lambda { |_, text|
          Restart::Worker.stop!
          fake.type(text)
        }) { assert_equal :waiting, Restart::Claude.restart(entry) }
      end
      refute fake.entered?
      assert_equal "", fake.box
    ensure
      Restart::Worker.instance_variable_set(:@stop, false)
    end

    def test_another_servers_stale_sessions_are_counted_and_listed
      one, w1 = workspace("one")
      plan = with_sessions([rec(1, one)], cwds: { 1 => one }, ttys: { 1 => "ttys001" }, panes: {}, tmux_elsewhere: true) do
        Restart.plan({ one => w1 })
      end
      assert_equal 1, plan.elsewhere
      assert(CLI.send(:restart_listing, plan, all: false).any? { |l| l.include?("1 stale session(s) in another tmux server's panes") })
    end

    # Value: protects=a canary that never confirms ends the run however it leaves: it drops out
    # of the plan (exited between passes), comes back gone, or hits its hour; fails_when=the
    # next session becomes the canary; why_new=the canary was found in each plan, not held;
    # seam=stubbed plan, typing and identity; no_claim=why the canary failed
    def test_a_canary_that_leaves_or_times_out_unconfirmed_stops_the_run
      a = entry(pid: 1, label: "app/a")
      b = entry(pid: 2, label: "app/b")
      left = [a, b]
      exits = lambda do |e, _|
        left.delete(a) if e.pid == 1 # its process exits after the unconfirmed try
        :unconfirmed
      end
      result, visited = stub_method(ProcessIdentity, :identity, ->(*) { :different }) { run_worker(-> { plan_of(*left) }, exits) }
      assert_equal :canary_failed, result
      assert_equal [1], visited
      assert_equal ["lost_after_restart"], Restart::Outcome.all.map { |o| o["kind"] }

      FileUtils.rm_rf(Restart::Outcome.dir)
      result, visited = run_worker(-> { plan_of(entry(pid: 1, label: "app/a"), entry(pid: 2, label: "app/b")) },
                                   ->(e, v) { e.pid == 1 && v.empty? ? :unconfirmed : :gone })
      assert_equal :canary_failed, result
      assert_equal [1, 1], visited, "the canary came back gone: nothing else touched"

      FileUtils.rm_rf(Restart::Outcome.dir)
      ENV["SWITCHBOARD_RESTART_CEILING"] = "6"
      result, visited = run_worker(-> { plan_of(entry(pid: 1, label: "app/a"), entry(pid: 2, label: "app/b")) },
                                   ->(e, v) { e.pid == 1 && v.empty? ? :unconfirmed : :held })
      assert_equal :canary_failed, result
      refute_includes visited, 2, "a canary out of time stops the run"
      assert_equal ["canary_failed"], Restart::Outcome.all.map { |o| o["kind"] }
    end

    def test_an_enter_that_never_went_takes_the_text_back_out
      fake = FakePane.new
      with_pane(fake) do
        stub_method(Tmux, :send_keys, lambda { |_, *keys|
          next false if keys == ["Enter"] # tmux refused the key

          fake.press(*keys)
        }) { assert_equal :waiting, Restart::Claude.restart(entry) }
      end
      assert_equal "", fake.box
      assert_equal "2.1.335", fake.version
    end

    def test_a_malformed_row_is_never_listed_and_never_crashes_doctor
      FileUtils.mkdir_p(Restart::Outcome.dir)
      File.write(File.join(Restart::Outcome.dir, "bad1"), JSON.generate("kind" => "failed_send"))
      File.write(File.join(Restart::Outcome.dir, "bad2"), JSON.generate("kind" => "failed_send", "pid" => "x", "proc_start" => 1))
      assert_empty Restart::Outcome.all
      out, = capture_io { Doctor.doctor_restarts }
      assert_equal "", out
    end

    # Value: protects=a restart counts only once it reaches its target; fails_when=landing on
    # 2.1.336 when 2.1.337 is installed confirms and releases the canary; why_new=confirm took
    # any newer version; seam=FakePane; no_claim=why it landed short
    def test_a_restart_that_lands_short_of_the_target_is_unconfirmed
      fake = FakePane.new
      with_pane(fake) do
        stub_method(Tmux, :send_keys, lambda { |_, *keys|
          fake.keys << keys
          if keys == ["Enter"]
            fake.box = ""
            fake.version = "2.1.336" # moved, but not to 2.1.337
          end
          true
        }) { assert_equal :unconfirmed, Restart::Claude.restart(entry) }
      end
    end

    # Value: protects=one install's confirmed restart never unguards another's sessions;
    # fails_when=after install A confirms, B's first restart dying lets B's next session go;
    # why_new=the canary was fleet-wide; seam=stubbed typing; no_claim=why B's died
    def test_each_install_has_its_own_canary
      a = entry(pid: 1, label: "app/a").tap { |e| e.binary = "/a/claude" }
      b1 = entry(pid: 2, label: "app/b1").tap { |e| e.binary = "/b/claude" }
      b2 = entry(pid: 3, label: "app/b2").tap { |e| e.binary = "/b/claude" }
      left = [a, b1, b2]
      results = lambda do |e, _|
        next :lost if e.pid == 2

        left.delete(e)
        :confirmed
      end
      result, visited = run_worker(-> { plan_of(*left) }, results)
      assert_equal :canary_failed, result
      assert_equal [1, 2], visited, "b2 is never sent /restart"
    end

    def test_a_rerun_that_joins_the_worker_retries_a_session_it_gave_up_on
      a = entry(pid: 1, label: "app/a")
      b = entry(pid: 2, label: "app/b")
      left = [a, b]
      calls = 0
      results = lambda do |e, visited|
        calls += 1
        if e.pid == 2 && visited.count(2).zero?
          Restart::Requests.write("sock", all: false) # the user clears b's prompt and reruns
          next :failed_send
        end
        left.delete(e)
        :confirmed
      end
      result, visited = run_worker(-> { plan_of(*left) }, results)
      assert_equal :done, result
      assert_equal [1, 2, 2], visited
    end

    def test_an_old_request_is_dropped_unread_and_a_worker_without_one_types_nothing
      old = Restart::Requests.write("sock", all: true)
      File.utime(Time.now - 3600, Time.now - 3600, old)
      assert_empty Restart::Requests.take("sock")
      refute File.exist?(old)
      stub_method(Restart, :plan, ->(*, **) { flunk "no plan without a request" }) do
        assert_equal :idle, Restart::Worker.run("sock", workspaces: -> { {} })
      end
    end

    def test_a_bare_claude_with_two_installs_on_path_is_no_launcher
      one = path("one", "claude")
      two = path("two", "claude")
      [one, two].each do |p|
        FileUtils.mkdir_p(File.dirname(p))
        File.write(p, "#!/bin/sh\n")
        File.chmod(0o755, p)
      end
      ENV["PATH"], saved = [File.dirname(one), File.dirname(two)].join(":"), ENV["PATH"]
      assert_equal :ambiguous, Restart.search_path("claude")
      ENV["PATH"] = File.dirname(one)
      assert_equal one, Restart.search_path("claude")
    ensure
      ENV["PATH"] = saved if saved
    end

    def test_the_version_probe_is_cached_until_the_launcher_changes
      bin = path("claude-bin")
      File.write(bin, "#!/bin/sh\n")
      calls = 0
      probes = {}
      stub_method(Restart, :installed, lambda { |_|
        calls += 1
        NEW
      }) do
        2.times { Restart.probe(bin, probes) }
        File.utime(Time.now + 5, Time.now + 5, bin)
        Restart.probe(bin, probes)
      end
      assert_equal 2, calls
    end

    # Value: protects=a session that caught up stops being reported, except Remote Control left
    # off, reported until it's back; fails_when=the caught-up clean-up erases rc_left_off, or
    # keeps a stale skip; why_new=forget_caught_up; seam=holds? stubbed; no_claim=holds? itself
    def test_a_caught_up_session_is_cleared_unless_its_row_still_holds
      skip_row = entry(pid: 9, label: "app/z")
      left_off = entry(pid: 8, label: "app/rc")
      Restart::Outcome.record(skip_row, :skipped_unknown_cwd)
      Restart::Outcome.record(left_off, :rc_left_off)
      Restart::Requests.write("sock", all: false)
      plan = Restart::Plan.new(stale: [], skipped: [], current: 2, current_keys: [skip_row.key, left_off.key], outside: 0, targets: [NEW])
      stub_method(Restart::Outcome, :holds?, ->(*) { true }) do # a skip row with no target holds too
        stub_method(Restart, :plan, ->(*, **) { plan }) do
          assert_equal :done, Restart::Worker.run("sock", workspaces: -> { {} }, sleeper: ->(_) {})
        end
      end
      assert_equal ["rc_left_off"], Restart::Outcome.all.map { |o| o["kind"] }
    end

    def test_a_worker_that_cannot_plan_stops_on_request_and_reports_what_it_owed
      Restart::Requests.write("sock", all: false)
      stub_method(Restart, :plan, ->(*, **) { Restart::Plan.new(error: :tmux_unreadable) }) do
        result = Restart::Worker.run("sock", workspaces: -> { {} }, sleeper: ->(_) { Restart::Worker.stop! })
        assert_equal :stopped, result
      end
      Restart::Worker.instance_variable_set(:@owed, [entry])
      assert_equal :unreadable, Restart::Worker.give_up(:unreadable)
      assert_equal ["worker_error"], Restart::Outcome.all.map { |o| o["kind"] }
    ensure
      Restart::Worker.instance_variable_set(:@stop, false)
    end

    def test_status_names_an_interrupted_rc_off_and_check_fails_on_it
      row = { "label" => "app/monitor", "pane" => "%5", "had_rc" => true }
      stub_method(Restart::RemoteControl, :orphans, -> { [row] }) do
        code, out, = cli("--status", "--check")
        assert_equal 1, code
        assert_includes out, "[rc-off-interrupted] app/monitor (pane %5)"
      end
    end

    def test_doctor_names_a_session_a_dead_run_left_with_rc_off
      row = { "label" => "app/monitor", "pane" => "%5", "had_rc" => true }
      out = nil
      stub_method(Restart::RemoteControl, :orphans, -> { [row] }) do
        out, = capture_io { Doctor.doctor_restarts }
      end
      assert_includes out, "agent restart: [rc-off-interrupted] app/monitor (pane %5)"
    end

    # Value: protects=a worker with nothing asked exits even with an unrelated Pending row;
    # fails_when=a late worker after a failed hand-off restarts sessions; why_new=the idle guard
    def test_a_worker_with_no_request_exits_despite_a_pending_row_not_ours
      Restart::RemoteControl::Pending.write(entry(pid: 5, label: "app/x"), "had_rc" => true, "refused" => true)
      planned = false
      stub_method(Restart, :plan, ->(*, **) { planned = true }) do
        assert_equal :idle, Restart::Worker.run("sock", workspaces: -> { {} }, sleeper: ->(_) {})
      end
      refute planned
    end

    def test_a_failed_version_probe_is_tried_again
      calls = 0
      stub_method(Restart, :installed, ->(_) { (calls += 1) == 1 ? nil : NEW }) do
        probes = {}
        assert_nil Restart.probe("/bin/sh", probes)
        assert_equal NEW, Restart.probe("/bin/sh", probes)
        assert_equal NEW, Restart.probe("/bin/sh", probes)
      end
      assert_equal 2, calls
    end
  end
end
