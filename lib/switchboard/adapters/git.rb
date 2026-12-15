# frozen_string_literal: true

require "open3"

require "shellwords"
require "fileutils"
require_relative "../support/process_identity"

module Switchboard
  # Git is the source of truth for what worktrees exist and what they contain.
  module Git
    module_function

    FETCH_DEADLINE = 60 # a stalled best-effort fetch (workspace build, clone upgrade check) gives up

    # All worktrees registered against a repo, parsed from porcelain output. `strict:` is for
    # callers deciding what's safe to destroy: nil unless git listed them all readably (a
    # failed run reads as an empty list, and a skipped path could hold any branch).
    def worktrees(repo, strict: false)
      out = capture(repo, "worktree", "list", "--porcelain")
      return nil if strict && (!$?&.success? || undecodable?(out))

      parse_worktrees(out)
    end

    def parse_worktrees(out)
      # Split as bytes, then skip a worktree whose path isn't valid UTF-8 (Linux only;
      # macOS can't hold one): passed on as binary it would raise in every compare
      # against a UTF-8 path, so it's left out rather than crash the tree.
      out.b.split("\n\n").filter_map do |block|
        block.force_encoding(Encoding::UTF_8)
        next unless block.valid_encoding?

        h = {}
        block.each_line do |line|
          key, _, val = line.strip.partition(" ")
          h[key] = val unless key.empty?
        end
        next if h["worktree"].nil?

        {
          path: h["worktree"],
          branch: h["branch"]&.sub("refs/heads/", ""),
          bare: h.key?("bare")
        }
      end
    end

    # Does this porcelain listing hold an entry worktrees skips (its path isn't valid UTF-8)?
    # Display can live without it; deciding what's safe to destroy can't (strict: is nil).
    def undecodable?(porcelain)
      porcelain.b.split("\n\n").any? { |block| !block.force_encoding(Encoding::UTF_8).valid_encoding? }
    end

    def dirty?(worktree)
      !capture(worktree, "status", "--porcelain").b.strip.empty? # bytes: a non-UTF-8 name can't raise
    end

    # Fail-CLOSED clean check for the destructive delete path: true ONLY when
    # `git status` runs cleanly AND reports nothing. `dirty?` above is deliberately
    # fail-OPEN (capture swallows the exit status, so a git error reads as ""), which
    # is right for the render path — a transient error must not flag a workspace dirty
    # — but WRONG for gating a force-delete confirm: an undeterminable state ("git
    # status failed") would read as clean and skip the "you have uncommitted changes"
    # prompt. So here a non-zero exit ⇒ not clean ⇒ the caller prompts to force. Still
    # fast: porcelain skips fully-ignored dirs, so a huge node_modules doesn't stall.
    # The flags override a user's status.showUntrackedFiles=no / submodule ignores, which
    # would read a tree holding new files as clean.
    def clean?(worktree)
      out = capture(worktree, "status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none")
      ok = $?&.success? # set by capture's backtick; grab before anything else runs
      !!ok && out.b.strip.empty?
    end

    # Best-effort refresh so a base ref like origin/main is current before we
    # branch a new worktree from it. Fetches the remote the base lives on
    # (origin for origin/main) when that's a real remote; else the default.
    # No credential prompt (GIT_TERMINAL_PROMPT=0; the worker has no tty for ssh's own
    # prompt either) and killed past `timeout:` — the caller builds off the last fetch
    # either way. Your ssh config (core.sshCommand, agent) still applies.
    def fetch_base(repo, base, timeout:, env: {})
      remote = base.to_s.split("/").first
      args = ["git", "-C", repo, "fetch", "--quiet"]
      args << remote if remote && remotes(repo).include?(remote)
      pid = Process.spawn({ "GIT_TERMINAL_PROMPT" => "0" }.merge(env), *args,
                          in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
      status = ProcessIdentity.wait_within(pid, timeout)
      return status.success? if status

      ProcessIdentity.terminate_group(pid) # git and its ssh/credential helpers
      false
    rescue SystemCallError
      false
    end

    def remotes(repo)
      `git -C #{Shellwords.escape(repo)} remote 2>/dev/null`.split
    end

    # The repo root for a path (resolving up from a subdir), or nil if the path
    # isn't inside a git working tree. Used to validate "register this dir".
    # Nil inside a folder project in that repo too: git would answer for the repo around it.
    def toplevel(path)
      return nil unless File.directory?(path)

      top = capture(path, "rev-parse", "--show-toplevel").strip
      return nil if top.empty? || FolderMarkers.inside?(path, upto: top)

      top
    end

    # The remote's default branch as a base ref (e.g. "origin/main"), read from
    # the local origin/HEAD symref — set by clone, so it's reliable for fresh
    # clones. nil when unset (caller falls back to the global base).
    def remote_head(repo)
      ref = capture(repo, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD").strip
      ref.empty? ? nil : ref.sub(%r{\Arefs/remotes/}, "")
    end

    # Clone a repo to dest (quiet; output captured so it never corrupts the sidebar TUI).
    # `--` guards against a URL that looks like a flag. Returns [ok, git's first stderr
    # line]: the line says why (auth, network, a bad URL); the caller redacts it.
    # Git's own HTTPS credential prompt is off (a credential helper still answers); ssh can
    # still ask on the terminal. stderr is read only up to CLONE_ERR_BYTES, and only whole
    # lines are kept, so a cut never splits a URL before its credentials are redacted.
    CLONE_ERR_BYTES = 4096

    def clone(url, dest)
      reader, writer = IO.pipe
      pid = Process.spawn({ "GIT_TERMINAL_PROMPT" => "0", "GCM_INTERACTIVE" => "never" },
                          "git", "clone", "--quiet", "--", url.to_s, dest.to_s, in: File::NULL, out: File::NULL, err: writer)
      writer.close
      head = reader.read(CLONE_ERR_BYTES).to_s
      nil while reader.read(65_536)
      ok = Process.wait2(pid).last.success?
      pid = nil
      [ok, head.lines.select { |l| l.end_with?("\n") }.map(&:strip).reject(&:empty?).first]
    rescue SystemCallError, IOError => e
      [false, e.message]
    ensure
      [reader, writer].each { |io| io&.close unless io&.closed? }
      Process.wait(pid) if pid rescue nil # rubocop:disable Style/RescueModifier
    end

    # Create a fresh repo at dest with an initial (empty) commit, so it's
    # immediately worktree-able — `git worktree add` refuses an unborn HEAD, so a
    # bare `git init` would leave `n` (Creator branches off the recorded base)
    # broken. No `-b`: honor the user's init.defaultBranch (register derives the
    # base from current_branch, whatever it is). --no-gpg-sign/--no-verify keep a
    # global signing key or a pre-commit hook from failing the synthetic commit.
    # Atomic: clean dest on any failure so a same-name retry isn't blocked by a
    # half-made repo. Output swallowed like clone.
    def init(dest)
      dest = dest.to_s
      ok = system("git", "init", "--quiet", dest, out: File::NULL, err: File::NULL) &&
           system("git", "-C", dest, "commit", "--quiet", "--allow-empty",
                  "--no-gpg-sign", "--no-verify", "-m", "Initial commit",
                  out: File::NULL, err: File::NULL)
      FileUtils.remove_entry(dest, true) unless ok
      ok
    end

    # Remove a worktree. Without force, git refuses if it's dirty (returns false
    # so the caller can ask before forcing).
    # `locked:` adds the second --force git needs for a locked tree (an add killed
    # mid-checkout leaves its "initializing" lock behind).
    def remove_worktree(repo, path, force: false, locked: false)
      # Unforced, git refuses a tree with changes; untracked files count even when the user's
      # status.showUntrackedFiles=no would hide them (git then deletes them without a word).
      args = ["git", "-c", "status.showUntrackedFiles=all", "-C", repo, "worktree", "remove"]
      args << "--force" if force
      args << "--force" if force && locked
      args << path
      system(*args, out: File::NULL, err: File::NULL)
    end

    # `git worktree remove`, with git's own stderr for the caller to show or match: [ok, err].
    # Unforced, git refuses a tree with changes (untracked files counted, whatever the user's
    # status.showUntrackedFiles says) or with initialized submodules.
    def remove_worktree_reporting(repo, path, force: false, locked: false)
      args = ["git", "-c", "status.showUntrackedFiles=all", "-C", repo, "worktree", "remove"]
      args << "--force" if force
      args << "--force" if force && locked
      _out, err, status = Open3.capture3(*args, path)
      [status.success?, err.to_s.scrub]
    rescue SystemCallError => e
      [false, e.message]
    end

    SUBMODULE_REFUSAL = /submodule/i

    # Commits on `sha` that are on neither `base` (when it resolves) nor any remote-tracking
    # ref. With neither, every commit counts. nil when git couldn't say.
    def unique_commits(repo, sha, base)
      args = ["rev-list", "--count", sha, "--not", "--remotes"]
      args << base if base && rev_parse(repo, base)
      out = capture(repo, *args).strip
      $?&.success? && out.match?(/\A\d+\z/) ? out.to_i : nil
    end

    # Commits that only this worktree's own history can reach: its HEAD reflog and its
    # per-worktree refs (refs/worktree/*, refs/bisect/*) all live in its admin dir and go
    # with it. Counted against every remote, `base`, and every local branch except `leaving`
    # (the ones being deleted with it). nil when git couldn't say.
    def history_only_commits(worktree, repo, base, leaving)
      log = capture(worktree, "log", "-g", "--format=%H", "HEAD")
      return nil unless $?&.success?

      own = capture(worktree, "for-each-ref", "--format=%(objectname)", "refs/worktree", "refs/bisect")
      return nil unless $?&.success?

      tips = (log.split + own.split).uniq
      return 0 if tips.empty?

      keep = local_branches(repo) - leaving
      args = ["git", "-C", repo, "rev-list", "--count", "--stdin", "--not", "--remotes"]
      args << base if base && rev_parse(repo, base)
      out, status = Open3.capture2(*args, stdin_data: (tips + ["--not"] + keep.map { |b| "refs/heads/#{b}" }).join("\n") + "\n", err: File::NULL)
      status.success? && out.strip.match?(/\A\d+\z/) ? out.to_i : nil
    rescue SystemCallError
      nil
    end

    # Commits in this worktree's submodules (recursively) that no remote of theirs has, or
    # nil when git couldn't say. A linked worktree keeps its submodules' git data in its own
    # admin dir, so they go with it.
    def submodule_unpushed(worktree)
      return 0 unless File.exist?(File.join(worktree, ".gitmodules"))

      out = capture(worktree, "submodule", "foreach", "--quiet", "--recursive", "git rev-list --count --all --not --remotes")
      $?&.success? ? out.split.sum(&:to_i) : nil
    end

    # Ignored files and folders git would delete with the tree, top level first.
    def ignored_paths(worktree)
      out = capture(worktree, "status", "--porcelain", "--ignored=matching", "--untracked-files=normal")
      $?&.success? ? out.scrub.lines(chomp: true).select { |l| l.start_with?("!! ") }.map { |l| l[3..] } : []
    end

    # This worktree's HEAD commit, or nil when it can't be read.
    def head(worktree)
      rev_parse(worktree, "HEAD")
    end

    # The worktree's own admin dir (`.git/worktrees/<id>` for a linked tree), absolute.
    def admin_dir(worktree)
      out = capture(worktree, "rev-parse", "--absolute-git-dir").strip
      $?&.success? && !out.empty? ? out : nil
    end

    # When git created this linked worktree, in epoch seconds, or nil (a main checkout,
    # whose .git is a directory, or anything unreadable). A file read and a stat, never a
    # subprocess: the sidebar sorts by this on every rebuild and hooks build the same Model.
    # The admin dir's birthtime, else its `commondir`, which `worktree add` writes once (the
    # dir's own mtime moves with every HEAD update).
    def created_at(worktree)
      dotgit = File.join(worktree, ".git")
      return nil unless File.file?(dotgit)

      line = File.read(dotgit, 4096, encoding: Encoding::UTF_8).scrub[/\Agitdir:[ \t]*(.+?)[ \t]*$/, 1] or return nil
      admin = File.expand_path(line, worktree) # a relative gitdir (worktree.useRelativePaths)
      begin
        File.birthtime(admin).to_f
      rescue NotImplementedError
        File.mtime(File.join(admin, "commondir")).to_f
      end
    rescue StandardError, NotImplementedError
      nil
    end

    # `git status --porcelain` lines, or nil when status failed.
    def status_lines(worktree)
      out = capture(worktree, "--no-optional-locks", "status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none")
      $?&.success? ? out.scrub.lines(chomp: true) : nil
    end

    # The repository's shared git dir (where `worktrees/<id>` admin dirs live), absolute.
    def common_dir(repo)
      out = capture(repo, "rev-parse", "--path-format=absolute", "--git-common-dir").strip
      $?&.success? && File.directory?(out) ? out : nil
    end

    # Branches some worktree of `repo` is in the middle of rebasing (git keeps the name in
    # the rebase state, not in `worktree list`), or nil when the common dir can't be read.
    def rebasing_branches(repo)
      common = common_dir(repo) or return nil

      dirs = [common, *Dir.glob(File.join(common, "worktrees", "*"))]
      dirs.flat_map do |d|
        %w[rebase-merge rebase-apply].filter_map do |state|
          name = File.read(File.join(d, state, "head-name")).strip rescue next
          name.delete_prefix("refs/heads/")
        end
      end
    end

    # Delete a branch. Default -d is safe (refuses if unmerged → returns false,
    # branch kept, no commit loss). -D force-deletes.
    def delete_branch(repo, branch, force: false)
      return false if blank?(branch)

      system("git", "-C", repo, "branch", force ? "-D" : "-d", branch, out: File::NULL, err: File::NULL)
    end

    # Every name this worktree's own HEAD has moved between, newest first. Reflog subjects
    # aren't localized. Detached shas and renamed-away names come along: callers keep only
    # what still resolves as a branch. nil when the reflog can't be read, which isn't the
    # same as a worktree that never moved. A name that isn't valid UTF-8 is left out, not
    # repaired: repaired, it could match a different branch.
    def visited_branches(worktree)
      log = capture(worktree, "reflog", "show", "--format=%gs", "HEAD")
      return nil unless $?&.success?

      log.each_line.select(&:valid_encoding?).flat_map do |line|
        line.strip.match(/\Acheckout: moving from (\S+) to (\S+)\z/)&.captures.to_a.reverse
      end.uniq
    end

    # Every local branch, spelled the way git stores it. Empty when git can't say (nil with
    # `strict:`). Skips a name that isn't valid UTF-8, as visited_branches does.
    def local_branches(repo, strict: false)
      out = capture(repo, "for-each-ref", "--format=%(refname)", "refs/heads")
      return nil if strict && !$?&.success?

      lines = out.each_line(chomp: true)
      lines.select(&:valid_encoding?).map { |r| r.delete_prefix("refs/heads/") }
    end

    # Is `commit` contained in `ref`? False when either can't be read.
    def ancestor?(repo, commit, ref)
      system("git", "-C", repo, "merge-base", "--is-ancestor", commit, ref, out: File::NULL, err: File::NULL) == true
    end

    def current_branch(worktree)
      capture(worktree, "rev-parse", "--abbrev-ref", "HEAD").strip
    end

    # Rename a local branch in place (git branch -m). Works on a branch checked out
    # in a linked worktree — git updates that worktree's HEAD to the new name. We use
    # -m, never -M: -m REFUSES if the target already exists, so a collision can't
    # silently clobber another branch (callers pre-check + map that to :branch_exists).
    def rename_branch(repo, old, new)
      return false if blank?(old) || blank?(new)

      system("git", "-C", repo, "branch", "-m", old, new, out: File::NULL, err: File::NULL)
    end

    # The commit `ref` names, or nil when it doesn't resolve.
    def rev_parse(repo, ref)
      return nil if blank?(ref)

      out = capture(repo, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}").strip
      $?&.success? && !out.empty? ? out : nil
    end

    # Delete `branch` only while it still points at `sha` — one atomic step (update-ref's
    # old-value check), so a commit landing on it after the caller looked is never lost.
    # Unlike `branch -D` it won't refuse a branch checked out somewhere: callers check.
    def delete_branch_at(repo, branch, sha)
      return false if blank?(branch) || blank?(sha)

      # --no-deref: delete this exact ref, never the branch a symref (a hook's doing) points at.
      ok = system("git", "-C", repo, "update-ref", "--no-deref", "-d", "refs/heads/#{branch}", sha,
                  out: File::NULL, err: File::NULL)
      # `branch -D` drops the branch's config too; update-ref doesn't. An upstream a hook set
      # would otherwise ride along to the next branch cut under this name (--no-track keeps it).
      system("git", "-C", repo, "config", "--remove-section", "branch.#{branch}", out: File::NULL, err: File::NULL) if ok
      ok
    end

    # Why git has `worktree` locked: the reason as written ("" when none was given, or when it
    # couldn't be read whole), or nil when it isn't locked (or its admin dir can't be found).
    def lock_reason(worktree)
      gitdir = capture(worktree, "rev-parse", "--absolute-git-dir").b.strip # a path, any bytes
      return nil unless $?&.success? && !gitdir.empty?

      lock = File.join(gitdir, "locked")
      return nil unless File.file?(lock)

      # Free text, any bytes, any length: only a whole read can match git's own marker, so one
      # cut short (or unreadable) is someone's lock. Only git's own trailing newline is dropped.
      raw = File.binread(lock, 4097).to_s
      return "" if raw.bytesize > 4096

      raw.b.force_encoding(Encoding::UTF_8).scrub.delete_suffix("\n") # chomp would eat a \r too
    rescue StandardError
      ""
    end

    # A local branch by this name already exists. Used to pre-check a rename target
    # before moving anything, so a collision fails clean (nothing renamed/moved).
    def branch_exists?(repo, branch)
      return false if blank?(branch)

      system("git", "-C", repo, "show-ref", "--verify", "--quiet", "refs/heads/#{branch}",
             out: File::NULL, err: File::NULL)
    end

    # Whether git would accept `name` as a branch (git check-ref-format --branch).
    # Placeholder.sanitize keeps names git rejects (foo..bar, *.lock, trailing dots), so
    # a rename target must be validated against git, not just the filesystem.
    def valid_branch_name?(name)
      return false if blank?(name)

      system("git", "check-ref-format", "--branch", name, out: File::NULL, err: File::NULL)
    end

    # Whether `branch` looks PUSHED / tracked — the "renaming it would orphan a
    # remote branch or PR" signal that gates rename's branch-sync (#94). True when a
    # remote-tracking ref exists for it OR it has a configured upstream. We can't use
    # `@{upstream}` alone: `git worktree add -b feat origin/main` would set feat's
    # upstream to origin/main, marking every fresh worktree "pushed" — which is why
    # Creator cuts branches with `--no-track`, so a configured upstream means a real
    # `git push -u` / deliberate tracking, not the create-time default. Local-only
    # (no fetch — rename stays offline); a branch pushed from another clone and never
    # fetched here is the documented residual gap.
    def pushed?(repo, branch)
      return false if blank?(branch)

      remote_tracking_ref?(repo, branch) || tracking_upstream?(repo, branch)
    end

    # A remote-tracking ref (refs/remotes/<remote>/<branch>) exists — set by a push
    # (with or without -u) or a fetch. Checks every remote so a non-origin one counts.
    def remote_tracking_ref?(repo, branch)
      remotes(repo).any? do |remote|
        system("git", "-C", repo, "rev-parse", "--verify", "--quiet", "refs/remotes/#{remote}/#{branch}",
               out: File::NULL, err: File::NULL)
      end
    end

    # The branch has a configured upstream (`<branch>@{upstream}` resolves). Addressed
    # by name (not the current-branch-relative `@{upstream}`) so it's correct for any
    # worktree's branch. Empty (no upstream) ⇒ false.
    def tracking_upstream?(repo, branch)
      !capture(repo, "rev-parse", "--symbolic-full-name", "#{branch}@{upstream}").strip.empty?
    end

    # Every branch ever checked out in this worktree, newest first, deduped.
    # Read from the worktree's own HEAD reflog — the signal neither GUI uses.
    # The reflog outlives its branches, so a name here may be deleted; a caller that cares
    # gives a block, which keeps the names it's true for. `limit` then caps what's left, so
    # a dropped name never uses a slot.
    #
    # `cache` (optional, a Hash owned by the caller — the Sidebar, which persists
    # across reloads) memoizes per worktree so a reload that finds the reflog
    # unchanged skips BOTH the rev-parse subprocess and the re-parse. Keyed on
    # logs/HEAD mtime: a new checkout appends to the reflog (bumping mtime) and
    # invalidates the entry. It holds the whole parse, before the block and `limit`:
    # deleting a branch doesn't touch logs/HEAD, so a filtered entry would go stale. The
    # git-dir is remembered too, and resolved again if its reflog is gone: a new worktree
    # can take a deleted one's path under another admin dir. cache nil ⇒ no memo (every
    # call recomputes). `strict:` returns nil when an existing worktree's git
    # dir can't be read, rather than an empty history; a folder removed by hand renders no
    # rows, so its history is empty either way.
    def branch_history(worktree, limit: nil, cache: nil, strict: false)
      entry = cache && cache[worktree]
      entry = nil if entry && !File.exist?(File.join(entry[0], "logs", "HEAD"))
      # --absolute-git-dir, not --git-dir: the latter returns a relative ".git",
      # which would resolve logs/HEAD against the process cwd (one worktree) for
      # every row in the tree. Absolute makes it the worktree's own reflog.
      gitdir = entry ? entry[0] : capture(worktree, "rev-parse", "--absolute-git-dir").strip
      return nil if strict && gitdir.empty? && Dir.exist?(worktree)

      head_log = File.join(gitdir, "logs", "HEAD")
      return [] unless File.exist?(head_log)

      mtime = File.mtime(head_log)
      if entry && entry[1] == mtime
        branches = entry[2]
      else
        branches = parse_branch_history(head_log)
        cache[worktree] = [gitdir, mtime, branches] if cache
      end
      branches = branches.select { |branch| yield branch } if block_given?
      limit ? branches.first(limit) : branches
    end

    # The HEAD-reflog parse behind branch_history, split out so the cache wrapper
    # above stays readable. Newest first, deduped, detached-HEAD checkouts dropped.
    def parse_branch_history(head_log)
      seen = {}
      File.readlines(head_log).reverse_each do |line|
        next unless line.valid_encoding? # a commit subject in another encoding; matching it would raise

        m = line.match(/checkout: moving from (\S+) to (\S+)/)
        next unless m

        # Each checkout names two branches used in THIS worktree: the one moved TO
        # (newer) and the one moved FROM (older). Capturing the "from" matters: the
        # branch a worktree was born on — or any branch you `checkout -b`'d AWAY
        # from — has no "moving to" line of its own, so to-only parsing dropped it
        # (the multiple-branches-on-one-worktree case this whole feature exists for).
        # Add to-then-from so the result stays newest-first.
        #
        # Drop a detached-HEAD endpoint: its token is the commit-ish you typed (a
        # full/abbrev SHA), always a hex prefix of the OID on THAT side of the move —
        # the new OID (2nd field) for "to", the old OID (1st field) for "from". A real
        # branch name, even all-hex like "deadbeef", won't prefix its own commit
        # except by astronomical coincidence. >=4 is git's min abbreviation; below it
        # a token is a branch name. Downcase: OIDs are lowercase, a typed abbrev may not be.
        old_oid, new_oid = line.split[0].to_s, line.split[1].to_s
        [[m[2], new_oid], [m[1], old_oid]].each do |ref, oid|
          # A ref-navigation spelling git records by name when you detach onto it
          # (HEAD~1, HEAD@{2}, main^) is not a local branch — drop tokens carrying a
          # character git forbids in a branch name. Tags / remote-refs (v1.0,
          # origin/main) are valid branch spellings, so they're indistinguishable
          # here and still slip through; a caller's block drops them, as no local
          # branch has that name.
          next if ref.match?(%r{[~^:?*\[\\]|@\{|\.\.}) || ref == "@"
          next if ref.match?(/\A[0-9a-f]{4,}\z/i) && oid.downcase.start_with?(ref.downcase)

          seen[ref] = true unless seen.key?(ref)
        end
      end
      seen.keys
    end

    def diffstat(worktree, base)
      capture(worktree, "diff", "--stat", range(base))
    end

    # diff --stat for an arbitrary branch (not the current HEAD) vs base.
    def diffstat_ref(repo, base, ref)
      capture(repo, "diff", "--stat", blank?(base) ? ref : "#{base}...#{ref}")
    end

    def shortstat(worktree, base)
      capture(worktree, "diff", "--shortstat", range(base)).strip
    end

    # [additions, deletions] of ref vs base (the branch's own committed work,
    # base...ref). --numstat, not --shortstat: the shortstat summary line is
    # gettext-localized, so a non-English git would slip past a word regex; the
    # numstat columns are never translated. ref defaults to HEAD (the worktree's
    # current branch). Blank base => [0, 0]; any git failure degrades to [0, 0].
    def diff_counts(worktree, base, ref = "HEAD")
      return [0, 0] if blank?(base)

      sum_numstat(capture(worktree, "diff", "--numstat", range(base, ref)))
    end

    # Sum the added/deleted columns of --numstat output. A binary file's columns
    # are "-\t-"; "-".to_i is 0, so they fall out of the sum without a special case.
    def sum_numstat(text)
      text.each_line.reduce([0, 0]) do |(adds, dels), line|
        a, d, = line.split("\t")
        [adds + a.to_i, dels + d.to_i]
      end
    end

    # [ahead, behind] of HEAD relative to base.
    def ahead_behind(worktree, base)
      return [0, 0] if blank?(base)

      out = capture(worktree, "rev-list", "--left-right", "--count", "#{base}...HEAD").strip
      behind, ahead = out.split(/\s+/).map(&:to_i)
      [ahead || 0, behind || 0]
    end

    # Commits on HEAD that `base` doesn't have, or nil when git can't say (no base, a
    # bad ref) — callers deciding whether anything would be lost must treat nil as "yes".
    def commits_since(worktree, base)
      return nil if blank?(base)

      out = capture(worktree, "rev-list", "--count", "#{base}..HEAD").strip
      $?&.success? && out.match?(/\A\d+\z/) ? out.to_i : nil
    end

    def range(base, ref = "HEAD")
      blank?(base) ? ref : "#{base}...#{ref}"
    end

    def blank?(str)
      str.nil? || str.empty?
    end

    # Tagged UTF-8 whatever the locale: under tmux's C locale a backtick hands back
    # US-ASCII holding git's raw path bytes, and the first split on a `café` path raises.
    def capture(repo, *args)
      cmd = ["git", "-C", repo, *args].map { |a| Shellwords.escape(a) }.join(" ")
      `#{cmd} 2>/dev/null`.force_encoding(Encoding::UTF_8)
    end
  end
end
