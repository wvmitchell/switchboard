# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Folder projects end to end: a project with no git, whose sessions are its marked
  # subfolders. Real folders, markers and stores; tmux and the process scans are stubbed
  # (no server runs in the sandbox), and a tripwire fails any git call where none belongs.
  class FolderProjectsTest < SandboxTest
    def setup
      super
      File.write(Config.path, YAML.dump("worktree_root" => path("worktrees"), "base" => "main", "projects" => []))
      entry, err = stub_method(CodeReload, :folder_blind_panes, -> { [] }) { Registrar.create_folder(Config.new, "ops") } # offline: no tmux needed
      assert_nil err
      @ops = entry["path"]
    end

    def config = Config.new

    def real(dir) = File.realpath(dir)

    def session(name, epoch: 1_000, id: "id-#{name}", token: nil)
      dir = File.join(@ops, name)
      FileUtils.mkdir_p(dir)
      FolderMarkers.write_session(dir, id: id, epoch: epoch, token: token)
      dir
    end

    # Every Git module function raises: a folder project's paths must never ask git.
    def without_git(&blk)
      calls = Git.singleton_methods.map { |m| [m, ->(*, **) { flunk "Git.#{m} was called" }] }
      calls.reverse.inject(blk) { |inner, (m, impl)| -> { stub_method(Git, m, impl, &inner) } }.call
    end

    def quiet(sessions: [], &blk)
      stub_method(Tmux, :sessions_strict, -> { sessions }) do
        stub_method(Tmux, :session_panes, ->(_id) { [] }) do
          stub_method(Tmux, :session_clients, ->(_id) { [] }) do
            stub_method(Tmux, :kill_session_id, ->(_id) { true }) do
              stub_method(Agents, :scan_pids, -> { {} }) do
                stub_method(Processes, :table, -> { {} }) do
                  stub_method(Processes, :in_tree, ->(*, **) { [] }) { stub_method(Tmux, :broadcast_warm, ->(**) {}, &blk) }
                end
              end
            end
          end
        end
      end
    end

    def delete(*args)
      CLI.instance_variable_set(:@config, nil)
      out = err = code = nil
      quiet { out, err = capture_io { code = CLI.delete(args) } }
      [code, out, err]
    end

    # --- markers and the listing -----------------------------------------------------

    # Value: protects=the marker format (a cross-version contract) reads back, ignores keys
    # it doesn't know and refuses anything else; fails_when=read_session trusts any JSON;
    # why_new=the format is new; seam=none
    def test_a_session_marker_is_pinned_json_and_anything_else_is_unparseable
      dir = session("quiet-fern", epoch: 1_700_000_000_123, token: "t")
      assert_equal({ "v" => 1, "id" => "id-quiet-fern", "epoch" => 1_700_000_000_123, "token" => "t" }, FolderMarkers.read_session(dir))
      file = File.join(dir, FolderMarkers::SESSION_MARKER)
      File.write(file, %({"v":1,"id":"x","epoch":5,"later":"ok"}))
      assert_equal "x", FolderMarkers.read_session(dir)["id"], "unknown keys are a newer writer's"
      [%({"v":2,"id":"x","epoch":5}), %({"v":1,"id":"x","epoch":"5"}), "not json", %({"v":1,"id":"x","epoch":5,"pad":"#{'x' * 5000}"})].each do |body|
        File.write(file, body)
        assert_equal :unparseable, FolderMarkers.read_session(dir), body[0, 40]
      end
      File.delete(file)
      assert_nil FolderMarkers.read_session(dir)
    end

    # Value: protects=only a real, undotted subfolder with a real marker is a session, and an
    # unreadable marker still lists (sorted last) so it's never a stray; fails_when=the listing
    # follows links or drops a bad marker; why_new=folder listing is new; seam=none
    def test_the_listing_takes_marked_real_subfolders_only
      a = session("alpha", epoch: 2_000)
      b = session("bravo", epoch: 1_000)
      bad = session("charlie")
      File.write(File.join(bad, FolderMarkers::SESSION_MARKER), "garbage")
      FileUtils.mkdir_p(File.join(@ops, "unmarked"))
      FileUtils.mkdir_p(File.join(@ops, ".hidden"))
      FolderMarkers.write_session(File.join(@ops, ".hidden"), id: "h", epoch: 1)
      File.symlink(a, File.join(@ops, "link"))
      fifo = File.join(@ops, "fifo")
      FileUtils.mkdir_p(fifo)
      File.mkfifo(File.join(fifo, FolderMarkers::SESSION_MARKER))
      listed = without_git { WorkspaceList.trees(@ops, strict: true, kind: "folder") }
      assert_equal %w[alpha bravo charlie], listed.map { |w| File.basename(w[:path]) }
      assert_equal [2_000, 1_000, nil], listed.map { |w| w[:epoch] }
      ws = without_git { Model.new(config, with_dirty: false).projects.first.worktrees }
      assert_equal [b, a, bad].map { |d| real(d) }, ws.map(&:real_path), "born order, an unreadable marker last"
      assert_equal [real(File.join(@ops, "fifo")), real(File.join(@ops, "unmarked"))], Leftovers.unmarked_folders(config).map { |d| real(d) }
    end

    # Value: protects=a stored J/K rank still wins over a session's birth; fails_when=ranked
    # ignores Order for folder sessions; why_new=epoch ranks are new; seam=none
    def test_a_moved_session_keeps_its_place
      a = session("alpha", epoch: 1_000)
      b = session("bravo", epoch: 2_000)
      Order.set(b, 0.5)
      assert_equal [real(b), real(a)], Model.new(config, with_dirty: false).projects.first.worktrees.map(&:real_path)
    end

    # Value: protects=a folder project whose marker is gone never lists the repo it sits in;
    # fails_when=the listing falls through to git; why_new=kind is new; seam=none
    def test_a_folder_project_without_its_marker_lists_nothing
      outer = temp_git_repo("home")
      nested = File.join(outer, "ops")
      FileUtils.mkdir_p(File.join(nested, "quiet-fern"))
      FolderMarkers.write_session(File.join(nested, "quiet-fern"), id: "x", epoch: 1)
      assert_nil WorkspaceList.trees(nested, strict: true, kind: "folder")
      assert_empty WorkspaceList.trees(nested, kind: "folder")
    end

    # --- registering ----------------------------------------------------------------------

    # Value: protects=no two projects share a folder or a tmux prefix, and a leftover marked
    # folder can't be adopted by a git project; fails_when=clash compares names exactly;
    # why_new=the checks are new; seam=none
    def test_a_name_that_would_share_a_folder_or_sessions_is_refused
      _, err = Registrar.create_folder(config, "Ops")
      assert_equal "name-collision", err.token
      assert_match(/name taken/, err)
      _, err = Registrar.create(config, "OPS")
      assert_match(/share a folder or sessions with project ops/, err)
      Registrar.create_folder(config, "a.b")
      _, err = Registrar.create_folder(config, "a-b")
      assert_match(/a\.b/, err, "a.b and a-b share the tmux prefix sb/a-b/")
      Registrar.unregister(config, "ops")
      _, err = Registrar.create(config, "ops")
      assert_equal "marked-folder", err.token
      assert_match(/is an unregistered folder project/, err)
      assert_match(/re-add it with `switchboard add ops /, err.fix)
      _, err = Registrar.create_folder(config, "ops")
      assert_equal "marked-folder", err.token
      assert_match(/is already a folder project, not registered/, err)
      assert_match(/re-add it with `switchboard add ops /, err.fix)
    end

    # Value: protects=enable-hooks in a folder project whose markers are all gone never
    # wires the repo around it; fails_when=the CLI stops passing its config to hook_root;
    # why_new=hook_root resolved by marker only from the CLI; seam=none
    def test_enable_hooks_never_wires_the_repo_around_a_markerless_folder_project
      outer = temp_git_repo("outer")
      File.write(Config.path, YAML.dump("worktree_root" => outer, "projects" => [{ "name" => "ops", "path" => File.join(outer, "ops"), "kind" => "folder" }]))
      dir = File.join(outer, "ops", "lost")
      FileUtils.mkdir_p(dir)
      CLI.instance_variable_set(:@config, nil)
      _, err = capture_io { refute CLI.enable_hooks(dir) }
      assert_match(/not inside a git worktree or a folder session/, err)
      refute File.exist?(File.join(outer, ".claude", "settings.local.json"))
    end

    # Value: protects=create --folder never nests a project inside a folder project, even
    # through a symlinked worktree_root; fails_when=create_folder skips folder_overlap or
    # compares the unresolved spelling; why_new=final-review finding; seam=CodeReload
    def test_create_folder_never_nests_inside_a_folder_project
      link = path("wt-link")
      File.symlink(@ops, link)
      File.write(Config.path, YAML.dump(YAML.load_file(Config.path).merge("worktree_root" => link)))
      stub_method(CodeReload, :folder_blind_panes, -> { [] }) do
        _, err = Registrar.create_folder(Config.new, "nested")
        assert_equal "inside-folder-project", err&.token
      end
      refute Dir.exist?(File.join(@ops, "nested"))
    end

    # Value: protects=the older-sidebar gate passes only when no tmux server runs at all;
    # fails_when=a server that couldn't be asked reads as "no sidebars"; why_new=the gate
    # read Tmux.sessions, which can't tell the two apart; seam=sidebar_reload_targets
    def test_the_older_sidebar_gate_passes_only_with_no_server
      stub_method(CodeReload, :sidebar_reload_targets, -> {}) do
        { [] => [], nil => nil, [{ id: "$1", name: "x", path: "/" }] => nil }.each do |sessions, want|
          stub_method(Tmux, :sessions_strict, -> { sessions }) do
            want.nil? ? assert_nil(CodeReload.folder_blind_panes, sessions.inspect) : assert_equal(want, CodeReload.folder_blind_panes)
          end
        end
      end
    end

    # Value: protects=no folder project exists while a sidebar from before them runs (it
    # would ask git about the folder); fails_when=create_folder skips the check; why_new=the
    # gate is new; seam=CodeReload.folder_blind_panes
    def test_no_folder_project_is_made_while_an_older_sidebar_runs
      stub_method(CodeReload, :folder_blind_panes, -> { ["%3"] }) do
        _, err = Registrar.create_folder(config, "tools")
        assert_equal "old-sidebars", err.token
        assert_match(/1 sidebar\(s\) run an older switchboard/, err)
        assert_match(/reload-sidebars/, err.fix)
      end
      stub_method(CodeReload, :folder_blind_panes, -> {}) do
        _, err = Registrar.create_folder(config, "tools")
        assert_match(/couldn't check the running sidebars/, err)
        assert_equal "tmux-unknown", err.token
      end
      refute config.project("tools")
    end

    # Value: protects=a folder project is never re-added around a registered git project (its
    # sessions are its subfolders, and git would answer for that one); fails_when=
    # folder_overlap checks only the folder-inside-a-project direction; why_new=re-add's
    # holds-a-project refusal was untested; seam=none
    def test_a_folder_project_holding_a_registered_repo_is_not_re_added
      Registrar.unregister(config, "ops")
      tools = File.join(@ops, "tools")
      FileUtils.mkdir_p(tools)
      git(tools, "init", "-q")
      git(tools, "-c", "user.name=Switchboard Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "x")
      _, err = Registrar.register(config, tools, name: "tools")
      assert_nil err
      entry, err = Registrar.register(config, @ops)
      assert_nil entry
      assert_match(/holds project tools/, err)
      assert_equal %w[tools], Config.new.projects.map { |p| p["name"] }
    end

    def test_projects_marks_a_folder_project
      CLI.instance_variable_set(:@config, nil)
      out, = capture_io { CLI.run(%w[projects]) }
      assert_match(/ops .*\(folder\)$/, out)
      refute_match(/base/, out)
    end

    # Value: protects=`new .` from a folder project's own folder names the fix; fails_when=it
    # reads as "not in a project"; why_new=folder projects are new; seam=none
    def test_new_dot_at_a_folder_projects_root_says_to_name_it
      CLI.instance_variable_set(:@config, nil)
      ENV["TMUX"] = "/tmp/fake-tmux,1,0"
      _, err = capture_io do
        Dir.chdir(@ops) { CLI.run(%w[new .]) }
      rescue SystemExit
        nil
      end
      assert_match(/ops is a folder project: name it — switchboard new ops "<task>"/, err)
    end

    # --- creating sessions ----------------------------------------------------------------

    # Value: protects=discard after a cancel never removes what the agent or a person wrote,
    # including a grant in the hooks file; fails_when=discard removes recursively or trusts
    # `ours?`; why_new=folder discard is new; seam=none
    def test_discard_removes_only_switchboards_own_files
      project = config.project("ops")
      own = session("own")
      AgentHooks.enable(own)
      assert Creator.discard(config, project, "own", own)
      refute Dir.exist?(own)

      granted = session("granted")
      AgentHooks.enable(granted)
      settings = File.join(granted, ".claude", "settings.local.json")
      File.write(settings, JSON.generate(JSON.parse(File.read(settings)).merge("permissions" => { "allow" => ["Bash(ls)"] })))
      refute Creator.discard(config, project, "granted", granted)
      assert File.exist?(settings), "a person's grant is theirs"

      notes = session("notes")
      File.write(File.join(notes, "todo.md"), "x")
      refute Creator.discard(config, project, "notes", notes)
      assert FolderMarkers.session?(notes)
    end

    # Value: protects=a file written between the check and the removal keeps the folder, its
    # marker and its hooks; fails_when=remove_own deletes recursively or restores only the
    # marker; why_new=the rmdir removal is new; seam=WorkspaceList.user_entries (the check
    # that went stale)
    def test_a_file_written_after_the_check_keeps_the_folder_and_its_marker
      dir = session("late")
      AgentHooks.enable(dir)
      hooks = File.read(File.join(dir, WorkspaceList::SETTINGS))
      stub_method(WorkspaceList, :user_entries, lambda { |_|
        File.write(File.join(dir, "late.txt"), "x")
        []
      }) do
        refute WorkspaceList.remove_own(dir)
      end
      assert File.exist?(File.join(dir, "late.txt"))
      assert_equal "id-late", FolderMarkers.read_session(dir)["id"], "the marker is back"
      assert_equal hooks, File.read(File.join(dir, WorkspaceList::SETTINGS)), "its hooks are back"
    end

    # Value: protects=a hooks file the agent changed after the check (a grant added) is never
    # deleted, and the folder stays with its marker; fails_when=remove_own unlinks settings
    # it re-read as not ours; why_new=a race in the rollback fix; seam=WorkspaceList.user_entries
    def test_a_hooks_file_changed_after_the_check_is_kept
      dir = session("granted")
      AgentHooks.enable(dir)
      settings = File.join(dir, WorkspaceList::SETTINGS)
      stub_method(WorkspaceList, :user_entries, lambda { |_|
        data = JSON.parse(File.read(settings))
        File.write(settings, JSON.generate(data.merge("permissions" => { "allow" => ["Bash(ls)"] })))
        []
      }) do
        refute WorkspaceList.remove_own(dir)
      end
      assert_match(/Bash\(ls\)/, File.read(settings), "the grant survives")
      assert FolderMarkers.session?(dir)
    end

    # Value: protects=a Claude folder session asks Claude's trust question once, in the
    # project folder, with the session's own Claude (env prefix kept) ending at /exit, and
    # never when Claude already trusts the folder or the agent is Codex; fails_when=the check
    # runs in the session folder (its answer wouldn't cover the next), every time, for Codex,
    # or drops the env prefix; why_new=folder trust; seam=Creator.system (the pane's shell),
    # ClaudeTrust.trusted?; no_claim=Claude's dialog itself (checked live on 2.1.337)
    def test_the_first_session_asks_claude_to_trust_the_project_folder
      ran = []
      bases = []
      out = StringIO.new
      stub_method(Creator, :system, ->(*args, **kw) { ran << [args.last, kw[:chdir]]; true }) do
        stub_method(ClaudeTrust, :trusted?, ->(_dir, base: nil) { bases << base; false }) do
          Creator.trust_folder_project(@ops, "env CLAUDE_CONFIG_DIR=/c claude --model opus {task}", out, name: "ops")
          Creator.trust_folder_project(@ops, "codex --yolo", out)
          Creator.trust_folder_project(@ops, "CLAUDE_CONFIG_DIR=~/cw ~/bin/claude", out)
          Creator.trust_folder_project(@ops, "claude --append-system-prompt 'be brief'", out) # not plain: asks in its own folder
        end
        ops = @ops
        stub_method(ClaudeTrust, :trusted?, ->(dir, base: nil) { dir == ops }) { Creator.trust_folder_project(@ops, "claude", out) }
      end
      assert_equal [["env CLAUDE_CONFIG_DIR=/c claude --model opus /exit", @ops], ["CLAUDE_CONFIG_DIR=~/cw ~/bin/claude /exit", @ops]], ran,
                   "the command as written (its shell expands ~), the task left out"
      assert_equal ["/c", File.expand_path("~/cw")], bases.first(2), "trust is read where the answer goes"
      assert_match(/Claude asks once to trust ops/, out.string)
    end

    # Value: protects=a build canceled while its trust question is open never starts its
    # agent; fails_when=the check runs after the launch go-ahead; why_new=the trust check is
    # an open-ended wait; seam=Creator.trust_folder_project, Creator.run_agent
    def test_a_build_canceled_during_the_trust_question_starts_nothing
      File.write(Config.path, YAML.dump("worktree_root" => path("worktrees"), "session_command" => "claude",
                                        "projects" => [{ "name" => "ops", "path" => @ops, "kind" => "folder" }]))
      rec = Creator.dispatch(config, "ops", "")
      FileUtils.mkdir_p(rec["path"])
      Creation.transition(rec["id"], from: :queued, to: :building, **Creation.owner_fields)
      Creation.update(rec["id"], worktree_added: true)
      cancel = ->(*, **) { Creation.transition(rec["id"], from: Creation::PRE_READY, to: :canceled) }
      stub_method(Creator, :trust_folder_project, cancel) do
        stub_method(Creator, :run_agent, ->(*, **) { flunk "started an agent on a canceled build" }) do
          Creator.launch(config, rec["path"], out: StringIO.new)
        end
      end
      assert_equal "canceled", Creation.find(rec["id"])["state"]
    end

    # Value: protects=launching a folder session puts the trust question before its agent, in
    # the project folder; fails_when=launch skips the check or runs it after the agent;
    # why_new=folder trust; seam=Creator.trust_folder_project, Creator.run_agent
    def test_a_folder_sessions_launch_asks_for_trust_before_its_agent
      File.write(Config.path, YAML.dump("worktree_root" => path("worktrees"), "session_command" => "claude",
                                        "projects" => [{ "name" => "ops", "path" => @ops, "kind" => "folder" }]))
      rec = Creator.dispatch(config, "ops", "")
      FileUtils.mkdir_p(rec["path"])
      Creation.transition(rec["id"], from: :queued, to: :building, **Creation.owner_fields)
      Creation.update(rec["id"], worktree_added: true)
      order = []
      stub_method(Creator, :trust_folder_project, ->(dir, cmd, _out, name: nil) { order << [:trust, dir, cmd, name] }) do
        stub_method(Creator, :run_agent, ->(_id, cmd, dest, *_rest, **) { order << [:agent, dest, cmd] && 0 }) do
          Creator.launch(config, rec["path"], out: StringIO.new)
        end
      end
      assert_equal [[:trust, @ops, "claude", "ops"], [:agent, rec["path"], "claude"]], order
    end

    # Value: protects=a folder project's sessions run only its own setup; fails_when=the
    # global worktree_creation_command runs in a folder session; why_new=folder setup is new;
    # seam=none
    def test_a_folder_project_runs_only_its_own_setup
      File.write(Config.path, YAML.dump("worktree_root" => path("worktrees"), "worktree_creation_command" => "make setup",
                                        "projects" => [{ "name" => "ops", "path" => @ops, "kind" => "folder" },
                                                       { "name" => "own", "path" => @ops, "kind" => "folder",
                                                         "worktree_creation_command" => "./bootstrap" }]))
      assert_nil config.folder_setup_for("ops")
      assert_equal "make setup", config.worktree_creation_command_for("ops"), "the git reading is unchanged"
      assert_equal "./bootstrap", config.folder_setup_for("own")
      File.write(Config.path, YAML.dump("worktree_creation_command" => true,
                                        "projects" => [{ "name" => "ops", "path" => @ops, "kind" => "folder" }]))
      refute config.setup_invalid?("ops", folder: true), "a global it never runs can't stop it"
      assert config.setup_invalid?("ops")
    end

    # Value: protects=two `n` on one folder project build two folders, and a folder that
    # appears at a reserved name (a racer's, a person's) is never marked or claimed;
    # fails_when=add_folder reuses an existing folder or both records share one; why_new=the
    # exclusive mkdir and re-reserve were untested; seam=Creator.open_session (no tmux)
    def test_two_creations_get_their_own_folders_and_a_taken_one_is_left_alone
      first = Creator.dispatch(config, "ops", "")
      second = Creator.dispatch(config, "ops", "")
      refute_equal first["path"], second["path"]
      FileUtils.mkdir_p(first["path"])
      File.write(File.join(first["path"], "theirs.md"), "x")
      stub_method(Creator, :open_session, ->(*) { false }) do
        [first, second].each { |r| Creator.work(config, r["id"]) }
      end
      built = [first, second].map { |r| Creation.find(r["id"]) }
      assert_equal 2, built.map { |r| r["path"] }.uniq.size
      refute_includes built.map { |r| r["path"] }, first["path"], "the taken folder moved the record"
      assert_equal %w[theirs.md], Dir.children(first["path"]), "never marked as ours"
      built.each { |r| assert_equal r["id"], FolderMarkers.read_session(r["path"])["id"] }
    end

    # Value: protects=a path reached through a symlink (macOS /var vs /private/var, a hook's
    # getcwd realpath) resolves to the same session either way round; fails_when=resolve
    # compares raw paths on either side; why_new=the realpath match was only exercised in one
    # form; seam=none
    def test_a_session_resolves_through_a_symlinked_path_either_way
      dir = session("quiet-fern")
      deep = File.join(dir, "notes")
      FileUtils.mkdir_p(deep)
      alias_root = path("alias")
      File.symlink(path("worktrees"), alias_root)
      via_link = File.join(alias_root, "ops", "quiet-fern", "notes")
      [deep, real(deep), via_link].each do |p|
        assert_equal real(dir), real(Model.resolve(config, p)[2]), p
        assert_equal real(dir), real(Model.hook_root(p)), p
        assert_equal real(dir), Model.workspace_at(config, p)&.real_path, p
      end
      File.write(Config.path, YAML.dump("worktree_root" => path("worktrees"),
                                        "projects" => [{ "name" => "ops", "path" => File.join(alias_root, "ops"), "kind" => "folder" }]))
      assert_equal real(dir), Model.workspace_at(config, deep)&.real_path, "registered through the link"
      assert_equal :inside, Model.resolve(config, real(@ops)).first
    end

    # Value: protects=a folder session's agent is told at SessionStart and Stop that renaming
    # changes no branch (it has none), resolved from the hook's realpath cwd; fails_when=the
    # hook commands pass folder: false or resolve the wrong path; why_new=only RenameNudge's
    # texts were tested, not the hook wiring; seam=HookCommands.report_stop_state (spawns sh)
    def test_a_folder_sessions_rename_nudges_never_mention_a_branch
      File.write(Config.path, YAML.dump(YAML.load_file(Config.path).merge("auto_rename" => true, "agent_dispatch" => false)))
      leaf = Placeholder.generate
      dir = session(leaf)
      run = lambda do |args, payload|
        out = nil
        stub_method(HookCommands, :report_stop_state, ->(*) {}) do
          with_stdin(StringIO.new(JSON.generate(payload.merge("cwd" => real(dir))))) do
            out, = capture_io { HookCommands.rename_nudge(args) }
          end
        end
        out
      end
      stop = JSON.parse(run.call(["--stop"], "stop_hook_active" => false))
      assert_equal "block", stop["decision"]
      assert_includes stop["reason"], leaf
      refute_match(/branch/, stop["reason"])
      start = JSON.parse(run.call([], "source" => "startup"))["hookSpecificOutput"]["additionalContext"]
      assert_includes start, leaf
      refute_match(/branch/, start)
      assert HookCommands.folder_session?(real(dir))
      stub_method(Model, :resolve, ->(*) { raise "boom" }) do
        refute HookCommands.folder_session?(real(dir)), "a failed lookup only changes the wording; the block still prints"
      end
    end

    # --- delete -----------------------------------------------------------------------------

    # Value: protects=a session holding only switchboard's files goes without --force, and
    # everything it kept for it goes too; fails_when=delete asks git or leaves the name;
    # why_new=folder delete is new; seam=Tmux/process scans
    def test_an_empty_session_is_deleted_and_forgotten
      dir = session("quiet-fern")
      AgentHooks.enable(dir)
      Names.write(real(dir), "notes-bot", project: "ops", branch: nil)
      code, out, err = without_git { delete("notes-bot") }
      assert_equal 0, code, err
      assert_match(/removed: folder/, out)
      refute Dir.exist?(dir)
      refute Names.read_all[1].key?(real(@ops) + "/quiet-fern")
      assert_empty DeleteReceipt.all
    end

    # Value: protects=an agent's work in a folder session is never deleted unasked: refused
    # (exit 5) naming what's there, a contained repo first; --force is the override;
    # fails_when=the contents check misses a file; why_new=has-files is new; seam=Tmux/process scans
    def test_a_session_with_files_is_refused_until_forced
      dir = session("work")
      File.write(File.join(dir, "notes.md"), "mine")
      FileUtils.mkdir_p(File.join(dir, "repo"))
      git(File.join(dir, "repo"), "init", "-q")
      code, _, err = delete("work")
      assert_equal 5, code
      assert_match(/\A\[has-files\]/, err)
      assert_match(/^  contains a git repository at repo\n  notes.md\n  repo$/, err)
      assert Dir.exist?(dir)
      code, _, err = delete("work", "--force")
      assert_equal 0, code, err
      refute Dir.exist?(dir)
    end

    # Value: protects=even forced, a checkout linked to a repo outside the session is never
    # removed; fails_when=--force skips the linked check; why_new=folder delete is new;
    # seam=Tmux/process scans
    def test_a_linked_checkout_stops_even_a_forced_delete
      dir = session("linked")
      repo = File.join(dir, "repo")
      FileUtils.mkdir_p(repo)
      git(repo, "init", "-q")
      git(repo, "-c", "user.name=Switchboard Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "x")
      outside = path("outside-wt")
      git(repo, "worktree", "add", "-q", "-b", "side", outside)
      code, _, err = delete("linked", "--force")
      assert_equal 4, code
      assert_match(/\[linked-worktree\].*repo has a worktree outside it/m, err)
      assert Dir.exist?(dir)
    end

    # Value: protects=a session whose marker can't be read, or whose token doesn't match its
    # record, is never deleted as switchboard's; fails_when=delete trusts the folder name;
    # why_new=folder delete is new; seam=Tmux/process scans
    def test_an_unreadable_marker_or_another_token_is_not_yours
      dir = session("odd")
      File.write(File.join(dir, FolderMarkers::SESSION_MARKER), "garbage")
      code, _, err = delete("odd")
      assert_equal 4, code
      assert_match(/\[not-yours\].*session marker switchboard can't read/, err)

      mine = session("mine", token: "theirs")
      rec = Creation.create(project: "ops", name: "mine", path: mine, task: "", kind: "folder")
      Creation.update(rec["id"], token: "ours", state: "ready")
      code, _, err = delete("--creation", rec["id"])
      assert_equal 4, code
      assert_match(/isn't the tree record/, err)
      assert Dir.exist?(mine)
    end

    # --- the sidebar's reap -------------------------------------------------------------

    # Value: protects=the sidebar's d removes a folder's files only when the confirm approved
    # them; fails_when=remove_folder! removes recursively unasked; why_new=folder reap is new;
    # seam=Tmux.sessions_strict
    def test_the_reap_removes_files_only_when_approved
      dir = session("reap")
      File.write(File.join(dir, "notes.md"), "x")
      why = quiet { Workspaces.remove_folder!(@ops, dir) }
      assert_equal "files appeared in it after the confirm", why
      assert Dir.exist?(dir)
      assert_empty DeleteReceipt.all, "a kept folder leaves no receipt"
      assert_nil(quiet { Workspaces.remove_folder!(@ops, dir, files_approved: true) })
      refute Dir.exist?(dir)
    end

    # Value: protects=the sidebar's approved reap never removes a checkout that is a worktree
    # of a repo outside the session; fails_when=remove_folder! rm -rf's once files are
    # approved, or the scan misses a `.git` file; why_new=only the CLI's forced delete (a
    # contained repo) was tested; seam=Tmux.sessions_strict
    def test_the_approved_reap_keeps_a_worktree_of_an_outside_repo
      dir = session("reap-linked")
      repo = temp_git_repo("elsewhere")
      wt = File.join(dir, "wt")
      git(repo, "worktree", "add", "-q", "-b", "side", wt)
      why = quiet { Workspaces.remove_folder!(@ops, dir, files_approved: true) }
      assert_match(/linked to another folder/, why)
      assert File.exist?(File.join(wt, ".git"))
      assert FolderMarkers.session?(dir)
      assert_empty DeleteReceipt.all, "a kept folder leaves no receipt"
    end

    # Value: protects=a session too big to count (node_modules) is still checked for linked
    # checkouts to its end, and one without any can be deleted; fails_when=the scan stops at
    # its cap and refuses forever; why_new=final-review finding; seam=none
    def test_a_big_session_is_checked_past_the_count_cap
      dir = session("big")
      5.times { |i| File.write(File.join(dir, "f#{i}"), "x") }
      deep = File.join(dir, "z", "wt")
      FileUtils.mkdir_p(deep)
      File.write(File.join(deep, ".git"), "gitdir: #{path('elsewhere', '.git', 'worktrees', 'wt')}\n")
      scan = WorkspaceList.scan(dir, cap: 2)
      assert scan.partial, "the counts stop at the cap"
      assert_equal ["z/wt"], scan.linked, "the checkout past the cap is still found"
      assert_match(/linked to another folder/, Deletion.linked_worktrees(dir, scan).what)
      FileUtils.rm_rf(File.join(dir, "z"))
      assert_nil Deletion.linked_worktrees(dir, WorkspaceList.scan(dir, cap: 2)), "a big session without one goes"
    end

    # Value: protects=a repo with submodules in a session is no linked worktree, so it can be
    # deleted; fails_when=every .git file counts as a checkout of an outside repo; why_new=
    # final-review finding; seam=none
    def test_a_repo_with_a_submodule_can_be_deleted
      dir = session("subs")
      source = temp_git_repo("lib-src")
      repo = File.join(dir, "app")
      git(nil, "clone", "-q", temp_git_repo("app-src"), repo)
      git(repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", source, "vendor/lib")
      assert File.file?(File.join(repo, "vendor", "lib", ".git")), "a submodule's .git is a file"
      code, _, err = delete("subs", "--force")
      assert_equal 0, code, err
      refute Dir.exist?(dir)
    end

    # Value: protects=a bare repository in a session that backs a worktree elsewhere is never
    # deleted from under it; fails_when=only folders named .git count as repositories;
    # why_new=final-review finding; seam=none
    def test_a_bare_repo_backing_an_outside_worktree_stops_a_forced_delete
      dir = session("bare")
      store = File.join(dir, "store.git")
      git(nil, "clone", "-q", "--bare", temp_git_repo("bare-src"), store)
      outside = path("bare-wt")
      git(store, "worktree", "add", "-q", outside)
      code, _, err = delete("bare", "--force")
      assert_equal 4, code
      assert_match(/\[linked-worktree\].*store\.git has a worktree outside it/m, err)
      assert Dir.exist?(store)
    end

    # Value: protects=a session folder that is itself a bare repository backing a worktree
    # elsewhere is never deleted from under it; fails_when=scan only looks below the root;
    # why_new=final-review finding; seam=none
    def test_a_session_that_is_itself_a_bare_repo_stops_a_forced_delete
      dir = File.join(@ops, "rootbare")
      git(nil, "clone", "-q", "--bare", temp_git_repo("rootbare-src"), dir)
      FolderMarkers.write_session(dir, id: "id-rootbare", epoch: 3_000)
      git(nil, "--git-dir=#{dir}", "worktree", "add", "-q", path("rootbare-wt"))
      code, _, err = delete("rootbare", "--force")
      assert_equal 4, code
      assert_match(/\[linked-worktree\].*\. has a worktree outside it/m, err)
      assert Dir.exist?(dir)
    end

    # Value: protects=doctor never offers rm -rf for a folder session's files, even when its
    # project lost its marker and sits in a git repo; fails_when=files_left judges folder
    # receipts by the marker alone; why_new=final-review finding; seam=none
    def test_a_folder_receipt_is_never_offered_for_rm_rf_once_its_project_marker_is_gone
      repo = temp_git_repo("host")
      proj = File.join(repo, "notes")
      dir = File.join(proj, "sess")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "work.md"), "mine")
      DeleteReceipt.write("path" => dir, "real" => real(dir), "project" => "notes", "repo" => proj, "name" => "sess",
                          "kind" => "folder", "branches" => [], "deleted" => [], "phase" => "removed")
      refute_includes Leftovers.files_left(config).map { |d| Paths.real_or_self(d) }, real(dir)
    end

    # Value: protects=the reap removes nothing while the session is still open or a process
    # outlived it; fails_when=it proceeds after its wait or skips the process check;
    # why_new=final-review finding; seam=Tmux.sessions_strict, Processes (the live system)
    def test_the_reap_keeps_a_folder_while_something_still_runs_there
      dir = session("live")
      File.write(File.join(dir, "notes.md"), "x")
      stub_method(Tmux, :sessions_strict, -> { [{ path: dir }] }) { refute Workspaces.wait_closed(real(dir), timeout: 0.2), "still open" }
      stub_method(Tmux, :sessions_strict, -> {}) { refute Workspaces.wait_closed(real(dir), timeout: 0.2), "tmux couldn't say" }
      quiet do
        stub_method(Processes, :in_tree, ->(*, **) { [{ pid: 4242, comm: "node", uid: Process.uid, tty: nil }] }) do
          stub_method(Processes, :detached?, ->(_) { true }) do
            assert_equal "process 4242 (node) is still running in it", Workspaces.remove_folder!(@ops, dir, files_approved: true, wait: 0.2)
          end
        end
        stub_method(Processes, :in_tree, ->(*, **) {}) do
          assert_equal "couldn't check for processes still running in it", Workspaces.remove_folder!(@ops, dir, files_approved: true, wait: 0.2)
        end
      end
      assert File.exist?(File.join(dir, "notes.md"))
    end

    # Value: protects=deleting a session whose agent takes a moment to exit deletes it, rather
    # than bringing its row back; fails_when=the reap asks once whether anything still runs
    # there; why_new=the row came back with no session; seam=Tmux.sessions_strict (the
    # process and its scan are real)
    def test_the_reap_waits_for_a_slow_process_to_exit
      dir = session("slow")
      FileUtils.mkdir_p(File.join(dir, ".claude"))
      File.write(File.join(dir, ".claude", "scheduled_tasks.lock"), "{}")
      pid = Process.spawn("sleep", "1", chdir: dir)
      waiter = Process.detach(pid) # reaps it on exit, as a closed pane's parent would
      refute_nil Workspaces.still_running(real(dir), timeout: 0), "it's running when the reap starts"
      stub_method(Tmux, :sessions_strict, -> { [] }) do
        assert_nil Workspaces.remove_folder!(@ops, dir, files_approved: true)
      end
      refute Dir.exist?(dir)
      assert waiter.value.success?, "it exited on its own, never signalled"
    end

    # Value: protects=a folder changed while the reap waits is judged as it was left: a
    # checkout linked elsewhere is kept, and a folder already gone counts as deleted;
    # fails_when=the wait moves below the checks, or only they say a folder is gone;
    # why_new=no test changed the folder during the wait; seam=Processes.in_tree
    def test_the_reap_checks_the_folder_as_the_last_process_left_it
      linked = session("late-link")
      File.write(File.join(linked, "notes.md"), "x")
      repo = temp_git_repo("elsewhere")
      on_first_scan(-> { git(repo, "worktree", "add", "-q", "-b", "late", File.join(linked, "wt")) }) do
        assert_match(/linked to another folder/, Workspaces.remove_folder!(@ops, linked, files_approved: true, wait: 5))
      end
      assert File.exist?(File.join(linked, "wt", ".git"))

      # Then nothing runs there, something still does, or the scan fails (the reap's own cwd went too).
      { "none" => [], "alive" => [{ pid: 4242, comm: "node", uid: Process.uid, tty: "??" }], "unknown" => nil }.each do |name, after|
        gone = session("late-gone-#{name}")
        key = real(gone)
        Names.write(key, "renamed-#{name}", project: "ops", branch: nil)
        on_first_scan(-> { FileUtils.rm_rf(gone) }, after: after) do
          assert_nil Workspaces.remove_folder!(@ops, gone, files_approved: true, wait: 0.3), name
        end
        refute_includes Names.read_all[1], key, "and switchboard forgets it"
      end
    end

    # Value: protects=a process started in the folder while its checkouts are scanned still
    # keeps it; fails_when=nothing looks again right before the removal; why_new=the wait
    # comes before that scan; seam=WorkspaceList.scan, Processes.in_tree
    def test_the_reap_keeps_a_folder_something_started_in_during_the_scan
      dir = session("late-start")
      File.write(File.join(dir, "notes.md"), "x")
      scan = WorkspaceList.method(:scan).unbind.bind(WorkspaceList)
      procs = []
      quiet do
        stub_method(Processes, :in_tree, ->(*, **) { procs }) do
          started = ->(*args, **opts) { scan.call(*args, **opts).tap { procs = [{ pid: 4242, comm: "zsh", uid: Process.uid, tty: "??" }] } }
          stub_method(WorkspaceList, :scan, started) do
            assert_match(/process 4242 \(zsh\) is still running in it/, Workspaces.remove_folder!(@ops, dir, files_approved: true))
          end
        end
      end
      assert File.exist?(File.join(dir, "notes.md"))
    end

    # Value: protects=the sidebar's reap waits for a session that's still closing, and keeps
    # the folder of one that never does; fails_when=wait_closed looks once, or its answer is
    # ignored; why_new=it was only tested alone, never waiting; seam=Tmux.sessions_strict
    def test_the_reap_waits_for_the_session_to_close
      dir = session("closing")
      open = { path: dir }
      quiet do
        stub_method(Tmux, :sessions_strict, -> { [open] }) do
          assert_equal "its session didn't close", Workspaces.remove_folder!(@ops, dir, wait: 0.2)
        end
        assert Dir.exist?(dir)
        assert_empty DeleteReceipt.all
        looks = 0
        stub_method(Tmux, :sessions_strict, -> { (looks += 1) < 3 ? [open] : [] }) do
          assert_nil Workspaces.remove_folder!(@ops, dir, wait: 5)
        end
      end
      refute Dir.exist?(dir)
    end

    # Value: protects=the command the sidebar's `d` runs: confirmed files go, a kept folder's
    # row comes back and tmux says why; fails_when=the approval is dropped on the way, or the
    # hide marker isn't cleared; why_new=the sidebar's tests stop at the spawn; seam=Tmux
    # (the messages), Process.daemon
    def test_the_reap_command_removes_approved_files_or_brings_the_row_back
      said = []
      run = lambda do |dir, *flags|
        PendingDelete.mark(dir)
        quiet do
          stub_method(Process, :daemon, ->(*) {}) do
            stub_method(Tmux, :notify_everyone, ->(msg, **) { said << msg }) do
              CLI.run(["reap-worktree", @ops, dir, "", Workspaces::FOLDER_REAP, *flags])
            end
          end
        end
        assert_empty PendingDelete.pending([dir])
      end
      dir = session("reaped")
      File.write(File.join(dir, "notes.md"), "x")
      run.call(dir)
      assert File.exist?(File.join(dir, "notes.md"))
      assert_equal ["switchboard: kept reaped (files appeared in it after the confirm); its session is closed"], said
      run.call(dir, Workspaces::FILES_APPROVED)
      refute Dir.exist?(dir)
      assert_equal 1, said.size, "a delete that worked says nothing"
    end

    # `change` happens while the reap's first look still finds a process; later ones find `after`.
    def on_first_scan(change, after: [])
      looks = 0
      scan = lambda do |*, **|
        next after if (looks += 1) > 1

        change.call
        [{ pid: 4242, comm: "node", uid: Process.uid, tty: "??" }]
      end
      quiet { stub_method(Processes, :in_tree, scan) { yield } }
    end

    # --- prune and doctor -----------------------------------------------------------------

    # Value: protects=prune never kills the agent in a session that lost its marker, and
    # still reaps one whose folder is gone; fails_when=folder sessions are judged by marker
    # alone; why_new=folder prune is new; seam=Tmux (sessions/kill)
    def test_prune_keeps_a_live_session_whose_marker_was_lost
      keep = session("keep")
      lost = session("lost")
      File.delete(File.join(lost, FolderMarkers::SESSION_MARKER))
      old = Time.now.to_i - 3600
      live = [{ name: "sb/ops/keep", created: old, path: keep }, { name: "sb/ops/lost", created: old, path: lost },
              { name: "sb/ops/gone", created: old, path: File.join(@ops, "gone") }]
      killed = []
      stub_method(Tmux, :sessions, -> { live }) do
        stub_method(Tmux, :session_of, ->(*) {}) do
          stub_method(Tmux, :kill_session, ->(name) { killed << name }) { Reconcile.prune(config) }
        end
      end
      assert_equal ["sb/ops/gone"], killed
    end

    def test_doctor_names_a_lost_marker_without_rm_rf
      session("fine")
      lost = File.join(@ops, "lost")
      FileUtils.mkdir_p(lost)
      out, = capture_io { Doctor.doctor_folder_projects(config) }
      assert_match(/folder project ops: 1 session/, out)
      assert_match(/lost: a folder in a folder project with no session marker/, out)
      refute_match(/rm -rf/, out)
      File.delete(File.join(@ops, FolderMarkers::PROJECT_MARKER))
      out, = capture_io { Doctor.doctor_folder_projects(config) }
      line = out.lines.find { |l| l.include?("is missing") }
      assert_match(/printf '\{"v":1\}\\n' > \S+`$/, line.chomp, "the repair is one pasteable line")
    end

    # Value: protects=a file name can't fake extra lines in a delete refusal or the preview;
    # fails_when=escape passes a newline or tab through; why_new=folder delete lists the
    # agent's file names; seam=none
    def test_a_file_name_with_a_newline_stays_on_one_line
      dir = session("odd-names")
      File.write(File.join(dir, "a\nfake line\tb"), "x")
      _, _, err = delete("odd-names")
      assert_includes err, '  a\x0afake line\x09b'
      refute_match(/^fake line/, err)
    end

    # Value: protects=a session that lost its marker never makes a same-named workspace in
    # another project the only match; fails_when=resolution sees only marked sessions;
    # why_new=the listing drops an unmarked folder; seam=Tmux/process scans
    def test_a_lost_session_marker_never_redirects_a_delete
      dev = Registrar.create_folder(Config.new, "dev").first["path"]
      lost = session("quiet-otter")
      theirs = File.join(dev, "quiet-otter")
      FileUtils.mkdir_p(theirs)
      FolderMarkers.write_session(theirs, id: "id-dev", epoch: 2_000)
      File.delete(File.join(lost, FolderMarkers::SESSION_MARKER))
      code, _, err = delete("quiet-otter", "--force")
      assert_equal 2, code
      assert_match(/\A\[ambiguous\]/, err)
      assert_match(%r{^  ops/quiet-otter \(no session marker\)$}, err)
      code, _, err = delete("ops/quiet-otter", "--force")
      assert_equal 4, code
      assert_match(/\A\[not-yours\] ops\/quiet-otter has no session marker/, err)
      Names.write(real(lost), "notes-bot", project: "ops", branch: nil)
      code, _, err = delete("notes-bot")
      assert_equal 4, code, "its stored name finds it too"
      assert_match(/\[not-yours\]/, err)
      assert [lost, theirs].all? { |d| Dir.exist?(d) }
      code, = delete("dev/quiet-otter", "--force")
      assert_equal 0, code, "naming the other one still deletes it"
      refute Dir.exist?(theirs)
    end

    # Value: protects=a folder an interrupted delete left never makes a same-named live
    # workspace in another project the only match; alone, its delete still resumes;
    # fails_when=receipt-held folders are dropped from the ambiguity check; why_new=main
    # deleted the other project's workspace here; seam=Tmux/process scans
    def test_an_interrupted_delete_never_redirects_a_delete_either
      dev = Registrar.create_folder(Config.new, "dev").first["path"]
      left = session("quiet-otter")
      theirs = File.join(dev, "quiet-otter")
      FileUtils.mkdir_p(theirs)
      FolderMarkers.write_session(theirs, id: "id-dev", epoch: 2_000)
      File.delete(File.join(left, FolderMarkers::SESSION_MARKER))
      DeleteReceipt.write("path" => left, "real" => real(left), "project" => "ops", "repo" => @ops, "name" => "quiet-otter",
                          "kind" => "folder", "branches" => [], "deleted" => [], "phase" => "removed")
      code, _, err = delete("quiet-otter", "--force")
      assert_equal 2, code
      assert_match(%r{^  ops/quiet-otter \(an interrupted delete\)$}, err)
      assert Dir.exist?(theirs), "the live workspace in dev is untouched"
      FileUtils.rm_rf(theirs)
      code, _, err = delete("quiet-otter")
      assert_equal 7, code, "alone, it resumes: the interrupted delete's own [partial], not a refusal"
      assert_match(/\A\[partial\] .*ops\/quiet-otter is gone, but/, err)
    end

    # Value: protects=a lost marker can't hide behind an unreadable project, and an
    # interrupted delete is found by the name its receipt recorded; fails_when=a scan error
    # reads as no candidates, or the receipt name is ignored; why_new=outside-voice review
    # finding; seam=WorkspaceList.unmarked
    def test_a_lost_marker_check_fails_closed_and_knows_the_receipts_name
      dev = Registrar.create_folder(Config.new, "dev").first["path"]
      theirs = File.join(dev, "notes-bot")
      FileUtils.mkdir_p(theirs)
      FolderMarkers.write_session(theirs, id: "id-dev", epoch: 2_000)
      left = session("quiet-otter")
      File.delete(File.join(left, FolderMarkers::SESSION_MARKER))
      DeleteReceipt.write("path" => left, "real" => real(left), "project" => "ops", "repo" => @ops, "name" => "notes-bot",
                          "kind" => "folder", "branches" => [], "deleted" => [], "phase" => "removed")
      code, _, err = delete("notes-bot", "--force")
      assert_equal 2, code, "the receipt's name matches the interrupted delete too"
      assert_match(%r{^  ops/quiet-otter \(an interrupted delete\)$}, err)
      File.write(DeleteReceipt.file(real(left)), "{not json")
      code, _, err = delete("notes-bot", "--force")
      assert_equal 2, code, "a receipt that can't be read may hold the name: never unique"
      assert_match(%r{^  ops/quiet-otter \(a delete receipt that can't be read\)$}, err)
      stub_method(WorkspaceList, :unmarked, ->(_) {}) do
        code, _, err = delete("notes-bot", "--force")
        assert_equal 4, code
        assert_match(/\A\[listing-failed\]/, err)
      end
      assert Dir.exist?(theirs)
    end

    # Value: protects=a forced delete still never removes a session whose marker can't be
    # read; fails_when=--force skips the not-yours check; why_new=untested state cell; seam=none
    def test_force_never_deletes_a_session_with_an_unreadable_marker
      dir = session("odd-forced")
      File.write(File.join(dir, FolderMarkers::SESSION_MARKER), "garbage")
      code, _, err = delete("odd-forced", "--force")
      assert_equal 4, code
      assert_match(/\[not-yours\]/, err)
      assert Dir.exist?(dir)
    end

    # Value: protects=the sidebar's reap keeps a session whose marker can't be read, as the
    # CLI's [not-yours] does, approved or not; fails_when=remove_folder! skips the marker
    # check; why_new=the reap trusted a marker it never read; seam=Tmux.sessions_strict
    def test_the_reap_keeps_a_session_with_an_unreadable_marker
      dir = session("odd-reap")
      File.write(File.join(dir, FolderMarkers::SESSION_MARKER), "garbage")
      [false, true].each do |approved|
        why = quiet { Workspaces.remove_folder!(@ops, dir, files_approved: approved) }
        assert_equal "its session marker can't be read", why
        assert Dir.exist?(dir)
      end
      assert_empty DeleteReceipt.all
    end

    # Value: protects=the reap never overwrites a running delete's receipt; fails_when=it
    # writes its claim unconditionally again; why_new=the reap didn't read the slot;
    # seam=DeleteReceipt.owner_alive?
    def test_the_reap_leaves_a_running_deletes_receipt_alone
      dir = session("busy-reap")
      theirs = { "path" => dir, "real" => real(dir), "project" => "ops", "repo" => @ops, "owner_pid" => 1, "phase" => "claimed" }
      DeleteReceipt.write(theirs)
      stub_method(DeleteReceipt, :owner_alive?, ->(_) { true }) do
        assert_equal "another delete of it is running", quiet { Workspaces.remove_folder!(@ops, dir, files_approved: true) }
      end
      assert Dir.exist?(dir)
      assert_equal 1, DeleteReceipt.read(real(dir))["owner_pid"]
    end

    # Value: protects=a forced reap that couldn't remove everything keeps its receipt, so
    # `delete` or prune can finish it; fails_when=the receipt is dropped with files left;
    # why_new=the reap dropped it on every failure; seam=FileUtils.rm_rf
    def test_a_reap_that_leaves_files_keeps_its_receipt
      dir = session("stuck")
      File.write(File.join(dir, "notes.md"), "mine")
      stub_method(FileUtils, :rm_rf, ->(*, **) {}) do
        assert_equal "couldn't remove all of it", quiet { Workspaces.remove_folder!(@ops, dir, files_approved: true) }
      end
      kept = DeleteReceipt.read(real(dir))
      assert kept, "kept for delete or prune to finish"
      refute DeleteReceipt.owner_alive?(kept), "no live owner, so delete and prune can take it over (the reap may run in the sidebar)"
      assert FolderMarkers.session?(dir), "its marker survived, so it is still a session"
      calm = real(session("calm"))
      assert_nil quiet { Workspaces.remove_folder!(@ops, calm) }
      assert_nil DeleteReceipt.read(calm), "an ordinary reap still drops its receipt"
    end

    # --- rename -------------------------------------------------------------------------------

    # Value: protects=renaming a folder session changes only its name (no branch, no git), and
    # its agent is told so; fails_when=rename asks git about the folder; why_new=folder
    # rename is new; seam=none
    def test_a_folder_session_renames_without_a_branch
      dir = session("quiet-fern-a1b2")
      result = without_git { Rename.name_it(config, "ops", dir, "standing-watch") }
      assert_equal :ok, result.status
      assert_equal "standing-watch", Names.read_all[1][real(dir)].name
      assert Dir.exist?(dir), "the folder never moves"
      refute_match(/branch/, RenameNudge.message("quiet-fern-a1b2", folder: true))
      refute_match(/branch/, RenameNudge.stop_message("quiet-fern-a1b2", folder: true))
    end
  end
end
