# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Tree.nodes turns the Model's project->worktree tree into the flat, ordered
  # Node list the sidebar draws. Pure given a model, so we feed it a hand-built
  # double and stub Git.branch_history — no real repos. The double's project path doesn't
  # exist, so git can't list its branches and no name counts as deleted unless a test stubs
  # Git.local_branches. Invariants under test: row order, primary always filtered out, and a
  # multi-branch workspace expanding into inline branch rows.
  class TreeTest < Minitest::Test
    # Minimal stand-in for Model: Tree only calls #projects and #pr_for.
    class FakeModel
      def initialize(projects, prs = {})
        @projects = projects
        @prs = prs
      end
      attr_reader :projects

      # Matches Model#pr_for(project, branch) (#66). These fixtures are single-project,
      # so the branch-keyed double ignores the project arg.
      def pr_for(_project, branch)
        @prs[branch]
      end
    end

    def wt(path:, branch:, primary: false, dirty: false, pr: nil, base: nil)
      Worktree.new(project: "app", path: path, branch: branch, dirty: dirty, pr: pr,
                   base: base, primary: primary)
    end

    def project(worktrees)
      Project.new(name: "app", path: "/repos/app", base_ref: "origin/main", worktrees: worktrees)
    end

    def no_history(&blk)
      stub_method(Git, :branch_history, ->(_path, limit:, cache: nil) { [] }, &blk)
    end

    def test_nodes_list_project_then_workspaces_and_skip_primary
      model = FakeModel.new([project([
        wt(path: "/repos/app", branch: "main", primary: true), # trunk checkout
        wt(path: "/wt/a", branch: "a"),
        wt(path: "/wt/b", branch: "b")
      ])])
      no_history do
        nodes = Tree.nodes(model)
        assert_equal %w[proj ws ws], nodes.map(&:kind)
        assert_equal "app", nodes[0].project
        assert_equal %w[a b], nodes[1..].map(&:name) # display_name = dir leaf
        ws_paths = nodes.select { |n| n.kind == "ws" }.map(&:path)
        refute_includes ws_paths, "/repos/app", "primary must be filtered out of workspaces"
      end
    end

    def test_single_branch_workspace_does_not_expand
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "solo")])])
      no_history do
        assert_equal %w[proj ws], Tree.nodes(model).map(&:kind)
      end
    end

    def test_multi_branch_workspace_expands_into_branch_rows
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "feature")])])
      stub_method(Git, :branch_history, ->(_path, limit:, cache: nil) { %w[feature main] }) do
        nodes = Tree.nodes(model)
        assert_equal %w[proj ws br br], nodes.map(&:kind)
        br = nodes.select { |n| n.kind == "br" }
        assert_equal %w[feature main], br.map(&:branch)
        assert br[0].active, "current branch is marked active"
        refute br[1].active
        assert br[1].last, "last branch is flagged for the tree glyph"
        refute br[0].last
      end
    end

    def test_branch_rows_carry_pr_from_model
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "feature")])],
                            "main" => { "identifier" => "#5" })
      stub_method(Git, :branch_history, ->(_path, limit:, cache: nil) { %w[feature main] }) do
        main = Tree.nodes(model).find { |n| n.kind == "br" && n.branch == "main" }
        assert_equal({ "identifier" => "#5" }, main.pr)
      end
    end

    # Both the workspace row and its inline branch rows carry the worktree's base
    # ref, so refresh_diffs can compute base...<branch> per row (issue #79).
    def test_ws_and_branch_rows_carry_the_base_ref
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "feature", base: "origin/main")])])
      stub_method(Git, :branch_history, ->(_path, limit:, cache: nil) { %w[feature main] }) do
        nodes = Tree.nodes(model)
        assert_equal "origin/main", nodes.find { |n| n.kind == "ws" }.base
        brs = nodes.select { |n| n.kind == "br" }
        assert(brs.all? { |b| b.base == "origin/main" }, "branch rows inherit the worktree base")
      end
    end

    # An expanded workspace must not show the current branch's PR twice — the branch
    # row owns it, so the workspace row drops it. (Single-branch case keeps it; see below.)
    def test_expanded_workspace_drops_pr_from_ws_row
      pr = { "identifier" => "#7" }
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "feature", pr: pr)])],
                            "feature" => pr)
      stub_method(Git, :branch_history, ->(_path, limit:, cache: nil) { %w[feature main] }) do
        nodes = Tree.nodes(model)
        ws = nodes.find { |n| n.kind == "ws" }
        feature_br = nodes.find { |n| n.kind == "br" && n.branch == "feature" }
        assert_nil ws.pr, "expanded workspace row drops the PR (the branch row owns it)"
        assert_equal pr, feature_br.pr, "the current branch's row still carries its PR"
      end
    end

    def test_single_branch_workspace_keeps_pr_on_ws_row
      pr = { "identifier" => "#9" }
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "solo", pr: pr)])])
      no_history do
        ws = Tree.nodes(model).find { |n| n.kind == "ws" }
        assert_equal pr, ws.pr, "a single-branch workspace shows the PR on its row — the only place for it"
      end
    end

    # The ws node carries `expanded` so the sidebar can suppress its diff count on
    # an expanded workspace (#90) — same condition that drops the PR badge above.
    def test_ws_node_carries_the_expanded_flag
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "feature")])])
      stub_method(Git, :branch_history, ->(_path, limit:, cache: nil) { %w[feature main] }) do
        ws = Tree.nodes(model).find { |n| n.kind == "ws" }
        assert ws.expanded, "a multi-branch workspace row is flagged expanded"
      end
    end

    def test_single_branch_ws_node_is_not_expanded
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "solo")])])
      no_history do
        ws = Tree.nodes(model).find { |n| n.kind == "ws" }
        refute ws.expanded, "a single-branch workspace row is not expanded"
      end
    end

    def test_lineage_defaults_to_the_config_default_and_appends_current
      seen_limit = nil
      stub_method(Git, :branch_history, ->(_path, limit:, cache: nil) { seen_limit = limit; %w[x y] }) do
        line = Tree.lineage(wt(path: "/wt/a", branch: "z"))
        assert_equal Config::BRANCH_HISTORY_DEFAULT, seen_limit
        assert_equal %w[x y z], line # current appended via dedup union
      end
    end

    # Value: protects=the documented soft cap, a full history without the current branch
    # shows cap + 1 rows; fails_when=lineage caps after appending, hiding the checked-out
    # branch; why_new=the test above uses a short history; seam=stub of Git.branch_history;
    # no_claim=real reflog parsing (git_test)
    def test_nodes_pass_the_limit_down_and_the_current_branch_can_add_one_row
      history = ->(_path, limit:, cache: nil) { %w[a b c d].first(limit) }
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "z")])])
      stub_method(Git, :branch_history, history) do
        rows = Tree.nodes(model, branch_limit: 2).select { |n| n.kind == "br" }
        assert_equal %w[a b z], rows.map(&:branch)
      end
    end

    # Value: protects=the documented meaning of the smallest cap, a plain workspace row that keeps
    # its PR badge; fails_when=the expansion check or badge placement changes for one branch;
    # why_new=the other tests use caps of 2 or more; seam=stub of Git.branch_history;
    # no_claim=a renamed branch, which still adds its one row
    def test_a_cap_of_one_shows_no_branch_rows_and_keeps_the_badge_on_the_workspace
      history = ->(_path, limit:, cache: nil) { %w[z y x].first(limit) }
      badge = { "identifier" => "#1" }
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "z", pr: badge)])])
      stub_method(Git, :branch_history, history) do
        nodes = Tree.nodes(model, branch_limit: 1)
        assert_equal %w[proj ws], nodes.map(&:kind)
        assert_equal badge, nodes.last.pr
      end
    end

    # Value: protects=the row rule for a name whose branch is gone: a PR keeps it, no known PR
    # drops it, and dropped names leave their slots to older live branches; fails_when=every
    # reflog name gets a row, or every deleted one loses it; why_new=no test above has a
    # deleted branch; seam=stubs of branch_history and local_branches; no_claim=the caches
    # (sidebar_rows_test)
    def test_a_deleted_branch_gets_a_row_only_for_its_pr
      badge = { "identifier" => "#1", "status" => "MERGED" }
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "z")])], { "merged" => badge, "asked" => nil })
      stub_history(%w[z merged asked unheard live older]) do
        stub_method(Git, :local_branches, ->(*, **) { %w[z live older] }) do
          rows = Tree.nodes(model, branch_limit: 3).select { |n| n.kind == "br" }
          assert_equal %w[z merged live], rows.map(&:branch)
          assert_equal badge, rows[1].pr
        end
      end
    end

    # Value: protects=a failed git read never empties the tree; fails_when=nil reads as "no
    # branches"; why_new=the rule's fail-safe; seam=as above
    def test_no_row_is_dropped_when_git_cannot_list_the_branches
      model = FakeModel.new([project([wt(path: "/wt/a", branch: "z")])])
      stub_history(%w[z y x]) do
        stub_method(Git, :local_branches, ->(*, strict: false) { strict ? nil : [] }) do
          assert_equal %w[z y x], Tree.nodes(model).select { |n| n.kind == "br" }.map(&:branch)
        end
      end
    end

    # Value: protects=the reload's cost: one branch listing per project at most, none when
    # every name is checked out or has a PR; fails_when=git is asked per worktree, per branch
    # or always; why_new=no test counts it; seam=as above
    def test_git_lists_a_projects_branches_at_most_once_and_only_when_needed
      trees = [wt(path: "/wt/a", branch: "a"), wt(path: "/wt/b", branch: "b")]
      calls = 0
      stub_method(Git, :local_branches, ->(*, **) { calls += 1; %w[a b] }) do
        stub_history(%w[a b pr]) { Tree.nodes(FakeModel.new([project(trees)], { "pr" => { "identifier" => "#1" } })) }
        assert_equal 0, calls
        stub_history(%w[a x y b]) { Tree.nodes(FakeModel.new([project(trees)])) }
        assert_equal 1, calls
      end
    end

    private

    # Git.branch_history's contract over a canned reflog: the block filters, then the limit caps.
    def stub_history(names, &blk)
      history = lambda do |_path, limit:, cache: nil, &keep|
        (keep ? names.select(&keep) : names).first(limit)
      end
      stub_method(Git, :branch_history, history, &blk)
    end
  end
end
