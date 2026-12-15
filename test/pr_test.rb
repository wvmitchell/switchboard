# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Pr's cache-location resolution, staleness check, cached reads, and the
  # fetch-failure no-clobber guard. The gh/git shell-outs (fetch/repo_slug) stay
  # untested; what matters is that refresh never clobbers a good cache when the
  # fetch fails, which is exercised here by stubbing fetch.
  class PrTest < SandboxTest
    def setup
      super
      @cache = File.join(@dir, "cache")
      ENV["SWITCHBOARD_CACHE_DIR"] = @cache
    end

    # --- cache_dir resolution ---

    def test_cache_dir_honors_explicit_override
      assert_equal File.expand_path(@cache), Pr.cache_dir
    end

    def test_cache_dir_falls_back_to_xdg
      ENV.delete("SWITCHBOARD_CACHE_DIR")
      ENV["XDG_CACHE_HOME"] = "/tmp/xdg-cache"
      assert_equal "/tmp/xdg-cache/switchboard/prs", Pr.cache_dir
    end

    def test_cache_dir_default_when_unset
      ENV.delete("SWITCHBOARD_CACHE_DIR")
      ENV.delete("XDG_CACHE_HOME")
      assert_equal File.expand_path("~/.cache/switchboard/prs"), Pr.cache_dir
    end

    def test_cache_dir_treats_empty_env_as_unset
      ENV["SWITCHBOARD_CACHE_DIR"] = ""
      ENV.delete("XDG_CACHE_HOME")
      assert_equal File.expand_path("~/.cache/switchboard/prs"), Pr.cache_dir
    end

    # --- stale? ---

    def test_stale_when_cache_missing
      assert Pr.stale?("nope", 60)
    end

    def test_fresh_cache_is_not_stale
      seed("proj", { "main" => {} })
      refute Pr.stale?("proj", 60)
    end

    def test_old_cache_is_stale
      file = seed("proj", { "main" => {} })
      backdate(file, 120)
      assert Pr.stale?("proj", 60)
    end

    # --- cache_age (doctor freshness) ---

    def test_cache_age_is_nil_when_never_fetched
      assert_nil Pr.cache_age("nope")
    end

    def test_cache_age_reflects_the_cache_mtime
      file = seed("proj", { "main" => {} })
      backdate(file, 120)
      assert_in_delta 120, Pr.cache_age("proj"), 5,
                      "age is seconds since the last successful fetch (the cache mtime)"
    end

    # --- for_project ---

    def test_for_project_reads_the_overridden_dir
      seed("proj", { "feature" => { "identifier" => "#7" } })
      assert_equal({ "feature" => { "identifier" => "#7" } }, Pr.for_project("proj"))
    end

    def test_for_project_returns_empty_on_missing
      assert_equal({}, Pr.for_project("ghost"))
    end

    def test_for_project_returns_empty_on_malformed_json
      FileUtils.mkdir_p(@cache)
      File.write(Pr.cache_file("broken"), "{not json")
      assert_equal({}, Pr.for_project("broken"))
    end

    # --- refresh: no-clobber on failure, atomic on success ---

    def test_refresh_leaves_cache_untouched_when_fetch_fails
      file = seed("proj", { "main" => { "identifier" => "#1" } })
      backdate(file, 300)
      mtime = File.mtime(file).to_i

      stub_fetch(nil) { Pr.refresh("proj", "/whatever", branch_limit: 10) }

      assert_equal({ "main" => { "identifier" => "#1" } }, Pr.for_project("proj"))
      assert_equal mtime, File.mtime(file).to_i # mtime not bumped -> backstop retries
    end

    def test_refresh_writes_atomically_on_success
      data = { "main" => { "identifier" => "#9", "status" => "OPEN", "is_draft" => 0 } }
      stub_fetch(data) { Pr.refresh("proj", "/whatever", branch_limit: 10) }

      assert_equal data, Pr.for_project("proj")
      assert_equal [File.basename(Pr.cache_file("proj"))], Dir.children(@cache).reject { |c| c.end_with?(".lock") },
                   "no temp file left behind after the rename"
    end

    # --- refresh: the sticky merge — a badge outlives the query windows ---

    # The disappearing-badge bug (#156's residue): on an active repo a merged PR
    # eventually falls out of BOTH fetch windows, but its worktree/branch row can
    # outlive that by months. The cached entry must survive a fetch that no
    # longer contains it — a badge is removed with its branch/workspace, never by
    # newer PRs existing.
    def test_refresh_keeps_a_cached_badge_the_fetch_windows_dropped
      seed("proj", { "old-merged" => { "identifier" => "#15434", "status" => "MERGED", "is_draft" => 0 } })

      fresh = { "new-branch" => { "identifier" => "#15900", "status" => "OPEN", "is_draft" => 0 } }
      stub_fetch(fresh) { Pr.refresh("proj", "/whatever", branch_limit: 10) }

      map = Pr.for_project("proj")
      assert_equal "#15434", map.dig("old-merged", "identifier"),
                   "a badge that fell out of the fetch windows must persist in the cache"
      assert_equal "#15900", map.dig("new-branch", "identifier") # fresh rows still land
    end

    # Sticky must never mean stale-frozen: a fresh row for the same head branch
    # (a state flip re-entering the update-ordered window) overwrites the old one.
    def test_refresh_fresh_entry_updates_a_sticky_one
      seed("proj", { "feature" => { "identifier" => "#7", "status" => "OPEN", "is_draft" => 0 } })

      fresh = { "feature" => { "identifier" => "#7", "status" => "MERGED", "is_draft" => 0 } }
      stub_fetch(fresh) { Pr.refresh("proj", "/whatever", branch_limit: 10) }

      assert_equal "MERGED", Pr.for_project("proj").dig("feature", "status")
    end

    # --- refresh: the repo-identity guard on the sticky base ---

    # The sticky merge must not let a project name reused for a DIFFERENT
    # repository inherit the old repo's badges (the old replace-style refresh
    # washed those out on the first fetch; sticky would keep them forever).
    def test_refresh_wipes_the_sticky_base_when_the_repo_identity_changed
      seed("proj", { Pr::REPO_KEY => "old/repo", "feature" => { "identifier" => "#7" } })

      stub_fetch({}) { stub_backfill([], {}) { Pr.refresh("proj", "/whatever", branch_limit: 10) } }

      map = Pr.for_project("proj")
      refute map.key?("feature"), "a different repo under the same name must not inherit badges"
      assert_equal "owner/repo", map[Pr::REPO_KEY] # re-stamped for the next guard
    end

    def test_refresh_keeps_the_sticky_base_when_identity_matches
      seed("proj", { Pr::REPO_KEY => "owner/repo", "feature" => { "identifier" => "#7" } })

      stub_fetch({}) { stub_backfill([], {}) { Pr.refresh("proj", "/whatever", branch_limit: 10) } }

      assert_equal "#7", Pr.for_project("proj").dig("feature", "identifier")
    end

    # A pre-guard cache has no marker: identity can't be verified, so keep it
    # (wiping would trade a rare wrong badge for common lost ones) and stamp it.
    def test_refresh_keeps_a_legacy_cache_without_marker_and_stamps_it
      seed("proj", { "feature" => { "identifier" => "#7" } })

      stub_fetch({}) { stub_backfill([], {}) { Pr.refresh("proj", "/whatever", branch_limit: 10) } }

      map = Pr.for_project("proj")
      assert_equal "#7", map.dig("feature", "identifier")
      assert_equal "owner/repo", map[Pr::REPO_KEY]
    end

    # --- fetch: two queries merged, open PRs never dropped ---

    # The bug: the all-states sweep is capped at the 200 newest PRs, so an
    # older-but-still-open PR falls off. The dedicated open query rescues it.
    def test_fetch_keeps_open_pr_outside_the_recent_window
      recent = [pr(9000, "MERGED", "old-merged")] # the 200-newest window, all closed/merged
      open   = [pr(8853, "OPEN", "feat-4207-part-3", draft: true)] # old but still open

      map = stub_gh_pr_list("all" => recent, "open" => open) { Pr.fetch("/whatever") }

      assert_equal({ "identifier" => "#8853", "status" => "OPEN", "is_draft" => 1, "review" => "" },
                   map["feat-4207-part-3"],
                   "an open PR below the recent-window cutoff must still get a badge")
      assert_equal "#9000", map["old-merged"]["identifier"] # sweep still badges merged/closed
    end

    # A reused head branch (old merged PR + new open PR) resolves to OPEN because
    # the open query is merged in last.
    def test_fetch_open_query_wins_a_reused_branch_name
      recent = [pr(10, "MERGED", "reused")]
      open   = [pr(42, "OPEN", "reused")]

      map = stub_gh_pr_list("all" => recent, "open" => open) { Pr.fetch("/whatever") }

      assert_equal({ "identifier" => "#42", "status" => "OPEN", "is_draft" => 0, "review" => "" }, map["reused"])
    end

    def test_fetch_returns_nil_when_the_all_states_query_fails
      map = stub_gh_pr_list("all" => nil, "open" => []) { Pr.fetch("/whatever") }
      assert_nil map, "a failed sweep must fail the whole fetch (no half cache)"
    end

    def test_fetch_returns_nil_when_the_open_query_fails
      map = stub_gh_pr_list("all" => [], "open" => nil) { Pr.fetch("/whatever") }
      assert_nil map, "a failed open query must fail the whole fetch (no half cache)"
    end

    def test_fetch_returns_empty_map_when_both_queries_are_empty
      map = stub_gh_pr_list("all" => [], "open" => []) { Pr.fetch("/whatever") }
      assert_equal({}, map, "a repo with genuinely no PRs is {}, not nil")
    end

    # The sweep must be UPDATE-ordered (a state flip on an old PR re-enters the
    # window and corrects its sticky cache entry); the open query needs no sort
    # (it grabs every open PR regardless).
    def test_fetch_sweep_is_update_ordered
      calls = []
      stub_gh_pr_list({ "all" => [], "open" => [] }, calls) { Pr.fetch("/whatever") }
      assert_equal [["all", 200, "updated-desc"], ["open", 500, nil]], calls
    end

    # The search-API sweep failing (quota, an incompatible gh) must degrade to
    # the plain creation-ordered list, not fail the refresh — a permanent search
    # breakage would otherwise freeze every badge at its last-cached state.
    def test_fetch_falls_back_to_the_plain_sweep_when_search_fails
      calls = []
      by = { ["all", "updated-desc"] => nil, ["all", nil] => [pr(1, "MERGED", "b")], "open" => [] }

      map = stub_gh_pr_list(by, calls) { Pr.fetch("/whatever") }

      assert_equal "#1", map["b"]["identifier"]
      assert_equal [["all", 200, "updated-desc"], ["all", 200, nil], ["open", 500, nil]], calls
    end

    # gh returns the sweep newest-first; a plain fold's last-write-wins would
    # hand a head branch naming several windowed PRs to the STALEST one.
    def test_fetch_newest_entry_wins_a_head_branch_with_two_recent_prs
      recent = [pr(20, "MERGED", "reused"), pr(10, "CLOSED", "reused")] # updated-desc order

      map = stub_gh_pr_list("all" => recent, "open" => []) { Pr.fetch("/whatever") }

      assert_equal "#20", map["reused"]["identifier"],
                   "the most recently updated PR must win a reused head branch"
    end

    # --- backfill: the targeted --head rescue for branches the windows missed ---

    def test_backfill_rescues_a_worktree_branch_the_windows_missed
      data = {}
      results = { "lost-branch" => [pr(15_434, "MERGED", "lost-branch")] }
      stub_backfill(["lost-branch"], results) { Pr.backfill(data, "/whatever") }

      assert_equal({ "identifier" => "#15434", "status" => "MERGED", "is_draft" => 0, "review" => "" },
                   data["lost-branch"],
                   "a worktree branch absent from every window gets a targeted query")
    end

    def test_backfill_skips_branches_already_cached
      data = { "cached" => { "identifier" => "#1" } }
      calls = []
      stub_backfill(["cached"], {}, calls) { Pr.backfill(data, "/whatever") }
      assert_empty calls, "a branch already in the map must not be re-queried"
    end

    # A branch with no PR is negative-cached as an explicit null: asked once,
    # then never again — a later PR overwrites it via the update-ordered window.
    def test_backfill_caches_no_pr_as_null_and_asks_only_once
      data = {}
      stub_backfill(["no-pr"], { "no-pr" => [] }) { Pr.backfill(data, "/whatever") }
      assert data.key?("no-pr")
      assert_nil data["no-pr"]

      calls = []
      stub_backfill(["no-pr"], {}, calls) { Pr.backfill(data, "/whatever") }
      assert_empty calls, "the null entry must suppress the query on later refreshes"
    end

    def test_backfill_failed_query_writes_nothing
      data = {}
      stub_backfill(["flaky"], { "flaky" => nil }) { Pr.backfill(data, "/whatever") }
      refute data.key?("flaky"), "a failed query is not 'no PR' — leave it for the next refresh"
    end

    # The provable-staleness rule: a cached OPEN badge whose branch the open
    # query no longer returns CANNOT still be open (that query lists every open
    # PR), so the sticky entry is re-queried instead of trusted forever.
    def test_backfill_requeries_a_cached_open_badge_the_open_query_dropped
      data = { "wt" => { "identifier" => "#5", "status" => "OPEN", "is_draft" => 0 } }

      stub_backfill(["wt"], { "wt" => [pr(5, "MERGED", "wt")] }) { Pr.backfill(data, "/whatever") }

      assert_equal "MERGED", data["wt"]["status"],
                   "an OPEN entry absent from the fresh fetch must be re-resolved"
    end

    def test_backfill_trusts_an_open_badge_the_fresh_fetch_still_lists
      entry = { "identifier" => "#5", "status" => "OPEN", "is_draft" => 0, "review" => "" }
      data = { "wt" => entry.dup }
      calls = []

      stub_backfill(["wt"], {}, calls) { Pr.backfill(data, "/whatever", { "wt" => entry }) }

      assert_empty calls, "a branch the fresh fetch covered needs no targeted query"
    end

    # The staleness proof needs a non-full open window: a truncated open result
    # can't prove absence, and trusting it would re-query every beyond-the-cap
    # OPEN badge on each refresh.
    def test_backfill_skips_the_stale_open_requery_when_the_open_window_is_full
      full = (1..Pr::OPEN_LIMIT).to_h { |i| ["b#{i}", { "identifier" => "##{i}", "status" => "OPEN", "is_draft" => 0 }] }
      data = { "wt" => { "identifier" => "#5", "status" => "OPEN", "is_draft" => 0, "review" => "" } }
      calls = []

      stub_backfill(["wt"], {}, calls) { Pr.backfill(data, "/whatever", full) }

      assert_empty calls, "absence from a FULL open window proves nothing"
    end

    # Value: protects=an OPEN badge cached before "review" existed gets its review state on a
    # 500+-open repo; fails_when=backfill ignores entries missing the key (they'd stay green
    # forever); why_new=the full-window gate above would otherwise skip it; seam=none
    def test_backfill_requeries_a_legacy_open_entry_with_no_review_even_past_a_full_window
      full = (1..Pr::OPEN_LIMIT).to_h { |i| ["b#{i}", { "identifier" => "##{i}", "status" => "OPEN", "is_draft" => 0 }] }
      data = { "wt" => { "identifier" => "#5", "status" => "OPEN", "is_draft" => 0 } }
      results = { "wt" => [pr(5, "OPEN", "wt", review: "REVIEW_REQUIRED")] }

      stub_backfill(["wt"], results) { Pr.backfill(data, "/whatever", full) }

      assert_equal "REVIEW_REQUIRED", data["wt"]["review"], "the legacy entry is re-asked once"
    end

    def test_backfill_leaves_a_legacy_merged_entry_with_no_review_alone
      data = { "wt" => { "identifier" => "#5", "status" => "MERGED", "is_draft" => 0 } }
      calls = []

      stub_backfill(["wt"], {}, calls) { Pr.backfill(data, "/whatever", {}) }

      assert_empty calls, "review only colors OPEN PRs, so a resting badge needs no re-query"
    end

    def test_backfill_caps_the_query_fanout
      branches = (1..12).map { |i| "b#{i}" }
      results = branches.to_h { |b| [b, []] }
      calls = []
      stub_backfill(branches, results, calls) { Pr.backfill({}, "/whatever") }
      assert_equal Pr::BACKFILL_LIMIT, calls.size
    end

    # End-to-end through refresh: the null negative-cache survives the JSON
    # round trip, so the next refresh issues no query for that branch.
    def test_refresh_persists_the_null_negative_cache
      stub_fetch({}) do
        stub_backfill(["no-pr"], { "no-pr" => [] }) { Pr.refresh("proj", "/whatever", branch_limit: 10) }
      end
      assert Pr.for_project("proj").key?("no-pr")

      calls = []
      stub_fetch({}) do
        stub_backfill(["no-pr"], {}, calls) { Pr.refresh("proj", "/whatever", branch_limit: 10) }
      end
      assert_empty calls
    end

    # --- pr_list_cmd: the sort/head wiring, testable without gh ---

    def test_pr_list_cmd_asks_for_the_review_decision
      assert_includes Pr.pr_list_cmd("owner/repo", "open", 500), "reviewDecision"
    end

    def test_fetch_carries_the_review_decision_into_the_entry
      open = [pr(7, "OPEN", "held", review: "REVIEW_REQUIRED"), pr(8, "OPEN", "plain", review: nil)]

      map = stub_gh_pr_list("all" => [], "open" => open) { Pr.fetch("/whatever") }

      assert_equal "REVIEW_REQUIRED", map["held"]["review"]
      assert_equal "", map["plain"]["review"], "a missing reviewDecision still writes the key"
    end

    def test_pr_list_cmd_sorts_via_search
      cmd = Pr.pr_list_cmd("owner/repo", "all", 200, sort: "updated-desc")
      assert_includes cmd, "--search sort:updated-desc"
      assert_includes cmd, "--state all"
    end

    def test_pr_list_cmd_omits_search_without_a_sort
      refute_includes Pr.pr_list_cmd("owner/repo", "open", 500), "--search"
    end

    def test_pr_list_cmd_targets_a_head_branch
      cmd = Pr.pr_list_cmd("owner/repo", "all", 1, head: "feature/x")
      assert_includes cmd, "--head feature/x"
    end

    # A branch name is user/git-controlled input reaching a backtick shell-out,
    # and `;` is legal in a git ref — dropping the escape must fail this test.
    def test_pr_list_cmd_escapes_a_metacharacter_head_branch
      cmd = Pr.pr_list_cmd("owner/repo", "all", 1, head: "a;b")
      assert_includes cmd, "--head #{Shellwords.escape('a;b')}"
      refute_includes cmd, "--head a;b", "an unescaped branch name reaches the shell"
    end

    # --- branches_in_reach: the seam every backfill test stubs, pinned real ---

    # One unstubbed test against a live repo so a Git.worktrees shape drift (or
    # losing the refs/heads/ strip --head matching depends on) can't silently
    # disable backfill: short names, reflog lineage included, primary excluded.
    def test_branches_in_reach_reads_lineage_and_skips_the_primary_checkout
      repo = temp_git_repo
      wt = path("wt-feature")
      git(repo, "worktree", "add", "-q", "-b", "feat-a", wt)
      git(wt, "checkout", "-q", "-b", "feat-b")

      assert_equal %w[feat-a feat-b], Pr.branches_in_reach(repo, {}).sort,
                   "lineage + current branch as short names; the primary's trunk stays out"
    end

    # Value: protects=PR lookups cover the rows the sidebar draws, not the whole history;
    # fails_when=branches_in_reach stops honoring the cap, or refresh stops handing it to
    # backfill; why_new=the test above and every backfill stub pass no limit; seam=stub of
    # backfill for the hand-off; no_claim=gh behavior
    def test_refresh_hands_its_limit_through_to_the_branches_in_reach
      repo = temp_git_repo
      wt = path("wt-feature")
      git(repo, "worktree", "add", "-q", "-b", "b0", wt)
      (1..4).each { |i| git(wt, "checkout", "-q", "-b", "b#{i}") }
      assert_equal %w[b4 b3], Pr.branches_in_reach(repo, {}, limit: 2)

      heads = []
      gh = ->(_repo, _state, _limit, sort: nil, head: nil) { heads << head; [] }
      stub_method(Pr, :repo_slug, ->(*) { "owner/repo" }) do
        stub_method(Pr, :gh_pr_list, gh) { Pr.backfill({}, repo, {}, branch_limit: 2) }
      end
      assert_equal %w[b3 b4], heads.sort, "backfill asks only about the rows within the cap"

      seen = nil
      backfill = ->(_data, _repo, _fresh, branch_limit:) { seen = branch_limit }
      stub_fetch({}) { stub_method(Pr, :backfill, backfill) { Pr.refresh("proj", "/whatever", branch_limit: 7) } }
      assert_equal 7, seen
    end

    # --- parse_pr_json: the gh-stdout -> nil/[] discrimination the cache guard rides ---
    # This is the crux the fetch-level tests can't reach (they stub past the string):
    # empty stdout is a FAILED call (-> nil, no clobber), only a literal "[]" is a
    # real empty list (-> []). Collapsing these would silently blank a good cache.

    def test_parse_pr_json_treats_empty_output_as_failure
      assert_nil Pr.parse_pr_json(""), "empty gh stdout means the call failed -> nil"
      assert_nil Pr.parse_pr_json("   \n"), "whitespace-only stdout is still a failure"
    end

    def test_parse_pr_json_treats_empty_list_as_a_real_result
      assert_equal [], Pr.parse_pr_json("[]"), "a literal [] is a genuine empty list, not a failure"
    end

    def test_parse_pr_json_treats_malformed_json_as_failure
      assert_nil Pr.parse_pr_json("{not json"), "malformed JSON is a failure -> nil"
    end

    # An API error body is valid JSON but not an array; a truthy non-array would
    # defeat fetch's sort-fallback `||` and crash the fold.
    def test_parse_pr_json_treats_non_array_json_as_failure
      assert_nil Pr.parse_pr_json('{"message":"API rate limit exceeded"}')
      assert_nil Pr.parse_pr_json("null")
    end

    def test_parse_pr_json_returns_the_parsed_array
      assert_equal [{ "number" => 7 }], Pr.parse_pr_json('[{"number":7}]')
    end

    # --- badges go with their branch ---

    def branch_repo
      repo = temp_git_repo("app")
      git(repo, "branch", "kept-local")
      git(repo, "branch", "deleted-soon")
      wt = path("wt")
      git(repo, "worktree", "add", "-q", "-b", "wt-branch", wt)
      repo
    end

    # Value: protects=a deleted branch's badge doesn't come back; fails_when=refresh writes
    # every merged key again; why_new=D5's prune; seam=fetch only (real git)
    def test_refresh_drops_badges_of_branches_that_no_longer_exist
      repo = branch_repo
      badge = { "identifier" => "#1", "status" => "MERGED", "is_draft" => 0 }
      seed("proj", { Pr::REPO_KEY => "o/r", "kept-local" => badge, "wt-branch" => badge, "gone" => badge })
      git(repo, "branch", "-D", "deleted-soon")

      stub_fetch({ "deleted-soon" => badge }) { Pr.refresh("proj", repo, branch_limit: 10) }

      assert_equal [Pr::REPO_KEY, "kept-local", "wt-branch"].sort, Pr.for_project("proj").keys.sort
    end

    # Value: protects=a failed git read never empties the cache; fails_when=a nil listing
    # reads as "no branches"; why_new=D5's fail-safe; seam=local_branches
    def test_refresh_prunes_nothing_when_git_cannot_list_branches
      repo = branch_repo
      seed("proj", { "gone" => { "identifier" => "#1" } })
      stub_method(Git, :local_branches, ->(*, **) {}) do
        stub_fetch({}) { Pr.refresh("proj", repo, branch_limit: 10) }
      end
      assert Pr.for_project("proj").key?("gone")
    end

    # Value: protects=delete drops exactly its branches' badges; fails_when=forget drops the
    # repo identity or a neighbour; why_new=Pr.forget; seam=none
    def test_forget_drops_only_the_named_branches
      repo = branch_repo
      seed("proj", { Pr::REPO_KEY => "o/r", "a" => nil, "b" => { "identifier" => "#2" } })
      assert Pr.forget("proj", ["a"], repo, branch_limit: 10)
      assert_equal [Pr::REPO_KEY, "b"], Pr.for_project("proj").keys
      assert Pr.forget("proj", ["a"], repo, branch_limit: 10), "already gone is success"
      assert Pr.forget("nothing-cached", ["a"], repo, branch_limit: 10)
    end

    # Value: protects=a failed git read never costs a badge another workspace shows;
    # fails_when=forget treats "can't tell" as "keep nothing"; why_new=fail-closed forget; seam=none
    def test_forget_drops_nothing_when_git_cannot_say_what_renders
      seed("proj", { "a" => nil })
      assert Pr.forget("proj", ["a"], path("not-a-repo"), branch_limit: 10)
      assert Pr.for_project("proj").key?("a")
    end

    # Value: protects=a worktree folder removed by hand doesn't stop pruning for the whole
    # repo; fails_when=a missing folder reads as "can't tell"; why_new=strict history; seam=none
    def test_refresh_still_prunes_with_a_worktree_folder_removed_by_hand
      repo = branch_repo
      FileUtils.rm_rf(path("wt"))
      seed("proj", { "gone" => { "identifier" => "#1" } })
      stub_fetch({}) { Pr.refresh("proj", repo, branch_limit: 10) }
      refute Pr.for_project("proj").key?("gone")
    end

    # Value: protects=one worktree's unreadable history never prunes its rows' badges;
    # fails_when=a failed reflog read counts as an empty history; why_new=strict branch_history;
    # seam=branch_history
    def test_refresh_prunes_nothing_when_a_history_cannot_be_read
      repo = branch_repo
      seed("proj", { "gone" => { "identifier" => "#1" } })
      stub_method(Git, :branch_history, ->(*, strict: false, **) { strict ? nil : [] }) do
        stub_fetch({}) { Pr.refresh("proj", repo, branch_limit: 10) }
      end
      assert Pr.for_project("proj").key?("gone")
    end

    # A branch deleted locally but visited in another workspace still renders there as a
    # history row: switch a worktree onto it and away, then delete it.
    def visit_and_delete(repo, branch)
      wt = path("wt")
      git(wt, "checkout", "-q", "-b", branch)
      git(wt, "checkout", "-q", "wt-branch")
      git(repo, "branch", "-D", branch)
    end

    # Value: protects=a history row keeps its badge after its branch is deleted; fails_when=keep
    # drops the rendered half; why_new=every kept key in the prune test is also local; seam=none
    def test_refresh_keeps_the_badge_of_a_branch_only_history_shows
      repo = branch_repo
      visit_and_delete(repo, "old-work")
      seed("proj", { "old-work" => { "identifier" => "#3" } })
      stub_fetch({}) { Pr.refresh("proj", repo, branch_limit: 10) }
      assert Pr.for_project("proj").key?("old-work")
    end

    # Value: protects=a deleted branch whose PR we haven't heard about gets asked about once,
    # and its answer sticks; fails_when=backfill asks only about drawn rows (a merged PR's row
    # never comes back on a fresh cache), or the prune drops the "no PR" answer (asked again
    # every refresh); why_new=the deleted-branch tests above seed the answer; seam=gh only
    def test_refresh_asks_once_about_a_deleted_branch_with_no_known_pr
      repo = branch_repo
      visit_and_delete(repo, "merged-work")
      visit_and_delete(repo, "scratch")
      merged = pr(7, "MERGED", "merged-work") # built here: a stub's self is Pr
      heads = []
      gh = lambda do |_repo, _state, _limit, sort: nil, head: nil|
        heads << head if head
        head == "merged-work" ? [merged] : []
      end
      stub_method(Pr, :repo_slug, ->(*) { "o/r" }) do
        stub_method(Pr, :gh_pr_list, gh) { 2.times { Pr.refresh("proj", repo, branch_limit: 10) } }
      end
      assert_equal %w[merged-work scratch wt-branch], heads.sort, "one lookup each across two refreshes"
      cached = Pr.for_project("proj")
      assert_equal "#7", cached.dig("merged-work", "identifier")
      assert cached.key?("scratch") && cached["scratch"].nil?, "no PR is an answer worth keeping"
    end

    # Value: protects=lookups reach as far down a history as the rows do; fails_when=deleted
    # names use up the cap, so the live rows below them never get a badge; why_new=the limit
    # test above has no deleted branch; seam=none
    def test_branches_in_reach_go_down_to_the_last_row_past_deleted_names
      repo = temp_git_repo
      wt = path("wt")
      git(repo, "worktree", "add", "-q", "-b", "b0", wt)
      (1..5).each { |i| git(wt, "checkout", "-q", "-b", "b#{i}") }
      git(repo, "branch", "-D", "b4", "b3")
      assert_equal %w[b5 b4 b3 b2], Pr.branches_in_reach(repo, {}, limit: 2)
      assert_equal %w[b5 b4], Pr.branches_in_reach(repo, { "b4" => { "identifier" => "#4" } }, limit: 2),
                   "a deleted branch with a PR is a row, so it counts"
      assert_equal %w[b5 b4], Pr.branches_in_reach(repo, {}, limit: 2, local: nil),
                   "git couldn't list the branches, so none counts as deleted"
    end

    # Value: protects=a refresh looks up and keeps nothing below the last row; fails_when=backfill
    # or keep loses the PR map (a deleted branch with a PR stops counting as a row), or keep
    # loses the limit; why_new=the test above calls branches_in_reach directly; seam=gh only
    def test_refresh_stops_at_the_last_row
      repo = temp_git_repo
      wt = path("wt")
      git(repo, "worktree", "add", "-q", "-b", "b0", wt)
      (1..5).each { |i| git(wt, "checkout", "-q", "-b", "b#{i}") }
      git(repo, "branch", "-D", "b4", "b3")
      seed("proj", %w[b5 b4 b3].to_h { |b| [b, { "identifier" => "##{b}", "status" => "MERGED" }] })
      heads = []
      stub_method(Pr, :repo_slug, ->(*) { "o/r" }) do
        stub_method(Pr, :gh_pr_list, ->(*, head: nil, **) { heads << head if head; [] }) do
          Pr.refresh("proj", repo, branch_limit: 2)
        end
      end
      assert_empty heads, "b5 and b4 fill the two rows, so nothing older is asked about"
      assert_equal %w[b4 b5], (Pr.for_project("proj").keys & %w[b3 b4 b5]).sort
    end

    # Value: protects=delete doesn't blank a badge another workspace still shows; fails_when=forget
    # drops every named branch; why_new=forget's keep rule; seam=none
    def test_forget_keeps_a_branch_another_workspace_still_shows
      repo = branch_repo
      visit_and_delete(repo, "old-work")
      git(repo, "branch", "-D", "deleted-soon")
      seed("proj", { "old-work" => nil, "deleted-soon" => nil })
      assert Pr.forget("proj", %w[old-work deleted-soon], repo, branch_limit: 10)
      assert_equal ["old-work"], Pr.for_project("proj").keys
    end

    # Value: protects=a refresh that fetched before a delete can't write the badge back;
    # fails_when=the branch lists are read before the lock; why_new=the race D5 closes;
    # seam=backfill (runs the delete between fetch and write)
    def test_a_delete_during_refresh_is_not_undone
      repo = branch_repo
      badge = { "identifier" => "#4" }
      seed("proj", { "deleted-soon" => badge })
      delete_branch = -> { git(repo, "branch", "-D", "deleted-soon") }
      stub_method(Pr, :backfill, lambda { |*, **|
        delete_branch.call
        Pr.forget("proj", ["deleted-soon"], repo, branch_limit: 10)
      }) do
        stub_fetch({ "deleted-soon" => badge }) { Pr.refresh("proj", repo, branch_limit: 10) }
      end
      refute Pr.for_project("proj").key?("deleted-soon")
    end

    def test_local_branches_strict_is_nil_when_git_fails
      assert_nil Git.local_branches(path("not-a-repo"), strict: true)
      assert_equal [], Git.local_branches(path("not-a-repo"))
    end

    private

    def pr(number, state, head, draft: false, review: "")
      { "number" => number, "state" => state, "isDraft" => draft, "reviewDecision" => review, "headRefName" => head }
    end

    def seed(name, data)
      FileUtils.mkdir_p(@cache)
      file = Pr.cache_file(name)
      File.write(file, JSON.dump(data))
      file
    end

    def backdate(file, seconds)
      t = Time.now - seconds
      File.utime(t, t, file)
    end

    # Gem-free stub: swap Pr.fetch for a constant, restore the original Method
    # afterward (the suite is stdlib-only, so no minitest/mock). Also stubs
    # repo_slug to nil so refresh's identity check and backfill are EXPLICITLY
    # inert — without this the refresh tests stayed offline only because the
    # fake repo path made the real git shell-out fail (nest stub_backfill inside
    # to give them a live repo_slug instead).
    def stub_fetch(value)
      orig_fetch = Pr.method(:fetch)
      orig_slug = Pr.method(:repo_slug)
      Pr.define_singleton_method(:fetch) { |*| value }
      Pr.define_singleton_method(:repo_slug) { |*| nil }
      yield
    ensure
      Pr.define_singleton_method(:fetch, orig_fetch)
      Pr.define_singleton_method(:repo_slug, orig_slug)
    end

    # Exercise the real fetch merge logic with canned gh results — keyed by
    # state ("all"/"open"), or by [state, sort] when a test needs to tell the
    # search-sorted sweep from its plain fallback; the value nil simulates a
    # failed query. Also stubs the git repo_slug shell-out so fetch doesn't bail
    # at "no origin" before it queries. Pass a calls array to record each
    # query's (state, limit, sort) for wiring asserts. Positional, not a kwarg:
    # a kwarg would make the braceless string-key by_state hashes at the call
    # sites parse as keywords.
    def stub_gh_pr_list(by_state, calls = nil)
      orig_list = Pr.method(:gh_pr_list)
      orig_slug = Pr.method(:repo_slug)
      Pr.define_singleton_method(:gh_pr_list) do |_repo, state, limit, sort: nil, head: nil|
        calls << [state, limit, sort] if calls
        by_state.fetch([state, sort]) { by_state.fetch(state) }
      end
      Pr.define_singleton_method(:repo_slug) { |*| "owner/repo" }
      yield
    ensure
      Pr.define_singleton_method(:gh_pr_list, orig_list)
      Pr.define_singleton_method(:repo_slug, orig_slug)
    end

    # Exercise the real backfill with canned rendered branches and per-head gh
    # results (missing key -> the branch is never queried; value nil -> a failed
    # query). Pass a calls array to record each query's (state, limit, sort, head).
    def stub_backfill(branches, by_head, calls = nil)
      orig_list = Pr.method(:gh_pr_list)
      orig_slug = Pr.method(:repo_slug)
      orig_rb   = Pr.method(:branches_in_reach)
      Pr.define_singleton_method(:gh_pr_list) do |_repo, state, limit, sort: nil, head: nil|
        calls << [state, limit, sort, head] if calls
        by_head.fetch(head)
      end
      Pr.define_singleton_method(:repo_slug) { |*| "owner/repo" }
      Pr.define_singleton_method(:branches_in_reach) { |*, **| branches }
      yield
    ensure
      Pr.define_singleton_method(:gh_pr_list, orig_list)
      Pr.define_singleton_method(:repo_slug, orig_slug)
      Pr.define_singleton_method(:branches_in_reach, orig_rb)
    end
  end
end
