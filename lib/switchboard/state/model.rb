# frozen_string_literal: true

module Switchboard
  # A single worktree, the unit you switch between. `branch` is the live HEAD
  # (git truth). Its folder never moves; what it's CALLED is the stored name for its
  # realpath (Names), else the folder name. Anything shown, matched or typed uses
  # display_name; folder_name is only for paths on disk (test/name_folder_guard_test.rb).
  # `rank` orders it in its project, lowest first (Order); nil on the main checkout, or when
  # git's creation time is unreadable (sorted last; a J/K move renumbers it).
  Worktree = Struct.new(:project, :path, :branch, :dirty, :pr, :base, :primary, :rank, keyword_init: true) do
    def folder_name
      File.basename(path)
    end

    def display_name
      Names.name_for(real_path) || folder_name
    end

    def real_path
      @real_path ||= Paths.real_or_self(path)
    end

    # Whether display_name reflects the store, not a folder-name fallback for one that
    # couldn't be read: anything that renames a session from it checks this first.
    def name_known? = Names.read_all.first == :ok
  end

  # `kind` is "folder" for a project with no git (its sessions are marked subfolders).
  Project = Struct.new(:name, :path, :base_ref, :worktrees, :kind, keyword_init: true) do
    def git? = kind != "folder"
  end

  # Assembles the project -> worktree tree from switchboard's own config (git
  # for truth, gh for PR badges). No emdash/Conductor database at runtime.
  class Model
    # The folder an agent's hooks belong to for a path: its folder session, nothing inside
    # a folder project otherwise (its own folder, a subfolder that isn't a session), else
    # its git root, registered or not (hooks can be wired into any repo). Outside every
    # marked folder the config isn't read, so a Stop hook pays nothing for it.
    def self.hook_root(path, config: nil)
      full = File.expand_path(path)
      config ||= Config.new if FolderMarkers.inside?(full)
      kind, _, session = config ? resolve(config, full) : [:outside]
      return session if kind == :session
      return nil if kind == :inside

      Git.toplevel(full)
    end

    # Where a path sits among the registered folder projects, before git is asked anything:
    # [:session, project, session_path] inside one of a project's marked subfolders (at
    # any depth, even after its agent ran `git init` there), [:inside, project] elsewhere
    # in a folder project, or [:outside]. Matched by realpath against the registered
    # folder, so a copy of a project folder is no project.
    def self.resolve(config, path)
      real = Paths.real_or_nil(File.expand_path(path)) or return [:outside]
      config.projects.each do |p|
        next unless WorkspaceList.folder?(p["path"], p["kind"])

        root = Paths.real_or_nil(p["path"]) or next
        next unless real == root || real.start_with?("#{root.chomp('/')}/")

        child = real.delete_prefix("#{root.chomp('/')}/").split("/").first if real != root
        session = child && File.join(root, child)
        return [:session, p, session] if session && FolderMarkers.real_dir?(session) && FolderMarkers.session?(session)

        return [:inside, p]
      end
      [:outside]
    end

    # The workspace a path (default: the cwd) is in, or nil outside every registered project.
    # A folder project answers first (see resolve); otherwise Git.toplevel is the question
    # for "which git root", registered or not. Both sides are
    # realpath-normalized so a match holds across macOS symlinked roots (/tmp, symlinked
    # HOME); `primary` is re-derived from realpath too, not trusted from the raw string
    # compare in build_worktrees. A path that no longer resolves matches no workspace.
    def self.workspace_at(config, path = nil)
      full = path ? File.expand_path(path) : Dir.pwd
      kind, project, session = resolve(config, full)
      return nil if kind == :inside
      return folder_workspace(config, project["name"], session) if kind == :session

      top = Git.toplevel(full)
      real = top && Paths.real_or_nil(top)
      return nil unless real

      new(config, with_dirty: false).projects.each do |project|
        project.worktrees.each do |w|
          wp = Paths.real_or_nil(w.path)
          next unless wp == real

          w.primary = wp == Paths.real_or_nil(project.path)
          return w
        end
      end
      nil
    end

    def self.folder_workspace(config, project_name, session)
      project = new(config, with_dirty: false).projects.find { |p| p.name == project_name } or return nil
      project.worktrees.find { |w| Paths.real_or_nil(w.path) == session }
    end

    def initialize(config = Config.new, with_dirty: true)
      @config = config
      @prs = {}                # project name => { branch => pr }; keyed per project
                               # so two repos sharing a branch name don't collide (#66)
      @with_dirty = with_dirty # the sidebar skips the per-worktree git status
    end

    def projects
      @projects ||= ProjectOrder.sort(@config.projects).filter_map do |row|
        next unless Dir.exist?(row["path"])

        Project.new(
          name: row["name"], path: row["path"], base_ref: row["base_ref"], kind: row["kind"],
          worktrees: build_worktrees(row)
        )
      end
    end

    # PR for a branch within a project (cached map, accumulated as projects build).
    # Keyed by (project, branch), not bare branch: two registered projects can both
    # have a `feature/foo`, and a flat branch-keyed map let the second to load shadow
    # the first — rendering the wrong repo's badge on a branch row (issue #66). `dig`
    # is nil-safe for an unknown project.
    def pr_for(project, branch)
      projects # ensure the map is populated
      @prs.dig(project, branch)
    end

    private

    def build_worktrees(project)
      return folder_sessions(project) if WorkspaceList.folder?(project["path"], project["kind"])

      prs = Pr.for_project(project["name"])
      @prs[project["name"]] = prs # this project's branch->PR map, under its own key

      listed = WorkspaceList.trees(project["path"])
      trees = listed.reject { |w| w[:bare] }.map do |w|
        branch = w[:branch] || Git.current_branch(w[:path])
        Worktree.new(
          project: project["name"],
          path: w[:path],
          branch: branch,
          dirty: @with_dirty ? Git.dirty?(w[:path]) : false,
          pr: prs[branch],
          base: project["base_ref"],
          primary: w[:path] == project["path"]
        )
      end
      # git lists the main checkout first, so it stays first by position: `primary` is a
      # string compare that a trailing slash or a symlinked root defeats.
      main = listed.first
      head, rest = trees.partition { |t| main && !main[:bare] && t.path == main[:path] }
      head.each { |t| t.primary = true }
      head + ranked(rest)
    end

    # A folder project's sessions: no branch, no PR, never dirty or primary (its own folder
    # isn't a session), and never a git question even when an agent made its folder a repo.
    # Born in marker order: the epoch is milliseconds, ties broken by the creation id.
    def folder_sessions(project)
      listed = WorkspaceList.trees(project["path"], kind: "folder")
      trees = listed.map do |s|
        Worktree.new(project: project["name"], path: s[:path], branch: nil, dirty: false, pr: nil,
                     base: nil, primary: false)
      end
      ranked(trees, born: listed.to_h { |s| [s[:path], [s[:epoch] && (s[:epoch] / 1000.0), s[:id]]] })
    end

    # Oldest first, so a new workspace lands at the bottom (Order); an unknown time sinks
    # below it, out of the way. Ties by realpath so every sidebar agrees. real_or_self, never
    # real_or_nil: a pruned worktree has no realpath, and nil can't compare with a String.
    def ranked(trees, born: nil)
      ranks = order_ranks
      keyed = trees.map do |t|
        real = Paths.real_or_self(t.path)
        epoch, id = born[t.path] if born
        t.rank = ranks[real] || (born ? epoch : Git.created_at(t.path))
        [t, real, id.to_s]
      end
      keyed.sort_by { |t, real, id| [t.rank ? 0 : 1, t.rank || 0.0, id, real] }.map(&:first)
    rescue StandardError
      trees
    end

    # One scan per Model, not one per project.
    def order_ranks
      @order_ranks ||= Order.ranks
    end
  end
end
