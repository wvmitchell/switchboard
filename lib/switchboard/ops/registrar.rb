# frozen_string_literal: true

require "fileutils"
require "shellwords"

module Switchboard
  # Registers projects into the config — the capability that lets switchboard
  # stand up from an empty sidebar with no CLI round-trip (and finally decouple
  # from emdash's project seeding). Three ways in: point at a repo already on
  # disk, clone one from a URL, or create a brand-new empty one. All land in the
  # same Config.add_project write path, so the CLI and the sidebar never drift.
  module Registrar
    module_function

    # Register an existing local git repo. Derives the project name from the
    # repo's directory leaf unless one is given. Returns [entry, nil] on success
    # or [nil, error_message].
    def register(config, path, name: nil, base: nil)
      full = File.expand_path(path.to_s)
      return register_folder(config, full, name) if FolderMarkers.project?(full) # re-adding a folder project

      if (owner = folder_project_at(config, full))
        return [nil, "#{path} is inside folder project #{owner['name']}; its sessions are made with `n` or `switchboard new #{owner['name']}`"]
      end

      # Git.toplevel answers nil for a folder in a marked folder project inside a repo,
      # rather than that repo: say why.
      repo = Git.toplevel(full)
      return [nil, "#{path} is inside a folder project that isn't registered; add the folder holding #{FolderMarkers::PROJECT_MARKER}"] if repo.nil? && FolderMarkers.inside?(full)
      return [nil, "not a git repo: #{path}"] unless repo

      name ||= File.basename(repo)
      return [nil, "invalid name (can't start with -): #{name}"] if name.start_with?("-")

      # Pick the base ref new worktrees branch from. Prefer an explicit base
      # (from the CLI); else the remote's default branch; else, for a repo with
      # no origin, the local HEAD branch. Drop it when it's blank (e.g. an unborn
      # repo) or just echoes the global default — then the project inherits the
      # global base instead of carrying redundant (or empty) per-project noise.
      if base.nil?
        base = Git.remote_head(repo)
        base = Git.current_branch(repo) if base.to_s.empty? # no origin → local HEAD
        base = nil if base.to_s.empty? || base == config.base
      end
      Config.with_lock do
        fresh = Config.new
        why = clash(fresh, name) || folder_overlap(fresh, repo)
        why ? [nil, why] : [Config.add_project(name, repo, base), nil]
      end
    end

    # A folder project: a folder holding nothing but its project marker, under the
    # worktree root (its sessions are its subfolders, so it needs no checkout).
    def create_folder(config, name)
      name = name.to_s.strip
      return [nil, "name required"] if name.empty?
      return [nil, "invalid name (letters, digits, . _ - only)"] unless valid_name?(name)

      blind = sidebars_blind
      return [nil, blind] if blind

      Config.with_lock do
        fresh = Config.new
        why = clash(fresh, name, except: :any) # a registered project first: on macOS `Ops` finds `ops`' folder
        next [nil, why] if why

        dest = File.join(fresh.worktree_root, Placeholder.sanitize(name))
        if FolderMarkers.project?(dest)
          next [nil, "already exists: #{dest} is a folder project; re-add it with #{readd_command(name, dest)}"]
        end
        next [nil, "already exists: #{dest}"] if File.exist?(dest) || File.symlink?(dest)

        make_folder_project(fresh, name, dest)
      end
    end

    def make_folder_project(config, name, dest)
      FileUtils.mkdir_p(config.worktree_root)
      Dir.mkdir(dest) # exclusive: a racing create gets EEXIST, never a shared folder
      begin
        FolderMarkers.write_project(dest)
      rescue StandardError => e
        Dir.rmdir(dest) rescue nil # rubocop:disable Style/RescueModifier
        return [nil, "create failed: #{dest}: #{e.message}"]
      end
      [Config.add_project(name, dest, kind: "folder"), nil]
    rescue SystemCallError => e
      [nil, "create failed: #{dest}: #{e.message}"]
    end

    # Register a folder that holds a project marker (one `remove` unregistered): named
    # after its folder unless a name is given.
    def register_folder(config, dir, name)
      name ||= File.basename(dir)
      return [nil, "invalid name (letters, digits, . _ - only): #{name}"] unless valid_name?(name)

      blind = sidebars_blind
      return [nil, blind] if blind

      Config.with_lock do
        fresh = Config.new
        real = Paths.real_or_self(dir)
        if (same = fresh.projects.find { |p| Paths.real_or_self(p["path"]) == real })
          next [nil, "already registered as #{same['name']}: #{dir}"]
        end

        why = clash(fresh, name, except: dir) || folder_overlap(fresh, dir)
        why ? [nil, why] : [Config.add_project(name, dir, kind: "folder"), nil]
      end
    end

    # A sidebar running code from before folder projects would ask git about the new one's
    # folder (the repo it sits in, if any): none may run while one exists.
    def sidebars_blind
      blind = CodeReload.folder_blind_panes
      return "couldn't check the running sidebars (tmux didn't answer); retry" if blind.nil?
      return nil if blind.empty?

      "#{blind.size} sidebar(s) run an older switchboard that can't show a folder project; run `switchboard reload-sidebars`, then retry"
    end

    # How to answer Claude's folder-trust dialog once, so a folder project's sessions start
    # unattended: its children inherit the trust. Never written for you (Claude's trust store
    # is its own). The last line is the command to paste.
    def trust_hint(config, name, dest)
      lines = ["Trust #{dest} once in Claude so its sessions start without asking (Codex asks nothing):"]
      lines << "(no session_command is set, so this runs plain claude)" unless config.session_command_for(name)
      lines << "cd #{Shellwords.escape(dest)} && #{trust_command(config, name)}"
    end

    # The project's agent with no task (a `{task}` placeholder left out), or plain claude.
    def trust_command(config, name)
      cmd = config.session_command_for(name)
      (cmd && Creator.agent_command(cmd, "").first&.strip) || "claude"
    end

    # Why `name` can't be registered beside the projects already there, or nil. Two
    # projects whose names sanitize to one folder (case aside: macOS folders ignore it) or
    # one tmux session prefix would share worktrees or sessions, and a marked folder left
    # where this project's worktrees would go belongs to an unregistered folder project.
    def clash(config, name, except: nil)
      return "name taken: #{name}" if config.project(name)

      leaf = Placeholder.sanitize(name).downcase
      prefix = Tmux.session_prefix(name)
      other = config.projects.find do |p|
        Placeholder.sanitize(p["name"]).downcase == leaf || Tmux.session_prefix(p["name"]) == prefix
      end
      return "name taken: #{name} would share a folder or sessions with project #{other['name']}" if other

      dest = File.join(config.worktree_root, Placeholder.sanitize(name))
      return nil if except == :any # the caller says what a marked folder there means

      marked = FolderMarkers.project?(dest) && (except.nil? || Paths.real_or_self(dest) != Paths.real_or_self(except))
      "#{dest} is an unregistered folder project; re-add it with #{readd_command(name, dest)}" if marked
    end

    # A folder project can't hold another project or sit inside one: its sessions are its
    # subfolders, and git must never answer for them.
    def folder_overlap(config, path)
      real = Paths.real_or_self(path)
      config.projects.each do |p|
        theirs = Paths.real_or_self(p["path"])
        if p["kind"] == "folder" && within?(real, theirs)
          return "#{path} is inside folder project #{p['name']}"
        elsif FolderMarkers.project?(path) && within?(theirs, real)
          return "#{path} holds project #{p['name']}"
        end
      end
      nil
    end

    def folder_project_at(config, path)
      real = Paths.real_or_self(path)
      config.projects.find { |p| p["kind"] == "folder" && within?(real, Paths.real_or_self(p["path"])) }
    end

    def within?(path, dir) = path == dir || path.start_with?("#{dir.chomp('/')}/")

    def readd_command(name, dest) = "`switchboard add #{Shellwords.escape(name)} #{Shellwords.escape(dest)}`"

    def valid_name?(name) = name.match?(/\A[\w.-]+\z/) && !name.start_with?(".", "-")

    # Unregister a project by name — the inverse of register, and the keyboard
    # path to removing a project without hand-editing config.yml. Pure registry
    # surgery: the repo and its worktrees on disk are untouched (callers own any
    # session teardown). Returns [entry, nil] on success or [nil, error_message]
    # when no project by that name is registered.
    def unregister(config, name)
      return [nil, "no such project: #{name}"] unless config.project(name)

      [Config.remove_project(name), nil]
    end

    # Clone a URL under the projects root, then register the result. Returns
    # [entry, nil] on success or [nil, error_message].
    def clone(config, url, name: nil, base: nil)
      name ||= name_from_url(url)
      return [nil, "can't derive a name from: #{url}"] if name.to_s.empty?
      return [nil, "invalid name (can't start with -): #{name}"] if name.start_with?("-") # before cloning anything
      return [nil, clash(config, name)] if clash(config, name)

      root = config.projects_root
      dest = File.join(root, name)
      return [nil, "already exists: #{dest}"] if File.exist?(dest)

      FileUtils.mkdir_p(root)
      return [nil, "clone failed: #{url}"] unless Git.clone(url, dest)

      register(config, dest, name: name, base: base)
    end

    # Create a brand-new empty repo under the projects root, then register it —
    # the third add mode beside register/clone. The name is free user input, so
    # validate it to a sanitize-stable charset (letters/digits/._-, no leading
    # dot): that keeps the source-checkout dir, the project name, and Creator's
    # worktree-root segment identical (no "my repo" vs "my-repo" divergence) and
    # blocks path-traversal. Returns [entry, nil] on success or [nil, error].
    def create(config, name, base: nil)
      name = name.to_s.strip
      return [nil, "name required"] if name.empty?
      return [nil, "invalid name (letters, digits, . _ - only)"] unless valid_name?(name)
      return [nil, clash(config, name)] if clash(config, name)

      root = config.projects_root
      dest = File.join(root, name)
      return [nil, "already exists: #{dest}"] if File.exist?(dest)

      FileUtils.mkdir_p(root)
      begin
        Dir.mkdir(dest) # exclusive: two creates of one name can't share it
      rescue SystemCallError
        return [nil, "already exists: #{dest}"]
      end
      return [nil, "create failed: #{name}"] unless Git.init(dest)

      register(config, dest, name: name, base: base)
    end

    # Project name from a git URL: the last path segment, minus a trailing
    # slash and the .git suffix (git@host:org/repo.git -> repo).
    def name_from_url(url)
      url.to_s.strip.sub(%r{/+\z}, "").split(%r{[/:]}).last.to_s.sub(/\.git\z/, "")
    end
  end
end
