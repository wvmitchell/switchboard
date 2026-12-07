# frozen_string_literal: true

require_relative "smoke_helper"
require "json"
require "open3"

module Switchboard
  # `switchboard boot` as the login item runs it: no terminal, no client ever attached, and
  # what was running before comes back. Real tmux, the real binary, the fake codex.
  class BootSmokeTest < SmokeCase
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

    # Value: protects=the start-at-login promise: with no terminal and no client, boot starts the
    # server and home, and the workspace that was running resumes its conversation exactly once
    # (G4); fails_when=boot attaches, skips the restore, or the restore depends on a client or a
    # visible sidebar; why_new=the resume smoke attaches a client; seam=fake codex,
    # SWITCHBOARD_RESUME_SMOKE, SWITCHBOARD_RESTORE_NET_WAIT=0; no_claim=launchd itself (live check)
    def test_boot_with_no_terminal_brings_back_what_was_running
      sess = create_workspace
      wt = worktree_path(sess.split("/").last)
      rec = wait_until("the agent's hook records its conversation") { ResumeRecord.read(wt) }
      wait_until("the live set names the workspace") { Restore.live_files.any? { |f| File.read(f).include?(File.realpath(wt)) } }
      close_pty
      stop_drain
      run_bin("quit")
      wait_until("quit closed every session") { sb_sessions.empty? }
      tmux("kill-server")
      wait_until("the server is gone") { !tmux!("list-sessions") }

      out, err, status = Open3.capture3(BIN, "boot", stdin_data: "")
      assert status.success?, "boot failed: #{out}#{err}"
      assert_match(/switchboard started; bringing back what was running/, out)
      back = wait_until("the workspace comes back with no client") { sb_sessions.find { |s| s.start_with?("sb/proj/") } }
      wait_until("its agent resumed the same conversation") { argv_log.size == 2 }
      assert_equal ["resume", rec["session_id"]], argv_log.last.first(2)
      refute_nil sidebar_pane_ids(back).first, "the restored session has its sidebar"
      refute_nil sidebar_pane_ids(HOME).first, "home has its sidebar"
      assert_empty tmux("list-clients").strip, "nothing ever attached"
      assert_equal({ "origin" => "manual", "outcome" => "started", "restore" => "queued" },
                   BootStatus.read.slice("origin", "outcome", "restore"))

      out, = Open3.capture3(BIN, "boot", stdin_data: "")
      assert_match(/already running; nothing to bring back/, out)
      sleep 1
      assert_equal 2, argv_log.size, "resumed exactly once"
    end
  end
end
