# TODOs

Deferred work, captured so the reasoning isn't lost. Each item says what, why,
and where to start.

## Release automation (issues #8, #9) follow-ups

- **Test that release.yml's trigger list and `GATES` agree.** *Why:* the
  `workflow_run.workflows: [test, formula]` trigger and the job's `GATES: test
  formula` must match, and only a comment ties them; adding a gate to one but not
  the other either skips that gate's check before tagging or stops its completion
  from triggering a release. *Start in:* `test/release_test.rb` — `YAML.safe_load_file`
  the workflow (note Psych reads the `on:` key as `true`), assert the trigger list
  equals `GATES.split`, and that each gate is the `name:` of a file under
  `.github/workflows/`. **Priority:** P2.

## `switchboard upgrade` (issue #10) follow-ups

Found by the 0.52.0 ship reviews and deliberately deferred (the behavior fails loudly or
safe today; each is narrow).

- **A settings file with an overflowing number (`1e400`) crashes current?/refresh.** *Why:*
  `JSON.parse` yields Infinity, `merged`'s `JSON.generate` raises `GeneratorError`, unrescued
  on `leftovers?`, `doctor` and `enable-hooks`. *Start in:* round-trip in `load_settings`
  and raise `Corrupt`. **Priority:** P2.
- **Clear GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE for the clone upgrade's git commands.**
  *Why:* `-C` doesn't override them, so upgrade run with them exported (inside a git hook)
  acts on another repo. *Start in:* `Upgrade.clone_pull`/`clone_behind?`/`stamp`/`git_out`.
  **Priority:** P2.
- **A checkout `install` can take over tmux and PATH from the Homebrew install.** *Why:*
  `bin/switchboard install` from a dogfood checkout rewrites the tmux marker (keys and
  server hooks bound to the checkout) and may create `~/.local/bin/switchboard` ahead of
  Homebrew, before any codex gate runs; deleting the worktree then breaks the sidebar
  key. A Homebrew recovery command printed after such a takeover can then refuse itself
  (PATH now resolves to the checkout). *Start in:* `Installer.install`, decide takeover
  once before the first shared write. **Priority:** P2.
- **`switchboard sandbox` doesn't redirect `CODEX_HOME`.** *Why:* a first
  `install --codex-hooks` inside the sandbox writes the sandbox reporter's path into the
  real `~/.codex/config.toml`, and detach deletes that reporter. Redirecting costs codex
  its login inside the sandbox. *Start in:* `Sandbox` env (`sandbox.rb:77`). **Priority:** P2.
- **Confirm a running Claude picks up hooks after an atomic rename.** *Why:* `write_json`
  now replaces settings.local.json by rename and the output says "a running Claude picks the
  change up on its own"; unverified live. *Start in:* rewrite mid-session, check a new hook
  fires; else restore the restart / `/hooks` hint. **Priority:** P2.
- **Homebrew edges.** *Why:* the bare `brew upgrade switchboard` resolves through PATH (a
  second Homebrew prefix, a same-named core formula, a pinned keg), and a formula revision at
  the same version is never applied (up-to-date is decided by the tag). *Start in:* the
  keg's own `brew`, the qualified `wvmitchell/switchboard/switchboard`, `brew outdated`.
  **Priority:** P2.
- **Smaller upgrade/doctor nits.** Refuse a non-Homebrew install that isn't its repo's
  top level; doctor's tmux rows advise `upgrade` where it can't help (tmux < 3.0, unwired);
  clone failure advice on a diverged or detached clone says "re-run", which can't succeed;
  install's closing hint names the configured key, not a fallback; concurrent upgrades can
  re-apply the older one's wiring; release lookup: proxy/CA dropped, `GIT_CONFIG_PARAMETERS`
  inherited, repo discovery when TMPDIR sits in a repo (`GIT_CEILING_DIRECTORIES`), a git
  helper that ignores TERM outlives the deadline; doctor's network call could be cached;
  the reporter's `script_state` reads a FIFO/`/dev/zero` unbounded; a non-UTF-8 `$HOME`
  keeps hooks from ever converging. **Priority:** P3.
- **Code tidy-ups.** `Upgrade.git_out` → a status-aware `Git` helper; `HookFile.bin` ==
  `CodexHook.bin`; `unreadable?` reads the whole file; the tmux 3.0 floor literal ×4 → a
  constant; the `upgrade.rb` header diagram lacks `update_blocked`; `reporter_unwritable`'s
  message omits the exec bit; `hooked_worktrees`' comment omits unreadable files;
  `doctor_hooks` calls Claude-only adapter methods; a 0444 settings file is now replaced
  by the rename; `refresh` drops a user's empty hook groups once; `install --print-tmux`
  still refreshes hooks; the `'{ // mine'` test fixtures trip json's comment warning; the
  stalled-lookup test's timing margin. **Priority:** P3.
- **tmux fragment digest.** *Why:* `leftovers?` notices stale hook slots and the toggle key,
  not a fragment whose other lines changed. *Start in:* hash the fragment into a
  `@switchboard-*` option at bind time. **Priority:** P3.

## Background dispatch (v0.51.0) follow-ups

- **A stale failed record can attach to a clash-relabeled tree.** *Why:* a failed record
  whose path a later build is clash-relabeled onto attaches to that unrelated tree, and
  `unfinished_at?` then lets a confirmed `d` force past its lock. (Renames no longer move
  folders, so they can't land on a record's path, and rename refuses a name an in-flight
  build reserved.) *Start in:* the relabel in `Creator.move_off`: refuse a destination a
  record claims, under `Creation.with_project_lock`. **Priority:** P3.
- **Paste edges bracketing doesn't cover.** *Why:* a literal end marker inside pasted text
  ends the paste early, and the rest runs as keys; a 1 KB read split on a terminal without
  bracketed paste can still submit early and spill keys; tmux's pane-menu Paste (`prefix >`)
  sends `paste-buffer` without `-p`, so that paste is never bracketed. *Start in:*
  `PasteFrame#feed` and `Prompt#edit_keys`. **Priority:** P2.
- **Say what's actually wrong when the config fails a build.** *Why:* the `config`
  reason's pane/row text says the config couldn't be read, but `setup_invalid?` now fires
  it for a file that parsed fine; `doctor` never checks `setup_invalid?`; the config
  branch of `launch` ignores whether `mark_failed` landed (wrong text after a racing
  cancel); a worker starting on an unparseable config fails as `worktree_add` "unknown
  project"; a failed ✘ never shows the typed task again. *Start in:* `Creation::REASONS`
  (a `setup_config` reason or text keyed on `load_error`), `ops/doctor.rb`,
  `Creator.launch`/`work`. **Priority:** P2.
- **Make the record store fail closed.** *Why:* one record file that parses as JSON but
  isn't an object makes `all` return `[]` for every pane, and any read error reads as "no
  record" — both turn `certified?(nil)` into "start the agent". Writes aren't fsynced;
  records and their dir are world-readable (tasks may hold secrets); record ids aren't
  validated as path segments. *Start in:* `Creation.all`/`read` (keep only Hashes;
  distinguish "unreadable" from "absent"), `write` (`perm: 0o600`, fsync), `state_dir`
  (`0o700`), id shape check. **Priority:** P2.
- **One ping per task for hook-less dispatches (codex, wrapped claude).** *Why:* a
  `hooked: false` record pings on `ready` (we can't see its first turn), but codex's
  global hook block — and a claude behind a wrapper, whose per-worktree hook is still
  written — DOES report that turn, so its first `:done` edge rings and bolds a second
  time. `owns_first_turn?` only covers hooked records. *Start in:*
  `Creation.owns_first_turn?` / `Edges#suppress_completion?` — e.g. suppress exactly one
  `:done` edge for an unacked tasked record that already rang on ready, then let go.
  Codex trust (D18) is why it's `hooked: false` at all. **Priority:** P2.
- **A dispatch stuck before its first turn is silent.** *Why:* a brand-new worktree path
  makes Claude show its folder-trust prompt; no hooks run until you answer, so a hooked
  record sits `ready` with no ping and no dot — and `n` no longer drops you in the pane
  where you'd have seen it. *Start in:* `Creation.ringing?` / the sidebar scan — ping (or
  a distinct glyph) when a hooked `ready` record gets no hook state file within N
  seconds of launch. **Priority:** P1.
- **Smaller dispatch edges noted in review, all below the fix bar.** A ring for the
  workspace you're viewing if its `wait: false` ack was skipped that scan; `quit` from
  outside tmux cancels every server's builds; the launcher claiming by path rather than record id (`launch <id> <dest>` would make
  every by-path lookup moot). From the 0.51.0 /ship run: a finished record whose path git
  stops listing shows an undismissable "still creating…" row; `reap_dead_owner` waits on
  the record lock and can return a just-deleted record (one-scan ghost); an empty
  `owner_start` leaves ◌ up to `PID_ONLY_CEILING`; a project hand-removed from config.yml
  mid-build leaves an orphan session; `add_reserved` giving up after a clash leaves a
  failed record on someone else's tree and keeps retrying after a cancel;
  `terminate_group` returns once the leader exits (a TERM-ignoring helper survives);
  wall-clock deadlines trip across laptop sleep; `^Z` in the agent hangs the launcher's
  `wait2`, and `SB_REEXEC`/rbenv vars leak into the agent; `{task}` in single quotes of
  `bash -lc '…'` re-parses as code (documented), inside `$(…)` it word-splits, after a
  `#` it's silently dropped; a task starting with `-` reads as an agent option (no `--`);
  a huge task hits E2BIG; the prompt draws C1/bidi characters raw; `project_node` takes
  the first same-name entry, `projects` the first with a path; `Sidebar#create`'s rescue
  misses ArgumentError/TypeError (a bad `worktree_root`); `send-keys -t name` lacks the
  exact-match `=`; a pre-upgrade sandbox/smoke `server.pid` (local-TZ start time) never
  matches the UTC read, so that throwaway server leaks. **Priority:** P3.
