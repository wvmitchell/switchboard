# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Home's tank pane: the launch argv, restarting live tanks onto new code (preflight,
  # handshake, own binary), reverting them when home_tank is off, and doctor's row.
  # tmux is stubbed; test/smoke drives the real thing.
  class HomeTankTest < SandboxTest
    def with_bin(bin = "/opt/sb/bin/switchboard")
      old = ENV["SWITCHBOARD_BIN"]
      ENV["SWITCHBOARD_BIN"] = bin
      stub_method(HomeTank, :tmux_ok?, -> { true }) { yield }
    ensure
      old ? ENV["SWITCHBOARD_BIN"] = old : ENV.delete("SWITCHBOARD_BIN")
    end

    def test_the_launcher_is_one_fixed_script_and_takes_its_values_as_arguments
      with_bin("/path with space/switchboard") do
        argv = HomeTank.command
        assert_equal ["/bin/sh", "-c", HomeTank::LAUNCHER, "sb-tank", "/path with space/switchboard",
                      TankSnapshot.log_path, TankSnapshot.server_tag], argv
      end
      assert_match(/\A# sb-tank-launcher v1\n/, HomeTank::LAUNCHER)
      refute_includes HomeTank::LAUNCHER, "#{'#'}{", "nothing is interpolated into the script"
      HomeTank::LAUNCHER.lines.grep(/\btmux\b/).each { |l| assert_includes l, "-t \"$p\"", "every tmux call names its pane: #{l}" }
    end

    def test_no_launcher_when_off_no_bin_no_tank_env_or_old_tmux
      with_bin do
        File.write(Config.path, YAML.dump("home_tank" => false))
        assert_nil HomeTank.command
        File.write(Config.path, YAML.dump({}))
        refute_nil HomeTank.command
        ENV["SWITCHBOARD_NO_TANK"] = "1"
        assert_nil HomeTank.command
      ensure
        ENV.delete("SWITCHBOARD_NO_TANK")
      end
      assert_nil HomeTank.command, "no baked binary"
      refute HomeTank.tmux_version_ok?("tmux 2.9a")
      assert HomeTank.tmux_version_ok?("tmux 3.0a")
      assert HomeTank.tmux_version_ok?("tmux next-3.8")
      refute HomeTank.tmux_version_ok?(nil)
    end

    def test_the_launcher_runs_a_tank_and_hands_over_on_75
      Dir.mktmpdir do |d|
        fake = File.join(d, "switchboard")
        File.write(fake, "#!/bin/sh\nexit 75\n")
        File.chmod(0o755, fake)
        shell = File.join(d, "shell")
        File.write(shell, "#!/bin/sh\necho handed-over\n")
        File.chmod(0o755, shell)
        out = IO.popen({ "SHELL" => shell, "TMUX_PANE" => "%0", "PATH" => "#{d}:/usr/bin:/bin" },
                       ["/bin/sh", "-c", HomeTank::LAUNCHER, "sb-tank", fake, File.join(d, "tank.log"), "abc"], &:read)
        assert_includes out, "handed-over"
        refute File.exist?(File.join(d, "tank.log")), "a handoff logs nothing"
      end
    end

    def test_the_launcher_logs_a_bounded_line_and_falls_back_to_a_shell
      Dir.mktmpdir do |d|
        shell = File.join(d, "shell")
        File.write(shell, "#!/bin/sh\necho fallback\n")
        File.chmod(0o755, shell)
        log = File.join(d, "tank.log")
        File.write(log, "x" * 70_000)
        out = IO.popen({ "SHELL" => shell, "TMUX_PANE" => "%9", "PATH" => "#{d}:/usr/bin:/bin" },
                       ["/bin/sh", "-c", HomeTank::LAUNCHER, "sb-tank", File.join(d, "missing"), log, "abc"], err: File::NULL, &:read)
        assert_includes out, "fallback"
        lines = File.readlines(log)
        assert_equal 1, lines.size, "an oversized log is truncated before the line"
        assert_match(/TANK_START_FAILED pane=%9 boot=1 state=shell cause=rc=127 bin=.*missing server=abc/, lines.first)
      end
    end

    def tank(id, pid: 100, tank_pid: 200, bin: "/opt/sb/bin/switchboard", boot: 1, title: Tmux::TANK_TITLE)
      { id: id, pane_pid: pid, title: title, tank_pid: tank_pid, bin: bin, boot: boot }
    end

    # A scripted tmux: tagged panes, live parents, pane options, and what ran.
    def with_tmux(panes, parents: nil, after_respawn: nil, options: {})
      ran = []
      state = { panes: panes, options: options }
      parents ||= panes.to_h { |p| [p[:tank_pid], p[:pane_pid]] }
      run = lambda do |*args|
        ran << args
        if args.first == "set-option" && args[1] == "-p" && args[2] != "-u"
          state[:options][[args[3 + 0] == "-t" ? args[4] : args[3], args[-2]]] = args[-1] if args.include?("-t")
        end
        state[:panes] = after_respawn.call(state[:panes], args) if args.first == "respawn-pane" && after_respawn
        true
      end
      stub_method(HomeTank, :tagged_panes, -> { state[:panes] }) do
        stub_method(Tmux, :parent_pid, ->(pid) { parents[pid] }) do
          stub_method(Tmux, :run, run) do
            stub_method(Tmux, :pane_option, ->(pane, name) { state[:options][[pane, name]] }) do
              stub_method(Tmux, :set_pane_option, ->(pane, name, value) { ran << ["set", pane, name]; state[:options][[pane, name]] = value.to_s }) do
                stub_method(HomeTank, :untagged_home_shell?, -> { false }) { yield ran, state }
              end
            end
          end
        end
      end
    end

    def no_pause = ->(_) {}

    def test_restart_preflights_once_per_binary_and_respawns_with_the_panes_own_binary
      panes = [tank("%1"), tank("%2", pid: 101, tank_pid: 201), tank("%3", pid: 102, tank_pid: 202, bin: "/other/switchboard")]
      respawned = ->(list, args) { id = args[args.index("-t") + 1]; list.map { |p| p[:id] == id ? p.merge(boot: p[:boot] + 1, tank_pid: p[:tank_pid] + 1000) : p } }
      checked = []
      with_bin do
        with_tmux(panes, after_respawn: respawned) do |ran|
          counts = HomeTank.respawn_tanks(preflight: ->(bin) { checked << bin; [true, 0, ""] }, pause: no_pause)
          assert_equal 3, counts[:restarted]
          assert_equal ["/opt/sb/bin/switchboard", "/other/switchboard"], checked.sort
          r3 = ran.find { |a| a.first == "respawn-pane" && a.include?("%3") }
          assert_includes r3, "/other/switchboard", "a pane restarts on its own binary"
        end
      end
    end

    def test_a_failing_preflight_leaves_tanks_alone_and_says_so
      with_bin do
        with_tmux([tank("%1")]) do |ran|
          counts = HomeTank.respawn_tanks(preflight: ->(_) { [false, 1, "load failed: boom"] }, pause: no_pause)
          assert_empty(ran.select { |a| a.first == "respawn-pane" })
          line = HomeTank.describe(counts).find { |k, _| k == :note }.last
          assert_match(/1 tank left running old code: tank --check failed for .* \(rc 1; see .*tank\.log\)/, line)
          assert_includes File.read(TankSnapshot.log_path), "TANK_PREFLIGHT_FAILED"
        end
      end
    end

    def test_only_live_tagged_tanks_are_touched
      dead = tank("%1", tank_pid: 999)
      retitled = tank("%2", pid: 101, tank_pid: 201, title: "vim")
      with_bin do
        with_tmux([dead, retitled], parents: { 999 => nil, 201 => 101 }) do |ran|
          HomeTank.respawn_tanks(preflight: ->(_) { [true, 0, ""] }, pause: no_pause)
          assert_empty(ran.select { |a| a.first == "respawn-pane" })
        end
      end
    end

    def test_enter_during_the_handshake_skips_the_pane
      # Enter untags (the tank pid is gone from the tag) between the token and the recheck.
      handed = ->(*) { [] }
      with_bin do
        with_tmux([tank("%1")]) do |ran, state|
          pause = ->(_) { state[:panes] = handed.call }
          counts = HomeTank.respawn_tanks(preflight: ->(_) { [true, 0, ""] }, pause: pause)
          assert_empty(ran.select { |a| a.first == "respawn-pane" }, "the shell Enter started survives")
          assert_equal 0, counts[:restarted]
        end
      end
    end

    # Value: protects=Enter still hands over after a failed restart; fails_when=the handshake
    # token is left set when respawn-pane fails; why_new=new; seam=none; no_claim=real tmux
    def test_a_failed_respawn_clears_the_handshake_token
      with_bin do
        with_tmux([tank("%1")]) do |ran, state|
          stub_method(Tmux, :run, lambda { |*args|
            ran << args
            state[:options].delete(["%1", "@sb_tank_respawn"]) if args[0, 3] == ["set-option", "-p", "-u"]
            args.first != "respawn-pane"
          }) do
            HomeTank.respawn_tanks(preflight: ->(_) { [true, 0, ""] }, pause: no_pause)
          end
          assert_includes ran, ["set-option", "-p", "-u", "-t", "%1", "@sb_tank_respawn"]
          assert_nil state[:options][["%1", "@sb_tank_respawn"]]
        end
      end
    end

    # Value: protects=turning the tank off never kills a shell Enter just opened; fails_when=the
    # revert skips the handshake; why_new=only restarts had it; seam=none; no_claim=real tmux
    def test_enter_during_the_off_revert_skips_the_pane
      File.write(Config.path, YAML.dump("home_tank" => false))
      with_tmux([tank("%1")]) do |ran, state|
        counts = HomeTank.respawn_tanks(pause: ->(_) { state[:panes] = [] })
        assert_empty(ran.select { |a| a.first == "respawn-pane" })
        assert_equal 0, counts[:reverted]
      end
    end

    # Value: protects=a reload's preflight runs the binary as a fresh process would (no inherited
    # SB_REEXEC); fails_when=the env leaks and system Ruby refuses; why_new=new; seam=none; no_claim=real Ruby
    def test_preflight_clears_sb_reexec
      Dir.mktmpdir do |d|
        bin = File.join(d, "switchboard")
        File.write(bin, "#!/bin/sh\n[ -z \"$SB_REEXEC\" ] || { echo inherited >&2; exit 1; }\nexit 0\n")
        File.chmod(0o755, bin)
        ENV["SB_REEXEC"] = "1"
        assert_equal [true, 0, ""], HomeTank.preflight(bin)
      ensure
        ENV.delete("SB_REEXEC")
      end
    end

    # Value: protects=Enter works on a freshly restarted tank, and one reload never erases
    # another's claim; fails_when=the token outlives the respawn into the retag wait, or the
    # cleanup unsets a token it didn't set; why_new=round-2 review; seam=none; no_claim=real tmux
    def test_the_claim_is_released_before_the_retag_wait_and_only_if_ours
      with_bin do
        with_tmux([tank("%1")]) do |_ran, state|
          seen = :unset
          stub_method(Tmux, :run, lambda { |*args|
            state[:options].delete(["%1", "@sb_tank_respawn"]) if args[0, 3] == ["set-option", "-p", "-u"]
            true
          }) do
            stub_method(HomeTank, :retagged?, ->(*) { seen = state[:options][["%1", "@sb_tank_respawn"]]; true }) do
              HomeTank.respawn_tanks(preflight: ->(_) { [true, 0, ""] }, pause: no_pause)
            end
          end
          assert_nil seen, "the token is gone before we wait for the new tank to tag itself"
        end
        with_tmux([tank("%1")]) do |ran, state|
          # Another reload replaces our token while we wait: our cleanup leaves its claim alone.
          HomeTank.claimed(tank("%1"), ->(_) { state[:options][["%1", "@sb_tank_respawn"]] = "theirs" }) { true }
          refute_includes ran, ["set-option", "-p", "-u", "-t", "%1", "@sb_tank_respawn"]
          assert_equal "theirs", state[:options][["%1", "@sb_tank_respawn"]]
        end
      end
    end

    def test_a_late_tank_is_reported
      with_bin do
        with_tmux([tank("%1")]) do
          counts = HomeTank.respawn_tanks(preflight: ->(_) { [true, 0, ""] }, pause: no_pause)
          assert_equal ["%1"], counts[:late]
          assert_includes HomeTank.describe(counts).last.last, "tank in %1 didn't come back yet"
        end
      end
    end

    def test_home_tank_off_reverts_live_tanks_to_an_untagged_shell
      File.write(Config.path, YAML.dump("home_tank" => false))
      with_tmux([tank("%1")]) do |ran|
        counts = HomeTank.respawn_tanks(pause: no_pause)
        assert_equal 1, counts[:reverted]
        respawn = ran.find { |a| a.first == "respawn-pane" }
        assert_equal ["respawn-pane", "-k", "-t", "%1"], respawn.first(4)
        assert_equal "-l", respawn.last, "an explicit login shell, never the pane's own launcher"
        Tmux::TANK_OPTIONS.each { |o| assert_includes ran, ["set-option", "-p", "-u", "-t", "%1", o] }
        assert_includes ran, ["select-pane", "-t", "%1", "-T", ""], "the title is cleared too"
      end
    end

    def test_status_every_state_and_precedence
      live = { tank: "200", live: true, still: false, command: "ruby" }
      assert_equal "off", HomeTank.status({ server: true, home: true, tagged_live: false }, home_tank: false)
      assert_match(/\Aoff \(tank running until next reload-sidebars; run: switchboard reload-sidebars\)/,
                   HomeTank.status({ server: true, home: true, tagged_live: true, pane: live }, home_tank: false))
      assert_equal "no home session", HomeTank.status({ server: false }, home_tank: true)
      assert_equal "no home session", HomeTank.status({ server: true, home: false }, home_tank: true)
      assert_equal "running", HomeTank.status({ server: true, home: true, pane: live }, home_tank: true)
      assert_equal "running (still frame: TANK_ERROR x)",
                   HomeTank.status({ server: true, home: true, pane: live.merge(still: true), still_line: "TANK_ERROR x" }, home_tank: true)
      shell = { tank: "", live: false, still: false, command: "zsh" }
      assert_equal "shell (start failed: TANK_START_FAILED rc=127)",
                   HomeTank.status({ server: true, home: true, pane: shell.merge(start_failed: "TANK_START_FAILED rc=127") }, home_tank: true)
      assert_match(/\Ashell \(type exit there/, HomeTank.status({ server: true, home: true, pane: shell.merge(exit_safe: true) }, home_tank: true))
      assert_match(/restore the sidebar/, HomeTank.status({ server: true, home: true, pane: shell }, home_tank: true))
      assert_equal "work pane busy (vim)",
                   HomeTank.status({ server: true, home: true, pane: shell.merge(command: "vim") }, home_tank: true)
    end

    def test_the_exit_hint_needs_two_panes_and_remain_on_exit_off
      work = { id: "%1", command: "zsh", tank: "", dead: false, panes: 2 }
      stub_method(HomeTank, :home_work_pane, -> { work }) do
        stub_method(HomeTank, :remain_on_exit?, ->(_) { false }) { assert HomeTank.untagged_home_shell? }
        stub_method(HomeTank, :remain_on_exit?, ->(_) { true }) { refute HomeTank.untagged_home_shell? }
      end
      stub_method(HomeTank, :home_work_pane, -> { work.merge(panes: 3) }) do
        stub_method(HomeTank, :remain_on_exit?, ->(_) { false }) { refute HomeTank.untagged_home_shell? }
      end
    end
  end
end
