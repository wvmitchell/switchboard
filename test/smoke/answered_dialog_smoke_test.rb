# frozen_string_literal: true

require_relative "smoke_helper"
require "json"

module Switchboard
  # An answered permission dialog end to end in a real attached sidebar: a hook-only ◆ (no
  # session ever read `waiting`, as when you approve between two scans) turns into the
  # spinner as soon as Claude's session writes `busy` after the report, with no chime, and
  # the turn's finish chimes exactly once. Sounds stay on, but go to a stand-in player on
  # PATH that logs each play instead of reaching the speakers.
  class AnsweredDialogSmokeTest < SmokeCase
    def write_project_and_config
      super
      @wt = worktree_path("ask-ws")
      FileUtils.mkdir_p(File.dirname(@wt))
      git(@project, "worktree", "add", "-q", "-b", "ask-ws", @wt, "main")
      @hook = File.join(AgentState.state_dir, "smoke-ask-ws")
      write_hook("waiting")
      @report_at = Time.at(Time.now.to_i - 5, 250_000_000, :nsec) # fractional: a whole second is no evidence
      File.utime(@report_at, @report_at, @hook)
      @plays = path("plays.log")
      bin = path("player-bin")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "afplay"), "#!/bin/sh\necho play >> '#{@plays}'\n")
      File.chmod(0o755, File.join(bin, "afplay"))
      ENV["PATH"] = "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}"
    end

    def mute_sounds; end # the stand-in player keeps them off the speakers

    def teardown
      Process.kill("TERM", @sleeper) if @sleeper
      Process.wait(@sleeper) if @sleeper
    rescue StandardError
      nil
    ensure
      super
    end

    def write_hook(state)
      FileUtils.mkdir_p(AgentState.state_dir)
      File.write(@hook, "#{state}\t#{File.realpath(@wt)}\t#{Time.now.to_i}\n")
    end

    def write_session(status, at_ms)
      FileUtils.mkdir_p(ClaudeSessions.sessions_dir)
      File.write(File.join(ClaudeSessions.sessions_dir, "#{@sleeper}.json"), JSON.generate(
        "pid" => @sleeper, "sessionId" => "smoke", "cwd" => File.realpath(@wt), "kind" => "interactive",
        "procStart" => ProcessIdentity.start_of(@sleeper), "status" => status, "statusUpdatedAt" => at_ms
      ))
    end

    def row(pane)
      capture(pane).lines.find { |l| l.include?("ask-ws") }.to_s
    end

    def plays = File.exist?(@plays) ? File.readlines(@plays).size : 0

    def test_an_unseen_approval_spins_silently_and_its_finish_chimes_once
      pane = sidebar_pane_ids(HOME).first
      refute_nil pane, "home sidebar should exist"
      tmux!("send-keys", "-t", pane, "C-l") # pick up the worktree added before boot
      wait_until("the hook-only ◆") { row(pane).match?(/[◆◇]/) }

      @sleeper = Process.spawn("sleep", "300", chdir: @wt, out: File::NULL, err: File::NULL)
      report_ms = (@report_at.to_r * 1000).to_i
      write_session("busy", report_ms + 1_500)
      wait_until("the spinner replaces the ◆ while the approved tool runs") do
        row(pane).match?(Regexp.union(Sidebar::Render::SPIN_FRAMES)) && !row(pane).match?(/[◆◇]/)
      end
      assert_equal 0, plays, "answering rings nothing"

      write_session("idle", ((Time.now.to_f - 10) * 1000).to_i)
      write_hook("done")
      wait_until("the finish chimes") { plays.positive? }
      sleep 4 # two more scans: nothing rings again
      assert_equal 1, plays, "the finish chimes exactly once"
    end
  end
end
