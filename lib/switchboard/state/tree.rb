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
        project.worktrees.reject(&:primary).each do |wt|
          branches = project.git? ? lineage(wt, branch_cache, branch_limit: branch_limit) : [] # a folder session has none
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

    def lineage(worktree, branch_cache = nil, branch_limit: Config::BRANCH_HISTORY_DEFAULT)
      Git.branch_history(worktree.path, limit: branch_limit, cache: branch_cache) | [worktree.branch].compact
    end
  end
end