- **Test and cleanup gaps from the 0.51.0 review.** *Tests:* `spawn_worker`'s `SystemCallError` rescue; `undo_add` on a locked tree;
  `unfinished_at?` with a newer set-up record / a `setup_ok` failure / a canceled record;
  `setup_invalid?` for a valueless per-project key over a junk global; the typeahead test
  can't see a missing `@typeahead.clear`, and rename/add typeahead is untested; 10
  untested state cells (queued/turn_done/canceled×d, building/ready/turn_done×enter,
  queued/launching/turn_done/canceled×remove_project); three wall-clock-bounded tests lack
  `gstack-timing-ok`. *Cleanup:* `doctor_sounds` skips `failed` (loop over
  `DEFAULT_SOUNDS.keys`); comments cite D*/DR* ids that live only in gitignored
  `thoughts/`; stale `start` docstrings (`adapters/tmux/sessions.rb` `go`, `Config#session_command_for`)
  and `columns`; declare `@typeahead` in `Sidebar#initialize`; `NOTE_WIDE` as `\u{…}`
  ranges; drop `terminal?` (always true at its caller), the dead `PRE_READY` clause on
  the project rule, `drop?`'s unused defaults, `owner_fields`' `pid` param,
  `notify_pane`'s trailing `true`; share the column-walk in `tail_view`/`fit_columns`;
  `@warming` → a `rebuild` kwarg. **Priority:** P3.

## Session lifecycle (issue #7) follow-ups

- **Validate/normalize project names at `add` time.** At registration, reject or
  de-dupe names that collapse to the same sanitized session prefix, and strip
  path-traversal characters. *Why:* `Tmux.session_name`/`session_prefix` sanitize
  `. : whitespace` to `-`, so `app.dev` and `app-dev` collide on the `sb/app-dev/`
  prefix. `Reconcile.prune` diffs against the **union** of all *verified* projects'
  valid names, so two live colliding projects protect each other — but a
  *de-registered* project colliding with a live one is unresolvable at prune time
  (you can't tell the two apart by name). Same root cause as the raw-name path
  traversal in `Creator` (`switchboard add` passes the project name straight into
  `File.join(worktree_root, project_name, name)`). One validation point closes
  both. *Start in:* `Registrar.register`/`create` / `CLI#add_project`; decide the
  collision policy (reject vs auto-suffix). Note `Registrar.create`'s
  `/\A[\w.-]+\z/` already blocks traversal + spaces but still permits the dot/dash
  collapse (`example.com` and `example-com` both map to `sb/example-com/`), so the
  fix belongs at this shared point, not a create-only regex tweak. Low priority — the collision needs unusual names
  and `prune --dry-run` makes it visible before anything is killed. (Workspace names are
  covered: rename refuses a name whose tmux session name another workspace already has.)

- **`doctor` warns on missing/moved project repo dirs.** A `switchboard doctor`
  line listing config projects whose `path` no longer exists. *Why:* `prune`
  deliberately leaves unverifiable projects' sessions alone (so a moved repo never
  nukes live sessions), but that means a stale config pointer is invisible — doctor
  is the read-only place to surface it before orphans accumulate. *Start in:*
  `ops/doctor.rb` (a `Dir.exist?` loop over `config.projects`). Independent of the
  above.

## Add-project error handling (create/clone) follow-ups

- **Guard `mkdir_p(projects_root)` and give clone/create actionable errors.**
  Both `Registrar.clone` and `Registrar.create` (`registrar.rb`) call
  `FileUtils.mkdir_p(config.projects_root)` unguarded — a non-writable
  `projects_root` raises straight up through the sidebar input loop instead of
  flashing a message. Both also surface a generic tail error (`"clone failed"` /
  `"create failed: <name>"`) that doesn't name the cause: for `create` the usual
  culprit is a missing git identity (the `--allow-empty` initial commit fails
  when git can't derive `user.name`/`user.email` and `user.useConfigOnly` is set)
  or a global `commit.gpgsign` with no key; for `clone` it's usually no network
  or a bad URL. *Why deferred:* pre-existing and shared with `clone`, so folding
  it into the create-repo feature would mix unrelated cleanup into a focused diff
  (per the 2026-07 plan-eng-review). *Start in:* rescue the `mkdir_p` in
  `Registrar.clone`/`create` (→ `[nil, err]`), and have `Git.init`/`Git.clone`
  distinguish the failing step so the message can hint at identity vs permissions
  vs network. Low priority — `projects_root` defaults to `~` (writable) and the
  generic errors match today's posture.

## Opening pages over SSH (v0.98.0) follow-ups

- **Open links from panes where you're sitting, too.** *Why:* only the sidebar's `o` / `O` follow
  you over SSH. A link opened by an agent or a shell (`gh pr create --web`, an OAuth login) still
  opens on the remote machine, and that's probably the more common case. *Start in:*
  `OpenLink.deliver`, which takes any URL; a pane would reach it through `BROWSER` / `GH_BROWSER`.
  *Open question:* it changes every pane's environment, and a pane's own client has to be picked
  without a keypress. **Priority:** P2.
- **Say "no PR" and show `gh` failures for local `o` / `O`.** *Why:* they're still silent at the
  machine itself, while the same key explains itself over SSH. *Start in:* `Actions.spawn_gh`;
  `OpenLink.gh_problem` already has the wording. **Priority:** P3.

## Sidebar tearing (sync output + line diff) follow-ups

- **Send the home tank's frames as atomic updates too.** *Why:* the sidebar fix sends each
  frame inside a sync-output pair (`\e[?2026h` … `\e[?2026l`). The tank already redraws only
  changed rows, but its multi-row frames, and the `\e[2J` clear it sends on resize, can still
  reach the terminal in pieces over SSH. Nobody has reported it, and it wasn't part of the
  measured flash. *Start in:* `Tank::Runner#draw` (wrap a non-empty frame, skip an empty one)
  and `apply_resize` (`tank/runner.rb:155`): set a pending-clear flag instead of writing
  `\e[2J`, because `live` calls `apply_resize` before `draw`. Also close any open pair first in
  `Terminal.enter`/`restore`, `plain_fallback` and `HomeTank::LAUNCHER`'s abnormal-exit
  restore. *Open question:* the launcher script is versioned (`sb-tank-launcher v1`), so
  editing it should follow the tank launcher's contract. **Priority:** P3.

## PR-badge refresh (issue #19) follow-ups

- **Opt-in gh-runtime smoke for the sticky-cache query contracts.** The sweep now
  rides `gh pr list --state all --search "sort:updated-desc"` and backfill rides
  `--head <branch> --state all --limit 1` — gh runtime contracts the offline suite
  can only pin as command *strings* (verified live against gh 2.96.0 during the
  sticky-cache work, including that `--search` still returns `isDraft`/
  `headRefName`). If a future gh rejects either combo, the sweep degrades to the
  plain creation-ordered fallback (`Pr.fetch`) rather than failing — but backfill
  has no fallback and would silently stop rescuing badges. An opt-in networked
  smoke (the `SWITCHBOARD_CODEX_SMOKE` shape, needs `gh` auth + a real repo)
  would make the contract auditable. Low priority — the fallback bounds the blast
  radius to pre-sticky behavior.

- **Unify the two "is this the primary checkout?" predicates.** `Model#build_worktrees`
  marks primary by string equality (`w[:path] == project["path"]`) while
  `Pr.branches_in_reach` uses `File.identical?` (symlink-proof) — under a symlinked
  config-path spelling the true primary can render as a phantom workspace row
  (pre-existing Model quirk) while backfill correctly excludes it. Safe direction,
  but two predicates in two files will drift; extract one `File.identical?`-based
  helper both use (which also fixes the phantom row). Surfaced by the sticky-cache
  red-team pass. Related: the sanitized `Pr.cache_file` name can collide for two
  registered projects (`app one` / `app_one`) — pre-existing shadowing that the
  new REPO_KEY identity guard turns into a wipe-and-refill alternation; the add-time
  name validation TODO (under Session lifecycle) is the right chokepoint for both.

- **`Pr.repo_slug` doesn't pin the host.** It parses `owner/repo` out of any
  origin URL, so a GitLab/self-hosted origin queries the same-named *GitHub* repo
  via `gh` — and sticky now makes any resulting wrong badges durable (pre-existing
  exposure, worsened at the margin). Fix: return nil unless the origin host is
  github.com (or the `gh`-configured host), so non-GitHub projects cleanly show no
  badges. Start in `Pr.repo_slug`; surfaced by the sticky-cache adversarial review.

## Sidebar off-screen-work (architecture-review) follow-ups

- **Tighten off-screen detection (zoom + bare-attach).** After the visibility-aware
  sidebar work, two paths still leave a hidden/stale sidebar to the idle backstop
  (`IDLE`, ~8s): (1) `Tmux.visible?` checks `window_active` + `session_attached` but
  **not** pane zoom, so a sidebar hidden behind a `prefix-z` zoomed work pane reads as
  visible and keeps scanning/painting; (2) a bare `tmux attach -t sb/...` (not the
  sidebar-driven `switch-client`) may fire neither `client-session-changed` nor
  `session-window-changed`, so that session's sidebar isn't poked and only refreshes on
  the ~8s backstop. *Why deferred:* the conservative `IDLE` makes both self-heal within
  ~8s, so they're low-severity; closing them is extra tmux surface (a `window_zoomed_flag`
  check + a third global hook). *Start in:* `Tmux.visible?` (consult
  `#{window_zoomed_flag}` and whether our pane is the zoomed one); add a
  `client-attached[99]` poke in `switchboard.tmux` + clear it in
  `Installer.teardown_live`. Low priority — measure whether either is felt in practice
  first.

