# frozen_string_literal: true

require_relative "test_helper"
require "open3"

module Switchboard
  # Git is the runtime source of truth, so these run against real throwaway repos
  # (temp_git_repo) rather than stubbing — git is already a dependency and the
  # porcelain parsing is exactly what we want to pin. All hermetic via SandboxTest.
  class GitTest < SandboxTest
    def test_worktrees_lists_main_and_added_with_branches
      repo = temp_git_repo("app")
      git(repo, "worktree", "add", "-q", path("wt2"), "-b", "feature")
      wts = Git.worktrees(repo)
      assert_equal 2, wts.size
      branches = wts.map { |w| w[:branch] }
      assert_includes branches, "main"
      assert_includes branches, "feature"
      refute(wts.any? { |w| w[:bare] })
    end

    # Value: protects=a non-ASCII worktree listing under tmux's C locale; fails_when=capture
    # keeps the locale's US-ASCII tag (split raises "invalid byte sequence"); why_new=no
    # encoding test on Git.worktrees (reproduced at the v0.53.0 ship); seam=none
    def test_worktrees_lists_a_non_ascii_path_under_a_c_locale
      repo = temp_git_repo("app")
      cafe = path("café")
      git(repo, "worktree", "add", "-q", cafe, "-b", "cafe")
      saved = Encoding.default_external
      Encoding.default_external = Encoding::US_ASCII # what backticks tag output with under LC_ALL=C
      found = Git.worktrees(repo).find { |w| w[:branch] == "cafe" }
      refute_nil found
      assert_equal Encoding::UTF_8, found[:path].encoding
      assert found[:path].valid_encoding?
      assert File.identical?(cafe, found[:path])
    ensure
      Encoding.default_external = saved if saved
    end

    # Value: protects=the real C-locale path (backticks tag output from LC_ALL, not from
    # Ruby's default_external set in-process); fails_when=capture loses its UTF-8 tag under
    # LC_ALL=C; why_new=the test above only sets default_external; seam=none
    def test_worktrees_lists_a_non_ascii_path_in_an_lc_all_c_process
      repo = temp_git_repo("app")
      cafe = path("caf\u00e9")
      git(repo, "worktree", "add", "-q", cafe, "-b", "cafe")
      lib = File.expand_path("../lib", __dir__)
      script = 'require "switchboard"; w = Switchboard::Git.worktrees(ARGV[0]).find { |x| x[:branch] == "cafe" }; ' \
               'print w && w[:path].encoding.to_s + " " + w[:path].valid_encoding?.to_s'
      out, status = Open3.capture2({ "LC_ALL" => "C", "LANG" => "C" }, RbConfig.ruby, "-I", lib, "-e", script, repo)
      assert status.success?, out
      assert_equal "UTF-8 true", out
    end

    # Value: protects=one undecodable worktree (a Latin-1 path on Linux) not taking the whole
    # project's tree down; fails_when=worktrees splits invalid UTF-8 text (raises) or passes a
    # binary path on (raises in later compares); why_new=R1 (D2); seam=Git.capture
    def test_worktrees_skips_an_entry_whose_path_isnt_utf8
      porcelain = "worktree /ok\nHEAD abc\nbranch refs/heads/main\n\n" \
                  "worktree /caf\xE9\nHEAD def\nbranch refs/heads/latin\n".dup.force_encoding(Encoding::UTF_8)
      wts = stub_method(Git, :capture, ->(*) { porcelain }) { Git.worktrees("/repo") }
      assert_equal ["/ok"], wts.map { |w| w[:path] }
    end

    # Value: protects=destructive callers can tell a skipped worktree happened (strict: is nil),
    # while display still lists the readable ones; fails_when=worktrees(strict: true) ignores an
    # invalid block, or flags a readable repo; why_new=D10, ship 3 D4/D6; seam=Git.capture
    def test_strict_worktrees_is_nil_when_an_entry_cant_be_read
      bad = "worktree /ok\nHEAD abc\n\nworktree /caf\xE9\nHEAD def\n".dup.force_encoding(Encoding::UTF_8)
      `true` # a successful $? for the stubbed capture
      assert_nil(stub_method(Git, :capture, ->(*) { bad }) { Git.worktrees("/repo", strict: true) })
      assert_equal ["/ok"], (stub_method(Git, :capture, ->(*) { bad }) { Git.worktrees("/repo") }).map { |w| w[:path] }
      refute_nil Git.worktrees(temp_git_repo("app"), strict: true)
    end

    # Value: protects=a symref branch is deleted as itself, never its target (main); fails_when=
    # delete_branch_at drops --no-deref; why_new=ship 2 Codex adversarial; seam=none
    def test_delete_branch_at_never_follows_a_symref
      repo = temp_git_repo("app")
      main = Git.rev_parse(repo, "main")
      git(repo, "symbolic-ref", "refs/heads/alias", "refs/heads/main")
      assert Git.delete_branch_at(repo, "alias", main)
      assert Git.branch_exists?(repo, "main"), "main survives"
      refute Git.branch_exists?(repo, "alias")
    end

    # Value: protects=a rolled-back branch takes its config with it, so an upstream a hook set
    # can't ride along to the next branch cut under the same name (a plain push to it);
    # fails_when=delete_branch_at drops the ref but not branch.<name>.*; why_new=ship 5 Codex
    # adversarial rerun (branch -D did this; update-ref doesn't); seam=none. Extended (ship 5
    # coverage audit): a refused delete (the branch moved) keeps its config — that branch is
    # someone's; fails_when=the config removal runs whether or not update-ref deleted the ref
    def test_delete_branch_at_drops_the_branchs_config
      repo = temp_git_repo("app")
      main = Git.rev_parse(repo, "main")
      git(repo, "branch", "wv/x", "main")
      git(repo, "config", "branch.wv/x.remote", "origin")
      git(repo, "config", "branch.wv/x.merge", "refs/heads/main")
      assert Git.delete_branch_at(repo, "wv/x", main)
      refute Git.branch_exists?(repo, "wv/x")
      assert_empty `git -C #{Shellwords.escape(repo)} config --get-regexp '^branch\\.wv/x\\.' 2>/dev/null`

      git(repo, "commit", "-q", "--allow-empty", "-m", "moved")
      git(repo, "branch", "wv/y", "main")
      git(repo, "config", "branch.wv/y.remote", "origin")
      refute Git.delete_branch_at(repo, "wv/y", main), "wv/y moved past the old sha"
      assert_equal "origin", git(repo, "config", "branch.wv/y.remote").strip
    end

    # Value: protects=destructive callers can tell a failed listing from an empty one; fails_when=
    # worktrees(strict: true) returns [] on a git failure; why_new=ship 2 (D7); seam=none
    def test_strict_worktrees_is_nil_when_git_fails
      assert_nil Git.worktrees(path("not-a-repo"), strict: true)
      assert_equal [], Git.worktrees(path("not-a-repo"))
    end

    def test_worktrees_flags_a_bare_repo
      repo = temp_git_repo("app", origin: true)
      assert(Git.worktrees("#{repo}.git").any? { |w| w[:bare] }, "bare clone reports bare: true")
    end

    def test_current_branch
      assert_equal "main", Git.current_branch(temp_git_repo)
    end

    def test_fetch_base_with_a_timeout_succeeds_on_a_fast_remote
      assert Git.fetch_base(temp_git_repo("proj", origin: true), "origin/main", timeout: 10)
    end

    # A stalled remote (a hung ssh, a dead network) must not pin a background build: past
    # the timeout the fetch is killed and the caller builds off the last fetch.
    def test_fetch_base_gives_up_on_a_stalled_remote_at_its_timeout
      repo = temp_git_repo("proj")
      git(repo, "remote", "add", "slow", "ssh://example.invalid/x.git")
      # Stands in for an ssh that never answers. `#` swallows the host + command git
      # appends; a bare `sleep 3` fails on those args at once and never stalls.
      ENV["GIT_SSH_COMMAND"] = "sleep 3 #"
      started = Time.now
      refute Git.fetch_base(repo, "slow/main", timeout: 0.5)
      elapsed = Time.now - started
      assert_operator elapsed, :>=, 0.5, "waited for the timeout, not a fast failure"
      assert_operator elapsed, :<, 2.5, "killed at the timeout, not after the stall"
    ensure
      ENV.delete("GIT_SSH_COMMAND")
    end

    # Generated by /ship coverage audit.
    # Value: protects=upgrade's ssh BatchMode reaching the clone's fetch; fails_when=fetch_base
    # drops its env: argument; why_new=upgrade tests stub fetch_base, so the spawn env was
    # never checked; seam=none; no_claim=ssh's own BatchMode behavior
    def test_fetch_base_runs_git_with_the_given_env
      repo = temp_git_repo("proj")
      git(repo, "remote", "add", "slow", "ssh://example.invalid/x.git")
      marker = path("ssh-ran")
      ENV.delete("GIT_SSH_COMMAND") # the env argument alone must pick the ssh
      refute Git.fetch_base(repo, "slow/main", timeout: 5, env: { "GIT_SSH_COMMAND" => "touch #{marker}; exit 1 #" })
      assert File.exist?(marker), "git ran the env's ssh, not the default"
    end

    def test_dirty_is_false_when_clean_true_with_changes
      repo = temp_git_repo
      refute Git.dirty?(repo)
      File.write(File.join(repo, "new.txt"), "x")
      assert Git.dirty?(repo)
    end

    # clean? is the fail-CLOSED twin used by the delete force-confirm.
    def test_clean_true_only_when_confirmed_clean
      repo = temp_git_repo
      assert Git.clean?(repo)
      File.write(File.join(repo, "new.txt"), "x")
      refute Git.clean?(repo), "an untracked file makes it not clean"
    end

    # The point of the fail-closed twin: an undeterminable status (not a repo / git
    # errored) is NOT clean, so the destructive delete prompts to force rather than
    # silently skipping the guard — unlike dirty?, which reads a git error as "clean".
    # Value: protects=a new untracked file counts as a change even when the user's git config
    # hides untracked files from status; fails_when=clean? runs a bare `status --porcelain`;
    # why_new=ship 8 Codex adversarial (a failed create force-removed such a draft); seam=none
    def test_clean_sees_untracked_files_even_when_status_hides_them
      repo = temp_git_repo
      git(repo, "config", "status.showUntrackedFiles", "no")
      File.write(File.join(repo, "draft.txt"), "x")
      refute Git.clean?(repo)
    end

    def test_clean_is_false_when_status_cannot_be_determined
      refute Git.clean?(path("notarepo")), "git error ⇒ not clean (fail-closed)"
      assert Git.dirty?(path("notarepo")) == false, "dirty? stays fail-open (reads as clean)"
    end

    # Value: protects=a status line naming a file whose name isn't UTF-8 (Linux, with
    # core.quotePath=false) reads as dirty, never raises out of the rollback that relies on
    # clean?; fails_when=either check strips the UTF-8-tagged text; why_new=ship 7 red team;
    # seam=Git.capture (macOS won't create such a name)
    def test_clean_and_dirty_read_a_non_utf8_status_as_changes
      repo = temp_git_repo
      status = ->(*) { `true`; "?? caf\xE9".dup.force_encoding(Encoding::UTF_8) }
      stub_method(Git, :capture, status) do
        refute Git.clean?(repo)
        assert Git.dirty?(repo)
      end
    end

    # A fully-ignored heavy dir (node_modules) isn't dirty, so the check both matches
    # what `git worktree remove` allowed AND stays fast (porcelain skips ignored dirs).
    def test_clean_ignores_gitignored_dirs
      repo = temp_git_repo
      File.write(File.join(repo, ".gitignore"), "node_modules/\n")
      git(repo, "add", ".gitignore")
      git(repo, "commit", "-qm", "ignore")
      FileUtils.mkdir_p(File.join(repo, "node_modules"))
      File.write(File.join(repo, "node_modules", "x"), "y")
      assert Git.clean?(repo), "an ignored dir doesn't make the worktree dirty"
    end

    def test_branch_history_reads_checkout_reflog_newest_first
      repo = temp_git_repo
      git(repo, "checkout", "-q", "-b", "feature")
      git(repo, "checkout", "-q", "main")
      hist = Git.branch_history(repo)
      assert_includes hist, "feature"
      assert_includes hist, "main"
      assert_equal "main", hist.first, "the most recent checkout target comes first"
    end

    def test_branch_history_strict_is_nil_when_the_git_dir_cannot_be_read
      FileUtils.mkdir_p(path("not-a-repo"))
      assert_nil Git.branch_history(path("not-a-repo"), strict: true)
      assert_equal [], Git.branch_history(path("not-a-repo"))
      assert_equal [], Git.branch_history(path("removed-by-hand"), strict: true), "a missing folder has no rows"
    end

    # The Sidebar passes a per-process cache so a reload that finds the reflog
    # unchanged skips the rev-parse subprocess AND the re-parse. Prove the hit path
    # by poisoning the cached parse: an unchanged reflog must return the poison,
    # i.e. it didn't read the file again.
    def test_branch_history_returns_the_cache_when_the_reflog_is_unchanged
      repo = temp_git_repo
      git(repo, "checkout", "-q", "-b", "feature")
      git(repo, "checkout", "-q", "main")
      cache = {}
      Git.branch_history(repo, cache: cache) # populate
      gitdir, mtime, = cache[repo]
      cache[repo] = [gitdir, mtime, ["SENTINEL"]]
      assert_equal ["SENTINEL"], Git.branch_history(repo, cache: cache),
                   "an unchanged reflog returns the cached parse, not a fresh read"
    end

    # A new checkout appends to logs/HEAD, bumping its mtime — the cache key — so the
    # entry invalidates and the history is re-parsed.
    def test_branch_history_reparses_when_the_reflog_mtime_changes
      repo = temp_git_repo
      git(repo, "checkout", "-q", "-b", "feature")
      git(repo, "checkout", "-q", "main")
      cache = {}
      Git.branch_history(repo, cache: cache)
      gitdir, = cache[repo]
      cache[repo] = [gitdir, Time.at(0), ["STALE"]] # force a mtime mismatch
      hist = Git.branch_history(repo, cache: cache)
      assert_includes hist, "feature", "a changed reflog mtime invalidates the cache and re-parses"
      refute_includes hist, "STALE"
    end

    # Value: protects=a live cap change takes effect with the reflog untouched; fails_when=the
    # memo holds a capped list, so a sidebar keeps the old rows until the next checkout;
    # why_new=the cache tests above never change the limit; seam=none; no_claim=none beyond
    # protects
    def test_branch_history_applies_a_changed_limit_to_the_memo
      repo = temp_git_repo
      (1..12).each { |i| git(repo, "checkout", "-q", "-b", "b#{i}") }
      cache = {}
      assert_equal 8, Git.branch_history(repo, limit: 8, cache: cache).size
      assert_equal (3..12).map { |i| "b#{i}" }.reverse, Git.branch_history(repo, limit: 10, cache: cache),
                   "newest first, and the oldest beyond the limit drop"
      gitdir, mtime, = cache[repo]
      cache[repo] = [gitdir, mtime, %w[s1 s2 s3]]
      assert_equal %w[s1 s2], Git.branch_history(repo, limit: 2, cache: cache), "a new limit needs no reparse"
    end

    # Value: protects=a deleted branch leaves the list with the reflog untouched, and the cap
    # counts what's left; fails_when=the memo holds the block's result, or the limit applies
    # before the block; why_new=no test passes a block; seam=none
    def test_branch_history_runs_its_block_on_every_call_and_caps_what_is_left
      repo = temp_git_repo
      (1..4).each { |i| git(repo, "checkout", "-q", "-b", "b#{i}") }
      cache = {}
      local = -> { Git.local_branches(repo) }
      list = -> { Git.branch_history(repo, limit: 2, cache: cache) { |b| local.call.include?(b) } }
      assert_equal %w[b4 b3], list.call

      git(repo, "branch", "-D", "b3")
      assert_equal %w[b4 b2], list.call, "the next live branch takes the deleted one's slot"
    end

    # Value: protects=the sidebar from a commit subject in another encoding; fails_when=the
    # parse matches a line that isn't valid UTF-8 (it raises); why_new=every other reflog is
    # ASCII; seam=none (the line is appended by hand)
    def test_branch_history_skips_a_line_that_is_not_valid_utf8
      repo = temp_git_repo
      git(repo, "checkout", "-q", "-b", "feature")
      File.open(File.join(repo, ".git", "logs", "HEAD"), "ab") { |f| f << "0 0 a <a> 0 +0\tcommit: caf\xE9\n".b }
      assert_equal %w[feature main], Git.branch_history(repo)
    end

    # Value: protects=a long-lived sidebar's branch rows when a deleted workspace's path is reused under another admin dir; fails_when=a cached gitdir with no logs/HEAD is trusted instead of resolved again; why_new=the tests above keep one worktree at its path; seam=none (real git worktrees); no_claim=a cached gitdir that is still alive but now belongs to another worktree
    def test_branch_history_resolves_again_when_a_new_worktree_takes_the_path
      repo = temp_git_repo
      reused = path("reused")
      git(repo, "worktree", "add", "-q", "-b", "old-first", reused)
      git(reused, "checkout", "-q", "-b", "old-second")
      cache = {}
      assert_equal %w[old-second old-first], Git.branch_history(reused, cache: cache)
      old_gitdir = cache[reused][0]

      git(repo, "worktree", "remove", reused)
      elsewhere = path("elsewhere")
      git(repo, "worktree", "add", "-q", "-b", "new-first", elsewhere)
      git(elsewhere, "checkout", "-q", "-b", "new-second")
      git(repo, "worktree", "move", elsewhere, reused)

      new_gitdir = git(reused, "rev-parse", "--absolute-git-dir").strip
      refute_equal old_gitdir, new_gitdir, "the new worktree must sit under a different admin dir"
      assert_equal %w[new-second new-first], Git.branch_history(reused, cache: cache)
      assert_equal new_gitdir, cache[reused][0], "refresh_diffs and warm_fingerprint read the healed gitdir"
    end

    # Value: protects=refresh_diffs' compute-once gate, which needs the entry to outlive a missing reflog; fails_when=a failed re-resolve deletes or overwrites the entry; why_new=the test above only reaches a re-resolve that succeeds; seam=none (real git worktrees); no_claim=what refresh_diffs paints
    def test_branch_history_keeps_the_entry_when_resolving_again_finds_no_reflog
      repo = temp_git_repo
      wt = path("wt")
      git(repo, "worktree", "add", "-q", "-b", "first", wt)
      git(wt, "checkout", "-q", "-b", "second")
      cache = {}
      Git.branch_history(wt, cache: cache)
      entry = cache[wt]

      File.delete(File.join(entry[0], "logs", "HEAD")) # a live worktree with no reflog
      assert_empty Git.branch_history(wt, cache: cache)
      assert_equal entry, cache[wt]

      FileUtils.rm_rf(wt) # no worktree at all: rev-parse prints nothing
      assert_empty Git.branch_history(wt, cache: cache)
      assert_equal entry, cache[wt]
    end

    # A detached-HEAD checkout records the commit-ish (full or abbreviated SHA) in
    # the reflog `to` token; it must not surface as a branch row. Covers the #21
    # regression (abbreviated SHA) plus the 4-char and full-SHA cases — the latter
    # two pin both ends of the filter on the line we changed.
    def test_branch_history_excludes_detached_sha_checkouts
      repo = temp_git_repo
      full = git(repo, "rev-parse", "HEAD").strip
      short = git(repo, "rev-parse", "--short=7", "HEAD").strip
      four = full[0, 4] # git's minimum abbreviation; unique in a one-commit repo
      [short, four, full].each do |sha|
        git(repo, "checkout", "-q", sha) # detached HEAD at a SHA
        git(repo, "checkout", "-q", "main")
      end
      hist = Git.branch_history(repo)
      refute_includes hist, short, "abbreviated (7-char) detached SHA is not a branch"
      refute_includes hist, four, "abbreviated (4-char) detached SHA is not a branch"
      refute_includes hist, full, "full SHA detached checkout is not a branch"
      assert_includes hist, "main"
    end

    # The inverse of the SHA filter: a real branch whose name happens to be hex
    # (the failure mode of a naive length regex) must still appear. "abc" sits
    # below the 4-char floor; "deadbeef" exercises the OID-prefix discrimination.
    def test_branch_history_keeps_hex_named_branches
      repo = temp_git_repo
      git(repo, "checkout", "-q", "-b", "abc") # 3 hex chars, below the abbrev floor
      git(repo, "checkout", "-q", "main")
      git(repo, "checkout", "-q", "-b", "deadbeef") # 8 hex chars, looks like a SHA
      git(repo, "checkout", "-q", "main")
      hist = Git.branch_history(repo)
      assert_includes hist, "abc", "a short hex branch name is still a branch"
      assert_includes hist, "deadbeef", "a real hex-named branch is not mistaken for a SHA"
    end

    # The OID-prefix filter is hash-agnostic; prove it on SHA-256. Skipped (not
    # failed) on git builds that lack the object format.
    def test_branch_history_excludes_sha256_detached_checkout
      repo = begin
        temp_git_repo("sha256repo", object_format: "sha256")
      rescue RuntimeError
        skip "git lacks sha256 object format"
      end
      short = git(repo, "rev-parse", "--short=12", "HEAD").strip
      git(repo, "checkout", "-q", short)
      git(repo, "checkout", "-q", "main")
      refute_includes Git.branch_history(repo), short, "sha256 abbreviated detached checkout is not a branch"
    end

    # The bug this whole feature exists to avoid: a branch you only ever moved AWAY
    # from — including the one a worktree was BORN on (which has no "moving to" line
    # of its own) — must still appear. To-only parsing dropped it, so a worktree that
    # cut a second branch in place showed only the new branch, never the first.
    def test_branch_history_includes_a_branch_only_ever_moved_from
      repo = temp_git_repo # born on main
      git(repo, "checkout", "-q", "-b", "feature") # main -> feature; main is only a "from"
      hist = Git.branch_history(repo)
      assert_includes hist, "feature"
      assert_includes hist, "main", "the born-on branch (only ever a 'from') still appears"
      assert_equal "feature", hist.first, "the branch moved TO is still newest-first"
    end

    # The mirror of the detached-`to` filter: a detached SHA in the `from` position
    # (you moved away from a detached HEAD) is filtered against the OLD oid, not the new.
    def test_branch_history_excludes_a_detached_sha_in_the_from_position
      repo = temp_git_repo
      short = git(repo, "rev-parse", "--short=7", "HEAD").strip
      git(repo, "checkout", "-q", short)           # detach at SHA
      git(repo, "checkout", "-q", "-b", "feature") # short -> feature; 'short' is now the "from"
      hist = Git.branch_history(repo)
      refute_includes hist, short, "a detached SHA moved-from is not a branch"
      assert_includes hist, "feature"
      assert_includes hist, "main"
    end

    # A HEAD-relative detached spelling (HEAD~1, HEAD@{2}, main^) is recorded by name
    # in the reflog `to` token but is not a local branch — the branch-name-illegal
    # character guard drops it. (Tags / remote-refs are valid branch spellings and
    # still slip through; that's a known, accepted limitation.)
    def test_branch_history_excludes_head_relative_detached_checkouts
      repo = temp_git_repo
      git(repo, "commit", "--allow-empty", "-q", "-m", "c2") # need a parent for HEAD~1
      git(repo, "checkout", "-q", "HEAD~1")        # detach onto HEAD~1 by name
      git(repo, "checkout", "-q", "-b", "feature")
      hist = Git.branch_history(repo)
      refute_includes hist, "HEAD~1", "a HEAD-relative detached spelling is not a branch"
      assert_includes hist, "feature"
      assert_includes hist, "main"
    end

    # The guard path: a repo with no checkout reflog (a fresh init has no
    # logs/HEAD at all) yields no branches instead of raising.
    def test_branch_history_empty_without_checkout_reflog
      repo = path("freshrepo")
      FileUtils.mkdir_p(repo)
      git(repo, "init", "-q", "-b", "main") # no commits → no logs/HEAD
      assert_empty Git.branch_history(repo)
    end

    def test_remote_head_with_and_without_origin
      assert_equal "origin/main", Git.remote_head(temp_git_repo("withremote", origin: true))
      assert_nil Git.remote_head(temp_git_repo("noremote"))
    end

    # --- init: create a brand-new repo (create-new-repo feature) --------------

    # A fresh repo must be immediately worktree-able: the empty initial commit
    # births HEAD so `git worktree add` (and thus `n`) works — a bare `git init`
    # leaves an unborn HEAD and worktree add fails. Seed an identity in the
    # walled-off global so the commit is deterministic, not reliant on git's
    # author auto-derivation (which fails on some runners).
    def test_init_creates_a_worktree_able_repo
      git(nil, "config", "--global", "user.email", "test@example.com")
      git(nil, "config", "--global", "user.name", "Switchboard Test")
      dest = path("fresh")
      assert Git.init(dest), "init succeeds"
      assert Git.toplevel(dest), "dest is a git repo"
      refute_empty Git.current_branch(dest), "HEAD is born, not unborn"
      git(dest, "worktree", "add", "-q", path("wt"), "-b", "feat") # the whole point
      assert_equal "feat", Git.current_branch(path("wt"))
    end

    # init is atomic: if the commit fails (here forced via useConfigOnly + no
    # identity, so git can't auto-derive one), dest is removed so a same-name
    # retry isn't blocked by a half-made repo.
    def test_init_cleans_up_when_the_commit_fails
      File.write(path("gitconfig"), "[user]\n\tuseConfigOnly = true\n")
      dest = path("doomed")
      refute Git.init(dest), "init reports failure when the commit can't be made"
      refute File.exist?(dest), "the half-made repo is cleaned up"
    end

    def test_ahead_behind_counts_relative_to_base
      repo = temp_git_repo("app", origin: true)
      assert_equal [0, 0], Git.ahead_behind(repo, "origin/main")
      git(repo, "commit", "--allow-empty", "-q", "-m", "ahead")
      assert_equal [1, 0], Git.ahead_behind(repo, "origin/main")
    end

    # --- diff counts (issue #79) ---------------------------------------------

    def test_diff_counts_sums_additions_and_deletions_vs_base
      repo = temp_git_repo("app", origin: true) # seed: README.md = "seed\n"
      assert_equal [0, 0], Git.diff_counts(repo, "origin/main"), "nothing ahead of base"
      File.write(File.join(repo, "README.md"), "one\ntwo\nthree\n") # -1 seed, +3 lines
      File.write(File.join(repo, "new.txt"), "x\n")                 # +1
      git(repo, "add", "-A")
      git(repo, "commit", "-q", "-m", "work")
      assert_equal [4, 1], Git.diff_counts(repo, "origin/main")
    end

    def test_diff_counts_blank_base_is_zero
      assert_equal [0, 0], Git.diff_counts(temp_git_repo, nil)
      assert_equal [0, 0], Git.diff_counts(temp_git_repo("empty"), "")
    end

    # The branch-row case: count an arbitrary branch (not HEAD) vs base, from any checkout.
    def test_diff_counts_for_an_arbitrary_ref
      repo = temp_git_repo("app", origin: true)
      git(repo, "checkout", "-q", "-b", "feat")
      File.write(File.join(repo, "g.txt"), "x\ny\n")
      git(repo, "add", "-A")
      git(repo, "commit", "-q", "-m", "feat")
      git(repo, "checkout", "-q", "main")
      assert_equal [2, 0], Git.diff_counts(repo, "origin/main", "feat")
    end

    def test_sum_numstat_parses_columns_and_skips_binary
      assert_equal [711, 34], Git.sum_numstat("700\t30\ta.rb\n11\t4\tb.rb\n")
      assert_equal [5, 0], Git.sum_numstat("5\t0\tonly_adds.rb\n")
      assert_equal [0, 9], Git.sum_numstat("0\t9\tonly_dels.rb\n")
      assert_equal [0, 0], Git.sum_numstat("-\t-\timage.png\n"), "binary rows fall out via to_i"
      assert_equal [0, 0], Git.sum_numstat(""), "empty diff"
    end

    # Pr.repo_slug is a git-shelling helper, so it lives with the other real-repo
    # tests. No network — we only set the remote URL.
    def test_repo_slug_from_origin_url
      repo = temp_git_repo("app")
      git(repo, "remote", "add", "origin", "git@github.com:wvmitchell/switchboard.git")
      assert_equal "wvmitchell/switchboard", Pr.repo_slug(repo)
    end

    def test_repo_slug_nil_without_origin
      assert_nil Pr.repo_slug(temp_git_repo("noremote"))
    end

    # --- branch sync helpers (#94) -------------------------------------------

    # rename_branch renames a branch checked out in a LINKED worktree (not a stub):
    # the worktree must end up on the new branch.
    def test_rename_branch_renames_a_worktree_checked_out_branch
      repo = temp_git_repo("app")
      wt = path("wt")
      git(repo, "worktree", "add", "-q", wt, "-b", "old")
      assert Git.rename_branch(repo, "old", "feature/new")
      assert_equal "feature/new", Git.current_branch(wt), "the worktree follows the rename"
    end

    def test_rename_branch_refuses_when_the_target_exists
      repo = temp_git_repo("app")
      git(repo, "branch", "taken")
      git(repo, "worktree", "add", "-q", path("wt"), "-b", "old")
      refute Git.rename_branch(repo, "old", "taken"), "-m fails into an existing branch"
      assert Git.branch_exists?(repo, "old"), "the source branch is untouched on refusal"
    end

    # Value: protects=the rollback's proof of ownership — a base that won't resolve is nil, never
    # a non-sha string; fails_when=rev_parse drops --verify/^{commit} or the exit check (git echoes
    # an unresolved arg to stdout); why_new=undo_add tests only pass a resolvable "main"; seam=none
    def test_rev_parse_names_a_commit_or_nil
      repo = temp_git_repo("app")
      git(repo, "tag", "-a", "-m", "annotated", "v1")
      head = git(repo, "rev-parse", "HEAD").strip
      assert_equal head, Git.rev_parse(repo, "main")
      assert_equal head, Git.rev_parse(repo, "v1"), "an annotated tag peels to its commit"
      assert_nil Git.rev_parse(repo, "no-such-ref")
      assert_nil Git.rev_parse(repo, "")
      assert_nil Git.rev_parse(repo, nil)
    end

    def test_branch_exists
      repo = temp_git_repo("app")
      git(repo, "branch", "here")
      assert Git.branch_exists?(repo, "here")
      refute Git.branch_exists?(repo, "absent")
    end

    def test_valid_branch_name
      assert Git.valid_branch_name?("feature/auth")
      refute Git.valid_branch_name?("foo..bar"), "git rejects double-dot"
      refute Git.valid_branch_name?("foo.lock"), "git rejects a .lock suffix"
      refute Git.valid_branch_name?(""), "blank is not valid"
    end

    # pushed? arm 1 — a remote-tracking ref: a --no-track branch off origin/main is
    # NOT pushed, and becomes so after a push to the (local, offline) bare origin.
    def test_pushed_via_remote_tracking_ref
      repo = temp_git_repo("app", origin: true)
      git(repo, "worktree", "add", "--no-track", "-b", "feat", path("wt"), "origin/main")
      refute Git.pushed?(repo, "feat"), "a --no-track branch off origin/main is not pushed"

      git(repo, "push", "-q", "origin", "feat") # offline: pushes to the local bare clone
      assert Git.pushed?(repo, "feat"), "a remote-tracking ref now exists"
    end

    # pushed? arm 2 — a configured upstream with NO remote-tracking ref (a stale/
    # set-upstream case): the @{upstream} arm catches it. This is why Creator uses
    # --no-track (else a fresh branch would carry origin/main as upstream here).
    def test_pushed_via_configured_upstream
      repo = temp_git_repo("app")
      git(repo, "branch", "feat")
      refute Git.tracking_upstream?(repo, "feat"), "no upstream yet"
      refute Git.pushed?(repo, "feat")

      git(repo, "branch", "--set-upstream-to=main", "feat") # upstream config, no remote ref
      assert Git.tracking_upstream?(repo, "feat")
      assert Git.pushed?(repo, "feat"), "a configured @{upstream} counts as tracked"
    end

    # --- delete's helpers ---------------------------------------------------------

    # Value: protects=delete's unpushed check counts commits on neither the base nor a
    # remote, and every commit with neither; fails_when=a base or remote is ignored;
    # why_new=delete preflight; seam=none
    def test_unique_commits
      repo = temp_git_repo("app", origin: true)
      git(repo, "checkout", "-q", "-b", "work")
      File.write(File.join(repo, "a"), "x")
      git(repo, "add", "-A")
      git(repo, "commit", "-q", "-m", "a")
      sha = Git.rev_parse(repo, "work")
      assert_equal 1, Git.unique_commits(repo, sha, "main")
      git(repo, "push", "-q", "origin", "work")
      assert_equal 0, Git.unique_commits(repo, sha, "main")
      assert_equal 0, Git.unique_commits(repo, Git.rev_parse(repo, "main"), "main")
      bare = temp_git_repo("solo")
      assert_equal 1, Git.unique_commits(bare, Git.rev_parse(bare, "main"), nil), "no base, no remote: every commit counts"
      assert_nil Git.unique_commits(repo, "0" * 40, "main")
    end

    # Value: protects=an unforced removal refuses an untracked file even when the user hides
    # untracked files, and a submodule refusal is recognized; fails_when=the -c flag stops
    # reaching git's check; why_new=delete's unforced removal; seam=none
    def test_unforced_removal_refuses_hidden_untracked_files_and_names_submodules
      repo = temp_git_repo("app")
      wt = path("wt")
      git(repo, "worktree", "add", "-q", "-b", "w", wt)
      git(repo, "config", "status.showUntrackedFiles", "no")
      File.write(File.join(wt, "new.txt"), "x")
      ok, err = Git.remove_worktree_reporting(repo, wt)
      refute ok
      assert_includes err, "--force"
      assert File.exist?(File.join(wt, "new.txt"))

      sub = temp_git_repo("sub")
      git(wt, "-c", "protocol.file.allow=always", "submodule", "add", "-q", sub, "sub")
      git(wt, "commit", "-q", "-am", "sub")
      File.delete(File.join(wt, "new.txt"))
      ok, err = Git.remove_worktree_reporting(repo, wt)
      refute ok
      assert_match Git::SUBMODULE_REFUSAL, err
      assert Git.remove_worktree_reporting(repo, wt, force: true).first
    end
  end
end
