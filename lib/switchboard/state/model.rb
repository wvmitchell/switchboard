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

  Project = Struct.new(:name, :path, :base_ref, :worktrees, keyword_init: true)

  # Assembles the project -> worktree tree from switchboard's own config (git
  # for truth, gh for PR badges). No emdash/Conductor database at runtime.
  class Model
    # The folder an agent's hooks belong to for a path: today its git root, registered or
    # not (hooks can be wired into any repo). `config` is for project kinds that need it.
    def self.hook_root(path, config: nil)
      Git.toplevel(File.expand_path(path))
    end

    # The workspace a path (default: the cwd) is in, or nil outside every registered project.
    # Git.toplevel is the question for "which git root", registered or not. Both sides are
    # realpath-normalized so a match holds across macOS symlinked roots (/tmp, symlinked
    # HOME); `primary` is re-derived from realpath too, not trusted from the raw string
    # compare in build_worktrees. A path that no longer resolves matches no workspace.
    def self.workspace_at(config, path = nil)
      top = Git.toplevel(path ? File.expand_path(path) : Dir.pwd)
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
          name: row["name"], path: row["path"], base_ref: row["base_ref"],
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
      # A folder project (no git): this release only leaves it alone. Asking git would list
      # the worktrees of whatever repo the folder sits in.
      return [] if FolderMarkers.project?(project["path"])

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

    # Oldest first, so a new workspace lands at the bottom (Order); an unknown time sinks
    # below it, out of the way. Ties by realpath so every sidebar agrees. real_or_self, never
    # real_or_nil: a pruned worktree has no realpath, and nil can't compare with a String.
    def ranked(trees)
      ranks = order_ranks
      keyed = trees.map do |t|
        real = Paths.real_or_self(t.path)
        t.rank = ranks[real] || Git.created_at(t.path)
        [t, real]
      end
      keyed.sort_by { |t, real| [t.rank ? 0 : 1, t.rank || 0.0, real] }.map(&:first)
    rescue StandardError
      trees
    end

    # One scan per Model, not one per project.
    def order_ranks
      @order_ranks ||= Order.ranks
    end
  end
end
