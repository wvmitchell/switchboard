# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Folder projects (projects with no git) beside git projects. The hard case is a folder
  # project nested in some git repo (a $HOME that is a dotfiles repo puts the default
  # worktree root inside one): asking git about it lists that repo's worktrees as the
  # project's own. Real repos and folders; only tmux is stubbed.
  class FolderMarkersTest < SandboxTest
    NOW = 1_700_000_000
    OLD = NOW - 100

    def setup
      super
      @outer = temp_git_repo("home") # the repo the worktree root happens to sit in
      @outer_wt = path("home-feat")
      git(@outer, "worktree", "add", "-q", "-b", "home-feat", @outer_wt)
      @root = File.join(@outer, "worktrees")
      @ops = File.join(@root, "ops")
      @session = File.join(@ops, "quiet-fern")
      FileUtils.mkdir_p(@session)
      File.write(File.join(@ops, FolderMarkers::PROJECT_MARKER), %({"v":1}\n))
      File.write(File.join(@session, FolderMarkers::SESSION_MARKER), %({"v":1,"id":"x","epoch":1}\n))
      @app = temp_git_repo("app")
      @feat = File.join(@root, "app", "feat")
      FileUtils.mkdir_p(File.dirname(@feat))
      git(@app, "worktree", "add", "-q", "-b", "feat", @feat)
      File.write(Config.path, YAML.dump("worktree_root" => @root, "base" => "main",
                                        "projects" => [{ "name" => "app", "path" => @app },
                                                       { "name" => "ops", "path" => @ops, "kind" => "folder" }]))
    end

    def config = Config.new

    def real(dir) = File.realpath(dir)

    # --- the markers --------------------------------------------------------------------

    # Value: protects=only a real marker file marks a folder project; fails_when=a symlink or
    # FIFO named like a marker counts; why_new=new adapter; seam=none; no_claim=none beyond protects
    def test_a_marker_is_a_regular_file_and_nothing_else
      assert FolderMarkers.project?(@ops)
      assert FolderMarkers.session?(@session)
      refute FolderMarkers.project?(@app), "a git repo has no marker"
      refute FolderMarkers.project?(path("missing"))
      refute FolderMarkers.project?(nil)
      linked = path("linked")
      FileUtils.mkdir_p(linked)
      File.symlink(File.join(@ops, FolderMarkers::PROJECT_MARKER), File.join(linked, FolderMarkers::PROJECT_MARKER))
      refute FolderMarkers.project?(linked), "a symlinked marker is not a marker"
      fifo = path("fifo")
      FileUtils.mkdir_p(fifo)
      File.mkfifo(File.join(fifo, FolderMarkers::SESSION_MARKER))
      refute FolderMarkers.session?(fifo), "a FIFO is not a marker (and is never opened)"
    end

    def test_a_receipt_belongs_to_a_folder_project_by_its_repo_or_its_parent
      assert FolderMarkers.receipt?("repo" => @ops, "path" => "/elsewhere/x")
      assert FolderMarkers.receipt?("repo" => "", "path" => @session)
      refute FolderMarkers.receipt?("repo" => @app, "path" => @feat)
    end

    # --- the listings -------------------------------------------------------------------

    # Value: protects=a nested folder project lists its own sessions, never its enclosing
    # repo's worktrees; fails_when=Model asks git about a marked folder; why_new=folder
    # projects are new; seam=none; no_claim=none beyond protects
    def test_the_model_lists_a_folder_projects_sessions_even_inside_a_repo
      refute_empty Git.worktrees(@ops), "the hazard: git answers for the enclosing repo"
      projects = Model.new(config, with_dirty: false).projects
      ops = projects.find { |p| p.name == "ops" }
      assert_equal [real(@session)], ops.worktrees.map(&:real_path)
      refute ops.git?
      session = ops.worktrees.first
      assert_nil session.branch
      refute session.primary, "a folder session is never the project's own checkout"
      assert_equal [real(@feat)], projects.find { |p| p.name == "app" }.worktrees.reject(&:primary).map(&:real_path)
    end

    # Value: protects=prune never kills a folder session's live tmux session; fails_when=a
    # folder project is verified from the enclosing repo's listing; why_new=folder projects are
    # new; seam=Tmux (sessions/session_of/kill_session); no_claim=a real tmux server
    def test_prune_leaves_a_folder_projects_sessions_alone_and_still_reaps_the_rest
      live = [{ name: "sb/ops/quiet-fern", created: OLD, path: @session },
              { name: "sb/app/feat", created: OLD, path: @feat },
              { name: "sb/app/gone", created: OLD, path: path("gone") }]
      killed = []
      stub_method(Tmux, :sessions, -> { live }) do
        stub_method(Tmux, :session_of, ->(*) {}) do
          stub_method(Tmux, :kill_session, ->(name) { killed << name; true }) do
            Reconcile.prune(config, now: NOW)
          end
        end
      end
      assert_equal ["sb/app/gone"], killed
    end

    def test_delete_lists_folder_sessions_beside_git_workspaces
      listed = Deletion.listings(config)
      assert_kind_of Hash, listed
      assert_equal %w[app ops], listed.keys
      assert_equal [real(@session)], listed["ops"].map { |w| w[:real] }
    end

    def test_a_folder_projects_sessions_are_not_strays_and_their_state_is_kept
      stray = File.join(@root, "app", "stray")
      FileUtils.mkdir_p(stray)
      strays = Leftovers.stray_folders(config).map { |d| Paths.real_or_self(d) }
      assert_includes strays, real(stray), "the stray check stays on for git projects"
      refute(strays.any? { |d| d.start_with?(real(@ops)) })
      Order.set(real(@session), 1.0)
      assert_empty Leftovers.scan(config)[:order], "a folder session's order is not an orphan"
    end

    # Value: protects=a folder project outside any repo doesn't switch off the leftovers checks
    # for every project; fails_when=context asks git about it and its failure nils the listing;
    # why_new=folder projects are new; seam=none; no_claim=a newer release's own folder scans
    def test_a_folder_project_outside_any_repo_keeps_the_stray_check_on
      plain = path("plain-ops")
      FileUtils.mkdir_p(plain)
      File.write(File.join(plain, FolderMarkers::PROJECT_MARKER), %({"v":1}\n))
      assert_nil Git.worktrees(plain, strict: true), "the premise: git fails outside a repo"
      File.write(Config.path, YAML.dump("worktree_root" => @root, "base" => "main",
                                        "projects" => [{ "name" => "app", "path" => @app },
                                                       { "name" => "ops", "path" => @ops, "kind" => "folder" },
                                                       { "name" => "plain-ops", "path" => plain, "kind" => "folder" }]))
      stray = File.join(@root, "app", "stray")
      FileUtils.mkdir_p(stray)
      assert_includes Leftovers.stray_folders(config).map { |d| Paths.real_or_self(d) }, real(stray)
      assert_equal %w[app ops plain-ops], Deletion.listings(config).keys, "listed by its markers, not by git"
    end

    def test_hooks_are_refreshed_in_worktrees_and_folder_sessions_only
      trees = Installer.configured_worktrees.map { |p| Paths.real_or_self(p) }
      assert_includes trees, real(@feat)
      assert_includes trees, real(@session)
      refute_includes trees, real(@outer_wt), "the enclosing repo's worktrees are never touched"
    end

    def test_pr_badges_never_ask_gh_about_a_folder_project
      fetched = false
      stub_method(Pr, :fetch, ->(*) { fetched = true }) { Pr.refresh("ops", @ops, branch_limit: 5) }
      refute fetched, "gh was asked about a folder project"
    end

    # --- creation records and delete receipts ------------------------------------------

    # Value: protects=GC keeps a folder session's setup guard and delete handle; fails_when=
    # tree_on_disk? only looks for .git; why_new=folder sessions have none; seam=none;
    # no_claim=a newer release's own GC rules
    def test_a_folder_session_counts_as_a_tree_on_disk
      assert Creation.tree_on_disk?("path" => @session)
      refute Creation.tree_on_disk?("path" => @ops), "the project folder itself is no session"
      # Value: protects=a folder record keeps its setup guard after its marker is lost;
      # fails_when=tree_on_disk? reads only the marker; why_new=kind is new; seam=none
      File.delete(File.join(@session, FolderMarkers::SESSION_MARKER))
      assert Creation.tree_on_disk?("path" => @session, "kind" => "folder")
      FileUtils.rm_rf(@session)
      refute Creation.tree_on_disk?("path" => @session, "kind" => "folder")
    end

    # Value: protects=an interrupted folder-session delete is finished from its receipt, and
    # never with rm -rf advice; fails_when=resume asks git, or files_left offers a folder
    # session; why_new=folder sessions are new; seam=none; no_claim=none beyond protects
    def test_a_folder_sessions_delete_receipt_is_finished_without_git
      receipt = { "path" => @session, "real" => real(@session), "project" => "ops", "repo" => @ops, "name" => "quiet-fern",
                  "kind" => "folder", "branches" => [], "deleted" => [], "phase" => "removed" }
      DeleteReceipt.write(receipt)
      assert_equal "listing-failed", Deletion.resume(receipt).token, "still listed: not finished"
      assert Dir.exist?(@session), "nothing was touched"
      File.write(File.join(@session, "notes.md"), "mine\n")
      left = Leftovers.files_left(config).map { |d| Paths.real_or_self(d) }
      refute_includes left, real(@session), "a folder session's files are never offered for rm -rf"
      FileUtils.rm_rf(@session)
      result = Deletion.resume(receipt)
      assert result.ok?, result.what
      assert_empty DeleteReceipt.all
    end

    # --- creating workspaces ------------------------------------------------------------

    # Value: protects=sidebar n / switchboard new make a folder session, never a branch or
    # worktree in the repo the folder project sits in; fails_when=the worker asks git;
    # why_new=folder projects are new; seam=Tmux (stubbed session open); no_claim=the launch
    def test_a_session_is_a_new_marked_subfolder_and_git_is_never_asked
      before = Git.worktrees(@outer).map { |w| w[:path] }.sort
      rec = Creator.dispatch(config, "ops", "")
      assert_equal "folder", rec["kind"]
      assert_equal real(@ops), real(File.dirname(rec["path"]))
      stub_method(Git, :fetch_base, ->(*, **) { flunk "fetched for a folder project" }) do
        stub_method(Creator, :open_session, ->(*) { false }) { Creator.work(config, rec["id"]) }
      end
      built = Creation.find(rec["id"])
      marker = FolderMarkers.read_session(built["path"])
      assert_equal rec["id"], marker["id"]
      assert_equal built["token"], marker["token"], "the generation token lives in the marker"
      assert_equal before, Git.worktrees(@outer).map { |w| w[:path] }.sort
      refute Git.branch_exists?(@outer, rec["name"]), "no branch cut in the enclosing repo"
      exclude = File.join(@outer, ".git", "info", "exclude")
      refute_match(/settings\.local/, File.exist?(exclude) ? File.read(exclude) : "", "the enclosing repo's excludes are untouched")
    end

    def test_switchboard_new_dispatches_into_a_folder_project
      CLI.instance_variable_set(:@config, nil)
      ENV["TMUX"] = "/tmp/fake-tmux,1,0" # past the inside-tmux check; nothing reaches a server
      ENV.delete("SWITCHBOARD_BIN") # the worker can't start: the record fails at once
      _out, err = capture_io do
        CLI.run(%w[new ops])
      rescue SystemExit
        nil
      end
      assert_match(/couldn't start the build worker/, err)
      assert_equal "folder", Creation.all.first["kind"]
    end

    # Value: protects=a folder session being built shows its ◌ row; fails_when=inject_creations
    # still drops folder-project records; why_new=folder projects are new; seam=none
    def test_a_folder_projects_creation_records_get_a_sidebar_row
      Creation.create(project: "ops", name: "late-owl", path: File.join(@ops, "late-owl"), task: "")
      Creation.create(project: "app", name: "new-hawk", path: File.join(@root, "app", "new-hawk"), task: "")
      sb = Sidebar.allocate
      sb.instance_variable_set(:@config, config)
      sb.instance_variable_set(:@nodes, [Tree::Node.new(kind: "proj", project: "app"), Tree::Node.new(kind: "proj", project: "ops")])
      sb.send(:inject_creations, Creation.all)
      assert_equal %w[new-hawk late-owl], sb.instance_variable_get(:@nodes).select { |n| n.kind == "ws" }.map(&:name)
    end

    # --- commands run from inside a folder project ---------------------------------------

    # Value: protects=new ., rename, enable-hooks and the hook stamp resolve a folder session,
    # never the repo it sits in; fails_when=the resolver asks git first; why_new=folder
    # projects are new; seam=none; no_claim=none beyond protects
    def test_a_path_in_a_folder_project_resolves_to_its_session_never_the_repo
      outer_top = real(Git.toplevel(@outer))
      deep = File.join(@session, "notes", "drafts")
      FileUtils.mkdir_p(deep)
      [@session, deep].each do |dir|
        assert_nil Git.toplevel(dir), dir
        assert_equal real(@session), Model.workspace_at(config, dir)&.real_path, dir
        assert_equal real(@session), Model.hook_root(dir), dir
      end
      assert_nil Model.workspace_at(config, @ops), "the project's own folder is no workspace"
      assert_nil Model.hook_root(@ops)
      assert_equal outer_top, real(Git.toplevel(@root)), "the enclosing repo still answers outside it"
      # An agent that makes its session a repo is still in its session.
      git(@session, "init", "-q")
      assert_equal real(@session), Model.workspace_at(config, deep)&.real_path
      assert_nil Model.workspace_at(config, deep).branch
      # A copy of the project folder is no project.
      copy = File.join(@root, "ops-bak")
      FileUtils.cp_r(@ops, copy)
      assert_equal :outside, Model.resolve(config, File.join(copy, "quiet-fern")).first
    end

    # Value: protects=a git repo kept inside a folder project, or under a stray marker, keeps
    # its nudges, rename and hooks; fails_when=the folder-project walk runs past git's own
    # toplevel; why_new=folder projects are new; seam=none; no_claim=none beyond protects
    def test_a_repo_inside_a_folder_project_still_answers_for_itself
      nested = File.join(@ops, "tools")
      FileUtils.mkdir_p(nested)
      git(nested, "init", "-q")
      assert_equal real(nested), real(Git.toplevel(nested))
      File.write(File.join(File.dirname(@app), FolderMarkers::PROJECT_MARKER), "stray\n")
      assert_equal real(@app), real(Git.toplevel(@app)), "a marker above the repo is not the repo's"
      assert_nil Git.toplevel(@session), "a folder project inside the repo still answers nil"
    end

    # Value: protects=a folder project placed under a git project's worktree folder is never
    # stray (doctor's rm -rf) nor its sessions' state orphaned (prune); fails_when=Leftovers
    # protects folder projects by name only; why_new=folder projects are new; seam=none;
    # no_claim=where a newer release places them
    def test_a_folder_project_under_a_git_projects_folder_is_never_a_leftover
      nested = File.join(@root, "app", "nest")
      held = File.join(@root, "app", "holder", "deep")
      [File.join(nested, "late-owl"), held].each { |d| FileUtils.mkdir_p(d) }
      [nested, held].each { |d| File.write(File.join(d, FolderMarkers::PROJECT_MARKER), %({"v":1}\n)) }
      strays = Leftovers.stray_folders(config).map { |d| real(d) }
      refute_includes strays, real(nested)
      refute_includes strays, real(File.dirname(held)), "a folder that holds one is no stray either"
      refute Leftovers.orphaned?(File.join(nested, "late-owl"), Leftovers.context(config, Time.now))
    end

    def test_folder_projects_take_no_pr_refresh_slot
      spawned = []
      edges = Sidebar::Edges.new
      edges.define_singleton_method(:maybe_refresh_prs) { |name| spawned << name }
      edges.refresh_stale_prs(config)
      assert_equal %w[app], spawned
    end

    def test_a_symlink_into_a_folder_project_is_refused_like_the_folder
      link = path("alias")
      File.symlink(@session, link)
      entry, err = Registrar.register(config, link, name: "ops2")
      assert_nil entry
      assert_match(/folder project/, err)
      assert FolderMarkers.inside?(link)
      refute FolderMarkers.inside?(@root)
    end

    # --- creating and re-adding folder projects ---------------------------------------

    # Value: protects=`create --folder` makes a folder project wherever the flag sits, never a
    # git project named --folder; fails_when=create reads argv[1] only; why_new=the flag is
    # new; seam=CodeReload.folder_blind_panes (no tmux here); no_claim=none beyond protects
    def test_create_folder_works_in_either_position
      [%w[create --folder shiny], %w[create glossy --folder]].each do |argv|
        CLI.instance_variable_set(:@config, nil)
        out, err = capture_io { CLI.run(argv) }
        assert_empty err, argv.join(" ")
        assert_match(/created folder project/, out)
        assert_match(/^cd .* && claude$/, out.lines.last, "the last line is the trust command to paste")
      end
      created = Config.new.projects.select { |p| %w[shiny glossy].include?(p["name"]) }
      assert_equal %w[folder folder], created.map { |p| p["kind"] }
      created.each { |p| assert FolderMarkers.project?(p["path"]) }
    end

    def test_a_name_that_looks_like_an_option_is_refused
      status = nil
      capture_io do
        CLI.run(%w[create -x])
      rescue SystemExit => e
        status = e.status
      end
      assert_equal 64, status
      _, err = Registrar.register(config, @app, name: "--folder")
      assert_match(/can't start with -/, err)
    end

    def test_adding_a_folder_in_a_folder_project_never_registers_its_repo
      sub = File.join(@session, "notes")
      FileUtils.mkdir_p(sub)
      _, err = Registrar.register(config, @ops, name: "ops2")
      assert_match(/already registered as ops/, err)
      [@session, sub].each do |dir|
        entry, err = Registrar.register(config, dir, name: "ops2")
        assert_nil entry, dir
        assert_match(/inside folder project ops/, err)
      end
      assert_equal %w[app ops], Config.new.projects.map { |p| p["name"] }
    end

    # Value: protects=a removed folder project comes back as one, at its own folder, even
    # inside a repo; fails_when=register asks git first; why_new=re-add is new; seam=none
    def test_a_removed_folder_project_is_re_added_as_a_folder_project
      Registrar.unregister(config, "ops")
      CLI.instance_variable_set(:@config, nil)
      out, err = capture_io { CLI.run(["add", @ops]) }
      assert_empty err
      assert_match(/added ops/, out)
      ops = Config.new.project("ops")
      assert_equal ["folder", real(@ops)], [ops["kind"], real(ops["path"])]
    end

    def test_cloning_under_an_option_like_name_clones_nothing
      entry, err = Registrar.clone(config, "file:///nowhere.git", name: "--folder")
      assert_nil entry
      assert_match(/can't start with -/, err)
      refute File.exist?(File.join(config.projects_root, "--folder"))
    end
  end
end