## Sidebar `O` open-repo (issue #63) follow-ups

- **Deep-link branches that are pushed but have no *open* PR.** `O` (open the
  highlighted row's repo) deep-links to `/tree/<branch>` only when the row has an
  OPEN PR — the one signal that proves, without a keypress network call, that the
  branch is still on the remote (GitHub closes a PR the moment its head branch is
  deleted, so an open PR ⇒ live branch). A branch that's pushed but has a
  merged/closed PR, or no PR yet, falls back to the repo home / default branch.
  *Why deferred:* covering it needs either a keypress network call (`git ls-remote`
  — rejected; `O` detaches precisely to stay off that path) or a local
  `refs/remotes/origin/<branch>` check that's itself imperfect (a push without
  `-u` and no fetch leaves no tracking ref, so it still falls back). *Start in:*
  `Actions.browse_args` (`sidebar/actions.rb`) + a `Git` remote-branch helper. **Priority:** P3.

## Silent failures (v0.57.1) follow-ups

- **State-dir globs break on a path with glob characters.** *What:* ten `Dir.glob` calls
  build their pattern from a state dir (`creation.rb` `all`, `agent_state.rb`, `notify.rb`,
  `monitoring.rb`, `pending_delete.rb`, `keyed_marker_store.rb`, `offstage_hold.rb`,
  `Sidebar#dir_fingerprint`; grep `Dir.glob(File.join` for the rest); switch each to `Dir.glob(pattern, base: dir)` the way
  `ClaudeSessions.session_files` now does. *Why:* an `XDG_STATE_HOME` containing `[`, `{`, `*`
  or `?` makes them match nothing; worst is `Creation.all` coming back empty, which drops a
  failed build's guard (`certified?(nil)` lets re-entry start the agent un-set-up).
  *Pros:* mechanical, one test per store. *Cons:* touches every store. *Context:* found in
  the TODO triage that produced v0.57.1. **Priority:** P2.

- **The rest of `Git`'s readers on a non-UTF-8 path.** *What:* v0.57.1 made
  `Git.worktrees` skip an undecodable entry; `current_branch`, `commits_since` and the diff
  readers (with `core.quotePath=false`) can still raise on one. Audit each caller and either
  scrub or compare as bytes. Also `parse_worktrees` itself: it drops a whole entry when ANY
  line is undecodable, so a worktree on a branch whose name isn't valid UTF-8 (git prints
  `branch <ref>` raw) vanishes from the tree, and `strict: true` returns nil for the whole
  listing (rollback then keeps everything, prune skips the project: safe, but silent).
  Validate only the `worktree` line and drop or scrub just the bad field. *Why:* a
  Linux-only crash path in the sidebar's helpers, and an invisible row.
  *Context:* v0.57.1 item 3 caller audit; ship 4 red team. **Priority:** P3.

- **Two narrow paths that can still act on someone's work.** *What:* (a) `prune` takes
  its valid session names from Model's `Git.worktrees` and verifies the project with a
  second, strict listing; if the first comes back partial and the second full, a live
  session older than `SESSION_GRACE` reads as orphaned. Build `names` from the strict
  listing itself. (b) A post-checkout hook that starts a rebase or bisect and then fails
  leaves a worktree git lists as detached, so `keep_branch` finds no holder and
  `delete_branch_at` deletes a branch the rebase still needs (the old `branch -D` refused
  it). Check rebase/bisect state before deleting. *Why:* each can kill a session or delete
  a branch; neither trigger was reproducible in normal use. *Context:* v0.57.1 ship 5
  adversarial review (Claude + Codex structured P2), deferred by the user. **Priority:** P3.

- **Rollback and key-tracking design notes.** *What:* (a) `undo_add` assumes git cuts the
  `-b` branch before it checks the path (true in current `builtin/worktree.c`, no version
  pinned); (b) an older switchboard install whose fragment tmux also sources rewrites
  `@switchboard-*-key` but not `-rejected`/`-config-path`, so doctor can show a stale row
  (upgrade is gated on `fragment_wired_here?`, doctor isn't); (c) a config value spelled
  `\\;` resolves to `\;` while tmux records `;` (drift row never clears); (d) a branch kept
  after `move_off` (named in the ✘) is never collected later; (e) a project with a
  non-UTF-8 worktree path keeps every failed create's branch and is never pruned, and
  doctor doesn't name why; (f) on a tmux too old for `list-keys -- KEY`, the whole-table
  fallback reads a bound `C-;` as unbound (its regex allows a backslash only before the
  whole key). *Why:* all fail safe or say so in the ✘ text; worth a pass once (a)-(b) of
  the entry above land. *Context:* v0.57.1 ship 5 adversarial + state-machine reviews.
  **Priority:** P4.

- **Small cleanups from the v0.57.1 review.** *What:* the `rebind_ops` header doesn't
  mention `taken:`; `Upgrade.tmux_stale?` and `Doctor.doctor_key_drift` hard-code
  `%w[toggle home]` instead of `Installer::ROLE_SUBCOMMANDS.keys`; the
  `@switchboard-<role>-rejected` name is hand-built at 7 sites (route it through
  `tmux_argv` ops like `-key`/`-clobbered`); `install` re-parses config.yml to pick its
  "Done, except …" label instead of asking `refresh_wiring` which part failed; the
  `key_drift?` comment lists only two of the reasons it returns nil (`bound_from?` has them
  all); a dead `if p["name"]` guard in `Reconcile.prune` (`Config#projects` drops nameless
  entries); `docs/howto-manage-projects.md` hard-codes "5 tries" where the code uses
  `PLACEHOLDER_TRIES`. *Why:* no behavior change today; each is a place a later edit can
  drift. *Context:* ship 5 and 6 maintainability reviews, deferred by the user. **Priority:** P4.

- **Rollback edges from the v0.57.1 lock and config fixes.** *What:* (a) `delete_branch_at`
  ignores a failed `git config --remove-section` (a held `config.lock`), so a hook-set
  upstream can survive onto the next branch cut under that name; (b) `d` on a ✘ row whose
  tree the rollback kept "(it's locked)" still double-forces after the confirm, and the prompt
  doesn't say the tree is locked; (c) a failed `git` spawn in `Git.lock_reason` also reads as
  "(it's locked)" (fails safe, wrong reason); (d) `LANGUAGE=en` from `add_worktree` reaches
  the user's own checkout hooks; (e) a config.yml of literal `null`/`~` reads as empty (YAML's
  meaning) rather than broken. *Why:* all fail safe or only mislabel; none loses work.
  *Context:* ship 6 Claude + Codex adversarial reviews, deferred. **Priority:** P4.

- **More rollback and config edges (ship 7).** *What:* (a) `Config.add_project` /
  `remove_project` read config.yml raw, so a top level that isn't a map (a list, or one
  string after a dropped colon) raises a Ruby error out of `add` and sidebar `a` instead of
  `load_error_message` (pre-existing; `load_data` now calls that file broken); (b) when a
  clash leads `add_reserved` to retry under a new name, the `kept` text `undo_add` returned
  is dropped, so anything it kept goes unnamed; (c) the "can't tell whose they are" return
  skips `move_off`, so if the tree really is a workspace renamed onto the placeholder, its
  row keeps our ✘ and `d` there can force-remove a clean live workspace; (d) `run_tmux`
  escapes ANY argument ending in `;`, including the `@switchboard-config-path` value, so a
  config path ending in `\;` never matches `bound_from?` (escape only key arguments);
  (e) `upgrade` re-runs "finishing setup" forever when the fragment is wired here but its
  bind fails, since `finish` never re-checks `key_drift?` after `reload_fragment`; (f) a
  `locked` entry that isn't a regular file (a dir or FIFO) reads as unlocked, so the ✘ says
  "(couldn't remove it)" instead of "(it's locked)".
  *Why:* each fails safe, mislabels, or predates the branch. *Context:* ship 7 Claude
  adversarial and red-team reviews, deferred by the user. **Priority:** P3 for (a) and (c),
  P4 for the rest.

