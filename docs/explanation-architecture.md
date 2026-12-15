# Explanation: architecture

This explains *why* switchboard is shaped the way it is — the decisions a
contributor (or a future you) needs to hold in mind before changing anything. For
the *what*, see the [reference docs](reference-cli.md); for the agent-facing map,
see [CLAUDE.md](../CLAUDE.md).

## The problem

Conductor and emdash give a great glanceable view of parallel agent workspaces,
but they own a database, run an Electron app, and want the mouse. Switching
between worktrees means reaching for a trackpad or a command palette. The goal
was the same overview, driven entirely from the keyboard, with no daemon, no
database, and no build step — something that stands up on a fresh machine in one
command and gets out of the way.

That goal forces a few decisions.

## Git is the source of truth at runtime

Switchboard does not maintain a database of worktrees. It runs `git worktree
list` and renders what it finds. The config (`~/.config/switchboard/config.yml`)
is *only a registry* of which repos to scan — names and paths, plus a few
optional knobs.

This is the single most important design choice, and most of the others follow
from it:

- **No sync problem.** A worktree you create with plain `git`, or that emdash or
  Conductor creates, shows up the instant git knows about it. There's nothing to
  reconcile, no import step, no stale rows. emdash and Conductor are peers, not
  dependencies — their worktrees appear because git finds them.
- **No coupling.** Switchboard imports nothing from those tools. `install`/`init` write
  an empty config; the add-project flow grows it.
- **PR badges are the one thing git doesn't know,** so they come from `gh` —
  cached on disk (`~/.cache/switchboard/prs`) so the UI never blocks on the
  network. That cache is the only piece of external state, and it self-refreshes
  (see [agent presence](explanation-agent-presence.md) for the triggers).

The trade-off: every render shells out to `git`. That's cheap (worktree list is
fast, and the per-worktree reflog parse is cached by mtime), and it buys
correctness for free — the map is never out of date with the territory, because
the territory *is* the map.

