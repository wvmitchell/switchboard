# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/sidebar_case"

module Switchboard
  # Sidebar::Rows — the view-model half (#57): the z branch-fold row transform
  # (#107) and its cursor re-anchor, the #88/#90 diff-visibility gates, and the
  # refresh_diffs mtime-gated cache (#79). What a row SHOWS is pinned here;
  # what it looks like is sidebar_render_test.rb.
  class SidebarRowsTest < SidebarCase
    # --- z: global branch fold (issue #107) ----------------------------------
    #
    # A multi-branch workspace + a single-branch sibling, mirroring Tree.nodes:
    # the expanded ws carries NO pr (the active branch row owns the badge, #90),
    # the active branch row carries it, and folding restores it to the ws row.

    def folded_ws_of(sb, path = "/wt/m") = rows_of(sb).find { |n| n.kind == "ws" && n.path == path }

    # Project-header names in the rebuilt tree, in order.
    def project_names(sb) = sb.instance_variable_get(:@nodes).select { |n| n.kind == "proj" }.map(&:project)

    # Force a strictly-newer mtime so an mtime-gated re-read fires regardless of
    # filesystem timestamp granularity (two writes can share a coarse mtime).
    def bump_mtime(file, by: 2)
      t = File.mtime(file) + by
      File.utime(t, t, file)
    end

    def test_z_folds_every_branch_row_and_writes_through_to_the_store
      sb = sidebar(nodes: multi_branch_tree)
      assert_equal %w[proj ws br br ws], rows_of(sb).map(&:kind), "expanded: the branch rows are present"
      sb.send(:toggle_branch_fold)
      assert_equal %w[proj ws ws], rows_of(sb).map(&:kind), "folded: every branch row hidden, the ws rows remain"
      assert BranchFold.folded?, "the fold persists to the shared store"
      sb.send(:toggle_branch_fold)
      assert_equal %w[proj ws br br ws], rows_of(sb).map(&:kind), "unfolding brings the branch rows back"
      refute BranchFold.folded?, "unfold clears the shared store"
    end

    def test_a_folded_multi_branch_ws_shows_its_own_badge_again
      sb = sidebar(nodes: multi_branch_tree)
      sb.send(:toggle_branch_fold)
      folded = folded_ws_of(sb)
      refute folded.expanded, "the folded ws renders as not-expanded, so its own diff/PR badge shows"
      assert_equal "#1234", folded.pr["identifier"], "it stands in for its active branch's PR"
      assert sb.send(:diff_visible?, folded), "and #90's expanded-row suppression no longer hides its diff"
    end

    def test_a_folded_ws_shows_the_hidden_branch_count_cue
      sb = sidebar(nodes: multi_branch_tree)
      sb.send(:toggle_branch_fold)
      folded = folded_ws_of(sb)
      assert_equal 2, folded.folded, "two branch rows are tucked away"
      assert_includes strip_ansi(sb.send(:plain, folded)), "▸2", "the plain cue shows the hidden-branch count"
      colored = sb.send(:colored, folded, sb.send(:plain, folded))
      assert_includes colored, "\e[2m ▸2\e[0m", "the colored cue is dimmed"
    end

    # --- folded project: the (N) workspace count -----------------------------

    def folded_header(sb, project = "app") = rows_of(sb).find { |n| n.kind == "proj" && n.project == project }

    def test_a_folded_project_counts_its_workspaces_not_their_branch_rows
      sb = sidebar(nodes: multi_branch_tree, collapsed: ["app"])
      assert_equal %w[proj], rows_of(sb).map(&:kind), "the fold hides every child row"
      assert_equal 2, folded_header(sb).folded, "two workspaces; their two branch rows don't count"
    end

    def test_a_folded_count_covers_only_its_own_project
      sb = sidebar(nodes: [proj("app"), ws("a"), ws("b"), proj("other"), ws("x", project: "other")], collapsed: ["app"])
      assert_equal 2, folded_header(sb).folded
      assert_nil folded_header(sb, "other").folded, "an expanded header is the plain node, no count"
    end

    def test_a_workspace_being_deleted_leaves_the_folded_count
      b = ws("b")
      sb = sidebar(nodes: [proj("app"), ws("a"), b], collapsed: ["app"])
      sb.instance_variable_set(:@pending_delete, Set[b.path])
      sb.send(:recompute_rows)
      assert_equal 1, folded_header(sb).folded, "unfolding wouldn't show it, so it doesn't count"
    end

    def test_a_folded_project_with_no_workspaces_counts_zero
      sb = sidebar(nodes: [proj("app")], collapsed: ["app"])
      assert_equal 0, folded_header(sb).folded
    end

    def test_a_folded_project_keeps_its_count_during_a_search_that_matches_inside_it
      sb = sidebar(nodes: [proj("app"), ws("alpha")], collapsed: ["app"])
      sb.send(:handle, "/alp")
      assert_equal 1, folded_header(sb).folded, "a search unfolds nothing"
    end

    def test_a_single_branch_ws_is_unchanged_by_the_fold
      sb = sidebar(nodes: multi_branch_tree)
      sb.send(:toggle_branch_fold)
      solo = folded_ws_of(sb, "/wt/s")
      assert_nil solo.folded, "a single-branch ws gets no fold clone / no cue"
      assert_equal "", sb.send(:fold_cue, solo)
    end

    def test_folding_from_a_branch_row_lands_the_cursor_on_its_workspace
      sb = sidebar(nodes: multi_branch_tree, cursor: 2) # on the active branch row (path /wt/m)
      sb.send(:toggle_branch_fold)
      landed = current_node(sb)
      assert_equal "ws", landed.kind
      assert_equal "/wt/m", landed.path, "z from a branch row re-anchors onto its workspace, not an unrelated row"
    end

    def test_z_folds_all_workspaces_at_once_regardless_of_cursor
      m1 = expanded_ws("one", path: "/wt/1", branch: "a")
      a1 = br("a", active: true); a1[:path] = "/wt/1"; a1[:pr] = open_pr("#1")
      b1 = br("b", last: true);   b1[:path] = "/wt/1"
      m2 = expanded_ws("two", path: "/wt/2", branch: "c")
      c2 = br("c", active: true); c2[:path] = "/wt/2"; c2[:pr] = open_pr("#2")
      d2 = br("d", last: true);   d2[:path] = "/wt/2"
      sb = sidebar(nodes: [proj("app"), m1, a1, b1, m2, c2, d2], cursor: 0) # cursor on the project header
      assert_equal 4, rows_of(sb).count { |n| n.kind == "br" }
      sb.send(:toggle_branch_fold)
      assert_equal 0, rows_of(sb).count { |n| n.kind == "br" }, "one z folds every workspace's branches, wherever the cursor is"
      assert_equal [2, 2], rows_of(sb).select { |n| n.kind == "ws" }.map(&:folded), "both workspaces show their hidden-branch counts"
    end

    def test_dispatch_routes_z_to_the_branch_fold_toggle
      sb = sidebar(nodes: multi_branch_tree)
      sb.send(:dispatch, "z")
      assert sb.instance_variable_get(:@fold_branches), "z flips the in-memory fold flag"
      assert BranchFold.folded?, "and writes through to the shared store"
    end

    def test_rebuild_hydrates_the_branch_fold_flag_from_the_shared_store
      repo = temp_git_repo("app")
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => repo }]))
      BranchFold.fold # as if another window's sidebar pressed z

      sb = sidebar(nodes: [])
      sb.instance_variable_set(:@config, Config.new)
      sb.send(:rebuild)
      assert sb.instance_variable_get(:@fold_branches),
             "rebuild picks up the branch-fold flag another sidebar wrote"
    end

    # The cross-session gap: @config is cached per sidebar process, so a project
    # added in ANOTHER session used to stay invisible here until this pane's
    # process was respawned. rebuild now re-reads config (mtime-gated) so it shows
    # on the next reload/warm/switch-in.
    def test_rebuild_picks_up_a_project_registered_in_another_session
      app = temp_git_repo("app")
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => app }]))
      sb = sidebar(nodes: [])
      sb.instance_variable_set(:@config, Config.new)
      sb.instance_variable_set(:@config_mtime, sb.send(:config_mtime))
      sb.send(:rebuild)
      assert_equal ["app"], project_names(sb)

      api = temp_git_repo("api")                # another session runs `a` / `switchboard add`
      File.write(Config.path, YAML.dump("projects" => [
                   { "name" => "app", "path" => app }, { "name" => "api", "path" => api }
                 ]))
      bump_mtime(Config.path)                   # guarantee a strictly newer mtime for the gate

      sb.send(:rebuild)
      assert_equal %w[api app], project_names(sb).sort,
                   "rebuild re-reads config, so the project added elsewhere appears without a respawn"
    end

    # The mtime gate is what keeps the frequent C-l reload cheap: an unchanged
    # config file is never re-parsed, only re-read once it actually changes.
    def test_refresh_config_only_re_reads_when_the_file_changed
      File.write(Config.path, YAML.dump("projects" => []))
      sb = sidebar(nodes: [])
      cfg = Config.new
      sb.instance_variable_set(:@config, cfg)
      sb.instance_variable_set(:@config_mtime, sb.send(:config_mtime))

      sb.send(:refresh_config)
      assert_same cfg, sb.instance_variable_get(:@config),
                  "an unchanged config file is not re-parsed (the mtime gate keeps C-l cheap)"

      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/x" }]))
      bump_mtime(Config.path)
      sb.send(:refresh_config)
      refute_same cfg, sb.instance_variable_get(:@config), "a changed config file IS re-read"
      assert sb.instance_variable_get(:@config).project("app"), "with the new project now in @config"
    end

    # The #118 alignment invariant must hold for a folded ws even at the minimum
    # pane width: a 2-digit diff + 4-digit PR gives left_cols=5, where the " ▸N"
    # cue would otherwise push colored past `text` and staircase the columns. The
    # cue is dropped when there's no room; the row must never overrun the pane.
    def test_a_folded_ws_never_overruns_at_the_minimum_pane_width
      sb = sidebar(nodes: multi_branch_tree, focused: false)
      sb.send(:toggle_branch_fold)
      folded = folded_ws_of(sb)
      sb.instance_variable_set(:@diffs, { [folded.path, folded.branch, "br"] => [nil, false, 22, 33] })
      aw, dw, pw = sb.send(:column_widths, rows_of(sb))
      line = sb.send(:line, folded, false, Width::MIN, adds_w: aw, dels_w: dw, pr_w: pw)
      assert_operator strip_ansi(line).length, :<=, Width::MIN,
                      "a folded ws row never overruns the pane (the cue yields before the badge columns)"
    end

    # A folded ws stands in for its active branch, so its diff reads the "br" cache
    # entry (which takes the #90 merged-bypass), NOT the nil-pr "ws" entry that can
    # go stale after a merge. Distinct values prove which key it reads.
    def test_a_folded_ws_reads_its_active_branch_diff_entry
      sb = sidebar(nodes: multi_branch_tree)
      sb.send(:toggle_branch_fold)
      folded = folded_ws_of(sb)
      sb.instance_variable_set(:@diffs, {
        [folded.path, folded.branch, "ws"] => [nil, false, 99, 99], # the stale nil-pr ws entry
        [folded.path, folded.branch, "br"] => [nil, true, 0, 0]     # the merged-healed active-branch entry
      })
      assert_equal [0, 0], sb.send(:diff_for, folded),
                   "a folded ws reads its active branch's healed br diff, not the stale ws entry"
    end

    def test_enter_on_a_workspace_switches_to_it_threading_the_session_command
      # Pin that switch() threads the project's resolved session_command into
      # Tmux.go(start:), not just the worktree.
      File.write(Config.path, YAML.dump("session_command" => "claude",
                                        "projects" => [{ "name" => "app", "path" => "/x" }]))
      sb = sidebar(nodes: [proj("app"), ws("a", path: "/wt/a")], cursor: 1)
      sb.instance_variable_set(:@config, Config.new)
      target = nil
      started = :unset
      stub_method(Tmux, :go, ->(worktree, start:) { target = worktree; started = start }) do
        sb.send(:enter)
      end
      assert_equal "/wt/a", target.path
      assert_equal "claude", started
    end

    def test_dispatch_routes_movement_and_jump_keys
      sb = sidebar(nodes: [proj("app"), ws("a"), ws("b")])
      sb.send(:dispatch, "\e[B") # ↓
      assert_equal 1, cursor_of(sb)
      sb.send(:dispatch, "\x0E") # ^N
      assert_equal 2, cursor_of(sb)
      sb.send(:dispatch, "\e[A") # ↑
      assert_equal 1, cursor_of(sb)
      sb.send(:dispatch, "\x10") # ^P
      assert_equal 0, cursor_of(sb)
      sb.send(:dispatch, "G")
      assert_equal 2, cursor_of(sb)
      sb.send(:dispatch, "g")
      assert_equal 0, cursor_of(sb)
    end

    # --- diff_visible? + toggle/expanded suppression (issues #88, #90) --------

    def diff_off_config
      File.write(Config.path, YAML.dump("diff_counts" => false, "projects" => []))
      Config.new
    end

    def test_diff_visible_truth_table
      sb = sidebar # default config: diff_counts on
      refute sb.send(:diff_visible?, proj("app")),    "projects never show a diff"
      assert sb.send(:diff_visible?, ws("solo")),     "a single-branch ws shows its diff"
      assert sb.send(:diff_visible?, br("feature")),  "branch rows show their diff"
      refute sb.send(:diff_visible?, expanded_ws),    "an expanded ws drops it (the branch row owns it, #90)"
    end

    def test_diff_visible_is_false_for_every_row_when_diff_counts_off
      sb = sidebar
      sb.instance_variable_set(:@config, diff_off_config)
      refute sb.send(:diff_visible?, ws("solo")),    "diff_counts:false hides ws counts (#88)"
      refute sb.send(:diff_visible?, br("feature")), "diff_counts:false hides branch counts (#88)"
    end

    def test_refresh_diffs_is_a_noop_when_diff_counts_off
      node = diff_ws
      sb = sidebar(nodes: [node])
      gd = head_log_gitdir
      sb.instance_variable_set(:@branch_cache, { node.path => [gd, nil, nil, []] })
      sb.instance_variable_set(:@config, diff_off_config)
      sb.instance_variable_set(:@diffs, { [node.path, node.branch, node.kind] => [nil, false, 1, 1] })
      calls = 0
      stub_method(Git, :diff_counts, ->(*) { calls += 1; [2, 1] }) do
        sb.send(:refresh_diffs)
      end
      assert_equal 0, calls, "diff_counts:false must skip the git diff shell-out entirely"
      assert_empty sb.instance_variable_get(:@diffs), "and clear any counts already cached (live flip)"
    end

    def test_line_hides_the_diff_count_on_an_expanded_workspace_row
      ws_node = expanded_ws
      br_node = br("feature", active: true)
      br_node[:path] = ws_node.path
      sb = sidebar(nodes: [proj("app"), ws_node, br_node], focused: false)
      sb.instance_variable_set(:@diffs, {
        [ws_node.path, ws_node.branch, "ws"] => [nil, false, 22, 333],
        [br_node.path, br_node.branch, "br"] => [nil, false, 22, 333]
      })
      refute_includes sb.send(:line, ws_node, false, 40), "+22", "the expanded ws name row drops the count"
      assert_includes  sb.send(:line, br_node, false, 40), "+22", "the active branch row still shows it"
    end

    def test_line_hides_the_diff_count_when_diff_counts_off
      node = ws("feature")
      sb = sidebar(nodes: [proj("app"), node], focused: false)
      sb.instance_variable_set(:@config, diff_off_config)
      sb.instance_variable_set(:@diffs, { [node.path, node.branch, node.kind] => [nil, false, 22, 333] })
      refute_includes sb.send(:line, node, false, 40), "+22", "diff_counts:false hides the count at render"
    end

    # --- refresh_diffs: the off-paint diff cache (issue #79) ------------------

    # A real <gitdir>/logs/HEAD so refresh_diffs can stat a fresh mtime; returns gitdir.
    def head_log_gitdir(name = "gd")
      gitdir = path(name)
      FileUtils.mkdir_p(File.join(gitdir, "logs"))
      File.write(File.join(gitdir, "logs", "HEAD"), "x\n")
      gitdir
    end

    def diff_ws(path: "/wt/a", branch: "feat", base: "origin/main", pr: nil)
      Tree::Node.new(kind: "ws", project: "app", path: path, branch: branch, base: base, pr: pr)
    end

    def test_refresh_diffs_skips_the_shell_out_when_the_reflog_is_unchanged
      node = diff_ws
      sb = sidebar(nodes: [node])
      gd = head_log_gitdir
      sb.instance_variable_set(:@branch_cache, { node.path => [gd, nil, nil, []] })
      calls = 0
      stub_method(Git, :diff_counts, ->(*) { calls += 1; [2, 1] }) do
        sb.send(:refresh_diffs) # computes
        sb.send(:refresh_diffs) # mtime unchanged -> skips
      end
      assert_equal 1, calls, "an unchanged logs/HEAD mtime must not re-run git diff"
      assert_equal [2, 1], sb.send(:diff_for, node)
    end

    def test_refresh_diffs_recomputes_when_the_reflog_advances
      node = diff_ws
      sb = sidebar(nodes: [node])
      gd = head_log_gitdir
      log = File.join(gd, "logs", "HEAD")
      sb.instance_variable_set(:@branch_cache, { node.path => [gd, nil, nil, []] })
      calls = 0
      stub_method(Git, :diff_counts, ->(*) { calls += 1; [calls, 0] }) do
        File.utime(Time.at(1000), Time.at(1000), log)
        sb.send(:refresh_diffs)
        File.utime(Time.at(2000), Time.at(2000), log) # a commit bumped the reflog
        sb.send(:refresh_diffs)
      end
      assert_equal 2, calls, "a fresh reflog mtime re-runs the diff (the agent-edge case)"
      assert_equal [2, 0], sb.send(:diff_for, node)
    end

    # A cached gitdir whose logs/HEAD is gone reads mtime nil; it must still compute
    # once and then gate (entry presence), never re-run git diff every reload.
    def test_refresh_diffs_with_a_missing_reflog_computes_once_not_every_reload
      node = diff_ws
      sb = sidebar(nodes: [node])
      bare = path("bare-gitdir") # exists, but has no logs/HEAD
      FileUtils.mkdir_p(bare)
      sb.instance_variable_set(:@branch_cache, { node.path => [bare, nil, nil, []] })
      calls = 0
      stub_method(Git, :diff_counts, ->(*) { calls += 1; [3, 0] }) do
        sb.send(:refresh_diffs)
        sb.send(:refresh_diffs)
      end
      assert_equal 1, calls, "nil mtime computes once, then the entry-presence gate holds"
      assert_equal [3, 0], sb.send(:diff_for, node)
    end

    def test_refresh_diffs_clears_a_stale_count_when_it_cannot_recompute
      node = diff_ws
      sb = sidebar(nodes: [node])
      gd = head_log_gitdir
      sb.instance_variable_set(:@branch_cache, { node.path => [gd, nil, nil, []] })
      stub_method(Git, :diff_counts, ->(*) { [9, 9] }) { sb.send(:refresh_diffs) }
      assert_equal [9, 9], sb.send(:diff_for, node)
      sb.instance_variable_set(:@branch_cache, {}) # worktree's cache slot vanished
      sb.send(:refresh_diffs)
      assert_nil sb.send(:diff_for, node), "no ghost count when the row can no longer be diffed"
    end

    # The merge heal recomputes ONCE on the flip to MERGED/CLOSED (origin may have
    # fast-forwarded past the branch), then the gate holds — it must NOT re-run a
    # synchronous git diff every reload, which would reintroduce the per-worktree
    # cost with_dirty:false avoids.
    def test_refresh_diffs_recomputes_a_resting_row_once_on_the_transition
      node = diff_ws(pr: { "identifier" => "#3", "status" => "open" })
      sb = sidebar(nodes: [node])
      gd = head_log_gitdir
      sb.instance_variable_set(:@branch_cache, { node.path => [gd, nil, nil, []] })
      calls = 0
      stub_method(Git, :diff_counts, ->(*) { calls += 1; [0, 0] }) do
        sb.send(:refresh_diffs)                          # open: computes (1)
        sb.send(:refresh_diffs)                          # open, unchanged: skips (1)
        node.pr = { "identifier" => "#3", "status" => "merged" } # PR flips merged
        sb.send(:refresh_diffs)                          # transition: recomputes once (2)
        sb.send(:refresh_diffs)                          # still merged, unchanged: skips (2)
      end
      assert_equal 2, calls, "recompute fires once on the resting flip, then the gate holds"
    end

    def test_refresh_diffs_counts_each_branch_row_by_its_own_ref
      ws_node = diff_ws(path: "/wt/a", branch: "feat")
      br_node = Tree::Node.new(kind: "br", project: "app", path: "/wt/a", branch: "old",
                               base: "origin/main")
      sb = sidebar(nodes: [ws_node, br_node])
      gd = head_log_gitdir
      sb.instance_variable_set(:@branch_cache, { "/wt/a" => [gd, nil, nil, []] })
      stub_method(Git, :diff_counts, ->(_p, _base, ref) { ref == "feat" ? [1, 0] : [2, 0] }) do
        sb.send(:refresh_diffs)
      end
      assert_equal [1, 0], sb.send(:diff_for, ws_node)
      assert_equal [2, 0], sb.send(:diff_for, br_node), "branch rows diff their own ref vs base"
    end

    # An expanded workspace emits a ws row (pr dropped → resting false) AND an active
    # br row for the SAME branch carrying the real (merged) pr. They share [path,
    # branch]; keying on kind too keeps their disagreeing resting flags from
    # ping-ponging one entry into an unbounded per-reload recompute.
    def test_refresh_diffs_does_not_pingpong_when_ws_and_active_br_share_a_branch
      ws_node = Tree::Node.new(kind: "ws", project: "app", path: "/wt/a", branch: "feat",
                               base: "origin/main", pr: nil)
      br_node = Tree::Node.new(kind: "br", project: "app", path: "/wt/a", branch: "feat",
                               base: "origin/main", pr: { "identifier" => "#9", "status" => "merged" })
      sb = sidebar(nodes: [ws_node, br_node])
      gd = head_log_gitdir
      sb.instance_variable_set(:@branch_cache, { "/wt/a" => [gd, nil, nil, []] })
      calls = 0
      stub_method(Git, :diff_counts, ->(*) { calls += 1; [1, 0] }) do
        sb.send(:refresh_diffs) # ws computes (1) + br computes-once-on-merge (2)
        sb.send(:refresh_diffs) # both gated now
        sb.send(:refresh_diffs) # still gated
      end
      assert_equal 2, calls, "kind-keyed entries never ping-pong into a per-reload recompute"
    end

    # Value: protects=a config edit reaches a running sidebar's rows and diff counts in both
    # directions, with no restart; fails_when=rebuild stops passing the configured cap, or
    # refresh_diffs skips a row that newly appeared; why_new=no test changed the cap on a running
    # sidebar; seam=none; no_claim=other windows and off-screen panes (manual check)
    def test_a_config_edit_changes_the_branch_rows_and_new_rows_get_diff_counts
      repo = temp_git_repo("app")
      wt = path("wt-many")
      git(repo, "worktree", "add", "-q", "-b", "b0", wt)
      (1..6).each { |i| git(wt, "checkout", "-q", "-b", "b#{i}") }
      write = lambda do |cap|
        File.write(Config.path, YAML.dump("max_branch_history" => cap, "base" => "main",
                                          "projects" => [{ "name" => "app", "path" => repo }]))
      end
      sb = sidebar(nodes: [])
      branch_rows = -> { rows_of(sb).select { |n| n.kind == "br" } }

      write.call(3)
      sb.send(:rebuild)
      assert_equal %w[b6 b5 b4], branch_rows.call.map(&:branch)
      sb.send(:refresh_diffs)

      write.call(5)
      bump_mtime(Config.path)
      sb.send(:rebuild)
      assert_equal %w[b6 b5 b4 b3 b2], branch_rows.call.map(&:branch), "raising the cap adds the older rows"
      sb.send(:refresh_diffs)
      branch_rows.call.each { |n| assert sb.send(:diff_for, n), "#{n.branch} has a diff count" }

      write.call(2)
      bump_mtime(Config.path, by: 4)
      sb.send(:rebuild)
      assert_equal %w[b6 b5], branch_rows.call.map(&:branch), "lowering the cap drops them again"
    end

    # --- rows of deleted branches ---

    # A running sidebar over one workspace on `work` that has also been on `side`.
    def sidebar_with_a_side_branch
      repo = temp_git_repo("app")
      wt = path("wt")
      git(repo, "worktree", "add", "-q", "-b", "work", wt)
      git(wt, "switch", "-q", "-c", "side")
      git(wt, "switch", "-q", "work")
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => repo }]))
      sb = sidebar(nodes: [])
      sb.send(:rebuild)
      assert_equal %w[work side], branches_shown(sb)
      [sb, wt]
    end

    def branches_shown(sb) = rows_of(sb).select { |n| n.kind == "br" }.map(&:branch)

    def seed_prs(data)
      FileUtils.mkdir_p(Pr.cache_dir)
      File.write(Pr.cache_file("app"), JSON.dump(data))
    end

    # Value: protects=a deleted branch's row goes on the running sidebar's next rebuild, though
    # the delete leaves the reflog (the history memo's key) alone, and the workspace gets its
    # plain row back; fails_when=rows come from the reflog without asking whether the branch
    # exists, or the memo holds the filtered list; why_new=no test deletes a branch under a
    # sidebar; seam=none (real git)
    def test_a_deleted_branch_with_no_pr_loses_its_row_on_the_next_rebuild
      sb, wt = sidebar_with_a_side_branch
      log = File.join(git(wt, "rev-parse", "--absolute-git-dir").strip, "logs", "HEAD")
      before = [File.mtime(log), File.read(log)]
      git(wt, "branch", "-q", "-d", "side")

      sb.send(:rebuild)
      assert_empty branches_shown(sb)
      refute rows_of(sb).find { |n| n.kind == "ws" }.expanded
      assert_equal before, [File.mtime(log), File.read(log)], "the reflog is the user's: read, never edited"
    end

    # Value: protects=a merged PR's row and badge outlive its branch, and a late answer brings
    # the row; fails_when=every deleted branch is dropped; why_new=as above; seam=the PR cache
    # file (no gh)
    def test_a_deleted_branch_with_a_pr_keeps_its_row_and_badge
      sb, wt = sidebar_with_a_side_branch
      git(wt, "branch", "-q", "-D", "side")
      seed_prs("side" => nil)
      sb.send(:rebuild)
      assert_empty branches_shown(sb), "gh said it has no PR"

      seed_prs("side" => { "identifier" => "#9", "status" => "MERGED", "is_draft" => 0 })
      sb.send(:rebuild)
      assert_equal %w[work side], branches_shown(sb)
      assert_equal "#9", rows_of(sb).find { |n| n.branch == "side" }.pr["identifier"]
    end

    # The same, below it two more workspaces, with the cursor on the `side` row.
    def sidebar_on_the_side_row
      sb, wt = sidebar_with_a_side_branch
      %w[b c].each { |n| git(path("app"), "worktree", "add", "-q", "-b", "wt-#{n}", path("wt-#{n}")) }
      sb.send(:rebuild)
      sb.instance_variable_set(:@cursor, rows_of(sb).index { |n| n.kind == "br" && n.branch == "side" })
      sb.define_singleton_method(:reload) { |**| rebuild } # no tmux: the rows are what's under test
      sb.define_singleton_method(:render) {}
      sb.define_singleton_method(:sync_mouse) { |**| }
      [sb, wt]
    end

    def selected(sb) = [current_node(sb).kind, File.basename(current_node(sb).path)]

    # Value: protects=the selection stays on its workspace when a background refresh drops the
    # selected branch row, so the next enter or d can't act on another one; fails_when=
    # keep_cursor keeps the old index once the row is gone, or one of these refreshes reloads
    # without it; why_new=the lower-cap test (sidebar_actions_test) only asks for a valid row;
    # seam=reload stubbed to its rebuild (real git); no_claim=every key that reloads (a prompt
    # you cancel stands for them)
    def test_the_cursor_stays_on_its_workspace_when_its_branch_row_goes
      { "the tick" => ->(sb) { sb.send(:reload_in_place) },
        "a peer's broadcast" => ->(sb) { sb.instance_variable_set(:@visible, true); sb.send(:warm_poke) },
        "reappearing with focus" => lambda { |sb|
          sb.instance_variable_set(:@visible, false)
          stub_method(sb, :cursor_to_current, -> {}) { sb.send(:focus_in) } # home: nothing to snap to
        },
        "a cancelled add" => ->(sb) { stub_method(sb, :prompt_line, ->(*, **) {}) { sb.send(:add_clone) } },
        "a closed add menu" => lambda { |sb|
          stub_method(sb, :read_char, ->(**) { "\e" }) { capture_stdout { sb.send(:add) } }
        } }.each do |refresh, run|
        sb, wt = sidebar_on_the_side_row
        git(wt, "branch", "-q", "-D", "side")
        run.call(sb)
        assert_equal %w[ws wt], selected(sb), refresh
      ensure
        FileUtils.rm_rf([path("app"), path("wt"), path("wt-b"), path("wt-c")])
      end
    end

    # Value: protects=a workspace deleted elsewhere hands the selection to a neighbour in its
    # project, never another project's row; fails_when=keep_cursor keeps the old index once the
    # workspace is gone too; why_new=the test above keeps the workspace; seam=as above
    def test_the_cursor_stays_in_its_project_when_its_workspace_goes
      sb, wt = sidebar_on_the_side_row
      other = temp_git_repo("other")
      git(other, "worktree", "add", "-q", "-b", "far", path("far"))
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => path("app") },
                                                       { "name" => "other", "path" => other }]))
      sb.send(:reload_config)
      sb.send(:rebuild)
      %w[b c].each { |n| git(path("app"), "worktree", "remove", path("wt-#{n}")) }
      git(path("app"), "worktree", "add", "-q", "-b", "above", path("above"))
      sb.send(:keep_cursor) { sb.send(:rebuild) }
      assert_equal %w[br wt], selected(sb)

      git(path("app"), "worktree", "remove", wt)
      sb.send(:reload_in_place)
      assert_equal %w[ws above], selected(sb)
    end

    # Value: protects=one repo registered under two names keeps the selection in the project it
    # was in, whose base and agent n uses; fails_when=a gone row's workspace is matched by folder
    # alone (the first project wins); why_new=every other fixture lists a folder once; seam=none
    def test_the_cursor_stays_in_its_project_when_two_share_a_folder
      one, two = %w[app second].map { |p| ws("a", project: p, path: "/wt/shared") }
      sb = sidebar(nodes: [proj("app"), one, proj("second"), two])
      sb.send(:restore_cursor, ["br", "/wt/shared", "second", "gone"], "second")
      assert_equal "second", current_node(sb).project

      sb.instance_variable_set(:@cursor, 0)
      sb.instance_variable_set(:@resume_cursor, { "kind" => "br", "project" => "second", "path" => "/wt/shared", "branch" => "gone" })
      sb.send(:restore_resumed_cursor)
      assert_equal %w[ws second], [current_node(sb).kind, current_node(sb).project]
    end

    # Value: protects=a bare `git checkout --detach` gets a HEAD row only while its own workspace
    # is detached, where it's the newest row and inside the limit; fails_when=another detached
    # worktree brings it back, or it's dropped for a detached workspace too, which appends it
    # last and past the limit; why_new=git_test detaches by SHA, which git records as the SHA;
    # seam=none (real git)
    def test_a_head_row_shows_only_while_its_own_workspace_is_detached
      sb, wt = sidebar_with_a_side_branch
      git(wt, "checkout", "-q", "--detach")
      sb.send(:rebuild)
      assert_equal %w[HEAD work side], branches_shown(sb)
      sb.instance_variable_get(:@config).define_singleton_method(:max_branch_history) { 2 }
      sb.send(:rebuild)
      assert_equal %w[HEAD work], branches_shown(sb)

      git(wt, "switch", "-q", "work")
      git(path("app"), "worktree", "add", "-q", "--detach", path("detached"))
      sb.send(:rebuild)
      assert_equal %w[work side], branches_shown(sb)
    end

    # Value: protects=a renamed branch's old name loses its row; fails_when=the old reflog name
    # counts as live; why_new=the tests above delete, never rename; seam=none (real git);
    # no_claim=switchboard's own rename command
    def test_a_renamed_branch_leaves_no_row_under_its_old_name
      sb, wt = sidebar_with_a_side_branch
      git(wt, "branch", "-q", "-D", "side")
      git(wt, "branch", "-q", "-m", "work", "renamed")

      sb.send(:rebuild)
      assert_empty branches_shown(sb)
      assert_equal "renamed", rows_of(sb).find { |n| n.kind == "ws" }.branch
    end
  end
end
