# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # This release only recognizes folder projects (projects with no git) and leaves them
  # alone, so a newer release can create them while this code still runs somewhere. The
  # hard case is a folder project nested in some git repo (a $HOME that is a dotfiles repo
  # puts the default worktree root inside one): asking git about it lists that repo's
  # worktrees as the project's own. Real repos and folders; only tmux is stubbed.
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

    # Value: protects=a nested folder project never lists its enclosing repo's worktrees;
    # fails_when=Model asks git about a marked folder; why_new=folder projects are new;
    # seam=none; no_claim=a newer release's own listing of folder sessions
    def test_the_model_lists_nothing_for_a_folder_project_even_inside_a_repo
      refute_empty Git.worktrees(@ops), "the hazard: git answers for the enclosing repo"
      projects = Model.new(config, with_dirty: false).projects
      assert_empty projects.find { |p| p.name == "ops" }.worktrees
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

    def test_delete_still_resolves_git_workspaces_beside_a_folder_project
      listed = Deletion.listings(config)
      assert_kind_of Hash, listed, "a folder project is skipped, not a failed listing"
      assert_equal ["app"], listed.keys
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
      assert_equal ["app"], Deletion.listings(config).keys, "delete skips it instead of failing every delete"
    end

    def test_hooks_are_refreshed_only_in_git_worktrees
      trees = Installer.configured_worktrees.map { |p| Paths.real_or_self(p) }
      assert_includes trees, real(@feat)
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
    end

    def test_a_folder_sessions_delete_receipt_is_left_for_newer_code
      receipt = { "path" => @session, "real" => real(@session), "project" => "ops", "repo" => @ops, "name" => "quiet-fern" }
      DeleteReceipt.write(receipt)
      result = Deletion.resume(receipt)
      assert_equal "listing-failed", result.token
      assert_match(/switchboard upgrade/, result.fix)
      assert Dir.exist?(@session), "nothing was touched"
      # Value: protects=doctor never advises rm -rf for a folder session; fails_when=files_left
      # stops rejecting folder receipts; why_new=folder sessions are new; seam=none;
      # no_claim=a newer release's own cleanup of folder sessions
      File.write(File.join(@session, "notes.md"), "mine\n")
      left = Leftovers.files_left(config).map { |d| Paths.real_or_self(d) }
      refute_includes left, real(@session), "a folder session's files are never offered for rm -rf"
      FileUtils.rm_rf(@session) # gone: git-era code would read this receipt as finishable
      assert_empty Leftovers.scan(config)[:delete_receipt], "prune leaves it for newer code"
      refute_empty DeleteReceipt.all, "the receipt survives"
    end

    # --- creating workspaces ------------------------------------------------------------

    # Value: protects=sidebar n / switchboard new never cut a branch or worktree in the repo a
    # folder project sits in; fails_when=Creator.dispatch reserves for a marked project;
    # why_new=folder projects are new; seam=none; no_claim=a newer release's own session creation
    def test_creating_a_workspace_in_a_folder_project_is_refused
      before = Git.worktrees(@outer).map { |w| w[:path] }.sort
      assert_equal :folder_project, Creator.dispatch(config, "ops", "")
      assert_empty Creation.all, "no record was written"
      assert_equal before, Git.worktrees(@outer).map { |w| w[:path] }.sort
      refute Git.branch_exists?(@outer, "quiet-fern"), "no branch cut in the enclosing repo"
    end

    # Value: protects=a record already queued for a folder project never builds; fails_when=the
    # worker trusts the record; why_new=folder projects are new; seam=none; no_claim=none beyond protects
    def test_a_queued_record_for_a_folder_project_fails_without_touching_git
      rec = Creation.create(project: "ops", name: "late-owl", path: File.join(@ops, "late-owl"), task: "")
      before = Git.worktrees(@outer).map { |w| w[:path] }.sort
      stub_method(Git, :fetch_base, ->(*, **) { flunk "fetched for a folder project" }) { Creator.work(config, rec["id"]) }
      assert_equal "failed", Creation.find(rec["id"])["state"]
      assert_equal before, Git.worktrees(@outer).map { |w| w[:path] }.sort
      refute Dir.exist?(File.join(@ops, "late-owl"))
    end

    def test_switchboard_new_refuses_a_folder_project
      CLI.instance_variable_set(:@config, nil)
      ENV["TMUX"] = "/tmp/fake-tmux,1,0" # past the inside-tmux check; nothing reaches a server
      status = nil
      _out, err = capture_io do
        CLI.run(%w[new ops])
      rescue SystemExit => e
        status = e.status
      end
      refute_equal 0, status
      assert_match(/ops: a folder project needs a newer switchboard/, err)
    end

    # Value: protects=a newer release's folder session never becomes a row this sidebar's
    # d/r would run git on; fails_when=inject_creations splices folder-project records;
    # why_new=folder projects are new; seam=none; no_claim=the record itself stays on disk
    def test_a_folder_projects_creation_records_get_no_sidebar_row
      Creation.create(project: "ops", name: "late-owl", path: File.join(@ops, "late-owl"), task: "")
      Creation.create(project: "app", name: "new-hawk", path: File.join(@root, "app", "new-hawk"), task: "")
      sb = Sidebar.allocate
      sb.instance_variable_set(:@config, config)
      sb.instance_variable_set(:@nodes, [Tree::Node.new(kind: "proj", project: "app"), Tree::Node.new(kind: "proj", project: "ops")])
      sb.send(:inject_creations, Creation.all)
      assert_equal %w[new-hawk], sb.instance_variable_get(:@nodes).select { |n| n.kind == "ws" }.map(&:name)
      assert_equal 2, Creation.all.size
    end

    # --- commands run from inside a folder project ---------------------------------------

    # Value: protects=new ., rename, enable-hooks and the hook stamp never resolve the repo a
    # folder project sits in; fails_when=Git.toplevel answers inside one; why_new=folder
    # projects are new; seam=none; no_claim=a folder project that is itself a git repo
    def test_git_never_answers_for_a_path_inside_a_folder_project
      outer_top = real(Git.toplevel(@outer))
      [@ops, @session].each do |dir|
        assert_nil Git.toplevel(dir), dir
        assert_nil Model.workspace_at(config, dir), dir
      end
      assert_equal outer_top, real(Git.toplevel(@root)), "the enclosing repo still answers outside it"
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

    # --- refusing what only a newer release can do -------------------------------------

    # Value: protects=this release never registers a project named --folder or a git project
    # for `create --folder`; fails_when=create reads argv[1] only; why_new=the flag is new;
    # seam=none; no_claim=none beyond protects
    def test_create_folder_is_refused_in_either_position
      [%w[create --folder shiny], %w[create shiny --folder]].each do |argv|
        CLI.instance_variable_set(:@config, nil)
        status = nil
        _out, err = capture_io do
          CLI.run(argv)
        rescue SystemExit => e
          status = e.status
        end
        assert_equal 64, status, argv.join(" ")
        assert_match(/\[unsupported\].*switchboard upgrade/, err)
      end
      assert_equal %w[app ops], Config.new.projects.map { |p| p["name"] }, "nothing was registered"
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

    def test_adding_a_folder_project_is_refused_instead_of_registering_its_repo
      sub = File.join(@session, "notes")
      FileUtils.mkdir_p(sub)
      [@ops, @session, sub].each do |dir|
        entry, err = Registrar.register(config, dir, name: "ops2")
        assert_nil entry, dir
        assert_match(/folder project.*switchboard upgrade/, err)
      end
      assert_equal %w[app ops], Config.new.projects.map { |p| p["name"] }
    end

    def test_cloning_under_an_option_like_name_clones_nothing
      entry, err = Registrar.clone(config, "file:///nowhere.git", name: "--folder")
      assert_nil entry
      assert_match(/can't start with -/, err)
      refute File.exist?(File.join(config.projects_root, "--folder"))
    end
  end
end
