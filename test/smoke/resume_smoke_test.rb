# frozen_string_literal: true

require_relative "smoke_helper"
require "json"

module Switchboard
  # Quit switchboard with an agent running in a workspace, start it again, and the workspace
  # comes back on its own, resuming the same conversation: real tmux, the real binary, and
  # a fake `codex` that calls the installed hook entry the way Codex's hook block does.
  class ResumeSmokeTest < SmokeCase
    # Before the server boots (SmokeCase#setup calls this first), so every pane inherits it:
    # the fake agent on PATH, and the opt-in that lets restore run under SWITCHBOARD_SANDBOX.
    def write_project_and_config
      super
      @agent_dir = path("fake-codex")
      bin = path("fake-bin")
      FileUtils.mkdir_p([@agent_dir, bin])
      FileUtils.cp(File.expand_path("fake_codex.rb", __dir__), File.join(bin, "codex"))
      File.chmod(0o755, File.join(bin, "codex"))
      ENV["PATH"] = "#{bin}:#{ENV.fetch('PATH')}"
      ENV["FAKE_CODEX_DIR"] = @agent_dir
      ENV["FAKE_CODEX_RUBY"] = RbConfig.ruby
      ENV["SWITCHBOARD_RESUME_SMOKE"] = "1"
      File.open(ENV["SWITCHBOARD_CONFIG"], "a") { |f| f.puts "session_command: codex" }
    end

    def argv_log
      File.readlines(File.join(@agent_dir, "argv.log")).map { |l| JSON.parse(l) }
    rescue Errno::ENOENT
      []
    end

    # Value: protects=decisions 1-3: after quit, the next start brings the workspace back with
    # its conversation, nothing opened by hand, exactly once; fails_when=the hook→record→live
    # set→resume-all→typed command chain breaks anywhere (tty match, generation, trigger,
    # command build, lock); why_new=units fake tmux; this runs the real one; seam=fake codex,
    # SWITCHBOARD_RESUME_SMOKE; no_claim=real Codex resuming (checked live)
    def test_a_quit_workspace_comes_back_on_the_next_start
      sess = create_workspace
      wt = worktree_path(sess.split("/").last)
      rec = wait_until("the agent's hook records its conversation") { ResumeRecord.read(wt) }
      assert_equal "codex", rec["agent"]
      assert_equal [[]], argv_log, "a fresh start first"

      # Let a sidebar scan note the live set, then quit as `q` does.
      wait_until("the live set names the workspace") { Restore.live_files.any? { |f| File.read(f).include?(File.realpath(wt)) } }
      close_pty
      stop_drain
      run_bin("quit")
      wait_until("quit closed every session") { sb_sessions.empty? }

      # Start again: a fresh server, home and its sidebar, and nothing else.
      boot_server
      source_tmux_fragment
      attach_client
      spawn_home_sidebar
      back = wait_until("the workspace's session comes back on its own") { sb_sessions.find { |s| s.start_with?("sb/proj/") } }
      wait_until("its agent resumed the same conversation") { argv_log.size == 2 }
      assert_equal ["resume", rec["session_id"]], argv_log.last.first(2)
      refute_nil sidebar_pane_ids(back).first, "the restored session has its sidebar"
      assert_equal HOME, client_session, "the restore didn't move the client"
      sleep 1
      assert_equal 2, argv_log.size, "resumed exactly once"
    end

    def live_set_names?(wt)
      Restore.live_files.any? { |f| File.read(f).include?(File.realpath(wt)) }
    end

    # Value: protects=with nobody looking (no client, no sidebar on screen, as after a start at
    # login), a hand close still leaves the live set through the session-closed hook (G1);
    # fails_when=the fragment's hooks or note-live don't fire or don't write; why_new=only visible
    # sidebars wrote the set before; seam=the real fragment and binary; no_claim=launchd
    def test_a_hand_close_with_nothing_attached_leaves_the_live_set
      sess = create_workspace
      wt = worktree_path(sess.split("/").last)
      wait_until("the live set names the workspace") { live_set_names?(wt) }
      close_pty
      stop_drain
      sidebar_pane_ids(HOME).each { |pane| tmux!("kill-pane", "-t", pane) } # no sidebar left to scan
      tmux!("kill-session", "-t", "=#{sess}")
      wait_until("the session-closed hook drops it") { !live_set_names?(wt) }
    end
  end
end