- **Ship 8 edges.** *What:* (a) a placeholder landing on a folder someone `rm -rf`'d without
  `git worktree prune` fails the create with git's last line ("use 'add -f' to override, or
  'prune' or 'remove' to clear"), which drops the path, and isn't retried under a fresh name;
  read git's `fatal:` line and treat "is a missing but already registered worktree" as a
  collision; (b) a relative `SWITCHBOARD_CONFIG` expands against a different directory in the
  tmux server than in the shell, so `bound_from?` never matches and key drift is never
  flagged, and a `~nosuchuser/...` value raises out of `tmux-bind` after the binds ran;
  (c) widens ship 7 (a): `Config.add_project` reads a top-level `false` as `{}` and rewrites
  the file with only the new project, dropping `worktree_root` and every comment (check
  `load_error` before writing); (d) on a tmux too old for `list-keys -- KEY`, the whole-table
  fallback can't match a quoted `"C-;"` (tmux 3.8 prints it quoted), so `upgrade` would loop
  on a `C-;` toggle there (design note (f) above). *Why:* each fails safe or is pre-existing.
  *Context:* ship 8 Claude adversarial review, deferred by the user. **Priority:** P3 for (c),
  P4 for the rest.

- **Rollback and cancel paths still trust a status check.** *What:* (a) the cancel teardowns,
  `Creator.discard` (`creator.rb` after `untouched?`) and `Sidebar#discard_built` (`d` on a
  built ◌ row, via `reap_worktree!` and `branch -D`), check the tree clean and then remove it
  with `--force`, so a file written between the check and the removal is deleted; remove
  unforced under `-c status.showUntrackedFiles=all` the way `undo_add` now does, and delete
  the branch with `delete_branch_at` at the base commit; (b) a tracked file flagged
  `assume-unchanged` or `skip-worktree` (sparse checkout, or a hook that flags it) hides its
  edits from `Git.clean?` and from git's own unforced `worktree remove`, so `undo_add` can
  delete them; fail closed when `git ls-files -v` shows an `h`/`S` entry; (c) the new
  `--ignore-submodules=none` in `Git.clean?` has no test (a submodule with
  `diff.ignoreSubmodules=all`); (d) `test/git_test.rb`: the "point of the fail-closed twin"
  comment now sits above the untracked-files test instead of the status-error one. *Why:*
  (a) and (b) can still lose a file in a narrow race or an unusual setup; (c)-(d) are test
  hygiene. *Context:* ship 8 reviews (security, red team, Codex adversarial), deferred by the
  user. **Priority:** P2 for (a)-(b), P4 for (c)-(d).

## Agent CLI hooks (Claude 2.1.301 / Codex 0.163 compat review) follow-ups

- **Remote-link glyph: rare edges deferred at ship review (v0.53.0).** *What, in priority
  order:* (1) the doctor canary misses a format change while one old-format leftover file sits
  beside the new ones (shaped > 0, alive 0 reads healthy); (2) `claude_pids` misses a
  Claude whose process shows as `node …/cli.js`; (3) an empty workspace name shifts that
  row's columns — let `fit_plain` report whether the cues were kept and share it with
  `colored` (the cursor-bar grey half of this went away in v0.53.1); (4) a stale comment:
  `Agents.lsof_path`'s encoding rationale predates the byte compares.
  *Why:* none hits a normal setup (the one verified user-visible item, the glob, shipped in v0.57.1). *Pros:*
  small, testable changes. *Cons:* each touches a reviewed path, so give it its own short
  review. *Context:* ship review of v0.53.0 (D2/D3 — deferred to keep the release from
  reopening its review loop).

- **Remote-link glyph: one batched `ps` for the start-time checks.** *What:* the full
  scan (`RemoteLink.scan`, visible panes, every `REFRESH`) calls
  `ProcessIdentity.same?` once per LIVE linked session on the machine (dead leftovers
  already skip it via `kill(0)`), each a `ps` fork; batch them into one
  `LC_ALL=C TZ=UTC ps -o pid=,lstart= -p a,b,c` (a `ProcessIdentity.starts_of(pids)`).
  *Why:* N linked sessions = N forks every 3s on the visible pane's input loop (6 on
  Will's machine at ship time, ~30-60 ms). *Pros:* one subprocess per scan whatever
  the count. *Cons:* a new helper + tests. *Context:* deferred at ship review (pass 2,
  D2=B); measure first.

- **Check whether Claude fires `Stop` when a turn ends on an API error.** *Why:*
  Claude documents a separate `StopFailure` event for a turn that dies on an API
  error. If `Stop` doesn't also fire there, the dot stays blue ("thinking") until
  `PRESENCE_TTL`. Wiring `StopFailure → done` is a one-line `ClaudeHook::EVENTS`
  entry, but only safe once we know `Stop` doesn't also fire. If both fire and the
  rename backstop blocks (writing `thinking`), a parallel `done` would race it,
  which is the race the single-command Stop design exists to avoid. *Start in:* a
  live `claude -p` run with a payload-capture hook on `Stop` + `StopFailure` and a
  forced API failure (bad model id or offline), then `claude_hook.rb` EVENTS. Note
  that it would chime and bold like a normal completion. **Priority:** P3.

- **Move a Codex-written `[[…]]` array-of-tables out of our block instead of refusing.**
  *Why:* Codex appends new tables inside our EOF marker block (toml_edit puts them before
  the trailing end-marker comment). `CodexHook.movable_parts` refuses any `[[…]]` chunk as
  `:unsafe`, so if Codex ever wrote one there, install, doctor and uninstall would all
  refuse, and uninstall (which runs the codex step first) would stop until the file was
  edited by hand. None in a real 0.163 config yet, but the 0.163 binary has a
  `skills/config` writer for `[[skills.config]]` entries; `UNSAFE_ADVICE` now tells the user
  codex may have written them and how to move them (decision dec-aae03c57; `gstack-shortcut`
  marker in `CodexHook.chunk_kind`). *Start in:* `movable_parts` / `chunk_kind`: move a
  contiguous run of one `[[name]]` array plus its `[name.…]` sub-tables as a single foreign
  piece when every `[[name]]` outside the block comes before it, keeping `:unsafe` for an
  array split across the marker boundary or interleaved. **Priority:** P3.

- **Codex: keep comments inside the block that head a codex table.** *Why:* comments are kept
  outside the block when an approval next to them is dropped, but inside the managed block a
  comment trailing our `[hooks]` chunk or a dropped approval goes with it, even one above a codex
  table that then moves out (decision dec-3417a712; `gstack-shortcut` marker in
  `CodexHook.movable_parts`). *Start in:* carry a dropped or regenerated chunk's trailing
  comment run onto the next kept chunk in `movable_parts`, and list it in what `conserved?`
  checks. **Priority:** P3.

- **Sandbox: start with `session_command: claude`.** *Why:* the sandbox's config sets no
  `session_command`, so `n` there never starts an agent ("no session_command configured"),
  and agent-dependent flows (a folder project's first-session trust question, the rename
  nudge, dots and chimes from a real turn) can't be tried without hand-editing it with `e`.
  HOME is real, so Claude runs with the usual login. *Start in:* `Sandbox.write_config`; note
  in the sandbox docs that its sessions run real Claude and write the real `~/.claude`
  (trust entries for its scratch folders, history). **Priority:** P3.
- **Sandbox: wall off CODEX_HOME so a pane can't rewrite the real codex block.** *Why:*
  `Sandbox.sandbox_env` keeps the real HOME and leaves CODEX_HOME alone, so `enable-hooks` /
  `install` / `uninstall` typed in a sandbox pane rewrite the real `~/.codex/config.toml` block to
  call the sandbox's throwaway bin and reporter (dead after teardown); codex then re-asks in
  `/hooks` for the changed commands while doctor still counts the carried approvals. A first fix (seed a private auth.json
  copy, write a refreshed one back on teardown) was pulled from v0.51.1 (decision
  dec-540ed953). *Start in:* `sandbox_env` + a seed step, with: capture the real CODEX_HOME
  before the redirect (one tested helper); copy only auth.json, 0700 dir / 0600 file created
  with that mode (not chmod after); write back only after the tmux server is killed, only a
  copy that parses as JSON, changed and newer than the real file, via a 0600 temp + rename
  removed on failure; never create a real auth.json that wasn't there. Or the smaller
  alternative: refuse CodexHook writes under SWITCHBOARD_SANDBOX. **Priority:** P2.

- **Doctor: tell a codex approval from a stale carried-over one.** *Why:* v0.50.1's install
  carries every `[hooks.state]` approval across a command change (a brew ↔ clone bin switch) —
  v0.51.1 keeps that on purpose (dropping them lost approvals across a checkout round trip and
  erased `enabled = false`; decision dec-d24d649e) — so such a block reads as N/M trusted while
  codex skips those hooks (decision dec-455f3bf8; `gstack-shortcut` marker in
  `CodexHook.trust_status`). The v0.51.1 CHANGELOG asks upgraders to review `/hooks` once.
  *Start in:* record a fingerprint of each group's command beside the block on install (or
  reproduce codex's `trusted_hash`) and count only approvals that match. **Priority:** P3.

