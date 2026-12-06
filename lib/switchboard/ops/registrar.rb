# frozen_string_literal: true

require "fileutils"
require "shellwords"

module Switchboard
  # Registers projects into the config — the capability that lets switchboard
  # stand up from an empty sidebar with no CLI round-trip (and finally decouple
  # from emdash's project seeding). Three ways in: point at a repo already on
  # disk, clone one from a URL, or create a brand-new empty one. All land in the
  # same Config.add_project write path, so the CLI and the sidebar never drift.
  #
  # Every way in returns [entry, nil] on success, [entry, nil, :already] when that exact
  # project was already registered (a retry is not a failure), or [nil, Refusal].
  module Registrar
    module_function

    # A refusal is its message (the sidebar flashes it as is) carrying the stable token
    # the CLI prints and exits on, what it left behind, and the one next step. Tokens and
    # their exits are a contract (docs/reference-cli.md#refusals-of-add-clone-and-create): a token never
    # changes meaning, new ones are only added.
    class Refusal < String
      attr_reader :token, :changed, :fix

      def initialize(token, what, changed: "none", fix: nil)
        super(what)
        @token = token
        @changed = changed
        @fix = fix
      end
    end

    # Delete's class meanings (Deletion::EXIT): 1 a name or path the caller can change, 4
    # a rule or a state that something else must settle first (or a human), 70 broke.
    EXIT = {
      "exists" => 1, "name-collision" => 1, "invalid-name" => 1, "not-a-repo" => 1,
      "marked-folder" => 4, "inside-folder-project" => 4, "holds-project" => 4,
      "old-sidebars" => 4, "tmux-unknown" => 4, "project-unmarked" => 4,
      "create-failed" => 70, "clone-failed" => 70, "usage" => 64
    }.freeze
    REMOVE_EXIT = { "not-found" => 1, "usage" => 64, "remove-failed" => 70 }.freeze

    def refuse(token, what, changed: "none", fix: nil) = [nil, Refusal.new(token, what, changed: changed, fix: fix)]

    # Register an existing local git repo. Derives the project name from the
    # repo's directory leaf unless one is given. `git_only` (a fresh clone) refuses a
    # folder project rather than registering one.
    def register(config, path, name: nil, base: nil, git_only: false)
      full = File.expand_path(path.to_s)
      if FolderMarkers.project?(full) # re-adding a folder project
        return register_folder(config, full, name) unless git_only

        return refuse("marked-folder", "#{path} holds a #{FolderMarkers::PROJECT_MARKER}, so it would be a folder project, not a git one",
                      fix: "ask a human; #{readd_command(name || File.basename(full), full)} registers it as a folder project if that was meant")
      end

      if (owner = folder_project_at(config, full))
        return refuse("inside-folder-project", "#{path} is inside folder project #{owner['name']}",
                      fix: "make its sessions with `n` or `switchboard new #{owner['name']}`")
      end

      # Git.toplevel answers nil for a folder in a marked folder project inside a repo,
      # rather than that repo: say why.
      repo = Git.toplevel(full)
      if repo.nil? && FolderMarkers.inside?(full)
        return refuse("marked-folder", "#{path} is inside a folder project that isn't registered",
                      fix: "add the folder holding #{FolderMarkers::PROJECT_MARKER} with `switchboard add <path>`")
      end
      return refuse("not-a-repo", "not a git repo: #{path}", fix: "pass the path of a git checkout") unless repo

      name ||= File.basename(repo)
      return refuse("invalid-name", "invalid name (can't start with -): #{name}", fix: "pick another name") if name.start_with?("-")

      # Pick the base ref new worktrees branch from. Prefer an explicit base
      # (from the CLI); else the remote's default branch; else, for a repo with
      # no origin, the local HEAD branch. Drop it when it's blank (e.g. an unborn
      # repo) or just echoes the global default — then the project inherits the
      # global base instead of carrying redundant (or empty) per-project noise.
      asked = base
      if base.nil?
        base = Git.remote_head(repo)
        base = Git.current_branch(repo) if base.to_s.empty? # no origin → local HEAD
        base = nil if base.to_s.empty? || base == config.base
      end
      locked { register_locked(Config.new, name, repo, base, asked) }
    end

    # Config.with_lock, where opening the lock can fail too (a full or read-only state dir).
    def locked(&)
      Config.with_lock(&)
    rescue SystemCallError => e
      refuse("create-failed", "couldn't lock the config: #{e.message}", fix: "fix what the message names, then retry")
    end

    # The registry write itself, under Config.with_lock (which isn't re-entrant).
    def register_locked(fresh, name, repo, base, asked)
      if (same = fresh.project(name)) && same["kind"] != "folder" && real(same["path"]) == real(repo)
        return [same, nil, :already] if asked.nil? || asked == same["base_ref"]

        return refuse("exists", "#{name} is already registered with base #{same['base_ref']}, not #{asked}",
                      fix: "edit its base with `switchboard config`")
      end
      why = clash(fresh, name) || folder_overlap(fresh, repo)
      why ? [nil, why] : persist(name, repo, base)
    end

    # The registry write: a full disk or read-only config is a refusal naming what's left,
    # never a backtrace.
    def persist(name, path, base = nil, kind: nil, left: "none")
      [Config.add_project(name, path, base, kind: kind), nil]
    rescue StandardError => e
      refuse("create-failed", "couldn't write the config #{Config.path}: #{e.message}", changed: left,
                                                                                         fix: "fix what the message names, then retry")
    end

    # A folder project: a folder holding nothing but its project marker, under the
    # worktree root (its sessions are its subfolders, so it needs no checkout).
    def create_folder(config, name)
      name = name.to_s.strip
      return refuse("usage", "name required", fix: "switchboard create --folder <name>") if name.empty?
      return invalid_name(name) unless valid_name?(name)

      blind = sidebars_blind
      return [nil, blind] if blind

      Config.with_lock do
        fresh = Config.new
        dest = File.join(fresh.worktree_root, Placeholder.sanitize(name))
        if (same = fresh.project(name)) && same["kind"] == "folder" && real(same["path"]) == real(dest)
          next repeat_folder(same, dest)
        end

        why = clash(fresh, name, except: :any) # a registered project first: on macOS `Ops` finds `ops`' folder
        next [nil, why] if why

        if FolderMarkers.project?(dest)
          next refuse("marked-folder", "#{dest} is already a folder project, not registered",
                      fix: "re-add it with #{readd_command(name, dest)}")
        end
        if File.exist?(dest) || File.symlink?(dest)
          next refuse("exists", "already exists: #{dest}", fix: "pick another name, or register that folder with `switchboard add`")
        end
        overlap = folder_overlap(fresh, dest)
        next [nil, overlap] if overlap

        make_folder_project(fresh, name, dest)
      end
    end

    # The same create again: success while it's still the project it was.
    def repeat_folder(entry, dest)
      return [entry, nil, :already] if FolderMarkers.project?(dest)

      refuse("project-unmarked", "#{entry['name']} is registered, but #{dest} has no #{FolderMarkers::PROJECT_MARKER}",
             fix: "run `switchboard doctor` and follow its fix for #{entry['name']}")
    end

    def make_folder_project(config, name, dest)
      FileUtils.mkdir_p(config.worktree_root)
      Dir.mkdir(dest) # exclusive: a racing create gets EEXIST, never a shared folder
      begin
        FolderMarkers.write_project(dest)
      rescue StandardError => e
        left = (Dir.rmdir(dest) rescue :left) == :left # rubocop:disable Style/RescueModifier
        return refuse("create-failed", "create failed: #{dest}: #{e.message}", changed: left ? "partial #{dest}" : "none",
                                                                                fix: "fix what the message names, then retry")
      end
      persist(name, dest, kind: "folder", left: "made #{dest} with its #{FolderMarkers::PROJECT_MARKER}")
    rescue SystemCallError => e
      refuse("create-failed", "create failed: #{dest}: #{e.message}", fix: "fix what the message names, then retry")
    end

    # Register a folder that holds a project marker (one `remove` unregistered): named
    # after its folder unless a name is given.
    def register_folder(config, dir, name)
      name ||= File.basename(dir)
      return invalid_name(name) unless valid_name?(name)

      blind = sidebars_blind
      return [nil, blind] if blind

      locked do
        fresh = Config.new
        if (same = fresh.projects.find { |p| real(p["path"]) == real(dir) })
          next [same, nil, :already] if same["name"] == name && same["kind"] == "folder"

          next refuse("exists", "already registered as #{same['name']}: #{dir}", fix: "use the name #{same['name']}")
        end

        why = clash(fresh, name, except: dir) || folder_overlap(fresh, dir)
        why ? [nil, why] : persist(name, dir, kind: "folder")
      end
    end

    # A sidebar running code from before folder projects would ask git about the new one's
    # folder (the repo it sits in, if any): none may run while one exists.
    def sidebars_blind
      blind = CodeReload.folder_blind_panes
      if blind.nil?
        return Refusal.new("tmux-unknown", "couldn't check the running sidebars (tmux didn't answer)",
                           fix: "check tmux is installed and on PATH, and `tmux ls` answers, then retry")
      end
      return nil if blind.empty?

      Refusal.new("old-sidebars", "#{blind.size} sidebar(s) run an older switchboard that can't show a folder project",
                  fix: "run `switchboard reload-sidebars`, then retry")
    end

    # Why `name` can't be registered beside the projects already there (a Refusal), or nil.
    # Two projects whose names sanitize to one folder (case aside: macOS folders ignore it)
    # or one tmux session prefix would share worktrees or sessions, and a marked folder
    # left where this project's worktrees would go belongs to an unregistered folder project.
    def clash(config, name, except: nil)
      return Refusal.new("exists", "name taken: #{name}", fix: "pick another name") if config.project(name)

      leaf = Placeholder.sanitize(name).downcase
      prefix = Tmux.session_prefix(name)
      other = config.projects.find do |p|
        Placeholder.sanitize(p["name"]).downcase == leaf || Tmux.session_prefix(p["name"]) == prefix
      end
      if other
        return Refusal.new("name-collision", "name taken: #{name} would share a folder or sessions with project #{other['name']}",
                           fix: "pick another name")
      end

      dest = File.join(config.worktree_root, Placeholder.sanitize(name))
      return nil if except == :any # the caller says what a marked folder there means

      marked = FolderMarkers.project?(dest) && (except.nil? || real(dest) != real(except))
      return nil unless marked

      Refusal.new("marked-folder", "#{dest} is an unregistered folder project", fix: "re-add it with #{readd_command(name, dest)}")
    end

    # A folder project can't hold another project or sit inside one: its sessions are its
    # subfolders, and git must never answer for them. A path not made yet is spelled from
    # its nearest existing parent's realpath, so a link on the way can't hide an overlap.
    def folder_overlap(config, path)
      mine = real_or_planned(path)
      config.projects.each do |p|
        theirs = real(p["path"])
        if p["kind"] == "folder" && within?(mine, theirs)
          return Refusal.new("inside-folder-project", "#{path} is inside folder project #{p['name']}", fix: "pick a folder outside it")
        elsif FolderMarkers.project?(path) && within?(theirs, mine)
          return Refusal.new("holds-project", "#{path} holds project #{p['name']}", fix: "pick a folder that holds no project")
        end
      end
      nil
    end

    def real_or_planned(path)
      full = File.expand_path(path.to_s)
      parts = []
      until (found = FolderMarkers.real_or_nil(full)) || File.dirname(full) == full
        parts.unshift(File.basename(full))
        full = File.dirname(full)
      end
      File.join(found || full, *parts)
    end

    def folder_project_at(config, path)
      mine = real(path)
      config.projects.find { |p| p["kind"] == "folder" && within?(mine, real(p["path"])) }
    end

    def real(path) = Paths.real_or_self(path)

    def within?(path, dir) = path == dir || path.start_with?("#{dir.chomp('/')}/")

    def readd_command(name, dest) = "`switchboard add #{Shellwords.escape(name)} #{Shellwords.escape(dest)}`"

    def valid_name?(name) = name.match?(/\A[\w.-]+\z/) && !name.start_with?(".", "-")

    def invalid_name(name) = refuse("invalid-name", "invalid name (letters, digits, . _ - only, not starting with . or -): #{name}",
                                    fix: "pick another name")

    # Unregister a project by name — the inverse of register, and the keyboard
    # path to removing a project without hand-editing config.yml. Pure registry
    # surgery: the repo and its worktrees on disk are untouched (callers own any
    # session teardown).
    def unregister(config, name)
      gone = refuse("not-found", "no such project: #{name}", fix: "check `switchboard projects`; to delete a workspace: `switchboard delete #{name}`")
      return gone unless config.project(name)

      removed = Config.remove_project(name) # under the lock: a racing remove gets nil
      removed ? [removed, nil] : gone
    rescue SystemCallError => e
      refuse("remove-failed", "couldn't write the config #{Config.path}: #{e.message}", fix: "fix what the message names, then retry")
    end

    # Clone a URL under the projects root, then register the result. The destination is
    # reserved before git runs, so a folder left after a failure is provably this call's.
    def clone(config, url, name: nil, base: nil)
      name ||= name_from_url(url)
      return refuse("invalid-name", "can't derive a name from: #{redact(url)}", fix: "pass a name: switchboard clone <url> <name>") if name.to_s.empty?
      unless valid_name?(name) # before cloning anything; keeps it a child of projects_root
        named = name == name_from_url(url) ? "the name from #{redact(url)}" : name
        return refuse("invalid-name", "invalid name (letters, digits, . _ - only, not starting with . or -): #{named}",
                      fix: "pass another name: switchboard clone <url> <name>")
      end

      why = clash(config, name)
      return [nil, why] if why

      dest = File.join(config.projects_root, name)
      reserved = reserve(config.projects_root, dest)
      return reserved unless reserved == true

      ok, cause = Git.clone(url, dest)
      unless ok
        left = (FileUtils.rm_rf(dest) && File.exist?(dest))
        return refuse("clone-failed", "clone failed: #{redact(url)}#{": #{redact(cause)}" if cause}",
                      changed: left ? "partial #{dest}" : "none", fix: "fix what git said (the URL, access, network), then retry")
      end

      entry, err, already = register(config, dest, name: name, base: base, git_only: true)
      return [entry, err, already] unless err

      [nil, Refusal.new(err.token, err, changed: "cloned to #{dest}", fix: err.fix)]
    end

    # Create a brand-new empty repo under the projects root, then register it — the third
    # add mode beside register/clone. The name is free user input, so validate it to a
    # sanitize-stable charset (letters/digits/._-, no leading dot): that keeps the
    # source-checkout dir, the project name, and Creator's worktree-root segment identical
    # and blocks path-traversal. `git init` runs outside the config lock (a commit hook
    # could call switchboard); register re-checks under it, and a refusal there removes
    # the folder this call made.
    def create(config, name, base: nil)
      name = name.to_s.strip
      return refuse("usage", "name required", fix: "switchboard create <name>") if name.empty?
      return invalid_name(name) unless valid_name?(name)

      dest = File.join(config.projects_root, name)
      same = config.project(name)
      if same && same["kind"] != "folder" && real(same["path"]) == real(dest) && File.directory?(File.join(dest, ".git"))
        return [same, nil, :already]
      end

      why = clash(config, name)
      return [nil, why] if why

      reserved = reserve(config.projects_root, dest)
      return reserved unless reserved == true
      return refuse("create-failed", "create failed: git init in #{dest}", fix: "check git works (`git init` somewhere), then retry") unless Git.init(dest)

      entry, err, already = register(config, dest, name: name, base: base)
      return [entry, err, already] unless err

      left = (FileUtils.rm_rf(dest) && File.exist?(dest))
      [nil, Refusal.new(err.token, err, changed: left ? "partial #{dest}" : "none", fix: err.fix)]
    end

    # true, or a refusal: dest made empty and exclusively, so no two calls share it.
    def reserve(root, dest)
      FileUtils.mkdir_p(root)
      Dir.mkdir(dest)
      true
    rescue Errno::EEXIST
      refuse("exists", "already exists: #{dest}", fix: "pick another name, or register that folder with `switchboard add`")
    rescue SystemCallError => e
      refuse("create-failed", "couldn't make #{dest}: #{e.message}", fix: "fix what the message names, then retry")
    end

    # A URL or git message as safe to print: credentials in any URL and token query
    # parameters are masked (the CLI escapes control characters).
    # Bytes that aren't UTF-8 are replaced first, and control and format characters (C1,
    # bidi) dropped, since a server writes git's message.
    def redact(text)
      text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?").gsub(/[\p{Cc}\p{Cf}&&[^\t]]/, "")
          .gsub(%r{(\w[\w+.-]*://)\S*@}, '\1***@') # to the last @: a password may hold / or @
          .gsub(/([?&](?:private_token|access_token|token|key|sig|signature|x-amz-[a-z-]+|x-goog-[a-z-]+)=)[^&\s]+/i, '\1***')
    end

    # Project name from a git URL: the last path segment, minus any query or fragment, a
    # trailing slash and the .git suffix (git@host:org/repo.git -> repo).
    def name_from_url(url)
      bare = url.to_s.strip.sub(/[?#].*\z/m, "").sub(%r{\A(\w[\w+.-]*://)[^/@]*@}, '\1') # never the credentials
      bare = bare.sub(%r{\A\w[\w+.-]*://[^/]*/?\z}, "") # a bare host names no repo
      bare.sub(%r{/+\z}, "").split(%r{[/:]}).last.to_s.sub(/\.git\z/, "")
    end
  end
end
