# frozen_string_literal: true

module Switchboard
  # Builds the flat project -> worktree -> branch list the sidebar renders as a
  # tree. A worktree with more than one branch in its history expands into
  # inline child rows you cycle with the normal arrow keys.
  module Tree
    module_function

    # Structured tree node — what the rendered sidebar draws. `folded` is never set
    # by Tree.nodes (stays nil): the sidebar sets it on a folded-workspace clone when
    # the global `z` branch-fold is on (issue #107), to the count of branch rows tucked
    # away — render reads it for the dim `▸N` cue — and on a collapsed project header's
    # clone, to the count of workspace rows its fold hides (the dim `(N)`).
    # `creation` is set only on a SYNTHETIC ws row: a dispatched workspace whose worktree
    # git doesn't list yet (or never will — a pre-worktree ✘), drawn from its Creation record.
    Node = Struct.new(:kind, :project, :path, :branch, :name, :pr, :dirty, :base, :active, :last,
                      :expanded, :folded, :creation, keyword_init: true)

    # Flat, ordered list of Nodes: project header, its workspaces, and a
    # workspace's branches (when it has more than one).
    def nodes(model, branch_cache: nil, branch_limit: Config::BRANCH_HISTORY_DEFAULT)
      model.projects.flat_map do |project|
        list = [Node.new(kind: "proj", project: project.name, path: project.path)]
        shown = row_rule(model, project)
        project.worktrees.reject(&:primary).each do |wt|
          branches = project.git? ? lineage(wt, branch_cache, branch_limit: branch_limit, &shown) : [] # a folder session has none
          expanded = branches.size > 1
          # When a workspace expands into per-branch rows, the PR badge belongs on the
          # branch row that owns it. The current branch's PR is wt.pr, so showing it on
          # the workspace row too would render the same #number twice. A single-branch
          # workspace keeps the badge on its row — the only place it can show. The diff
          # count rides the same logic (#90): the sidebar suppresses it on an expanded
          # ws row (the active branch row carries the identical base...HEAD count).
          list << Node.new(kind: "ws", project: project.name, path: wt.path, branch: wt.branch,
                           name: wt.display_name, pr: expanded ? nil : wt.pr, dirty: wt.dirty,
                           base: wt.base, expanded: expanded)
          next unless expanded

          branches.each_with_index do |branch, i|
            list << Node.new(kind: "br", project: project.name, path: wt.path, branch: branch,
                             pr: model.pr_for(project.name, branch), base: wt.base,
                             active: branch == wt.branch, last: i == branches.size - 1)
          end
        end
        list
      end
    end

    # The block says which history names get a row (none given: all of them). HEAD (a bare
    # `checkout --detach`) never reaches it: that's a row only while this worktree is detached,
    # and the block answers for the whole project.
    def lineage(worktree, branch_cache = nil, branch_limit: Config::BRANCH_HISTORY_DEFAULT, &shown)
      history = Git.branch_history(worktree.path, limit: branch_limit, cache: branch_cache) do |name|
        name == "HEAD" ? worktree.branch == name : shown.nil? || shown.call(name)
      end
      history | [worktree.branch].compact
    end

    # Whether a name in a project's histories gets a row (Pr.row?). Runs on every reload, so
    # git lists the project's branches at most once, and only for a name that isn't checked
    # out somewhere and has no PR.
    def row_rule(model, project)
      checked_out = project.worktrees.map(&:branch)
      listed = false
      local = nil
      lambda do |branch|
        pr = model.pr_for(project.name, branch)
        next true if pr || checked_out.include?(branch)

        unless listed
          local = Git.local_branches(project.path, strict: true)&.to_set
          listed = true
        end
        Pr.row?(branch, pr, local)
      end
    end
  end
end
