# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "yaml"
require "stringio"

module Switchboard
  # Resume (ops) and ResumeRecord (state): recording a workspace's agent conversation from its
  # hooks, building the command that resumes it, and deciding when it may.
  class ResumeTest < SandboxTest
    ID = "1f253fc9-bcc5-48d5-a576-b20b07cc3918"
    OTHER = "01a24c97-68d3-70d3-b40b-2d8ef9923b0d"
    START = "Sun Dec  6 13:18:00 2026"

    def setup
      super
      repo = temp_git_repo
      @wt_path = path("wts", "proj", "ws1")
      git(repo, "worktree", "add", "-q", "-b", "ws1", @wt_path)
      @wt_path = File.realpath(@wt_path)
      @wt = Worktree.new(project: "proj", path: @wt_path, branch: "ws1", primary: false)
      File.write(path("transcript.jsonl"), "{}\n")
      @transcript = File.realpath(path("transcript.jsonl"))
      write_config
    end

    def write_config(extra = {}, project_extra = {})
      data = { "worktree_root" => path("wts"), "agent_dispatch" => false, "session_command" => "claude",
               "projects" => [{ "name" => "proj", "path" => path("repo") }.merge(project_extra)] }
      File.write(Config.path, YAML.dump(data.merge(extra)))
      @config = Config.new
    end

    def claude_agent(pid: 4242, rc: false)
      { agent: "claude", pid: pid, proc_start: START, rc: rc }
    end

    def payload(id = ID, extra = {})
      { "session_id" => id, "transcript_path" => @transcript, "cwd" => @wt_path, "source" => "startup" }.merge(extra)
    end

    # Run SessionStart as an interactive agent in the workspace's own session.
    def start!(agent: claude_agent, id: ID, in_session: true, extra: {})
      stub_method(Resume, :agent_process, ->(*) { agent }) do
        stub_method(Resume, :in_workspace_session?, ->(*) { in_session }) do
          Resume.session_start(@config, @wt, payload(id, extra))
        end
      end
    end

    def record = ResumeRecord.read(@wt_path)

    def seed(fields = {})
      ResumeRecord.update(@wt_path) do
        { "agent" => "claude", "session_id" => ID, "pid" => 4242, "proc_start" => START, "transcript" => @transcript,
          "cwd" => @wt_path, "generation" => Resume.generation(@wt_path), "rc" => false, "monitoring" => false,
          "attempts" => [], "failed" => false, "at" => 1 }.merge(fields)
      end
    end

    # Value: protects=a SessionStart from the workspace's interactive agent records its conversation, from the payload's id; fails_when=the writer drops a field or keys by the sessions file; why_new=new store; seam=agent_process/in_workspace_session? stubbed; no_claim=real ps/tmux lookups
    def test_session_start_records_the_payloads_conversation
      start!
      rec = record
      assert_equal "claude", rec["agent"]
      assert_equal ID, rec["session_id"]
      assert_equal @transcript, rec["transcript"]
      assert_equal @wt_path, rec["worktree"]
      assert_equal Resume.generation(@wt_path), rec["generation"]
      refute_nil rec["generation"]
    end

    # Value: protects=headless runs and other folders' agents never touch the record (S25/ENG-10); fails_when=the pane check or the agent check is skipped; why_new=new; seam=stubs; no_claim=tty matching against real tmux
    def test_only_an_interactive_agent_in_the_workspaces_session_records
      start!(in_session: false)
      assert_nil record, "an agent outside the workspace's panes (a headless run in the folder)"
      start!(agent: nil)
      assert_nil record, "no interactive agent found"
      start!(id: "not-a-uuid")
      assert_nil record, "an id we don't recognize"
    end

    def test_the_gate_stops_new_records_but_not_the_end_clear
      write_config("resume_on_restart" => false)
      start!
      assert_nil record
      write_config
      start!
      write_config({}, "resume_on_restart" => false)
      Resume.session_end(@wt, { "session_id" => ID, "reason" => "prompt_input_exit" })
      assert_nil record, "ending the agent forgets it even with resume off (ENG-15)"
    end

    # Value: protects=the carry-on prompt goes only to the conversation that ran the loop (ENG-11); fails_when=monitoring survives a switch to another conversation; why_new=new; seam=stubs; no_claim=none beyond protects
    def test_monitoring_survives_only_the_same_conversation
      seed("monitoring" => true)
      start!(extra: { "source" => "resume" })
      assert record["monitoring"], "a resume of the same conversation keeps it"
      start!(id: OTHER)
      refute record["monitoring"], "another conversation doesn't inherit the loop"
    end

    def test_session_end_reasons
      { "prompt_input_exit" => nil, "logout" => nil, "clear" => nil, "other" => ID, "something_new" => nil }.each do |reason, kept|
        seed
        Resume.session_end(@wt, { "session_id" => ID, "reason" => reason })
        kept ? assert_equal(kept, record&.dig("session_id"), reason) : assert_nil(record, reason)
      end
      assert_equal "something_new", Resume.unknown_reason, "doctor's canary"
    end

    # Value: protects=`/resume` inside Claude forgets the conversation it left without doctor calling the reason unknown, and a canary an older release wrote for it goes quiet; fails_when=resume is missing from CLAUDE_REASONS or the stored canary isn't re-checked; why_new=seen live on 2.1.337 after a `/resume`; seam=none; no_claim=none
    def test_a_resume_inside_claude_ends_the_old_conversation_quietly
      seed
      Resume.session_end(@wt, { "session_id" => ID, "reason" => "resume" })
      assert_nil record
      assert_nil Resume.unknown_reason
      KeyedMarkerStore.write(File.dirname(Resume.canary_file), File.basename(Resume.canary_file), "resume")
      assert_nil Resume.unknown_reason, "a canary from before this release knew the reason"
    end

    def test_session_end_of_another_conversation_leaves_the_record
      seed
      Resume.session_end(@wt, { "session_id" => OTHER, "reason" => "prompt_input_exit" })
      assert_equal ID, record["session_id"]
    end

    def test_codex_end_always_forgets
      seed("agent" => "codex", "session_id" => OTHER)
      Resume.session_end(@wt, { "session_id" => OTHER, "reason" => "other" }) # Codex /quit reports `other`
      assert_nil record
    end

    # Value: protects=a damaged record is no record, never a wrong resume (S44); fails_when=validation is skipped on read; why_new=new; seam=none; no_claim=none
    def test_a_malformed_record_reads_as_none
      seed
      file = ResumeRecord.file(@wt_path)
      data = JSON.parse(File.read(file))
      [{ "session_id" => "x; rm -rf ~" }, { "agent" => "aider" }, { "pid" => 0 }, { "proc_start" => "" }].each do |bad|
        File.write(file, JSON.generate(data.merge(bad)))
        assert_nil record, bad.inspect
      end
    end

    def test_an_invalid_rewrite_drops_the_old_conversation
      seed
      ResumeRecord.update(@wt_path) { |cur| cur.merge("session_id" => "nope") }
      assert_nil record, "the old id no longer names the workspace's conversation"
    end

    # Value: protects=the resume command carries the user's settings and never drops them (ENG-14, DX-10); fails_when=flags are lost, a bare resume replaces a non-plain command, or --remote-control swallows the prompt; why_new=new builder; seam=none; no_claim=the agents accepting these argv (checked live)
    def test_command_shapes
      claude = { "agent" => "claude", "session_id" => ID, "rc" => false, "monitoring" => false }
      codex = { "agent" => "codex", "session_id" => OTHER, "rc" => false, "monitoring" => false }
      cases = {
        [claude, "claude --dangerously-skip-permissions"] => "claude --dangerously-skip-permissions --resume #{ID}",
        [claude.merge("rc" => true), "claude"] => "claude --remote-control --resume #{ID}",
        [claude.merge("rc" => true), "claude --rc"] => "claude --rc --resume #{ID}",
        [codex, "codex -m o3 --search"] => "codex resume #{OTHER} -m o3 --search",
        [codex, "env CODEX_HOME=/w codex -p work"] => "env CODEX_HOME=/w codex resume #{OTHER} -p work",
        [claude, "codex"] => "claude --resume #{ID}", # agent mismatch: no settings for that agent
        [claude, ""] => "claude --resume #{ID}"
      }
      cases.each { |(rec, cmd), want| assert_equal [want, nil], Resume.command(rec, cmd), cmd }

      %w[claude\ -p claude\ --continue claude\ --resume\ x codex\ exec codex\ -m\ o3\ exec
         claude\ &&\ echo FOO=$(x)\ claude].each do |cmd|
        assert_equal [nil, :command_not_plain], Resume.command(cmd.start_with?("codex") ? codex : claude, cmd), cmd
      end
    end

    def test_a_monitoring_resume_carries_the_prompt_last
      cmd, = Resume.command({ "agent" => "claude", "session_id" => ID, "rc" => true, "monitoring" => true }, "claude")
      assert_equal ["claude", "--remote-control", "--resume", ID, Resume::CARRY_ON], Shellwords.split(cmd)
      cmd, = Resume.command({ "agent" => "codex", "session_id" => OTHER, "monitoring" => true }, "codex -s workspace-write")
      assert_equal ["codex", "resume", OTHER, "-s", "workspace-write", Resume::CARRY_ON], Shellwords.split(cmd)
    end

    # Value: protects=opening a workspace resumes only a conversation that's safe to (S28, ENG-12); fails_when=a live agent, a recreated tree or a gone transcript still resumes; why_new=new; seam=ProcessIdentity stubbed; no_claim=none
    def test_for_open_reasons
      seed
      dead = ->(*) { :different }
      stub_method(ProcessIdentity, :identity, dead) do
        assert_equal ["claude --resume #{ID}", nil], Resume.for_open(@config, @wt)
      end
      { same: :agent_alive, unknown: :agent_unknown }.each do |state, reason|
        stub_method(ProcessIdentity, :identity, ->(*) { state }) { assert_equal [nil, reason], Resume.for_open(@config, @wt) }
      end
      stub_method(ProcessIdentity, :identity, dead) do
        seed("generation" => "0-0")
        assert_equal [nil, :worktree_changed], Resume.for_open(@config, @wt)
        seed("failed" => true)
        assert_equal [nil, :resume_failed], Resume.for_open(@config, @wt)
        seed("transcript" => path("gone.jsonl"))
        assert_equal [nil, :transcript_gone], Resume.for_open(@config, @wt)
        seed
        write_config("resume_on_restart" => false)
        assert_equal [nil, :opted_out], Resume.for_open(@config, @wt)
        ResumeRecord.delete(@wt_path)
        assert_equal [nil, :no_record], Resume.for_open(@config, @wt)
      end
    end

    # Value: protects=a resume that doesn't come up stops retrying after two tries, and an unprompted Codex that's running counts as up (ENG-1/2); fails_when=success waits for a hook or one failure marks it failed; why_new=new; seam=Tmux/agent_in_session? stubbed; no_claim=real pane process trees
    def test_launch_checks
      seed
      stub_method(Tmux, :session_for, ->(*) { "sb/proj/ws1" }) do
        up = false
        stub_method(Resume, :agent_in_session?, ->(*) { up }) do
          stub_method(Resume, :spawn_check, ->(*) {}) do
            a = Resume.launched(@wt_path)
            Resume.check_launch(@wt, a, wait: 0)
            refute record["failed"], "one failed launch"
            b = Resume.launched(@wt_path)
            Resume.check_launch(@wt, b, wait: 0)
            assert record["failed"], "two in a row"
            seed
            up = true
            c = Resume.launched(@wt_path)
            Resume.check_launch(@wt, c, wait: 0)
            refute record["failed"]
            assert_equal "up", record["attempts"].last["outcome"]
          end
        end
      end
    end

    def test_a_resumed_agent_ended_before_its_first_prompt_is_forgotten
      seed("resumed" => true, "attempts" => [{ "id" => "a", "at" => 1, "outcome" => "up" }])
      stub_method(Tmux, :session_for, ->(*) { "sb/proj/ws1" }) do
        stub_method(Resume, :agent_in_session?, ->(*) { true }) { Resume.clear_ended_resumes([@wt]) }
        refute_nil record, "still running"
        stub_method(Resume, :agent_in_session?, ->(*) { nil }) { Resume.clear_ended_resumes([@wt]) }
        refute_nil record, "can't tell"
        stub_method(Resume, :agent_in_session?, ->(*) { false }) { Resume.clear_ended_resumes([@wt]) }
        assert_nil record, "back at a shell"
      end
    end

    def test_monitoring_flag_on_off_and_lapse
      seed
      me = claude_agent
      stub_method(Resume, :agent_process, ->(*) { me.merge(pid: 9) }) { Resume.monitoring_on(@wt_path) }
      refute record["monitoring"], "another process can't mark this conversation"
      stub_method(Resume, :agent_process, ->(*) { me }) { Resume.monitoring_on(@wt_path) }
      assert record["monitoring"]
      stub_method(ProcessIdentity, :identity, ->(*) { :different }) { ResumeRecord.monitoring_lapsed(@wt_path) }
      assert record["monitoring"], "an outage keeps it"
      stub_method(ProcessIdentity, :identity, ->(*) { :same }) { ResumeRecord.monitoring_lapsed(@wt_path) }
      refute record["monitoring"], "the loop stopped while the agent ran"
      Resume.monitoring_off(@wt_path)
      refute record["monitoring"]
    end

    def test_a_lapsed_marker_clears_the_flag_through_the_gc
      seed("monitoring" => true)
      Monitoring.mark(@wt_path, ttl: 1)
      stub_method(ProcessIdentity, :identity, ->(*) { :same }) { Monitoring.live_paths(Time.now + 60) }
      refute record["monitoring"]
    end

    def test_rc_follows_the_matching_session
      seed
      Resume.refresh_rc({ @wt_path => [{ session_id: OTHER, bridge_id: "session_abc" }] })
      refute record["rc"], "another conversation's link"
      Resume.refresh_rc({ @wt_path => [{ session_id: ID, bridge_id: "session_abc" }] })
      assert record["rc"]
      Resume.refresh_rc({ @wt_path => [{ session_id: ID, bridge_id: nil }] })
      refute record["rc"]
    end

    # Value: protects=the launch check finds the agent anywhere under a work pane, node-wrapped too, and never counts the sidebar; fails_when=only the pane's own process is checked or the sidebar pane counts; why_new=new; seam=tmux/ps tables stubbed; no_claim=real ps output
    def test_agent_in_session_walks_each_work_panes_process_tree
      panes = [{ pid: 10, sidebar: true }, { pid: 20, sidebar: false }]
      table = { 10 => { ppid: 1, args: %w[switchboard sidebar] }, 11 => { ppid: 10, args: %w[codex] },
                20 => { ppid: 1, args: %w[-zsh] }, 21 => { ppid: 20, args: %w[node /opt/bin/claude --resume x] } }
      stub_method(Tmux, :session_panes, ->(*) { panes }) do
        stub_method(Resume, :process_table, ->(*) { table }) do
          assert Resume.agent_in_session?("s", "claude")
          refute Resume.agent_in_session?("s", "codex"), "the sidebar pane's children don't count"
        end
        stub_method(Resume, :process_table, ->(*) { nil }) { assert_nil Resume.agent_in_session?("s", "claude") }
      end
    end

    def hook_report(state, cwd = @wt_path)
      FileUtils.mkdir_p(AgentState.state_dir)
      File.write(File.join(AgentState.state_dir, "r#{rand(1 << 30)}"), "#{state}\t#{cwd}\t#{Time.now.to_i}\n")
    end

    # Value: protects=one message names everything the restart cut short, and a plain monitor keeps its exact carry-on text; fails_when=reasons are dropped, duplicated or split into several prompts; why_new=new prompts; seam=none; no_claim=how agents act on it
    def test_the_prompt_names_what_was_cut_short
      assert_nil Resume.prompt_for({})
      assert_equal Resume::CARRY_ON, Resume.prompt_for({ "monitoring" => true, "interrupted" => [] })
      both = Resume.prompt_for({ "monitoring" => true, "interrupted" => %w[turn background] })
      assert both.start_with?(Resume::RESUMED)
      [Resume::INTERRUPTED["turn"], Resume::INTERRUPTED["background"], Resume::LOOP].each { |part| assert_includes both, part }
      assert_includes Resume.prompt_for({ "interrupted" => ["waiting"] }), "Ask again"
      assert_nil Resume.prompt_for({ "interrupted" => ["unknown"] })
    end

    # Value: protects=a turn or background work cut short is seen from the dots' files and the session status (crash: the ◷ hold); fails_when=a subfolder's report or a held chime is missed, or a done reads as cut off; why_new=new; seam=none; no_claim=Claude's status values (checked live earlier)
    def test_cut_short_reads_the_last_report_and_background_work
      assert_empty Resume.cut_short(@wt)
      hook_report("done")
      assert_empty Resume.cut_short(@wt)
      FileUtils.rm_rf(AgentState.state_dir)
      sub = File.join(@wt_path, "svc")
      FileUtils.mkdir_p(sub)
      hook_report("thinking", sub)
      assert_equal ["turn"], Resume.cut_short(@wt)
      FileUtils.rm_rf(AgentState.state_dir)
      hook_report("waiting")
      assert_equal ["waiting"], Resume.cut_short(@wt)
      assert_equal %w[waiting background], Resume.cut_short(@wt, sessions: { @wt_path => [{ status: "shell" }] })
      FileUtils.rm_rf(AgentState.state_dir)
      OffstageHold.hold(@wt_path, pid: 1)
      assert_equal ["background"], Resume.cut_short(@wt), "after a crash, the held chime says so"
    end

    # Value: protects=after a crash the resume says the turn was cut off, but after a q only what q noted counts; fails_when=for_open ignores the dots' files or overrides quit's note; why_new=new; seam=ProcessIdentity stubbed; no_claim=none
    def test_open_after_a_crash_tells_the_agent_its_turn_was_cut_off
      seed
      hook_report("thinking")
      stub_method(ProcessIdentity, :identity, ->(*) { :different }) do
        cmd, = Resume.for_open(@config, @wt)
        assert_equal Resume.prompt_for({ "interrupted" => ["turn"] }), Shellwords.split(cmd).last
        seed("interrupted" => [])
        cmd, = Resume.for_open(@config, @wt)
        assert_equal "claude --resume #{ID}", cmd, "q noted nothing cut short"
      end
    end

    def test_codex_subcommands
      assert_nil Resume.codex_subcommand(%w[-m o3 --search])
      assert_nil Resume.codex_subcommand(["fix the bug"])
      assert_equal "exec", Resume.codex_subcommand(%w[-m o3 exec])
      assert_equal "resume", Resume.codex_subcommand(%w[resume abc])
    end

    # Value: protects=the record writes inside the hook print nothing and survive background_presence off (S13); fails_when=the resume write sits behind the ∞ gate or prints; why_new=new wiring; seam=Model/agent stubs; no_claim=none
    def test_the_hook_records_with_background_presence_off_and_prints_nothing
      write_config("background_presence" => false)
      out = StringIO.new
      wt = @wt
      agent = claude_agent
      stub_method(Model, :workspace_at, ->(*) { wt }) do
        stub_method(Resume, :agent_process, ->(*) { agent }) do
          stub_method(Resume, :in_workspace_session?, ->(*) { true }) do
            with_stdin(StringIO.new(JSON.generate(payload))) do
              $stdout = out
              HookCommands.monitoring_nudge([])
            ensure
              $stdout = STDOUT
            end
          end
        end
      end
      assert_equal "", out.string
      assert_equal ID, record["session_id"]
    end

    def test_leftovers_own_the_record_and_its_lock
      seed
      assert_equal({ resume: 1, resume_locks: 1 }, Leftovers.owned_by(@wt_path).slice(:resume, :resume_locks))
      Leftovers.clear_workspace(@wt_path)
      assert_nil record
      assert_empty Dir.children(ResumeRecord.locks_dir)
    end

    def test_config_oddities
      write_config({ "resume_on_restart" => "no" }, "resume_on_restart" => 0)
      assert @config.resume_on_restart_for("proj"), "anything but false reads as on"
      assert_equal 2, @config.resume_on_restart_oddities.size
    end
  end
end