Nothing outside one adapter asks git for that list directly, though. Every caller lists
a project's workspaces through `WorkspaceList`, and asks which repo a path belongs to
through `Model` (`hook_root`, `workspace_at`) or `Registrar`. For a git project those
answer exactly as git does; a [folder project](#folder-projects-the-filesystem-is-the-truth),
which has no git behind it, answers through the same few places from its markers instead
of every caller asking git about whatever repo happens to enclose it. `test/git_listing_guard_test.rb` fails when a new direct call appears.

### The PR cache keeps a badge as long as its branch

gh's queries are windows, not the full history: the 200 most recently *updated* PRs
(`--search sort:updated-desc`, falling back to the plain creation-ordered list if the
search API fails), plus every open PR up to `OPEN_LIMIT`. A merged PR that's been quiet
for a long time falls out of both. But its badge has to stay for as long as its row
renders; you remove a workspace or a branch, never a badge. Once the branch is gone, so
is the badge.

So the cache is *sticky*: `Pr.refresh` merges each fetch onto the previous map instead of
replacing it. Around that:

- **Rows the windows never saw get backfilled.** A branch that renders but never appeared
  in a query gets a capped per-branch `--head` lookup. `branches_in_reach` is each
  non-primary worktree's reflog lineage down to its last row, under the same
  `max_branch_history` cap as the rows. That includes deleted branches with no row, since
  finding a PR for one gives it a row. `Pr` sits below `Config` in the layers, so `CLI#refresh` passes that value down. A
  branch with no PR is cached as null, so it's
  asked about only once.
- **Stale open badges are re-checked.** A cached OPEN badge missing from an open query
  that *wasn't* full is provably stale, so it's queried again.
- **A reused project name starts fresh.** A `//repo` identity marker keeps a project name
  reused for a different repo from inheriting the old repo's badges.
- **Badges go with their branch.** Each write keeps only the badges of branches that
  exist locally or are in reach of a workspace's rows, and `switchboard delete` drops the ones it deleted
  unless another workspace still shows that branch in its history (`Pr.forget`). When git can't list the branches, nothing is dropped, so a failed read
  can't empty the cache.
- **Writes are atomic, and the last step is locked.** Several sidebars refresh the same
  file, so the write goes through `MarkerBlock.atomic_write`. The final re-read, prune and
  write run under a lock on the cache file, and the branch lists are read inside it, so a
  refresh that fetched before a delete can't write the deleted branch's badge back.

### A deleted branch keeps its row only for its PR

Branch rows come from a worktree's HEAD reflog, which remembers every branch the worktree was
ever on and isn't told when one is deleted. Showing every name would leave a row for each
scratch branch an agent made and threw away. Showing only branches that still exist would lose
the merged PRs whose branches were cleaned up, and those are what the rows are for.

So a deleted branch gets a row only when the PR cache has a PR for it (`Pr.row?`). "gh found no
PR" and "we haven't heard yet" both mean no row, because without a badge the row has nothing to
say: the branch can't be checked out or diffed. That also keeps rows from flickering. A failed
lookup leaves the cache as it was, so it can't take a row away. A PR learned about late, on a
fresh cache for example, adds the row and its badge together. If git can't list the branches,
nothing counts as deleted.

Deleting a branch doesn't touch the reflog, so the memoized reflog parse holds every name, and
the rule and the cap run on each reload. `Tree` lists a project's branches at most once per
reload, and only when a history holds a name that isn't checked out somewhere and has no PR.

The row can go while it's selected, because an agent can delete the branch in the background.
The cursor then moves to that branch's workspace. If the workspace is gone too, it moves to a
neighbour in the same project, or to the project's header when there's none.

### Folder projects: the filesystem is the truth

Some agents have no repo to work in: a standing agent that watches the other workspaces,
or a caretaker that keeps notes. A *folder project* gives them a workspace anyway. It's a
project with no git behind it, and each of its sessions is a plain subfolder of the
project's folder.

With no git to ask, the folders say what they are. The project's folder holds a
`.switchboard-project` marker, and each session holds a `.switchboard-session` marker:
one small JSON object carrying the record that built it, its birth time (which orders the
rows) and the token that proves a folder is the one that record built. The config says
`kind: folder` too, so a project whose marker went missing is never mistaken for
something git should answer for, but the markers decide which subfolders are sessions.
Keeping that on disk rather than in a session registry keeps the config what it always
was, a list of projects, and means no two sidebars can disagree about a list they both
write.

A session is a subfolder, not the project's folder itself, because everything an agent
keeps is keyed by the folder it starts in: Claude's history and `--continue`, Codex's
resume, switchboard's own name, order and dot. One folder per session keeps those apart,
exactly as worktrees do. Claude asks to trust a folder the first time it starts in one;
trusting the project's folder once covers every session made under it, so that step is
offered once, when the project is made, and never done for you (Claude's trust store is
its own).

Every caller lists a project's workspaces through one seam, so most of switchboard doesn't
know the difference. The places that do are the places git would have answered: a
session has no branch, no PR and no diff count; it runs no global setup; rename changes
only its name and session; and delete can't ask git whether the agent's work is saved. So
delete treats anything in the folder that switchboard didn't put there as unsaved work: an
agent or a script is refused (`has-files`), and only a person removes it, with `--force`
or the sidebar's confirm, which shows what goes. Without that approval, removal deletes
switchboard's own files one by one and the folder with `rmdir`, never recursively, so a
file written after the last check keeps the folder, and its marker and hooks file go back,
so what stays is still a working session. A git checkout inside a session that's
linked to a folder outside it stops even a forced delete.

A folder project can sit inside some git repo (a home directory that's a dotfiles repo puts
the default worktree root inside one), and asking git about it would list that repo's
worktrees as the project's own. So "which workspace is this path in" asks the folder
projects first, by realpath against each registered project's folder, and git only
outside them. Git's own "which repo is this" answers no repo anywhere inside a folder
project that sits in that repo, and the check stops at the repo's top, so a repo kept
inside a session (an agent's `git init`) still answers for itself. Releases from before
folder projects leave a marked project alone entirely, and a folder project can't be made
while a sidebar running one is up.

The markers are a cross-version contract: their names, format and meaning never change
(new keys only), so code from any release can tell what it's looking at.

## One data model, one front-end

```
Config ─┐
Git ────┼──▶ Model ──▶ Tree.nodes ──▶ Sidebar (the only front-end)
Pr  ────┘   (project    (ordered      (hand-rolled ANSI TUI in a
            → worktree   Node structs)  narrow tmux pane)
            tree)
```

- **`Model`** (`model.rb`) assembles the `project → worktree` tree from `Config`
  + `Git` + cached `Pr` data. A `Worktree` knows its branch (live HEAD, from git),
  its PR badge, and whether it's the project's primary checkout. (The struct also
  carries a dirty flag, but the sidebar builds the model `with_dirty: false` — 16
  per-worktree `git status` calls would be too slow on the synchronous paint, so
  dirty is left unread.) `Model.workspace_at` answers which registered workspace a path
  is in, for the commands and hooks that start from a folder. A caller that wants the git
  root, registered or not, asks `Git.toplevel` instead.
- **`Tree.nodes`** (`tree.rb`) flattens that into an ordered list of `Node`
  structs: a project header, its workspaces, and — for a workspace that has held
  more than one branch — inline branch rows. The branch history comes from the
  worktree's own HEAD reflog (`Git.branch_history`), a signal neither GUI uses.
  This is the multiple-PRs-per-workspace case made visible.
- **`Sidebar`** draws the nodes as a 3-level tree in a fixed-width tmux pane. No
  fzf, no curses — a hand-rolled ANSI renderer. It is the *only* navigator.
  `sidebar.rb` is the run-loop core. The rest is split into concern files
  under `sidebar/`: `edges`, `update_cue`, `reloader`, `search` and `paste_frame`,
  collaborator classes that own the agent-edge fan-out state, the update line's, the code
  reload's, the `/` search's and bracketed paste's (which bytes of a read are pasted text),
  and the `render`, `input`, `actions`, `prompt` and
  `rows` mixins. It's one class in several files, each with its own
  `test/sidebar_*_test.rb` built on the shared `test/support/sidebar_case.rb`.
- **`view.rb`** holds the compact badge helpers the sidebar uses: the PR's state shown by
  color, with just the `#number` (`pr_identifier`, `pr_tag`), and the `+adds −dels` count
  (`diff_label`, `diff_tag`), to fit the ~40-column pane.

The primary trunk checkout (`primary`) is always filtered out as a switch target
(you never switch *to* `main`).

## Layers

`lib/switchboard/` holds many files. Most are small, with one job each. In one flat
folder they wouldn't tell you which files talk to tmux, which hold switchboard's own
state, and which are the commands people run, so every new piece of code would land
wherever the nearest example was, and the codebase would slowly tangle.

So each file belongs to one of five layers, and its folder says which: `support/`,
`adapters/`, `state/` and `ops/`. The interfaces (`cli.rb`, `hook_commands.rb`, `sidebar.rb`
and `sidebar/`, `tank.rb` and `tank/`) sit at the top of `lib/switchboard/`. A file may use anything in its own layer or
a lower one, never a higher one:

| Layer | What lives there | Examples |
|---|---|---|
| **Support** | Plumbing with no switchboard concepts: atomic writes, marker stores, process identity | `MarkerBlock`, `KeyedMarkerStore`, `ProcessIdentity` |
| **Adapters** | One module per outside thing, answering questions about it and degrading to `[]`/`{}`/`nil` | `Tmux`, `Git`, `Pr` (gh), `ClaudeSessions`, `AgentState`, `Width` |
| **State** | Switchboard's own nouns: the workspace model, dispatch records, the per-workspace markers, and the snapshot of what's running where | `Model`, `Tree`, `Creation`, `Attention`, `Config`, `Presence` |
| **Operations** | One module per thing a person or agent can trigger | `Creator`, `Rename`, `Workspaces`, `Installer`, `Upgrade`, `CodeReload`, `Doctor` |
| **Interfaces** | Turn keys, commands or hook calls into operations and show the result | `CLI`, `HookCommands`, `Sidebar` and its concern files, `Tank` (home's aquarium) |

The sidebar is still the one front-end a person navigates with (see
[above](#one-data-model-one-front-end)). The CLI is the other interface: the commands you
type, and the entry point tmux hooks, agent hooks and background workers call back into.

The direction is the point. A tmux query belongs in an adapter, so it never needs to know
the sidebar exists. A rule both interfaces share belongs in an operation, so the sidebar
key and the CLI command can't drift apart. `Width` sits with the adapters even though it's
a view setting: it is one small file read deep inside `Tmux`'s session setup, and it
depends only on support files.

### Where state files live

`lib/switchboard/support/paths.rb` is the one place that knows where a store under the XDG roots
goes (the config file keeps its own path, in `Config`). `Paths.state`, `Paths.cache` and
`Paths.data` each take the store's leaf name, plus its override variable where it has one.
Every result is UTF-8, even under a C locale, where Ruby hands the
environment back as raw bytes that can't be joined with the rest of a message. The file
also holds `Switchboard.env`, the UTF-8 environment read, and the two canonicalizers:
`Paths.real_or_self` for a best-effort key, and `Paths.real_or_nil` for a path that must
match nothing once it stops resolving.

An exported-but-empty path variable counts as unset, for these stores and for the config
file, the install's bin directory and `CODEX_HOME`. Taken literally, an empty string expands
to the current directory, and a store's cleanup would delete the files there. The shell
reporter in `HookFile::SCRIPT`, which has to keep its own copy because it runs without Ruby,
reads it the same way. `test/paths_test.rb` pins all of this, so a change here is deliberate.

### The layer test holds it

`test/layers_test.rb` checks every file under `lib/switchboard/` on every run. It reads
each file's layer from its folder and fails when:

- a file sits outside the layer folders, and isn't an interface or pinned;
- a top-level constant is defined in two files, so its layer would be ambiguous;
- a file references a constant from a higher layer, or requires a file from one;
- any file but `root.rb` locates files relative to itself with `__dir__` or `__FILE__`.
  Such a file changes meaning when it moves. If `CodeReload`'s root shifted, `stale?`
  would read true on every tick, and every sidebar would re-exec forever.

That last rule has one home. `lib/switchboard/root.rb` defines `Switchboard::ROOT`, the
install this process loaded (a keg's real path under Homebrew, the checkout otherwise),
and `CodeReload`, `Installer` and `Sandbox` all take their root from it. They require
`root.rb` directly, so each still loads on its own, which `test/root_test.rb` checks
against the repo as the test sees it. `root.rb` is pinned: it must never move out of
`lib/switchboard/`, because `ROOT` is computed from where it sits. `version.rb` is pinned
too, because `UpdateCheck`, `packaging/release.rb` and the release workflow read it by path.

`lib/switchboard.rb` itself isn't scanned. It's the entry point that requires everything,
so it has no layer.

References come from Ruby's own tokenizer (Ripper), not from a text search. A name that
only appears in a comment, a string, a symbol (`:Config`) or a heredoc, such as the shell
script in `HookFile::SCRIPT`, is never counted as a dependency. A file Ripper can't parse
fails the test instead of being half-read. Nested names don't count either:
`Sidebar::Edges` is a use of `Sidebar`, and a constant a file defines for itself
(`CodeReload::VERSION`) doesn't count as the top-level one. Only constants count here: a
method called on `Switchboard` itself isn't an edge, and a `require_relative` gets its own
check against the same layer order.

A known violation goes in the test's `ALLOWED` table, with a note on what removes it. The
table is empty today, and it only shrinks: once an entry
is fixed, the test fails until the entry is deleted. An entry covers a whole pair of files,
though, so a *new* reference between those same two files goes unnoticed until the entry is
removed. Keep the entries few and short-lived. This is the same idea as Packwerk's constant analysis,
done with the standard library to keep switchboard free of gems.

## The binary re-invokes itself to spawn the sidebar

`bin/switchboard` exports its own absolute path as `$SWITCHBOARD_BIN`. `Tmux.spawn_sidebar`
uses that to `split-window` a pane running `switchboard sidebar` beside each
session. So the sidebar is just the same binary in a different mode, and tmux —
not a daemon — owns its lifecycle. The same trick lets the tmux hooks call back
into the binary (`poke-sidebar`, `sidebar-sync`, `tmux-bind`). `cli.rb` dispatches
the user-facing commands plus the tmux-internal ones like `toggle-sidebar` and
`poke-sidebar`.

Bare `bin/switchboard` adapts to where you run it (`CLI.start`). Inside tmux it toggles
the sidebar, like the bound key. From a plain shell it sets up and attaches the home
session (`Tmux.go_home`), so starting switchboard is always one command. Every command
and flag is in [Reference: the `switchboard` command](reference-cli.md).

## tmux is the window manager

Each worktree maps to exactly one tmux session named `sb/<project>/<name>`
(`Tmux.session_name`), where `<name>` is the workspace's display name: its stored name if
it has been renamed, otherwise its folder name (see
[a rename never moves the folder](#a-rename-never-moves-the-folder)). The name is only a
label, though. Switchboard finds a workspace's session by the folder the session was
created in (tmux's `#{session_path}`, `Tmux.session_for`), so switch, delete and prune
can't mistake a session for another workspace that happens to want the same name.

`tmux.rb` holds the shared constants and two small doors, `Tmux.run` and `Tmux.query`. The rest of
the module is split by concern under `adapters/tmux/` (`sessions`, `sidebar_panes`, `presence`, `notify`,
`keys`), still one `Tmux`. The reload code in `CodeReload` and the `e` pane in `Editor` reach tmux
through those doors, so a test that stubs `Tmux.system` or `IO.popen` still catches their calls.

- **Switching** (`↵`) creates the session on demand and attaches a fixed-width
  sidebar pane. On a session switch, a tmux hook "pokes" the sidebar with `C-l`
  (`poke-sidebar`) so it reloads.
- **Only a new session gets a start line.** When `Tmux.ensure_session` *creates* a
  session (never on a re-switch), it types the session's `start` line into the window.
  `ensure_session` returns whether this call created it (false if it already existed or
  `new-session` failed), and a live session is never disturbed.
  - Switching into a workspace whose session died starts the project's resolved
    `session_command` (`Config#session_command_for`: a global default plus per-project
    overrides). That's the "how the agent starts" knob, for example
    `claude --dangerously-skip-permissions`. Empty means a plain shell.
  - A *new* workspace starts the dispatch launcher instead.
- **Creating** (`n`) happens in the background and never moves you. It writes a
  Creation record; a detached worker builds the worktree and opens a *detached*
  session, and the one line typed into it is `switchboard launch <dest>`. The
  launcher runs the `worktree_creation_command` (the setup a fresh checkout needs —
  `.env`, `bundle install`) through `sh -ec` as one argument, so a multi-line script
  survives intact and the first failing step stops it. Only after setup succeeds
  does it start the agent, as its own child — so the agent never opens on a
  half-built tree, whatever the `session_command` looks like. Setup runs once per
  *worktree*: a later switch back carries the bare `session_command`. See
  [background dispatch](explanation-background-dispatch.md) for the full lifecycle.
- **The `sb/` prefix is the ownership signal.** There's no separate session
  registry; a session named `sb/…` is switchboard's, anything else isn't. This is
  what lets `prune` reconcile sessions against worktrees (`reconcile.rb`) without
  tracking state — it diffs the live `sb/` sessions against the worktrees git
  reports, matching each session by the folder it was created in.
- **`sb/home`** maps to no worktree (it lives in `$HOME`), so it never matches a
  project prefix and is never pruned. It's the safe fallback (deleting the
  workspace you're *in* switches you here first, then kills it) and the stable
  launch base (bare `switchboard` from a shell lands here).

## A rename never moves the folder

A new workspace is born with a random placeholder folder name, like `gentle-lantern-3f9a`,
and gets a real name later (from you with `r`, or from its agent with `switchboard
rename`). The obvious way to rename it would be to move the folder. Switchboard doesn't,
and the folder keeps its birth name for as long as the workspace lives.

The reason is conversation history. Claude and Codex both file a session's history under
the directory it ran in, as the operating system reports it (`getcwd`). Move the folder and
`claude --continue`, `/resume` and `codex resume` all go looking under the new path and
find nothing, while a session still running keeps writing under the old one. Keeping that
working across a move takes agent-specific code that follows each agent's private storage
layout, and breaks whenever an agent changes it. A folder that never moves needs none of
that: every agent, present or future, finds its history where it left it.

So what a workspace is *called* lives apart from where it lives. The names store
(`Names`, one small file per workspace under `$XDG_STATE_HOME/switchboard/names`) maps a
folder's real path to its name, and a workspace with no entry is called by its folder
name. `Worktree#display_name` reads it, and the sidebar, the tmux session, the branch and
Claude's session title all follow the display name. A rename changes the stored name, the
branch (only while it's unpushed and still matches the old name), the tmux session in
place, and Claude's title. It runs under the project lock and refuses a name another
workspace, folder, in-progress build or live session in that project already uses. Names
are compared the way tmux will spell them, so `foo.bar` and `foo-bar` count as the same.

The cost is that a folder's name on disk stops matching what you call the workspace.
`switchboard path <name>` closes that gap for shells and scripts: it prints the folder of
the workspace with that name, and `switchboard name` goes the other way, from a folder to
its `project/name`. `doctor` does the same in its own output: a line about one workspace
leads with its name and puts the folder after it.

Every sidebar is its own process, and one still running older code would show folder names
and race a rename. So a sidebar that reads stored names says so with a pane option
(`@sb_caps`, set alongside the `@sb_reload` tag and cleared before every re-exec), and
rename refuses with `[stale-peers]` while any sidebar doesn't advertise it. When tmux is
running but can't list its panes, rename refuses with `[panes-unknown]` instead: a sidebar
it can't see isn't proof there is none.

## Adding a project

The add-project flow (`Registrar`, `registrar.rb`; the sidebar's `a`, and the CLI's
`add`, `clone` and `create`) has three modes:

- **register** a repo that's already on disk;
- **clone** one from a URL into `projects_root`;
- **create** a brand-new empty repo there.

All three end in the same `Config.add_project` write, so the CLI and the sidebar can't
drift apart.

Create is the subtle one (`Git.init`). A bare `git init` leaves an *unborn* HEAD, and the
`git worktree add … <base>` that `Creator` runs for `n` fails with `invalid reference`
against it. So `Git.init` makes an empty initial commit, which makes the repo
worktree-able right away. Around that commit:

- **No `-b`.** It honors your `init.defaultBranch`, and `register` reads the base from
  `current_branch`.
- **Your global setup can't break it.** `--no-gpg-sign` and `--no-verify` keep a global
  signing key or pre-commit hook from failing the synthetic commit.
- **A failure cleans up.** It removes `dest` on any failure, so a retry with the same name
  isn't blocked by a half-made repo.
- **The name has to be stable.** The name is free-form input, so `Registrar.create`
  rejects anything that wouldn't survive sanitizing unchanged (`\A[\w.-]+\z`, no leading
  dot). That keeps the source folder, the project name and Creator's worktree folder
  identical, with no `my repo` vs `my-repo` split.

## Install, doctor and prune

### Install is one command

Setup is `git clone && bin/switchboard install`, or for Homebrew
`brew tap wvmitchell/switchboard && brew trust wvmitchell/switchboard && brew install switchboard && switchboard install`
(`Installer`, `installer.rb`). Install does five things:

1. **Puts switchboard on your PATH.** It symlinks `bin/switchboard` into `~/.local/bin`,
   plus the short `sb` alias beside it. If something else already owns `sb`, the alias is
   skipped and the real command still installs.
2. **Wires tmux.** It adds a marker-delimited line to the tmux.conf tmux actually loads
   (found via `#{config_files}`), sourcing the self-locating `switchboard.tmux` fragment.
3. **Writes a starter config.** It's an annotated template (`Config::SCAFFOLD_TEMPLATE`)
   that shows every optional knob but whose only value-carrying keys are `worktree_root`
   and `projects`, so its *effective* config equals `default_data`.
4. **Offers the global codex hooks block.** This is opt-in and prompted, since it writes
   your personal `~/.codex/config.toml` (see
   [agent presence](explanation-agent-presence.md)). `--codex-hooks` and
   `--no-codex-hooks` skip the prompt, and without a terminal the default is no.
5. **Refreshes the Claude hooks in existing worktrees** that already have them, through
   the same `refresh_wiring` as `switchboard upgrade`, and only when run as the
   `switchboard` on your PATH.

A few details of the starter config matter:

- **Nested headers are present but empty.** The nested-map headers (`sounds`,
  `tmux_keys`, `sidebar_keys`) are uncommented but empty. An empty map reads exactly like
  an absent one (`@data["sounds"]` is nil either way), so they change nothing. But a child
  override is then one uncomment away with its parent already in place, and a key can't
  end up orphaned at the margin because its header was commented out.
- **Tests check the effective shape.** `assert_effective_default_config` compares the
  parse with the nil headers removed.
- **The comments are temporary.** They're stripped by the first `add_project` rewrite
  (a `YAML.dump`), after a new user has read them.
- **Misplaced keys are caught.** Stray top-level keys, usually a misindented child, are
  reported by `Config#unknown_keys` through `doctor`. A key switchboard used to read, such
  as `agent_state_hooks`, gets a "retired" hint (`Config::RETIRED_KEYS`) instead of the
  typo guess.

### The tmux fragment

The fragment runs `switchboard tmux-bind`, which binds the configured keys (see
[below](#configurable-tmux-keys)), and sets five indexed hooks:

- **`client-session-changed[99]`** pokes the now-visible sidebar to reload when you switch
  sessions.
- **`after-new-window[99]`** gives a new window its own sidebar when the session is showing
  one (see [per-session visibility](explanation-sidebar-lifecycle.md)).
- **`session-window-changed[99]`** pokes the sidebar when you switch *windows* within a
  session, which isn't a session change. It runs `poke-window`, gated to `sb/` sessions so
  the global hook does nothing elsewhere.
- **`session-created[99]`** and **`session-closed[99]`** run `note-live` in the background,
  recording which workspaces have a session so they can come back after a restart (see
  [Coming back on its own](explanation-agent-presence.md#coming-back-on-its-own)).

Every step is idempotent, and `uninstall` reverses all of them. It clears the five hook
slots (`Installer::HOOK_SLOTS`), the bound keys, the `@switchboard-*` options and the
global codex `[hooks]` block.

### What doctor checks beyond presence

**Hooks that are live, not just configured.** `doctor` reports whether those hooks are
loaded in the *running* server. They go stale after a `git pull` until tmux reloads.

**Leftovers from deleted workspaces.** Every store that keeps something per workspace (the
bold, ∞ (and which process declared it), alert and ◷ markers, agent hook states, rename-sync
outcomes and worker claims, `restart-stale` outcomes and Remote Control progress, hide
markers, dispatch records) is a
row in one registry, `Leftovers`. An entry is a
leftover when the folder it belongs to is gone. It is also one when that folder sits inside
a registered project's folder under the worktree root but isn't a worktree git lists: a
half-removed tree that a late writer touched. That second rule runs only when every
project's worktree listing was read in full, since a failed read must never make a live
workspace look deleted, and it never applies outside the worktree root, where the global
codex hook reports from folders switchboard doesn't own. Entries that carry a process id
instead of a path (rename-sync worker claims and typing locks) are leftovers once that
process is dead, and a crashed writer's temp file is one once it's an hour old and its
writer is gone. `restart-stale`'s outcomes, worker state and Remote Control progress go
only once their pid is provably another process (a failed `ps` keeps them), except that a
session lost during its restart keeps its outcome for a day, a request no worker took is a
leftover after an hour, and a Remote Control menu it didn't recognize, kept to become a test
fixture, is one after a week.

Most of these heal on their own when a sidebar scans, so `doctor` counts only entries left
over for more than an hour, by the file's modification time. A marker a sidebar is about to
collect never flaps the ✗. When some remain, doctor shows one ✗ line with the count per
store and points at `prune`. It also names folders under a project's worktree root that git
no longer lists, with the `rm -rf` to run, and never removes them itself. Doctor reads these
stores without collecting anything, so running it changes no file.

The registry is enforced rather than trusted: a test reads every store location in `lib/`
and fails until a new store is a `Leftovers` row or is listed as global (folds, width, the
PR cache, sounds, the update cache, and the home tank's snapshot and log hold nothing per
workspace; the tank's files hold hashed ids, not paths).

**Orphaned sidebar processes.** A `switchboard sidebar` can outlive its pane. `doctor`
finds them by comparing the number of running sidebar processes (`pgrep`) with the number
of sidebar panes (`Tmux.sidebar_pane_count`). A straggler matters because tmux recycles
pane ids, so it can end up reading a different live pane and double-fire completion sounds.

### Deleting leaves nothing behind

`switchboard delete` and the sidebar's `d` both end in the same place: the folder gone and
nothing switchboard keeps still naming it. The problem is that a workspace leaves traces in
a dozen stores (its name, its dispatch record, the bold and ∞ and ◷ markers, agent hook
states, rename-sync notes and worker claims, `restart-stale` outcomes, the hide marker, a moved workspace's place), and most of them only heal
when some sidebar happens to scan. The approach is one registry, `Leftovers`, that lists
every per-workspace store. Delete clears this workspace's entries from every row, doctor
counts what deleted workspaces left, and prune clears it, so the three can't drift; a test
fails until a new store is a row or is declared global.

The order is what makes it safe to run unattended. Every check runs before anything
changes: the target must be a workspace, not where the caller is, not still building or
being deleted, clean, with every commit on its base or a remote, and with nobody using it
(an agent thinking, a hookless agent process, a live ∞ or ◷, another attached client, a
process left running in the folder). An
agent counts as idle when its newest hook report is `done` and was written after the agent
started, however old: Claude and Codex both report `done` when they start and at the end of
every turn ([agent presence](explanation-agent-presence.md)), so an older one belongs to a
previous agent. Claude's own session file can still veto that, never grant it. A
refusal changes nothing. Then a **receipt** claims the workspace under the project lock and
the row hides everywhere; the session closes; the checks that could have changed run again;
git removes the folder unforced, so it refuses a file written after the re-check; and only
once git no longer lists the worktree does delete forget the name, the branches (each at
the sha pinned at preflight, after checking no other worktree uses it), their PR badges,
the record and the markers. The typing locks of rename-sync workers carry only a Claude's
pid, not a path, so `switchboard delete` records the workspace's agents (with their start times) at
preflight, waits a moment after closing the session for the session's own processes to
exit, and removes a lock
only once its pid is provably not that agent any more, and only while holding the lock, so
a worker typing for a reused pid keeps it. When a forced delete closes a session someone else is still
attached to, they're moved to `sb/home` first rather than detached; `d` does the same. Forgetting waits for the folder because a removal that fails must leave a
workspace that still works.

The receipt is both the lock and the recovery record. It names the workspace, its owner
process, the pinned branch plan and the branches already deleted, and it's rewritten before
each destructive step. It also stores the facts the report is built from (the sessions,
agents, stored name, marker counts and ignored files), never rendered lines, so the dry
run, the report and a resumed delete's report print the same subjects one for one, a
resumed one marking what the dead delete had already done as `already gone:`. If the delete dies, the next one decides from what git lists now,
not from the phase it stored: still listed means every check runs again, gone means the
forget step finishes from the receipt. Prune finishes those too, but only once no files are
left in the folder: files git left behind are yours, so doctor names that folder with the
`rm -rf` to run, and prune waits. Doctor also names a delete that stopped while git still
lists its workspace. Rename refuses while a live receipt exists.

Closing the session isn't enough on its own. A dev server started in the background
(`nohup`, a daemon) leaves the session's process tree, keeps running in the folder, and
writes it back after the delete. So `switchboard delete` looks for every process whose
working folder is in the tree. One under the session's panes goes with the session, an
agent session (an agent with a terminal) is left running, and a tmux server started there
is ignored (it carries every session). Any other blocks the delete by name, forced or not:
delete never signals anything outside its session, because whether a process is debris or
someone's work (a shell, an editor, a server with workers elsewhere) can't be told safely
from outside. Stopping it is one `kill` for the person who knows. Doctor names a process
still running in a folder it would have you remove, since removing the folder first only
gets it re-created.

One window stays open: a writer that passed its "folder exists" check just before the
folder went can still leave a marker. Delete clears its rows a second time at the very end,
and doctor and prune catch anything after that. Agent history is kept on purpose: Claude's
transcripts and Codex's sessions belong to those tools, and they're the only record of what
the agent did.

### Prune only touches what it can prove is stale

**Sessions.** `prune` kills only `sb/` sessions under the prefix of a project it could
*verify*: one whose worktree listing is non-empty and that `Git.worktrees(strict: true)`
read in full. Every configured project it couldn't verify (a missing folder, a failed or
undecodable listing) protects its prefix, since another project's name may sanitize to the
same one (`app.dev` and `app-dev`).

A session counts as backed by a worktree when the folder it was created in is a live
worktree, whatever the session is called. Only a session created somewhere that isn't a
live worktree falls back to matching by name. Each project is decided under its project
lock, from a fresh session list and worktree read, so a rename running at the same moment
can never make a live session look orphaned.

**Orphaned sidebars.** `prune` also reaps them (`Reconcile.reap_sidebars`). It pairs each
running sidebar with its tty (`Tmux.sidebar_processes`) and SIGTERMs any whose tty matches
no live pane (`Tmux.live_pane_ttys`). So a sidebar that owns a pane is never touched, and an
empty or nil pane list (a flaky or garbled `tmux` read) reaps nothing rather than wiping
every sidebar.

**Only this server's sidebars.** `Tmux.sidebar_processes` is scoped by parent pid to the
tmux server's own children (`ppid == Tmux.server_pid`). A sidebar is a direct child of the
server that ran its `split-window`, so this machine-wide `ps` can only reach sidebars *this*
server owns. A different server's sidebar, such as your real one while a throwaway smoke or
sandbox server runs a prune, is out of range by construction, not just by an env check.

The scope matters because the tty check alone would condemn your live sidebars during a
smoke run: their ttys aren't panes on the isolated server. It fails safe: a nil server
pid, or a wrong assumption about the process tree, reaps too little, never too much.
`SWITCHBOARD_SANDBOX`
is a second guard on top of that: inside a throwaway server, the reap is skipped entirely
(see [the sandbox](#the-sandbox)).

Orphans mostly pile up from interrupted `bin/test-smoke` runs, whose daemon servers outlive
the run; the smoke harness sweeps those before each run.

**Stored names.** Prune also tidies the names store. When a stored name's folder is gone,
prune marks the entry with the time it noticed, and drops it once the folder has been gone
30 days. The wait gives `doctor` time to point at a worktree you moved by hand, so you can
carry its name over. Prune only does this for verified projects, and does nothing when the
store can't be read.

**Leftovers.** `prune` removes every leftover the registry finds (see
[What doctor checks beyond presence](#what-doctor-checks-beyond-presence)) and reports the
count per store. A dispatch record goes by the same rule the sidebar's own collection uses,
re-decided under its lock, so a record someone just acknowledged or that is still building
stays. Names keep their 30-day rule above rather than this one.

**Legacy rename bridges.** Older versions moved the folder on rename and left a symlink at
the old path. Prune still removes those once they dangle (`Reconcile.reap_bridges`).

## Configurable tmux keys

The fragment leaves binding to `switchboard tmux-bind` (`Installer.apply_keybindings` in
`ops/installer/keybindings.rb`). It reads `tmux_keys:` from the config through
`Config#tmux_key`, which is global and resolves with a default like `sound_for`: `toggle`
defaults to `s`, and `home` is unbound.

### Unbinding exactly what we bound

Cleanup remembers the key it bound last in tmux options (`@switchboard-toggle-key`,
`@switchboard-home-key`) and lets go of exactly that. It finds the key from that record, never
by searching `list-keys` for our command, so it can't clobber your own `switchboard` binding,
and it survives the repo moving. tmux key bindings
and `@options` share a lifetime: both die when the server restarts.

The rest of the rules:

- **It binds before it unbinds,** so a key tmux rejects falls back to the default without
  losing the key you'd use to recover.
- **A displaced binding is recorded, then given back.** If binding replaced someone else's,
  that's recorded in `@switchboard-*-clobbered` for `doctor` to warn about, and the whole
  `list-keys` line goes in `@switchboard-*-displaced`. Both survive reloads for as long as the
  role holds the key. Moving off the key, or uninstalling,
  sources that line, so the key comes back with its flags and quoting (tmux doesn't list a
  binding's `-N` note, so that isn't restored). A binding you made on the key since is newer, so
  it's left alone. The record follows its key when toggle and home trade keys.
  `switchboard_binding?` decides what isn't someone else's: any install's path ending in
  `/switchboard`, followed by *either* role's exact subcommand. So neither swapping toggle and
  home nor a moved install's old key is counted as clobbering ourselves.
- **An unsafe install path binds nothing.** A quote or control character in the path can't
  survive the shell a bound key runs in, so `tmux-bind` refuses it (`tmux_safe_path?`), as
  `install` does, rather than replace a working key with a dead one.
- **A refused key is remembered** in `@switchboard-<role>-rejected`.
- **One role never takes another's key.** Cleanup never unbinds a key another role wants or
  now holds (`taken:`), so swapping toggle and home keeps both.
- **Toggle wins a tie.** When the toggle's fallback lands on home's key, home yields, is
  recorded as refused, and `doctor` names it (`Installer.refused_key`).

The decision is the pure `Installer.rebind_ops`, unit-tested through the `run_tmux` seam.
Validation is a minimal denylist (`Config#valid_tmux_key?`), since tmux is the authority on
which keys are real.

**Keys ending in `;` need escaping.** tmux reads *any* argument ending in an unescaped `;`
(such as `C-;`) as a command separator, even through `system` with no shell. So
`Installer.run_tmux` escapes it to `\;`. tmux then records the bound key as a bare `;`, so
`Config#tmux_key` reads the tmux.conf spelling `C-\;` as `C-;`; otherwise the drift check
would never clear. Asking tmux about a key needs the same escape, so `run_tmux` and the
`list-keys` queries share `Installer.escape_semicolon`.

### Applying changes, and catching drift

Editing `tmux_keys` with `e` or `switchboard config` re-applies right away
(`reload_config_poke` and `edit_config` call `apply_keybindings`, and `announce: true`
flashes the result). `install` reloads tmux itself when run inside tmux; run outside, with a
server already up, it needs a tmux reload.

A hand edit of `config.yml` shows up as *key drift* (`Installer.key_drift?`: the configured
key is neither the bound one nor a refused one). `doctor` shows a row per role, and `upgrade`
treats it as stale setup (`tmux_stale?`), so an otherwise up-to-date run re-applies it.

Drift is judged only against the config file the keys were bound from. `tmux-bind` records
that path in `@switchboard-config-path` (`Installer.bound_from?`), because the tmux server's
environment can resolve `config.yml` differently from your shell. Without that, a mismatch
would make every `upgrade` re-run forever.

### A malformed config

A malformed config never crashes anything. `Config#initialize` rescues the parse error to
`{}` plus a `load_error`. The sidebar keeps its last good config, and `tmux-bind` keeps the
keys already bound, binding the defaults only when none are.

But it's never silent either. `doctor`'s config row turns red, and `install` and `upgrade`
print the error and exit 1. `Installer.config_readable?` gates `refresh_wiring`, whose hook
refresh would otherwise walk zero projects and report success.

A file that parses to anything other than a map (a dropped colon makes one string, or a
bare `false`, or a list) counts as malformed too. Only an empty or comment-only file reads
as `{}`.

## Everything degrades, nothing crashes

The house rule, enforced everywhere: every shell-out escapes its args with
`Shellwords` and swallows stderr, and every failure returns `[]`/`{}`/`nil`
rather than raising into the UI. A lapsed `gh` token freezes the badges (it
doesn't blank them — see `Pr.refresh`); a malformed config degrades to empty, is
reported by `doctor` (`Config#load_data`), and makes `install`/`upgrade` print the
parse error and exit 1 (`Installer.config_readable?`); a missing audio player just stays
silent. The TUI is a long-lived loop with a person watching it, so a crash is the
worst outcome — worse than briefly-stale data. `doctor` exists precisely because
the UI degrades *quietly*: it's the honest surface where silent degradation
becomes visible.

## The sandbox

The sidebar is the whole UX, but it's a live tmux TUI the offline suite can't show you.
Checking a UI change means *looking* at it, and running an in-progress branch inside your
real tmux lets its own actions (`go_home`, a reconcile, a `quit`) land on your real `sb/`
sessions.

`switchboard sandbox` (`sandbox.rb`) is the smoke harness with you as the
client. It:

1. boots a throwaway tmux server on an isolated socket;
2. seeds a self-contained repo with worktrees in a range of visual states: a `#12` PR
   badge, a big `+/−` diff, a row with no PR, an expanded multi-branch workspace, and
   agent dots;
3. points the integration at *this* checkout;
4. drops you into an attached home session you drive by hand;
5. tears down the whole server and its state when you detach.

### Shared with the smoke layer

The isolated-server scaffolding is shared with the smoke tests. `IsolatedServer`
(`isolated_server.rb`) owns the socket lifecycle:

- **`make_socket_dir`** makes a short, `0700`, symlink-safe directory with an
  unpredictable suffix.
- **`sweep_stale`** sweeps dead servers' directories, gated on the pid being dead, with a
  prefix per caller (smoke uses `sbk`, the sandbox `sbx`).
- **`isolated_socket?`** is the boundary-aware guard.

`SmokeCase` delegates to it, so the guard that keeps teardown away from a real server has
one source and can't drift.

### Teardown can't leak a server

Teardown and the sweep both go through one primitive,
`IsolatedServer.kill_server(sock_dir)`.

The problem: a tmux daemon *outlives its socket*. Once the socket file is unlinked,
`tmux kill-server`, which finds the server by path, can never reach it. A socket-only
teardown that removed the directory after a kill that had merely been *attempted* would
strand a live daemon where `sweep_stale` (keyed by directory) could never find it.

So `kill_server` does both:

1. **`kill-server`,** confined by `kill_env`. That's the clean path while the socket is
   still there.
2. **A pid-kill guarantee.** `ensure_dead` SIGKILLs the server's pid, the only thing that
   reaches a daemon with no socket.

**Only the throwaway server's pid is ever killed.** The pid comes only from this server,
either read through its own confined socket or from a `server.pid` file that
`record_server_pid` writes at boot. That file stores `pid<TAB>start-time`, and
`recorded_pid` returns the pid only while the live process's start time still matches. A
pid that went stale and got *recycled* to another live process (even your real tmux
server) won't match, reads as nil, and is never killed. On top of that, `ensure_dead` only
SIGKILLs a process that's still a live `tmux`. So it can never reach your real server.

Callers remove the directory only *after* `kill_server` returns, so a kill that doesn't
take can't orphan a daemon.

`test/smoke/isolated_server_smoke_test.rb` verifies this: it unlinks a live server's socket
and asserts the server is still reaped by its recorded pid. The pure pieces
(`recorded_pid`, `tmux_comm?`, the recycle guard) are unit-tested offline.

### Walled off from your real state

`Sandbox` reuses `SandboxTest`'s full environment wall-off. `sandbox_env`:

- **Redirects every state path.** Every `SWITCHBOARD_*`, `XDG_*`, `GIT_CONFIG_*` and `GH_*`
  path goes into the throwaway tree, which sits *under* the socket directory so one sweep
  removes both.
- **Clears `TMUX` and `GH_TOKEN`.** Without clearing `TMUX`, a nested attach from inside
  your real tmux would fail.
- **Keeps your real `HOME`,** so the pane's shell, tmux and Ruby still work. That's safe
  because every state path is redirected.

The seeded config carries `base: main`, `projects:`, `auto_rename: false` and
`home_tank: true` (so home boots on the tank), all in the emitted YAML. Without `base`, the repo (which has no
origin) would default to `origin/main` and break `n` and the diff counts. Without
`projects:`, the tree would be empty. The lone-pane trap (a window left with only its sidebar) is avoided by always
seeding a work pane plus sidebar split, which is never touched.

### Three things that would escape the isolated server

**Two are gated by switchboard itself.** The command exports `SWITCHBOARD_SANDBOX=1`, and
switchboard's own code checks it. (`UpdateCheck.sandbox?` reads it too, only to draw the
seeded update line and skip the check.) Those two:

- **`prune`'s `Reconcile.reap_sidebars` does nothing.** Its `ps`-based process list is
  machine-wide, so inside an isolated server every *real* sidebar would look orphaned and
  get SIGTERM'd.
- **The sidebar's background PR refresh (`maybe_refresh_prs`) doesn't spawn.** The seeded
  repo has no origin, so a refresh would fetch `{}` and wipe the badge you're dogfooding.

**The third is Claude Code's self-updater, which switchboard can't gate with its own
flag.** It would install under the redirected `XDG_DATA_HOME` but repoint the *global*
`~/.local/bin/claude` symlink there, which teardown then deletes, leaving
`command not found: claude` system-wide. So `sandbox_env` also passes Claude its own
opt-outs, `DISABLE_UPDATES` and `DISABLE_AUTOUPDATER`, both set to 1. The first is the
documented superset of the second; both are set to be safe.

### Testing this checkout, not another

The checkout under test is `Switchboard::ROOT`, the code that's actually loaded, not the
symlink-resolved `SWITCHBOARD_BIN`, and printed as a banner. So running `switchboard
sandbox` from your PATH can't silently dogfood the canonical checkout instead.

`test/smoke/sandbox_smoke_test.rb` verifies that the seed renders, that view-state toggles
land in the throwaway tree, and that the self-updater guards reach a pane. The pure pieces
(`sandbox_env`, `isolated_socket?`, `stale_sock_dirs`, the `SWITCHBOARD_SANDBOX` guards) are
unit-tested offline.

## Trade-offs, named

- **Shelling out vs. a library.** Pure stdlib + `git`/`tmux`/`gh` subprocesses
  means zero gems and zero build step, but it means parsing porcelain output and
  paying process-spawn cost. Worth it: the install story is `git clone &&
  bin/switchboard install`, and the code stays readable.
- **Git as truth vs. a cache.** Re-deriving from git every render costs
  subprocesses but eliminates an entire class of staleness bugs. Caches are added
  only where the network is involved (PRs) or the parse is expensive (the reflog,
  memoized by mtime).
- **tmux as the substrate.** Leaning on tmux for sessions, panes, and hooks means
  switchboard does no window management itself, but it inherits tmux's quirks —
  most sharply, [recycled pane ids](explanation-sidebar-lifecycle.md), which could
  make a completion ring twice.

## Conventions

- Every file starts with `# frozen_string_literal: true`.
- Stateless helpers are `module_function` modules (`ClaudeHook`, `Tmux`, `Installer`,
  `Git`, `Pr`, …). Only `Model`, `Config`, `Sidebar` (plus its `Sidebar::Edges`,
  `Sidebar::UpdateCue`, `Sidebar::Reloader`, `Sidebar::Search` and `Sidebar::PasteFrame` collaborators — see above), `AgentState`, and the home tank's
  `Tank::Model`, `Tank::Runner` and `Tank::Renderer` are classes — they hold state.
- Comments explain *why* a non-obvious thing is done, not *what* the code does.
  Match that density.

See [CONTRIBUTING](../CONTRIBUTING.md) for how this maps to the test suite. To run
switchboard locally against throwaway state, see the env overrides in
[Reference: config](reference-config.md#filesystem-locations).

## Related

- [Explanation: agent presence](explanation-agent-presence.md) — the dots, sounds, and bold.
- [Explanation: sidebar lifecycle](explanation-sidebar-lifecycle.md) — per-session visibility and recycled pane ids.
- [Explanation: background dispatch](explanation-background-dispatch.md) — how `n` builds a workspace.
- [Reference: the `switchboard` command](reference-cli.md) — every command and flag.
- [Reference: config](reference-config.md) — the registry this all reads.
