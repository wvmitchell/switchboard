# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "yaml"
require "stringio"

module Switchboard
  # Restore: the per-server live set, and bringing its workspaces back on the next start.
  # tmux is faked by a small in-memory server (identity, sessions, created sessions).
  class RestoreTest < SandboxTest
    IDS = { "ws1" => "1f253fc9-bcc5-48d5-a576-b20b07cc3918", "ws2" => "01a24c97-68d3-70d3-b40b-2d8ef9923b0d",
            "ws3" => "6feb70af-ac84-4a02-859d-924c20c2e815" }.freeze

    def setup
      super
      ENV.delete("SWITCHBOARD_SANDBOX")
      repo = temp_git_repo
      @wts = IDS.keys.to_h do |leaf|
        dir = path("wts", "proj", leaf)
        git(repo, "worktree", "add", "-q", "-b", leaf, dir)
        [leaf, Worktree.new(project: "proj", path: File.realpath(dir), branch: leaf, primary: false)]
      end
      File.write(path("t.jsonl"), "{}")
      @transcript = File.realpath(path("t.jsonl"))
      File.write(Config.path, YAML.dump("worktree_root" => path("wts"), "session_command" => "claude",
                                        "projects" => [{ "name" => "proj", "path" => repo }]))
      @config = Config.new
      @server = "100-200"
      @live = []    # tmux sessions: [{ name:, path: }]
      @created = [] # [name, dir, command]
    end

    def record(leaf, fields = {})
      wt = @wts.fetch(leaf)
      ResumeRecord.update(wt.path) do
        { "agent" => "claude", "session_id" => IDS[leaf], "pid" => 4242, "proc_start" => "x", "transcript" => @transcript,
          "cwd" => wt.path, "generation" => Resume.generation(wt.path), "rc" => false, "monitoring" => false }.merge(fields)
      end
    end

    def session!(leaf)
      wt = @wts.fetch(leaf)
      @live << { name: Tmux.session_name(wt), path: wt.path }
    end

    # Run the block against the fake tmux.
    def tmux
      server = -> { @server }
      live = -> { @live }
      created = @created
      stub_method(Tmux, :server_identity, ->(*) { server.call }) do
        stub_method(Tmux, :sessions, ->(*) { live.call.dup }) do
          stub_method(Tmux, :ensure_session, lambda { |name, dir, cmd|
            created << [name, dir, cmd]
            live.call << { name: name, path: dir }
            true
          }) do
            stub_method(Tmux, :ensure_sidebar, ->(*) {}) do
              stub_method(Resume, :spawn_check, ->(*) {}) do
                stub_method(ProcessIdentity, :identity, ->(*) { :different }) { yield }
              end
            end
          end
        end
      end
    end

    def run_restore(**opts)
      out = StringIO.new
      code, results = Restore.run(@config, out: out, err: StringIO.new, sleeper: ->(_) {}, **opts)
      [code, results, out.string]
    end

    # Value: protects=what was running before `q` comes back on the next start, monitors first, and only that (decisions 2, 3; S34, E2); fails_when=the set isn't kept per generation, a hand-closed or recordless workspace comes back, or order ignores monitors; why_new=new; seam=fake tmux; no_claim=real tmux sessions (smoke)
    def test_quit_then_start_restores_what_was_running_monitors_first
      record("ws1")
      record("ws2", "monitoring" => true)
      record("ws3") # closed by hand before the quit: not in the set
      tmux do
        session!("ws1")
        session!("ws2")
        will, = Restore.before_quit(@config, @wts.values)
        assert_equal 2, will
        @live.clear # q killed them
        @server = "300-400" # and the server went with them
        code, results, out = run_restore
        assert_equal 0, code
        assert_equal %w[ws2 ws1], @created.map { |name, _, _| name.split("/").last }
        assert(@created.all? { |_, _, cmd| cmd.start_with?("claude --resume") })
        assert_equal Resume::CARRY_ON, Shellwords.split(@created.first.last).last, "the monitor gets the prompt"
        assert_equal %i[resumed resumed], results.map(&:code)
        assert_match(%r{proj/ws2  resumed claude}, out)
        assert_empty Restore.live_files.select { |f| Restore.read_live(f)["generation"] != Restore.generation }, "the set is spent"
        assert_equal 0, run_restore.first
        assert_equal 2, @created.size, "a second start restores nothing"
      end
    end

    # Value: protects=q notes who was mid-turn or running background work, and the next start tells them; fails_when=before_quit skips the note or the restore drops the prompt; why_new=new; seam=fake tmux, sessions stubbed; no_claim=real agents acting on it
    def test_q_notes_what_it_cuts_short_and_the_restore_says_so
      record("ws1")
      record("ws2")
      FileUtils.mkdir_p(AgentState.state_dir)
      File.write(File.join(AgentState.state_dir, "a"), "thinking\t#{@wts['ws1'].path}\t#{Time.now.to_i}\n")
      ws2 = @wts["ws2"].path
      tmux do
        session!("ws1")
        session!("ws2")
        stub_method(ClaudeSessions, :scan, ->(*) { { ws2 => [{ status: "busy", session_id: "x" }] } }) do
          Restore.before_quit(@config, @wts.values)
        end
        AgentState.clear_all if AgentState.respond_to?(:clear_all) # what quit_all does next
        @live.clear
        @server = "300-400"
        run_restore
        prompts = @created.to_h { |name, _, cmd| [name.split("/").last, Shellwords.split(cmd).last] }
        assert_equal Resume.prompt_for({ "interrupted" => ["turn"] }), prompts["ws1"]
        assert_equal Resume.prompt_for({ "interrupted" => ["background"] }), prompts["ws2"]
      end
    end

    def test_q_on_a_server_that_stays_up_still_counts_as_a_restart
      record("ws1")
      tmux do
        session!("ws1")
        Restore.before_quit(@config, @wts.values)
        @live.clear # same server: another tmux session kept it alive
        run_restore
        assert_equal 1, @created.size
      end
    end

    def test_a_crash_restores_the_last_scans_set
      record("ws1")
      tmux do
        session!("ws1")
        Restore.note_live(@wts.values)
        @live.clear
        @server = "999-1" # no quit: the server died
        run_restore
        assert_equal 1, @created.size
      end
    end

    def test_skips_say_why
      record("ws1")
      record("ws2", "transcript" => path("gone"))
      tmux do
        %w[ws1 ws2 ws3].each { |l| session!(l) }
        Restore.before_quit(@config, @wts.values)
        @live.select! { |s| s[:name].end_with?("ws1") } # ws1's session survived somehow
        @server = "300-400"
        _, results, out = run_restore
        assert_empty @created
        assert_equal %i[no_record session_exists transcript_gone].sort, results.map(&:code).sort
        assert_match(/ws2  skip: transcript-gone/, out)
      end
    end

    def test_dry_run_changes_nothing
      record("ws1")
      tmux do
        session!("ws1")
        Restore.before_quit(@config, @wts.values)
        @live.clear
        @server = "300-400"
        _, results, out = run_restore(dry_run: true)
        assert_empty @created
        assert_equal [:resumes], results.map(&:code)
        assert_match(/ws1  resume claude/, out)
        refute_nil Restore.previous, "the set waits for the real run"
      end
    end

    # Value: protects=the dry run answers "what would my next q bring back" while everything is open, instead of saying session-exists for every workspace; fails_when=the preview applies restore's own rules to running sessions; why_new=reported live after the 0.92.0 upgrade; seam=fake tmux; no_claim=none
    def test_dry_run_with_nothing_pending_previews_the_next_quit
      record("ws1", "monitoring" => true)
      record("ws2", "transcript" => path("gone"))
      tmux do
        %w[ws1 ws2 ws3].each { |l| session!(l) }
        _, results, out = run_restore(dry_run: true)
        assert_empty @created
        assert_match(/next start would bring back/, out)
        assert_match(%r{proj/ws1  resume claude \(told to pick its loop back up\)}, out)
        assert_match(%r{proj/ws2  skip: transcript-gone}, out)
        assert_match(%r{proj/ws3  skip: no-record}, out)
        assert_equal %i[no_record resumes transcript_gone], results.map(&:code).sort
      end
    end

    # Value: protects=q during a restore stops it before the next session, and a new server mid-run too (S38, ENG-3); fails_when=the run doesn't re-check before each create; why_new=new; seam=fake tmux; no_claim=real timing
    def test_a_quit_mid_run_stops_the_restore
      record("ws1")
      record("ws2")
      tmux do
        session!("ws1")
        session!("ws2")
        Restore.before_quit(@config, @wts.values)
        @live.clear
        @server = "300-400"
        sleeper = ->(_) { File.write(Restore.epoch_file, (Restore.epoch + 1).to_s) } # a q during the stagger
        _, results, = [*Restore.run(@config, out: StringIO.new, sleeper: sleeper)]
        assert_equal 1, @created.size
        assert_equal :canceled, results.last.code
      end
    end

    def test_a_held_lock_is_busy
      tmux do
        FileUtils.mkdir_p(Restore.dir)
        File.open(Restore.lock_file, File::RDWR | File::CREAT) do |f|
          f.flock(File::LOCK_EX)
          assert_equal Restore::BUSY, Restore.run(@config, out: StringIO.new).first
          refute Restore.lock_free?
        end
      end
    end

    def test_no_server_says_so
      @server = nil
      tmux do
        code, _, out = run_restore
        assert_equal 1, code
        assert_match(/no tmux server/, out)
      end
    end

    # Value: protects=restore never opens a session into an unfinished dispatch or a delete in progress (ENG-13); fails_when=launch skips its re-checks; why_new=new; seam=fake tmux; no_claim=none
    def test_launch_rechecks_setup_and_delete
      record("ws1")
      record("ws2")
      tmux do
        gen = Restore.generation
        PendingDelete.mark(@wts["ws1"].path)
        assert_equal :deleting, Restore.launch(@config, @wts["ws1"], gen).code
        stub_method(Creation, :for_path, ->(*) { { "setup_ok" => false } }) do
          assert_equal :not_set_up, Restore.launch(@config, @wts["ws2"], gen).code
        end
        assert_empty @created
      end
    end

    def test_a_long_idle_workspace_seen_alive_still_comes_back_but_a_stale_one_doesnt
      record("ws1")
      record("ws2")
      tmux do
        gen = "old/0"
        now = Time.now.to_i
        Restore.write_json(Restore.live_file(gen), { "generation" => gen,
                                                     "seen" => { @wts["ws1"].path => now - 60, @wts["ws2"].path => now - (15 * 86_400) } })
        _, results, = run_restore
        assert_equal({ "ws1" => :resumed, "ws2" => :stale_record }, results.to_h { |r| [r.wt.path.split("/").last, r.code] })
      end
    end

    def test_delete_forgets_the_workspace_everywhere
      record("ws1")
      tmux do
        session!("ws1")
        Restore.note_live(@wts.values)
        @live.clear
        @server = "300-400"
        run_restore
        real = @wts["ws1"].path
        session!("ws1")
        Restore.note_live(@wts.values)
        Restore.forget(real)
        (Restore.live_files + [Restore.last_file]).each { |f| refute_includes File.read(f), real, f }
      end
    end

    def test_the_sandbox_is_left_alone_unless_the_smoke_test_opts_in
      ENV["SWITCHBOARD_SANDBOX"] = "1"
      refute Restore.enabled?
      ENV["SWITCHBOARD_RESUME_SMOKE"] = "1"
      assert Restore.enabled?
    ensure
      ENV.delete("SWITCHBOARD_RESUME_SMOKE")
    end

    # A crash in generation "gen", leaving `leaves` in its live set.
    def crash_with(*leaves)
      leaves.each { |l| session!(l) }
      Restore.note_live(@wts.values)
      @live.clear
      @server = "#{@server}9" # the server died
    end

    def probe_with(table)
      calls = []
      stub_method(NetWait, :probe, lambda { |host, _port|
        calls << host
        table.fetch(host)
      }) { yield calls }
    end

    def offline = { "api.anthropic.com" => "SocketError", "api.openai.com" => "SocketError" }

    # Value: protects=a second power cut while the first restore waits offline loses nothing (D5/G2); fails_when=the earlier set is spent before its workspaces come back; why_new=new; seam=fake tmux, NetWait.probe stubbed; no_claim=real network timing
    def test_a_second_outage_while_waiting_offline_still_brings_it_back_once
      record("ws1")
      ENV["SWITCHBOARD_RESTORE_NET_WAIT"] = "60"
      tmux do
        crash_with("ws1")
        probe_with(offline) do
          code, results, = run_restore
          assert_equal 1, code, "a manual run that ran out of waiting says so"
          assert_equal [:awaiting_network], results.map(&:code)
        end
        assert_empty @created
        assert_equal [@wts["ws1"].path], Restore.pending.keys
        assert_empty Restore.earlier, "the set moved into the ledger"
        out, = capture_io { Doctor.doctor_pending_restore(Restore.last_run) }
        assert_match(/1 workspace still waiting to come back after a restart \(awaiting-network\)/, out)
        @server = "second-outage" # nothing ran in between: the server died again
        probe_with("api.anthropic.com" => nil) { run_restore }
        assert_equal ["sb/proj/ws1"], @created.map(&:first).map { |n| n.sub(/\A.*?(proj)/, 'sb/\1') }
        assert_empty Restore.pending
        run_restore
        assert_equal 1, @created.size, "restored exactly once"
      end
    end

    # Value: protects=a workspace the user opened and then closed by hand while a restore waited stays closed after the next crash (G2); fails_when=the ledger isn't settled when a later generation sees the session; why_new=the union approach resurrected it; seam=fake tmux; no_claim=none
    def test_opened_then_closed_by_hand_while_pending_stays_closed
      record("ws1")
      tmux do
        crash_with("ws1")
        Restore.absorb(Restore.generation)
        refute_empty Restore.pending
        session!("ws1") # opened by hand in this generation
        Restore.note_live(@wts.values)
        assert_empty Restore.pending, "seen alive: it's the user's again"
        @live.clear # closed by hand
        Restore.note_live(@wts.values)
        @server = "crash-again"
        run_restore
        assert_empty @created
      end
    end

    # Value: protects=with one provider up and the other down, the reachable agents come back now and the others stay pending; a quit while waiting leaves them for the next start without replaying the first (G2); fails_when=the run is all-or-nothing, or settles the whole ledger at the end; why_new=new; seam=fake tmux, probe stubbed, Resume.for_open stubbed; no_claim=real Codex
    def test_one_provider_up_restores_its_agents_and_keeps_the_rest_pending
      record("ws1")
      record("ws2", "agent" => "codex")
      ENV["SWITCHBOARD_RESTORE_NET_WAIT"] = "600"
      srv = -> { @server = "quit-during-wait" }
      tmux do
        crash_with("ws1", "ws2")
        stub_method(Resume, :for_open, ->(*) { ["agent", nil] }) do
          probe_with("api.anthropic.com" => nil, "api.openai.com" => "SocketError") do
            out = StringIO.new
            err = StringIO.new
            Restore.run(@config, out: out, err: err, sleeper: ->(s) { srv.call if s == 1 })
            assert_match(/waiting for the network \(api\.openai\.com:443: SocketError\) before restoring 1 workspace/, err.string)
          end
          assert_equal ["ws1"], @created.map { |n, _, _| n.split("/").last }
          assert_equal [@wts["ws2"].path], Restore.pending.keys
          probe_with("api.anthropic.com" => nil, "api.openai.com" => nil) { run_restore }
          assert_equal %w[ws1 ws2], @created.map { |n, _, _| n.split("/").last }
        end
      end
    end

    # Value: protects=an unreadable config or a missing project folder at login never counts as "workspace gone" (Codex critical); fails_when=unmatched paths are settled as worktree_gone without a whole listing; why_new=a delayed mount would consume the set; seam=fake tmux; no_claim=real mounts
    def test_a_broken_config_keeps_everything_pending_until_it_reads_again
      record("ws1")
      tmux do
        crash_with("ws1")
        good = File.read(Config.path)
        File.write(Config.path, "projects: [unclosed")
        _, results, = Restore.run(Config.new, out: StringIO.new, err: StringIO.new, sleeper: ->(_) {})
        assert_equal [:projects_unreadable], results.map(&:code)
        refute_empty Restore.pending
        File.write(Config.path, good)
        run_restore
        assert_equal 1, @created.size
      end
    end

    def test_a_missing_project_folder_keeps_its_workspaces_pending
      record("ws1")
      tmux do
        crash_with("ws1")
        repo = YAML.load_file(Config.path)["projects"].first["path"]
        File.rename(repo, "#{repo}.away") # not mounted yet
        _, results, = run_restore
        assert_equal [:projects_unreadable], results.map(&:code)
        refute_empty Restore.pending
        File.rename("#{repo}.away", repo)
        run_restore
        assert_equal 1, @created.size
      end
    end

    # Value: protects=the session hooks' writer never shrinks the set from a partial listing, and records with no sidebar on screen (G1); fails_when=note_live_now writes on an incomplete inventory, or needs a drawn tree; why_new=hidden sidebars wrote empty sets; seam=fake tmux; no_claim=the real hook firing (smoke)
    def test_the_hook_writer_lists_everything_and_skips_a_partial_listing
      tmux do
        session!("ws1")
        session!("ws2")
        Restore.note_live_now(@config)
        assert_equal [@wts["ws1"].path, @wts["ws2"].path].sort, Restore.read_live(Restore.live_file(Restore.generation))["seen"].keys.sort
        cfg = YAML.load_file(Config.path)
        cfg["projects"] << { "name" => "gone", "path" => path("nowhere") }
        File.write(Config.path, YAML.dump(cfg))
        @live.clear
        Restore.note_live_now(Config.new)
        assert_equal 2, Restore.read_live(Restore.live_file(Restore.generation))["seen"].size, "a partial listing writes nothing"
      end
    end

    # Value: protects=a detached monitor running for weeks with no sidebar drawn doesn't age past STALE_AFTER (G1); fails_when=monitoring on doesn't refresh seen; why_new=new; seam=fake tmux; no_claim=none
    def test_a_monitor_cycle_keeps_its_workspace_fresh
      tmux do
        gen = Restore.generation
        old = Time.now.to_i - (20 * 86_400)
        Restore.write_json(Restore.live_file(gen), { "generation" => gen, "seen" => { @wts["ws1"].path => old } })
        Restore.note_seen(@wts["ws1"].path)
        assert_operator Restore.read_live(Restore.live_file(gen))["seen"][@wts["ws1"].path], :>, Time.now.to_i - 5
        Restore.note_seen(@wts["ws2"].path)
        refute Restore.read_live(Restore.live_file(gen))["seen"].key?(@wts["ws2"].path), "only workspaces already in the set"
      end
    end

    # Value: protects=whatever changed while the restore waited wins: a session opened by hand, resume_on_restart turned off (G5); fails_when=launch uses the plan or config from before the wait; why_new=an uncapped wait made the window hours long; seam=fake tmux; no_claim=none
    def test_launch_rereads_the_config_and_the_sessions
      record("ws1")
      record("ws2")
      tmux do
        gen = Restore.generation
        session!("ws1")
        assert_equal :session_exists, Restore.launch(@config, @wts["ws1"], gen).code
        cfg = YAML.load_file(Config.path).merge("resume_on_restart" => false)
        File.write(Config.path, YAML.dump(cfg))
        assert_equal :opted_out, Restore.launch(@config, @wts["ws2"], gen).code, "the config read before the wait is stale"
        assert_empty @created
      end
    end

    # Value: protects=a session tmux failed to create stays pending, told apart from one that already exists (G4); fails_when=both read as session_exists and settle; why_new=new; seam=fake tmux; no_claim=send-keys failures (the launch check catches those)
    def test_a_failed_create_is_launch_failed_and_stays_pending
      record("ws1")
      tmux do
        crash_with("ws1")
        stub_method(Tmux, :ensure_session, ->(*) { false }) do
          _, results, = run_restore
          assert_equal [:launch_failed], results.map(&:code)
        end
        refute_empty Restore.pending
      end
    end

    # Value: protects=`resume-all --no-wait` reaches a run already waiting, instead of bouncing off its lock (G6); fails_when=the waiter never checks; why_new=new; seam=fake tmux, probe stubbed; no_claim=real concurrency
    def test_no_wait_tells_a_waiting_run_to_go
      record("ws1")
      ENV["SWITCHBOARD_RESTORE_NET_WAIT"] = "600"
      tmux do
        crash_with("ws1")
        nowait = -> { File.write(Restore.nowait_file, "") }
        probe_with(offline) do
          code, results, = [*Restore.run(@config, out: StringIO.new, err: StringIO.new, sleeper: ->(_) { nowait.call })]
          assert_equal 0, code
          assert_equal [:resumed], results.map(&:code)
        end
        refute File.exist?(Restore.nowait_file)
      end
    end

    def test_no_wait_while_another_run_holds_the_lock_leaves_word_for_it
      tmux do
        FileUtils.mkdir_p(Restore.dir)
        File.open(Restore.lock_file, File::RDWR | File::CREAT) do |f|
          f.flock(File::LOCK_EX)
          out = StringIO.new
          assert_equal 0, Restore.run(@config, mode: :none, out: out).first
          assert File.exist?(Restore.nowait_file)
          assert_match(/go ahead/, out.string)
          assert_equal Restore::BUSY, Restore.run(@config, out: StringIO.new, sleeper: ->(_) {}).first
        end
      end
    end

    def test_a_sidebar_start_never_waits_and_a_login_start_waits_without_a_cap
      ENV.delete("SWITCHBOARD_RESTORE_NET_WAIT")
      assert_equal 0, Restore.wait_for(:sidebar)
      assert_equal Float::INFINITY, Restore.wait_for(:booted)
      assert_equal 120, Restore.wait_for(:manual)
      ENV["SWITCHBOARD_RESTORE_NET_WAIT"] = "7"
      assert_equal 7, Restore.wait_for(:booted)
    end

    def test_a_conversation_from_a_subfolder_resumes_there
      wt = @wts["ws1"]
      sub = File.join(wt.path, "svc")
      FileUtils.mkdir_p(sub)
      record("ws1", "cwd" => sub)
      stub_method(ProcessIdentity, :identity, ->(*) { :different }) do
        cmd, = Resume.for_open(@config, wt)
        assert_equal "cd #{Shellwords.escape(sub)} && claude --resume #{IDS['ws1']}", cmd
      end
    end
  end
end
