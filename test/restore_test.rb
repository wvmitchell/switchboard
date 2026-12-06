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
      code, results = Restore.run(@config, out: out, sleeper: ->(_) {}, **opts)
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