- **Claude: check whether auto-compaction fires SessionStart mid-turn.** *Why:* the SessionStart
  `done` reporter has no matcher, so a SessionStart(compact) while the agent keeps working would
  ring a false completion chime + bold until the next tool call (pre-existing since v0.50.1;
  decision dec-549dc4af; `gstack-shortcut` marker in `ClaudeHook::EVENTS`). *Start in:* force a
  `/compact` mid-turn in a live session and watch the dot; if it flips, give the reporter a
  matcher skipping `compact` (every worktree then needs `enable-hooks`). **Priority:** P3.

- **Install: say `/hooks` when a re-ensure changes the commands.** *Why:* after a brew ↔ clone
  switch, re-running `install` rewrites the block's commands and carries their old approvals,
  and the one-time `/hooks` note is skipped on a re-ensure, so nothing tells the user codex now
  re-asks. *Start in:* check `CodexHook.block_state` before `install_global` in
  `step_codex_hooks`; print the note when it was `:stale`. **Priority:** P3.

- **Doctor: tighten the trust-bypass and disabled-hook reporting.** *Why:*
  `codex_bypasses_trust?` matches the bypass flag anywhere in a command, so
  `codex --dangerously-bypass-hook-trust; codex` (or the flag in a comment) reads as bypassed,
  and the bypass row shows green even for a hook set `enabled = false`, which bypass doesn't
  re-enable. *Start in:* `Doctor.codex_bypasses_trust?` (match per launch) and count disabled
  handlers separately in `CodexHook.trust_status`. **Priority:** P3.

- **Monitoring: don't let a fork clear a still-running session's ∞.** *Why:* the marker is
  per worktree, so `SessionStart(fork)` (now in `CLEARS_ON`) clears a marker the original,
  still-live session declared; the ∞ drops until its next `monitoring on`. *Start in:* store the
  declaring session id in the marker and clear only on a matching id. **Priority:** P3.

- **Smoke: tell "the model didn't run the tool" from a trust failure.** *Why:* the untrusted
  codex smoke flunks if the model answers in text instead of running `cp`, and a future codex
  that refuses unreviewed hooks would read as auth/network trouble and skip. *Start in:* skip
  when `sb-seen.txt` is missing, and add a pattern for codex's untrusted-hook text that asserts
  instead of skipping. **Priority:** P3.

- **Small hook-path hardening.** *Why:* each is low-impact today. (1) The notify reporter's
  `sed` takes the last `"notification_type"` on a line (a nested copy would win; Claude's
  payload is flat): anchor the first match.
  (2) `enable-hooks` outside a worktree exits 0 with only a warning. (3) The `conserved?`
  comment claims more than the uninstall-side check does. **Priority:** P4.

- **Tests: pin the rescue-only and untested-but-correct paths.** *Why:* the
  `block_state` / `trust_status` rescues and the `same_file?` expand_path fallback survive
  mutation, and the v0.51.1 state-machine review listed ~19 cells the code handles correctly but
  no test exercises (bare `[hooks.state]` on reinstall, `--no-codex-hooks` over each block state,
  enable-hooks over codex tables or a missing end marker, …). *Start in:* the cell list in the
  ship review; `test/codex_hook_test.rb`, `test/installer_test.rb`. **Priority:** P4.

- **Doctor: warn when Codex's shared app-server daemon is stale.** *Why:* codex-cli 0.173+
  routes the TUI through a long-running, self-updating daemon. Once (2026-12-04, CLI 0.173.0,
  daemon 0.174.0 up since 2026-11-17) it silently stopped running the global hook block:
  every Codex dot was dead while doctor read "9/9 trusted". `codex app-server daemon restart`
  fixed it; the cause (cached config vs version skew) wasn't isolated. *Start in:* doctor's
  codex section: read `codex app-server daemon version` (JSON: `cliVersion`,
  `appServerVersion`, `status`) and warn with the restart command when the versions differ,
  or when the daemon started before the codex block was last written. Treat an unreadable or
  unrecognized answer as no signal (fail closed). **Priority:** P2.

- **Move the security monitor into a folder project.** *Why:* its playbook
  (`docs/howto-security-monitor.md`) hosts it in a git workspace renamed
  `switchboard-security-monitor`, with a branch it never uses; folder projects (once
  shipped) are the intended home for standing agents. *Start in:* the playbook's setup
  steps: create an `ops` folder project, `n` a session, rename it, and update the
  "Workspace name" row. Depends on folder projects PR 1. **Priority:** P3.

## Background-wait `◷` (v0.56.0) follow-ups

- **Probe the Stop payload's `background_tasks` field.** *What:* Claude 2.1.310's `Stop`
  hook payload carries `background_tasks` (and `session_crons`) keys; the v0.56.0 probe
  logged key names only. *Why:* if it lists the outstanding work, it's an exact, hook-side
  hand-off signal — no session-file read, no settle window, and it would cover Codex if
  Codex grows the same. *Context:* rerun the T0 probe harness (a throwaway tmux + real
  claude, `DISABLE_UPDATES`) dumping the field's values for a background agent, a
  background Bash and a Monitor.
- **Reporter v6 attribution gap (reproduced at ship QA).** `field agent_id` matches an
  `agent_id` key nested in a main-agent tool's `tool_input` (the sed match is greedy, last
  wins), so that `thinking` refresh is dropped; fix by matching only top-level keys once a
  probe confirms Claude's payload key order (does `agent_id` precede `tool_input`?). Not a
  regression: v5 wrote `thinking` over the main `◆` on every subagent tool call.
- **A matured hold bolds only on an on-screen claim.** *What:* a hold that matures with no
  follow-up turn (pid gone, settled idle) while no sidebar is on screen leaves no bold,
  then chimes late on return. *Why kept:* an off-screen pane can't tell what you're
  viewing, so bolding there could re-bold a workspace you just looked at (Build note 1).
  *Fix idea:* stamp maturity time on the hold; any pane bolds; drop the sound when the
  claim comes long after maturity.
- **Pid-based maturity can't tell finished from abandoned.** A Claude killed or `/exit`ed
  mid-background-work matures its hold (a "done" chime for abandoned work); a recycled
  pid after a clean exit keeps a hold until the next settled idle there. Store
  `procStart` in the hold and use `ProcessIdentity.same?` on visible scans; treat "gone
  and file removed" as release.
- **Holds of a removed project aren't GC'd** (GC is `Dir.exist?` only): re-adding the
  project could ring a stale chime. Drop holds past an age ceiling in `held`.
