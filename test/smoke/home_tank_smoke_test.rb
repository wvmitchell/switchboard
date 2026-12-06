# frozen_string_literal: true

require_relative "smoke_helper"

module Switchboard
  # The home tank on a real, isolated tmux server: the launcher, the regrow paths, the
  # Enter handoff, restarts on reload, the off switch and `e`'s waterline. What the stubs
  # can't reach: real panes, real signals, real respawns.
  class HomeTankSmokeTest < SmokeCase
    def tank? = true

    def tank_pane = tank_panes.first

    def tank_panes
      tmux("list-panes", "-t", HOME, "-F", "#{fmt('pane_id')} #{fmt('@sb_tank')}").lines
        .map(&:split).select { |_, tag| tag.to_s.match?(/\A\d+\z/) }.map(&:first)
    end

    def option(pane, name) = tmux("show-options", "-p", "-q", "-v", "-t", pane, name).strip

    def title(pane) = tmux("display-message", "-p", "-t", pane, fmt("pane_title")).strip

    # Attaching the client spawns home's sidebar (the fragment's hooks); wait for it rather
    # than adding a second one, which would leave no lone pane to regrow from.
    def wait_for_sidebar
      wait_until("home's sidebar is up") { sidebar_pane_ids(HOME).size == 1 }
    end

    def wait_for_tank(timeout: WAIT)
      wait_until("home's work pane runs the tank", timeout: timeout) { tank_pane && title(tank_pane) == Tmux::TANK_TITLE }
      tank_pane
    end

    def test_home_boots_with_a_tagged_tank_that_draws
      pane = wait_for_tank
      assert_equal "1", option(pane, "@sb_tank_boot")
      assert_equal BIN, option(pane, "@sb_tank_bin").then { |b| b.empty? ? BIN : b }
      wait_until("the tank draws its sand") { capture(pane).include?("_.-·") }
    end

    def test_a_killed_tank_pane_regrows_as_a_tank
      wait_for_sidebar
      pane = wait_for_tank
      tmux!("kill-pane", "-t", pane)
      wait_until("home regrows a tank", timeout: 15) { (p = tank_pane) && p != pane && title(p) == Tmux::TANK_TITLE }
    end

    def test_sigterm_to_the_tank_closes_the_pane_and_home_regrows_it
      wait_for_sidebar
      pane = wait_for_tank
      Process.kill("TERM", option(pane, "@sb_tank").to_i)
      wait_until("the pane closes", timeout: 10) { !active_window_pane_ids(HOME).include?(pane) }
      wait_until("home regrows a tank", timeout: 15) { tank_pane && title(tank_pane) == Tmux::TANK_TITLE }
    end

    def test_enter_hands_over_an_untagged_shell_and_exit_closes_it_quietly
      pane = wait_for_tank
      tmux!("send-keys", "-t", pane, "Enter")
      wait_until("the tank hands over", timeout: 10) { option(pane, "@sb_tank").empty? }
      refute_equal Tmux::TANK_TITLE, title(pane), "the title is cleared"
      wait_until("a shell runs there") { Tmux.query("display-message", "-p", "-t", pane, fmt("pane_current_command")).to_s.strip.match?(/sh\z/) }
      tmux!("send-keys", "-t", pane, "exit 1", "Enter")
      wait_until("exit closes the pane", timeout: 10) { !active_window_pane_ids(HOME).include?(pane) }
      refute File.exist?(TankSnapshot.log_path) && File.read(TankSnapshot.log_path).include?("TANK_EXITED"),
             "a shell's own exit is no tank failure"
    end

    def test_a_paste_with_a_newline_runs_nothing
      pane = wait_for_tank
      tmux!("set-buffer", "-b", "sbk", "echo pasted\n")
      tmux!("paste-buffer", "-p", "-b", "sbk", "-t", pane) # -p: bracketed, as a terminal pastes
      sleep 0.5
      assert_equal option(pane, "@sb_tank").empty?, false, "still the tank"
    end

    def test_a_missing_binary_leaves_an_untagged_shell_and_a_log_line
      argv = HomeTank.command(bin: File.join(@sock_dir, "nope"))
      pane = tmux("split-window", "-t", HOME, "-d", "-P", "-F", fmt("pane_id"), *argv).strip
      wait_until("the launcher falls back to a shell", timeout: 10) do
        File.exist?(TankSnapshot.log_path) && File.read(TankSnapshot.log_path).include?("TANK_START_FAILED pane=#{pane}")
      end
      assert_empty option(pane, "@sb_tank")
      assert_match(/rc=127/, File.read(TankSnapshot.log_path))
    end

    def test_reload_sidebars_restarts_the_tank_on_new_code
      pane = wait_for_tank
      old = option(pane, "@sb_tank")
      run_bin("reload-sidebars")
      wait_until("the tank comes back on a higher boot", timeout: 15) { option(pane, "@sb_tank_boot") == "2" && !option(pane, "@sb_tank").empty? }
      refute_equal old, option(pane, "@sb_tank")
      assert_empty option(pane, "@sb_tank_respawn"), "the handshake token is cleared"
    end

    def test_home_tank_off_and_a_reload_gives_an_untagged_shell
      pane = wait_for_tank
      File.open(ENV["SWITCHBOARD_CONFIG"], "a") { |f| f.puts "home_tank: false" }
      run_bin("reload-sidebars")
      wait_until("the tank turns back into a shell", timeout: 15) { option(pane, "@sb_tank").empty? }
      refute_equal Tmux::TANK_TITLE, title(pane)
    end

    def test_e_squeezes_the_tank_to_a_waterline_and_it_fills_back_out
      wait_for_sidebar
      pane = wait_for_tank
      pid = option(pane, "@sb_tank")
      ENV["EDITOR"] = "sleep 100000 #"
      editor = nil
      stub_method(Tmux, :switch, ->(*) {}) do
        Editor.edit_in_home("sleep 100000")
        editor = Editor.live_editor_pane
      end
      refute_nil editor
      height = tmux("display-message", "-p", "-t", pane, fmt("pane_height")).strip.to_i
      assert_equal 1, height, "the tank keeps one row"
      assert_equal pid, option(pane, "@sb_tank"), "the same tank keeps running"
      wait_until("the waterline says how to get back") { capture(pane).include?("quit the editor to come back") }
      tmux!("kill-pane", "-t", editor)
      wait_until("the tank fills back out") { tmux("display-message", "-p", "-t", pane, fmt("pane_height")).strip.to_i > 10 }
    ensure
      ENV.delete("EDITOR")
    end
  end
end
