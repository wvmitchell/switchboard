# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Registrar.register adds an on-disk repo to the config. Tested against real
  # repos so the git toplevel + remote_head base-resolution actually run.
  class RegistrarTest < SandboxTest
    def setup
      super
      Config.scaffold # start from an empty, valid config
      # Registrar.create makes an empty initial commit; seed an identity in the
      # walled-off global so it's deterministic (not reliant on git auto-derivation).
      git(nil, "config", "--global", "user.email", "test@example.com")
      git(nil, "config", "--global", "user.name", "Switchboard Test")
    end

    def test_register_adds_a_repo_and_derives_the_name_from_its_dir
      repo = temp_git_repo("myproj", origin: true)
      entry, err = Registrar.register(Config.new, repo)
      assert_nil err
      assert_equal "myproj", entry["name"]
      assert Config.new.project("myproj"), "the project is now in the config"
    end

    # base == the global default is dropped, so the project inherits it rather
    # than carrying redundant per-project noise.
    def test_register_drops_base_when_it_equals_the_global_default
      repo = temp_git_repo("app", origin: true) # remote_head == origin/main == global base
      entry, = Registrar.register(Config.new, repo)
      assert_nil entry["base"]
    end

    def test_register_keeps_base_when_it_differs_from_the_global_default
      File.write(Config.path, YAML.dump("base" => "origin/trunk", "projects" => []))
      repo = temp_git_repo("app", origin: true) # remote_head origin/main != origin/trunk
      entry, = Registrar.register(Config.new, repo)
      assert_equal "origin/main", entry["base"]
    end

    def test_register_rejects_a_non_repo
      FileUtils.mkdir_p(path("plain"))
      entry, err = Registrar.register(Config.new, path("plain"))
      assert_nil entry
      assert_match(/not a git repo/, err)
    end

    # Value: protects=a retried add converges instead of failing; fails_when=the exact-repeat
    # check is dropped (name taken again) or loosened to another path; why_new=repeats were
    # refusals before; seam=none; no_claim=none beyond protects
    def test_registering_the_same_repo_again_is_a_repeat_not_a_refusal
      repo = temp_git_repo("dup", origin: true)
      Registrar.register(Config.new, repo)
      entry, err, already = Registrar.register(Config.new, repo) # fresh Config re-reads the now-populated file
      assert_nil err
      assert_equal [:already, "dup"], [already, entry["name"]]
      _, err = Registrar.register(Config.new, repo, base: "origin/other")
      assert_equal "exists", err.token, "a different base ref isn't a silent update"
      other = temp_git_repo("elsewhere")
      _, err = Registrar.register(Config.new, other, name: "dup")
      assert_equal "exists", err.token
      assert_match(/name taken/, err)
      assert_equal 1, Config.new.projects.size
    end

    # --- unregister: the inverse of register ---------------------------------

    def test_unregister_drops_a_registered_project
      repo = temp_git_repo("gone", origin: true)
      Registrar.register(Config.new, repo)
      entry, err = Registrar.unregister(Config.new, "gone")
      assert_nil err
      assert_equal "gone", entry["name"]
      refute Config.new.project("gone"), "the project is gone from the config"
    end

    def test_unregister_rejects_an_unknown_project
      entry, err = Registrar.unregister(Config.new, "ghost")
      assert_nil entry
      assert_match(/no such project/, err)
    end

    def test_unregister_leaves_the_repo_on_disk
      repo = temp_git_repo("keepme", origin: true)
      Registrar.register(Config.new, repo)
      Registrar.unregister(Config.new, "keepme")
      assert Dir.exist?(repo), "unregister is pure registry surgery — the repo stays"
    end

    # --- create: make and register a brand-new empty repo --------------------

    def test_create_makes_and_registers_a_new_repo
      entry, err = Registrar.create(Config.new, "fresh")
      assert_nil err
      assert_equal "fresh", entry["name"]
      assert Config.new.project("fresh"), "the new repo is in the config"
      assert Git.toplevel(entry["path"]), "a real git repo was created on disk"
    end

    def test_create_rejects_a_blank_name
      entry, err = Registrar.create(Config.new, "  ")
      assert_nil entry
      assert_match(/name required/, err)
    end

    # Free-form input that isn't sanitize-stable (a space would make the source
    # dir and Creator's worktree segment diverge; a slash or leading dot invites
    # traversal/hidden dirs) is rejected, not silently mangled.
    # Value: protects=the sidebar's add path rejects a name starting with - before it git-inits
    # anything; fails_when=create's name check drops the "-" prefix (register's own check then
    # refuses only after an orphan repo exists); why_new=option-like names are newly refused;
    # seam=none; no_claim=the CLI's own argv refusal
    def test_create_rejects_an_unclean_name
      ["my repo", "a/b", ".hidden", "we!rd", "-x"].each do |bad|
        entry, err = Registrar.create(Config.new, bad)
        assert_nil entry, "#{bad.inspect} is rejected"
        assert_match(/invalid name/, err)
        refute File.exist?(File.join(Config.new.projects_root, bad)), "#{bad.inspect} left nothing on disk"
      end
    end

    # Value: protects=a full disk or read-only config is a refusal naming what's left, and
    # a remove that loses a race says so; fails_when=the write raises out, or a nil removal
    # reads as success; why_new=outside-voice review finding; seam=Config.add_project/remove_project
    def test_registry_write_failures_and_racing_removes_are_refusals
      stub_method(Config, :add_project, ->(*, **) { raise Errno::EROFS, "config" }) do
        _, err = Registrar.register(Config.new, temp_git_repo("ro"))
        assert_equal ["create-failed", "none"], [err.token, err.changed]
      end
      Registrar.register(Config.new, temp_git_repo("gone"))
      stub_method(Config, :remove_project, ->(_) {}) do
        _, err = Registrar.unregister(Config.new, "gone")
        assert_equal "not-found", err.token, "the lock found it already removed"
      end
    end

    # Value: protects=a clone never prompts git's way, never buffers unbounded stderr, and
    # never keeps a cut line (a split URL escapes redaction); fails_when=the env is dropped,
    # the cap or drain goes, or a partial line is kept; why_new=review finding; seam=PATH
    def test_git_clone_is_promptless_and_keeps_only_whole_lines
      bin = path("fake-bin").tap { |d| FileUtils.mkdir_p(d) }
      log = path("git-env")
      File.write(File.join(bin, "git"), <<~SH)
        #!/bin/sh
        env > '#{log}'
        echo 'fatal: nope' >&2
        head -c 200000 /dev/zero | tr '\\0' x >&2
        exit 128
      SH
      File.chmod(0o755, File.join(bin, "git"))
      ENV["PATH"] = "#{bin}#{File::PATH_SEPARATOR}#{ENV['PATH']}"
      assert_equal [false, "fatal: nope"], Git.clone("https://h/r.git", path("d"))
      assert_match(/^GIT_TERMINAL_PROMPT=0$/, File.read(log))
      File.write(File.join(bin, "git"), "#!/bin/sh\nhead -c 200000 /dev/zero | tr '\\0' x >&2\nexit 128\n")
      assert_equal [false, nil], Git.clone("https://h/r.git", path("d")), "a line cut at the cap is dropped"
    end

    def test_a_config_that_cant_be_written_refuses_remove
      Registrar.register(Config.new, temp_git_repo("stuck"))
      stub_method(Config, :remove_project, ->(_) { raise Errno::EROFS, "config" }) do
        _, err = Registrar.unregister(Config.new, "stuck")
        assert_equal "remove-failed", err.token
      end
      stub_method(Config, :with_lock, ->(&) { raise Errno::ENOSPC, "lock" }) do
        _, err = Registrar.register(Config.new, temp_git_repo("full"))
        assert_equal "create-failed", err.token, "a lock that can't be opened refuses too"
        _, err = stub_method(CodeReload, :folder_blind_panes, -> { [] }) { Registrar.create_folder(Config.new, "dev") }
        assert_equal "create-failed", err.token, "and for a folder project"
      end
    end

    def test_creating_the_same_repo_again_is_a_repeat
      Registrar.create(Config.new, "dup")
      entry, err, already = Registrar.create(Config.new, "dup") # fresh Config re-reads the populated file
      assert_nil err
      assert_equal [:already, "dup"], [already, entry["name"]]
      assert_equal 1, Config.new.projects.size
    end

    def test_create_rejects_an_existing_dir
      FileUtils.mkdir_p(File.join(Config.new.projects_root, "occupied"))
      entry, err = Registrar.create(Config.new, "occupied")
      assert_nil entry
      assert_match(/already exists/, err)
    end

    # Value: protects=a folder that appears between create's existence check and its mkdir (a
    # racing create, a person's folder) is refused and left untouched, never git-inited or
    # registered; fails_when=create makes dest with a non-exclusive mkdir (mkdir_p) or ignores
    # its failure; why_new=only the pre-check was tested, never the exclusive mkdir behind it;
    # seam=File.exist? (the pre-check, made to lose the race); no_claim=the clash check
    def test_create_loses_a_race_for_the_folder_and_leaves_it_alone
      dest = File.join(Config.new.projects_root, "contested")
      FileUtils.mkdir_p(dest)
      File.write(File.join(dest, "theirs.txt"), "x")
      exist = File.method(:exist?)
      entry = err = nil
      stub_method(File, :exist?, ->(p) { p == dest ? false : exist.call(p) }) do
        entry, err = Registrar.create(Config.new, "contested")
      end
      assert_nil entry
      assert_equal "already exists: #{dest}", err
      assert_equal %w[theirs.txt], Dir.children(dest), "never git-inited"
      refute Config.new.project("contested")
    end

    # Value: protects=a clone that succeeds registers the new checkout under projects_root;
    # fails_when=clone misreads Git.clone's [ok, cause] pair or git_only refuses a plain
    # repo; why_new=only failing clones were tested; seam=none (a real local git clone)
    def test_clone_registers_the_new_checkout
      src = temp_git_repo("src/upstream")
      entry, err, already = Registrar.clone(Config.new, src)
      assert_nil err
      assert_nil already
      dest = File.join(Config.new.projects_root, "upstream")
      assert_equal ["upstream", File.realpath(dest)], [entry["name"], entry["path"]]
      assert File.exist?(File.join(dest, "README.md"))
      assert Config.new.project("upstream")
    end

    # Value: protects=cloning a repo that carries a folder-project marker never registers a
    # folder project and says the clone was left; fails_when=clone stops passing git_only, or
    # drops `changed: cloned to`; why_new=the refusal is new; seam=none
    def test_cloning_a_marked_repo_refuses_and_says_what_it_left
      src = temp_git_repo("src/marked")
      FolderMarkers.write_project(src)
      git(src, "add", "-A")
      git(src, "commit", "-q", "-m", "marker")
      entry, err = Registrar.clone(Config.new, src)
      dest = File.join(Config.new.projects_root, "marked")
      assert_nil entry
      assert_equal ["marked-folder", "cloned to #{dest}"], [err.token, err.changed]
      assert Dir.exist?(dest), "the clone is left for a human, as changed says"
      assert_empty Config.new.projects
    end

    # Value: protects=a create whose register refuses (a racing create took the name while
    # git init ran outside the lock) removes only the folder it made; fails_when=the cleanup
    # goes or changed stops saying what's left; why_new=init moved outside the lock;
    # seam=Git.init (the racing write happens during it)
    def test_create_that_loses_the_name_while_initing_removes_its_folder
      other = temp_git_repo("racer")
      init = Git.method(:init)
      racing = lambda do |dest|
        init.call(dest).tap { Config.add_project("raced", other, nil) }
      end
      entry = err = nil
      stub_method(Git, :init, racing) { entry, err = Registrar.create(Config.new, "raced") }
      assert_nil entry
      assert_equal ["exists", "none"], [err.token, err.changed]
      refute Dir.exist?(File.join(Config.new.projects_root, "raced")), "its own folder is gone"
      assert_equal other, Config.new.project("raced")["path"], "the winner's entry is untouched"
      assert Dir.exist?(other)
    end

    def test_create_registers_nothing_when_init_fails
      stub_method(Git, :init, ->(*) { false }) do
        entry, err = Registrar.create(Config.new, "flop")
        assert_nil entry
        assert_match(/create failed/, err)
      end
      refute Config.new.project("flop"), "a failed init registers nothing"
    end

    # The load-bearing guard: a repo created here must be immediately usable by
    # the real worktree-creation path — the regression test for the unborn-HEAD
    # bug (a bare `git init` would make Creator's `worktree add ... <base>` fail).
    def test_created_repo_is_immediately_worktree_able
      Registrar.create(Config.new, "usable")
      config = Config.new
      name, dest = Creator.reserve(config, "usable")
      rec = Creation.create(project: "usable", name: name, path: dest, task: "")
      stub_method(Tmux, :ensure_session, ->(*) { true }) do
        stub_method(Tmux, :ensure_sidebar, ->(_n) {}) do
          stub_method(Tmux, :broadcast_warm, ->(**_k) {}) do
            stub_method(Creator, :await_claim, ->(*_a, **_k) { true }) { Creator.work(config, rec["id"]) }
          end
        end
      end
      assert Creation.find(rec["id"])["worktree_added"], "the dispatch worker built a worktree off the new repo"
      assert Dir.exist?(dest), "the worktree exists on disk"
    end
  end
end