- **Late chime after an unwatched follow-up turn.** Only an announcing scan releases a hold
  (a silent pane can't tell a late-seen hand-off from a finished follow-up), so a follow-up
  turn that ends while no sidebar is on screen leaves the hold to mature — and chime — when
  you return, on a workspace already bold. Fix with a completion identity on the hold (the
  hook report's epoch), so a pane can tell "the turn after the hand-off ended" from "the
  hand-off itself". The same identity closes the two rare double-chime races: a delayed
  off-screen writer re-creating a hold an on-screen pane already rang (Codex review), and
  the hold write vs release ordering at a follow-up turn's own race window.
- **A per-file unreadable session reads as absent.** `ClaudeSessions.records` drops a file
  it can't parse, so a sole garbled busy session lets a dispatch ping ring early, and a busy
  one beside an idle sibling can mature a hold early. Count unreadable files per worktree
  and treat them as "no evidence".
- **The tracked-cwd pre-filter drops a session after an EXTERNAL `git worktree move`** (no
  rename bridge): its recorded cwd matches nothing, so lsof never runs and its ⇅/◷ vanish
  (D10's accepted trade). Fall back to an lsof pass when a live session matches no root.
- **A held chime is lost beside a running background shell (verification review).** A turn
  starts a background agent AND a dev server; the agent's follow-up turn finishes inside one
  3s scan (no `:thinking` seen, no edge); the session then reads `shell`, so `activity` never
  says `:idle`, the hold can't mature, and your next prompt releases it silently. Candidate
  fix: mature when the path leaves the `busy` set with no fresh idle — but first probe what
  `status` reads between an agent finishing and its follow-up turn (an early ring there,
  then the follow-up's own Stop, would double-chime).
- **Off-screen panes write holds from cheap-scan evidence.** A crashed Claude's leftover
  `busy` file whose pid got recycled passes the kill(0)-only cheap scan, so a hidden pane
  holds a normal turn the on-screen pane already rang — a double chime each turn while the
  recycled process lives. Write holds only from full scans, or store `procStart` in the hold.
- **Smaller ship-review notes (pass 3).** The tracked-cwd pre-filter `realpath`s every
  session file's cwd (dead leftovers too) before `kill(0)` — a cwd on a hung mount could stall
  a scan; `doctor`'s canary checks file shape, not `status` values (a renamed `idle` would
  leave holds waiting on pid exit); `settled_offstage` trusts a negative hook age after a
  backward clock step; a tab in a worktree path breaks `OffstageHold`'s tab-split content;
  `quit` clears holds before `Tmux.kill_all`, so a sidebar can write one in between.
- **A dispatched first turn bolds at the hand-off.** `Creation.stamp_first_turn` →
  `advance` marks Attention at `turn_done` immediately; only the sound waits for the work.
  Defer the bold with the ring.
- **Tests worth adding:** pin `report_stop_state`'s `in: File::NULL` (a never-closing
  stdin pipe + timeout); `ClaudeSessions.fingerprint`'s alive bit (kill a busy session's
  pid, file unchanged); a hold maturing on the viewed workspace (sound yes, bold no); a
  sidebar-level `ClaudeSessions.scan` raise keeping dots and links (plan T3).
- **Simplification (advisory, ship review):** one stamp-gated record cache for both
  `RemoteLink.fingerprint` and `ClaudeSessions.fingerprint` (each changed file is parsed
  twice per warm check); `roots_for`/`tracked?` helpers in `ClaudeSessions`;
  `RemoteLink.linked_records` = `ClaudeSessions.records.select { linked? }`; a shared
  `KeyedMarkerStore.clear_all` for OffstageHold/Notify/Monitoring.

## Sidebar cursor bar follow-ups

- **Keep row colors under the cursor bar.** *Why:* the focused cursor row is reverse video
  (`\e[7m`), so every color on it is stripped: the agent dot, the attention/current-name
  colors, the `⇅` live/idle color, the diff `+/−` and the PR state. Only shapes survive, and
  the selected row is exactly the one you're reading. Re-coloring a cell inside the reverse
  run doesn't work: fg and bg swap, so the color paints that cell's *background* (the idle
  `⇅` showed an off-shade block, which is why v0.53.1 dropped it). *Start in:* `cursor_bar`
  (`sidebar/render.rb`), which all three row paths share.
  Likely shape: draw the bar as an explicit background (`\e[48;…m`) with the normal `colored`
  row on top instead of reverse video, which keeps fg colors intact. The hard part is
  theme-relativity: a fixed bg has to read on light and dark themes (the #23 constraint behind
  the bright-black branch rows), so audition candidates in Will's terminal before choosing.
  Check the reset codes inside `colored` (`\e[0m` would also clear the bar's bg mid-row; they'd
  need to re-assert it or use targeted resets like `\e[39m`). **Priority:** P2.

## Agent session-name sync follow-ups

- **A Codex adapter for session-name sync.** *Why:* v1 syncs only Claude sessions, by typing
  `/rename` into the pane. Codex looks like it has a real API instead: codex-cli 0.164.0's
  app-server protocol includes `thread/name/set` and a `thread/name/updated` event (found in
  the binary's strings, not tested live), and Codex thread names live in
  `~/.codex/session_index.jsonl` as `thread_name`. That would need no typing at all. *Start
  in:* a spike answering one question: can switchboard reach the shared local app-server
  daemon (`codex agents` / `codex remote-control`) for the thread running in a given
  workspace, authenticate to it, and call `thread/name/set`? If yes, add a
  `SessionName::Codex` adapter beside the Claude one. **Priority:** P3.

- **Anchor the prompt box on the main prompt's footer.** *Why:* `SessionName::Box` accepts any
  single-line `❯` input between the last two divider lines. If one of Claude's local dialogs with a
  text field (config, feedback, agent creation) draws the same box while `status` stays idle, the
  worker could submit `/rename <name>` into it (no shell runs it, nothing is approved; unverified).
  Accepted at ship time (decision dec-2679bd5a, `gstack-shortcut` marker in `Box.parse`). *Start in:*
  capture those dialogs on a private tmux server (no model call), add them as fixtures that must
  parse `:unrecognized`, then require a footer line only the main prompt draws. **Priority:** P2.
- **Session-name sync: small items deferred at ship time (decision 4827ff6d).** None changes what
  gets typed or where; each was found by the /ship review and deferred by the owner. **Priority:** P2.
  - A session spent as `failed_send` that later carries the name (the user pressed Enter on our
    leftover) stays `failed_send`: drop any spent entry once the session carries the name.
  - Doctor's verdict is written on the pass that spends a session, and a crash after a newer
    worker's claim writes no verdict. Both are untested (worker tests read Outcome at the ceiling).
  - `RemoteLink.health`'s docstring doesn't describe the session-name canary keys, and `doctor`
    scans health twice (once per section). Compute it once and pass it to both.
  - Outcome kinds are symbols in the worker and strings in `Outcome::MESSAGES`: key both the same
    way, or test that every recordable verdict has a message.
  - `test/cli_test.rb`'s unknown-kind test carries the name-canary's value header; the
    zero-sessions check has a header nested in another test. `test/sandbox_test.rb` doesn't list
    `SWITCHBOARD_SESSION_NAME_DIR`.
  - One unreadable session file can read as "no session" (a false `:done` that clears the marker):
    tell an unparseable live file apart from a confirmed absence.
  - No subprocess (`lsof`, `ps`, `tmux`) has a timeout, so a hung one keeps the worker and its
    typing lock past the ceiling. Bound them.
  - The ceiling uses `CLOCK_MONOTONIC`, which pauses while a Mac sleeps: add a wall-clock cap.
  - A verdict can point at the wrong cause: a too-narrow pane or an unreadable `#{pane_synchronized}`
    ends as `ceiling`; a user's own `/rename …` draft reads as our leftover.
  - Design call: a session name the user chose by hand is overwritten by every workspace rename.
  - Run-3 review, none typing-safety: the session-file vocabulary (`STATUSES`,
    the bare `"bg"` in `RemoteLink.bg_kind?`) belongs in `ClaudeSessions` beside
    `OFFSTAGE_STATUSES`; `Sandbox.park_session` should default `kind` to `"bg"` (both callers
    override it, and the interactive default is the one a worker would type into); `Owner.claim` /
    `Owner.file` re-resolve an already-real path (key by it as given, like `Outcome.record_real`,
    and fix the comment and `docs/explanation-session-name-sync.md`'s superseded-outcome reason) — Codex round C showed the cost:
    a rename landing between `work`'s check and the claim lets the old worker overwrite the new
    one's claim through the bridge, both retire, and the newest name is never synced; the state matrix's untested
    verdict cells (`none`/`unrecognized`/`leftover`/`failed_send` × superseded or next pass).
  - Hardening, unconfirmed risks (run-3 review, below the report bar): `sessions_in` trusts the
    session file's pid without checking it runs Claude (`RemoteLink.claude_pids` could gate it); a
    vim NORMAL mode with no footer label would read as an empty box (capture a real one); idle
    overlays drawn above the box (the session survey) might take digit keys; whether a custom
    `rename` command can shadow the built-in `/rename`.
  - Run-3 adversarial, needs real captures before any fix: `foreground?` compares Claude's pgid
    to the tty's, so a child sharing Claude's group (the ^G external editor without an alternate
    screen, a nested interactive Claude) passes and an old frame can read `:empty` (check `ps -t`
    for a sole `+` foreground process); a box whose content is all dim (a paste chip?) reads empty;
    a whitespace-only draft reads empty and a user's trailing space reads as our exact line. Each
    can only leave text behind (no Enter matches), never submit it.
  - Run-3 adversarial, bookkeeping: the typing lock is per pid, but keys go to a tty (two sessions
    on one tty could interleave lines — both are then left); `:skip` (a tty missing from a stale
    pane snapshot, another tmux server) counts as done and clears doctor's marker; an `unconfirmed`
    Enter never re-reads the box, so leftover text reads `unconfirmed`; a SystemCallError inside
    `type_rename` discards the back-out's `failed_send`.
  - Run-3 adversarial round B: `Tmux.parse_panes_by_tty` merges rows that share a tty, so a
    `remain-on-exit` dead pane still listing a recycled pty mixes its flags with the live pane's
    (keys would go to the dead pane and be dropped): add `#{pane_dead}` and skip dead rows, or read
    two `%id`s on one tty as unknown. And a worker whose late gates keep flapping can type and back
    out every 2–30 s for an hour: cap clean back-outs per session.
  - Run-3 adversarial round C (not typing-safety): `sync_session_name?` (global, `!= false`) and
    `sync_session_name_for` (per project, `== true`) read a quoted "false"/"true" oppositely — give
    both one parse; `doctor_session_names` prints marker paths/names without stripping control
    bytes; nothing caps concurrent hour-long workers across workspaces. (The Owner race above was re-raised by
    Codex round D's structured review and deferred again, D2.)
  - Run-3 final rounds F/G (none typing-safety): the Enter gate checks `superseded?` right after
    the settle, before the pane/box/status re-reads (the typing gate checks it just before
    `still_claude?`; a rename landing in between submits the stale name); keys aren't re-checked
    against the session's kernel cwd, so a Claude whose cwd moved to another workspace mid-pass gets
    this workspace's name; `ClaudeSessions.own_session?` treats a submodule's `.git` file as a nested
    worktree, so a Claude started inside a submodule is never synced (and two empty scans clear the
    marker); `Claude.current` trusts `<pid>.json` without matching its own pid/procStart.
  - Captures to add as fixtures (verified live on Claude 2.1.311 during run 3, not yet pinned): the
    background-tasks dialog REPLACES the prompt box (`Box.parse` → `:unrecognized`; it has an
    `x to stop` key); typing while the footer task indicator is focused returns focus to the prompt;
    a foreground `!cmd` reads `busy`. Still uncaptured: other focusable footer items, and an open
    picker whose selected row is drawn dim.
- **Check whether a typed `/rename` fires `UserPromptSubmit`.** *Why:* switchboard's Claude hook maps
  `UserPromptSubmit` to `thinking`; a local slash command runs no model turn, so no `Stop` follows,
  and the workspace dot could stick on thinking until `PRESENCE_TTL`. Unverified (the smoke uses a
  stand-in). Deferred at ship time (decision dec-32768b9c, `gstack-shortcut` marker before the
  Enter in `type_rename`). *Start in:* a hooked workspace in the sandbox: rename it, watch the state file. If it
  fires, have the worker re-report the pre-type state once the rename is confirmed. **Priority:** P2.
- **Session-name focus gate (v0.60.1): items deferred at ship time.** None lets our keys land
  anywhere but our own empty prompt; each was found by the /ship reviews and deferred under the
  owner's rule that only a reachable typing-safety bug blocks. **Priority:** P2.
  - No notice when a session waits as `:unrecognized` or behind a modal; doctor only reports it at
    the ceiling.
  - Held-phase cost: each held poll is one `list-panes` + `list-clients` + `list-sessions` read for
    up to an hour; and a held pass can hide another worker's leftover line.
  - `doctor` wording for a `tmux -CC` (control-mode) client, which makes its session read unknown
    and so holds the worker indefinitely.
  - `display-message` gets no `--` before the notice text, and `Tmux.display_time` is read on every
    notice instead of memoized.
  - A truncated `list-panes` row (a session name holding a tab) is skipped, not read as unknown.
  - A clean back-out caused by a stall (Claude stays busy for seconds) still costs a visible
    type-and-erase before the back-off; and the back-off counts passes, so near minute 5 it can
    last ~15 min.
  - Test quality: a few FakeClaude tests assert call counts rather than outcomes, and the smoke
    typing test paces keys with sleeps.

## Folded-project count follow-ups

- **A finished turn should bold even in the workspace you left on screen.** *What:* treat
  the current workspace as unviewed for bold when the tmux client has been idle past a
  threshold. *Why:* "seen" today means "on screen", so a turn that finishes in the
  workspace you walked away from never goes bold. A prompt keeps its ◆ until answered, so
  only plain finished turns are affected. *Pros:* catches walk-away finishes. *Cons:* a
  new idle threshold to tune, and a false bold when you were reading without typing.
  *Start in:* `Edges#viewing?` and the view clear in `Sidebar#locate`; tmux's
  `#{client_activity}`. *Depends on:* the ◆ lasting until it's answered.
  **Priority:** P3.

## Sidebar search follow-ups

- **A key that walks the workspaces waiting on you.** *Why:* search gives the sidebar a way
  to step through a set of rows, and that set could also be every workspace in a waiting or
  unviewed state, so one key takes you to the next agent that needs you. Worth judging only
  after living with search. *Start in:* the stepping in `Sidebar::Input` (`step_search`),
  reading `@attention` and the dot states; it needs its own key, since `n` is scoped to a
  search. **Priority:** P3.

## json 3.x follow-ups

- **One bad `\u` escape makes json 3.x reject a whole Claude session file.** *Why:*
  `JSON.parse` in json 3.1.0 raises on a lone surrogate (`unpaired trailing surrogate`),
  where 2.18.3 returned an invalid string that `scrub_strings` then cleaned. `read_json`
  rescues to nil, so that session loses its ⇅ link and drops out of the other session-file
  checks. `test_a_lone_surrogate_in_one_file_never_takes_the_others_down` already fails
  wherever the json 3.1.0 gem is installed; CI still has Ruby's bundled 2.x. *Start in:*
  `ClaudeSessions.read_json`, replace lone surrogate escapes before parsing, and check it
  under both versions. **Priority:** P0.

## `switchboard delete` follow-ups

- **The sidebar's `d` could use delete's remote-aware unpushed check.** *Why:* `d`'s
  confirm marks `!` against the base only, so a branch already pushed to a remote still
  reads as at risk, while `switchboard delete` counts commits on neither the base nor any
  remote. *Start in:* `WorkspaceBranches.listing` and `Git.unique_commits`. **Priority:** P3.
- **A `switchboard workspaces` listing with each dispatch's creation id.** *Why:* an agent
  that lost the `id:` line `new` printed can only delete its throwaway by name, which
  skips the generation-token proof. *Start in:* `CLI#list_projects` for the table shape,
  `Creation.all` for the ids. **Priority:** P3.

## Resume after restart follow-ups

- **doctor checks for the macOS power-cut chain.** *Why:* start at login brings everything back
  only once macOS reaches a login session; after a power cut that needs "start up automatically
  after a power failure" and automatic login (which needs FileVault off), and nothing tells you
  which link is missing. *Start in:* doctor reading `pmset -g` (autorestart), `fdesetup status`,
  and the auto-login setting, explaining each without advising FileVault off. **Priority:** P2.
- **Tell you when a boot-time restore finishes.** *Why:* on an unattended Mac nobody runs doctor;
  a notification (or a line a phone sees) saying "restored 9, 1 monitor not looping" makes the
  outcome visible. *Start in:* `resume-all --booted`'s finish, `osascript` notification;
  needs notification-permission testing. **Priority:** P3.
- **Start every tmux server through Switchboard.app, not only the login item's.** *Why:* a
  server started over ssh (or from a terminal without Local Network permission) can't reach the
  LAN, and no app can be granted it over ssh; if switchboard started tmux through the frozen
  stub (for example via `launchctl asuser`/`submit`), every server would carry Switchboard's
  grant. *Start in:* the Local Network agent-app work (the stub and `LoginItem` shape), then
  `switchboard`'s server start; needs a live test that an ssh-launched submit is credited to
  the bundle. **Priority:** P3.
- **Make the launcher's `--verify` step blocking.** *Why:* `formula.yml`'s rebuild-and-compare
  is the only check tying the committed Switchboard.app to `launcher/src/main.c`; every blocking
  check compares against MANIFEST, which the same build writes. It runs `continue-on-error`
  until the pinned macos-26 runner shows one byte-identical rebuild. *Start in:* read that
  step's result on a formula run, then drop `continue-on-error`. **Priority:** P1.
- **`switchboard` from a terminal while start at login waits on Local Network.** *Why:* the
  hint prints and the attach clears it at once, and the server it starts keeps the terminal's
  access. *Start in:* `CLI#lan_wait_hint`: wait on BootStatus until the check settles (up to
  `Boot::LAN_BUDGET`), then attach to the server boot starts. **Priority:** P2.
- **A first start at login with no network never raises the prompt.** *Why:* the probe sends
  nothing offline and the launcher exits, and a prompt is raised only while the app is alive,
  so the grant waits for the next login or a `login-item on`. *Start in:* boot recording
  `unchecked` with no physical address; `doctor --lan` or the status line could say to rerun
  `login-item on` once online. Needs the post-release offline-boot check first. **Priority:** P2.
- **The Local Network check at login usually runs before Wi-Fi joins.** *Why:* seen on the first
  reboot after 0.96.0: boot ran seconds after login, found no physical address and recorded
  `offline` (waited 0), though the server was allowed, so `login-item status` reports "offline"
  at an ordinary login instead of the real answer. The network wait (`NetWait`) only runs later,
  in Restore. *Start in:* `Boot#check_lan`: poll `LanProbe.physical_address` within
  `LAN_BUDGET` before calling it offline, and fold the remaining budget into the send loop.
  It also narrows the offline-first-start item above. **Priority:** P2.
- **Boot's smaller edges from the 0.96.0 ship reviews.** *Why:* each fails safe today. A TERM
  outside the LAN wait leaves the record `starting` until readiness times out (trap across
  `start`); `await_ready` can read the record just before boot's failed one lands (re-read once
  on a non-zero exit); `LanProbe.physical_address` takes the lowest `en` address, not the default
  route's interface; an older release's rewrite moves a bash or fish item to zsh at the next
  upgrade without saying so. *Start in:* `Boot.run`, `LoginItem.await_ready`, `LanProbe`,
  `LoginItem.shell_of`. **Priority:** P3.
- **A monitors-only policy for unattended restores.** *Why:* start at login brings back every
  running workspace, so an ordinary coding agent that was mid-turn carries on with nobody there.
  *Start in:* a `resume_on_restart: monitors` value read by `resume-all --booted`. **Priority:** P3.
- **A per-row "resuming" glyph while a restored session boots.** *Why:* the status line says
  "resuming N", but not which workspaces are still coming back. *Start in:* the sidebar row
  renderer, reading `resume-all`'s progress. **Priority:** P3.
- **`switchboard quit --forget` to quit without resuming.** *Why:* `q` now suspends; stopping
  everything for good (token-burning monitors included) takes the `resume_on_restart: false`
  config edit or an `/exit` in each agent. *Start in:* `Workspaces.quit_all` clearing resume
  records; a sidebar variant needs a new `Keymap::ACTIONS` entry (appended last). **Priority:** P2.
- **Gap-free monitor recovery.** *Why:* a resumed monitor's carry-on prompt doesn't say when its
  last check ran, so an outage can miss or repeat a check. *Start in:* the monitor recording its
  cadence and last completed check beside its ∞ marker. **Priority:** P3.

- **Recover an agent that crashed inside a surviving session.** *Why:* restore only covers sessions
  that died; an agent that exits on its own while its tmux session lives stays at a shell
  (`session-exists`). *Start in:* the sidebar scan seeing a record whose agent is gone and pane at a
  shell, after the unprompted-Codex check settles what a deliberate exit looks like. **Priority:** P3.

## Stale-session restart follow-ups

- **Run each monitor check from a clean context.** *Why:* a monitor's conversation only
  grows, and that context size, not restarts, is what its checks cost: 6-hour checks rebuild
  76k–174k tokens each, a 30-minute monitor re-reads tens of millions of cached tokens a few
  days in. *Start in:* the playbook-only version first (each check in a subagent, state on
  disk), measured before anything else; only if monitors still grow, a
  `restart-stale --clear-self` that types `/clear` into the asker. It
  must first answer: clearing the wrong conversation (bind it to the asker's pid, procStart
  and session id), a crash or reboot between the clear and the next check losing the
  heartbeat (`/restart` restores only cron jobs from the current transcript, so a job made
  before a `/clear` is gone), and its size (reviews put it at 700–1,000 lines). **Priority:** P2.

- **Don't restart onto a Claude version the monitor hasn't vetted.** *Why:* `restart-stale`
  moves every idle session to whatever is installed; a release that breaks a hook contract
  would reach all of them at once. Today the monitor orders it (grep the changelog, then
  restart), which is enough until a bad release lands. *Start in:* a `--max-version` (or a
  vetted-version marker the monitor writes) read by `Restart.stale`. **Priority:** P3.

- **Codex adapter for `restart-stale`.** *Why:* switchboard runs either agent, and the
  Claude path ships first. Codex has no `/restart`: the plan is `/quit` then
  `codex resume <id>` in the same pane, its running version read from `lsof -d txt`.
  *Start in:* the plan's "Codex adapter" section; first prove one faithful quit-and-resume
  through switchboard's normal launch path (shell-launched and pane-root panes) and handle
  Codex's startup "Update available" menu. **Priority:** P2.

## Home aquarium follow-ups

- **A hand-typed `switchboard tank` in home's shell can be respawned by a reload.** *Why:*
  `HomeTank.live?` accepts any tagged pane whose tank is a child of the pane's process, so
  a tank someone runs by hand in home's login shell looks launcher-run, and the next
  `reload-sidebars` respawns that pane, ending the shell. *Start in:* bind `live?` to the
  launcher (a pane option the launcher sets to its own `$$`, or refuse in `Tank.run`
  without a launcher-set env var). **Priority:** P2.
- **One failed tmux query makes the tank exit.** *Why:* `Runner#live` exits 0 when
  `pane_shown?` returns nil, which also happens on a transient failure (a fork error under
  load), not only a dead server. With home's sidebar dismissed, the pane closing ends
  `sb/home`. *Start in:* require two failed checks in a row before exiting, or have the
  launcher fall back to a shell on rc 0 when the window has no other pane. **Priority:** P2.

- **A treasure chest beside the sunken ship that opens when a PR merges.** *Why:* the tank
  shows agents, but merges are the other good-news moment of the day, and the ship already
  sits on the sand. *Start in:* `Pr`'s cache for merged state. The snapshot (`TankSnapshot`)
  would gain an optional field, and an older tank shows scenery for a version it doesn't
  know. *Effort:* human M / CC S. **Priority:** P3.
- **A screensaver: tmux `lock-after-time` shows the tank full-screen in any session.**
  *Why:* the tank has the most value when you aren't working. Both outside reviews
  called this the bigger version of the idea. *Start in:* the tmux fragment the installer
  writes (`lock-command`). The snapshot is only fresh while home is visible, so the
  screensaver needs its own writer, or a home sidebar that keeps publishing while
  locked. *Effort:* human M / CC S. **Priority:** P3.
- **`switchboard tank --audition`: preview every creature, pose and colour in the
  terminal.** *Why:* once the big creatures land, changing their art means building a
  scratch script or a populated sandbox. *Start in:* the seeded scene from the tank tests;
  draw each species' poses facing both ways, in every look colour. *Effort:* human M / CC S.
  **Priority:** P3.
- **The puffer inflates on a sparkle leap.** *Why:* each species could celebrate a landed
  turn in its own way, and the round fish is the obvious first. *Start in:* a new inflated
  pose in `Sprites`, shown for the leap's frames. It needs an art pass. *Effort:* human S /
  CC S. **Priority:** P3.
- **A sidebar jump to the next waiting workspace.** *Why:* a creature tapping the glass
  says something needs you, but nothing takes you from the creature to its row. *Start
  in:* a `Keymap::ACTIONS` entry (added last) that moves the cursor to the next `◆` row.
  *Effort:* human S / CC S. **Priority:** P3.
- **A `tank_scale: auto | small` config key, if the motion proves too busy.** *Why:* the
  animated creatures sit beside your work all day; `home_tank: false` is the only quieter
  option today. *Start in:* the `SWITCHBOARD_TANK_SCALE` override the model already reads.
  Add it only if daily use asks for it. *Effort:* human S / CC S. **Priority:** P3.

## Folder projects follow-ups

What's left after PR 1c (which shipped the refusal tokens and exit codes, the delete
guard for a lost session marker, and the small fixes). Each fails safe today, never by
removing files. Pick these up only if real use of a standing agent shows the need: there's
no evidence yet that markers get lost (a `git clean` can't reach a folder project unless
it sits in a repo). The reviewed designs are in the gitignored
`thoughts/folder-projects-pr1c-plan.md`, sections 2-4 and 7, marked DEFERRED.

- **Lost-marker repair (1c-b).** *Why:* doctor prints a `printf` to restore a lost project
  marker, and a lost session marker has no repair (delete refuses it as `[not-yours]`).
  *Start in:* the plan's design: a `FolderIdentity` store outside the folder (inode, device,
  birth time; backfilled while markers are intact), `switchboard repair-marker`, a
  `[project-unmarked]` delete token, and `--adopt` only through a human. **Priority:** P2.
- **A lost project marker has wide effects.** *Why:* every `switchboard delete` then refuses
  `[listing-failed]` for all projects (fails safe). *Start in:* `Deletion.listings` leaving
  just that project out needs the hidden-project ambiguity guard in the plan's section 3.
  **Priority:** P2.
- **Teardown and forced-delete checks (1c-c).** *Why:* the sidebar's project `d` kills
  sessions by name prefix without checking each session's path (new names can't collide, an
  old config can); a forced delete trusts the folder it checked, so one replaced while its
  session closes would go as the old one. *Start in:* the plan's sections 4 and 7 (an ops-layer
  `Teardown` resolving ownership by membership, then deepest root; a `--folder-id` the
  reap compares). Even with that check, a rename in the instant before `rm_rf` could swap
  the folder; moving it into a private staging folder first, verifying it there, then
  removing it would close that window. **Priority:** P2.
- **`--json` output for add/clone/create/remove.** *Why:* agents can parse the tokens now,
  but a structured result (entry, token, changed, fix) would spare them the line format.
  **Priority:** P3.
- **A keyed `switchboard new`.** *Why:* `create` is safe to re-run, but every `new` starts
  another workspace, so a retried setup script makes two. A caller-supplied key would let a
  retry find the first. **Priority:** P3.
- **Review residuals from 1c.** Each needs an unlikely race or setup, and each fails
  safe or was already true before 1c. *Delete:*
  - An interrupted delete whose folder is already gone isn't counted as a candidate.
  - A marker restored between delete's two scans hides that session from both.
  - A registered project whose folder can't be traversed drops out of the ambiguity check.
  - A second reaper racing a partial one can drop its recovery receipt.
  - A bare repo whose folder also holds a project marker is listed as a folder project.
    This one belongs with 1c-c.

  *Registering:*
  - Rollback of `create` or `clone` removes a folder another process registered in the
    meantime (an `add` of a case-variant name).
  - The `create` repeat check doesn't ask git: a `.git` file reads as `[exists]`, and an
    empty `.git` directory reads as a repeat.
  - The folder-overlap check misses a folder project whose config entry has no `kind`.
  - A failed `git init` cleanup is reported as `changed: none`.

  *Clone and tmux:*
  - A post-checkout hook's background child keeps the clone's stderr open.
  - ssh prompts can still reach the sidebar's terminal, and a stalled clone can't be
    cancelled.
  - A tmux socket path that is too long counts as no server.
  - A sidebar left on its remove confirm can unregister a same-named replacement project.

  **Priority:** P3.
- **Smaller ones.** `reserve` doesn't skip a placeholder a renamed session already holds in
  the names store; an unforced removal still has a sub-millisecond window between reading
  and unlinking the hooks file; a folder delete walks a big session twice. **Priority:** P3.
