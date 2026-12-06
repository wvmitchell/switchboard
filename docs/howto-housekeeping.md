# How to keep sessions tidy and diagnose problems

Switchboard maps every worktree to its own tmux session. A worktree deleted,
moved, or renamed *outside* switchboard (or a crash) can leave a stray session
behind. This covers cleaning those up, tearing everything down, and using
`doctor` to find what's wrong.

## Prerequisites

- switchboard installed. These commands also work from a plain shell (they talk
  to the tmux server), so they're your recovery tools after a crash.

## See what's orphaned, then clean it

Preview first — `prune` with a dry run only reports:

```sh
switchboard prune --dry-run     # -n works too
```

```
would kill 2 orphaned session(s):
  sb/app/old-feature
  sb/api/spike
run `switchboard prune` to remove these
```

Then remove them:

```sh
switchboard prune
```

`prune` reconciles live `sb/` sessions against `git worktree list`. It only
touches projects it can **verify** — the project is in your config and git can
read it — so a project whose repo you *moved* or unregistered is left alone (its
sessions survive; use `quit` below for a full teardown). The same goes for a project
whose folder is missing (an unmounted drive) or whose worktree list git can't fully
read: its sessions are left alone even when another project's name maps to the same
`sb/<name>/` prefix (`app.dev` and `app-dev` both do). A session younger than a
short grace window is also spared, so a just-created session is never killed mid
launch.

A session belongs to the workspace whose folder it was started in, so a renamed
workspace's session is never mistaken for an orphan, whatever it's called.

`prune` also forgets names you gave workspaces that no longer exist. A stored name whose
folder has been gone for 30 days is dropped, with a line like:

```
dropped 2 stored name(s) for workspaces gone 30 days
```

The 30-day wait is deliberate: if you moved a worktree by hand, `doctor` points at where
it went so you can give it its name back first.

`prune` also clears what deleted workspaces left in switchboard's own stores: a bold or ∞
marker, an agent's last state, a rename-sync note. Most of it heals the next time a sidebar
looks, but nothing heals it if no sidebar runs. The line names each store:

```
cleared 3 leftover file(s) from deleted workspaces (attention 1, agents 2)
```

**Auto-prune on launch (on by default).** The home session's sidebar prunes orphans
for you when it starts. Turn it off in `config.yml`:

```yaml
prune_on_launch: false
```

## Tear everything down

```sh
switchboard quit
```

Closes *all* `sb/` sessions — the one you're in last, so nothing is orphaned —
and clears every agent-state file (so a torn-down agent doesn't read as still
working). It first cancels any workspace still being built in the background (`◌`),
so no agent starts after the teardown. Your config, projects, and durable view preferences (folded projects,
the full-header toggle, and the pane width) survive; `switchboard` brings it all
back.

The sidebar's `q` does the same with a confirm prompt.

### If switchboard isn't on your PATH

The raw equivalent of `quit`, safe to run from a plain terminal:

```sh
here=$(tmux display-message -p '#{session_name}' 2>/dev/null)
tmux list-sessions -F '#{session_name}' 2>/dev/null | grep '^sb/' | grep -vxF "$here" \
  | while read -r s; do tmux kill-session -t "=$s"; done
case "$here" in sb/*) tmux kill-session -t "=$here";; esac
```

This sweeps `sb/home` too — fine, it's recreated lazily next time.

## Run the doctor

`switchboard doctor` is read-only and the first place to look when something's
off. A line about one workspace names it the way the sidebar does, `app/oauth-fix
(~/worktrees/app/brave-finch-9468)`, since a renamed workspace's folder keeps its
placeholder name. It checks, with the fix inline for anything red:

- `tmux` / `git` / `gh` on PATH, and tmux ≥ 3.0.
- Config present and parseable (reports a parse error and the file to fix).
- PATH symlinks (`switchboard` required; `sb` optional). Under Homebrew it checks
  instead that `switchboard` (and `sb`) on PATH is this install: a shadowing clone
  link gets an `rm`, a clone's `bin/` directory on PATH gets "take it off PATH",
  and another program gets "put Homebrew's bin earlier".
- Which install your tmux.conf is wired to: this one (✓), another that still
  exists (a note; `switchboard install` re-wires it), or one that's gone (✗).
- tmux wiring: the fragment is sourced, the keys are bound, and the hooks are
  **live in the running server** — not just present in config. These diverge
  after a `git pull` until tmux reloads; `doctor` tells you when a reload is
  needed. It also names a `tmux_keys` key you edited in `config.yml` that tmux
  hasn't applied yet (`switchboard upgrade` applies it), and a key tmux refused.
- Whether a click on a sidebar row works, as a `sidebar clicks:` line: on, or what turns
  it off (tmux's global `mouse`, an `sb/` session that overrides it, or `sidebar_mouse:
  false`). See [Clicking a row](explanation-sidebar-views.md#clicking-a-row).
- Whether a newer release is out (Homebrew installs check GitHub's release tags,
  bounded to 5s, and say so when offline); a clone or `--HEAD` install says which
  branch it follows. `switchboard upgrade` fetches it.
- Agent hooks: whether the worktree you're standing in has switchboard's Claude
  hooks, and whether they're out of date or unparseable (with the reason). From any
  shell, the global codex block: how many of its hooks codex has approved
  (`N/M trusted`), or the fix when the block is stale, can't be rewritten safely,
  or collides with your own `[hooks]`. See
  [How-to: agent state & sounds](howto-agent-state-and-sounds.md).
- `gh` authenticated, and how stale each project's cached PR badges are (so
  "why are my badges old?" has an answer).
- An audio player on PATH, and whether each sound spec resolves.
- Orphaned `sb/` sessions (points you at `prune`).
- Files deleted workspaces left in switchboard's stores, once they're over an hour old
  (points you at `prune`), and folders under the worktree root that git no longer lists as
  a workspace (with the `rm -rf` to run; switchboard never removes a folder for you). A
  folder a delete left files in says so, and after the `rm -rf`, `prune` finishes that
  delete.
- Stored workspace names: a name whose folder is gone (with the `rename` command to run if
  a worktree on the same branch looks like where it moved), an entry file that can't be
  used, a name that clashes with another workspace's and so shows the folder name, and a
  session or unpushed branch whose name disagrees with the workspace's. A names store it
  can't read, a sidebar running code that doesn't know stored names, or a tmux that can't
  list its panes is flagged too, since renames are refused until it's fixed.
- Remote links (`⇅`): how many Claude sessions are linked, or a warning when a
  Claude update moved or reshaped the session files the glyph reads, and (inside
  tmux) when your shell and tmux disagree on `CLAUDE_CONFIG_DIR`. See
  [`remote_link_stale_after`](reference-config.md#remote_link_stale_after).
- Orphaned sidebar *processes* — a `switchboard sidebar` that outlived its pane.
  Harmless to the UI, but because tmux recycles pane ids a straggler can
  double-ring completion sounds, so it's worth seeing. See
  [Explanation: sidebar lifecycle](explanation-sidebar-lifecycle.md).
- A rename's Claude session-name sync that failed, with the retry, shown as a
  `session name:` line. See [session-name sync](explanation-session-name-sync.md#outcomes-and-doctor).
- A Claude session `switchboard restart-stale` couldn't restart, or whose Remote Control
  an interrupted run left off, with the fix, shown as an `agent restart:` line. See [Reference: CLI](reference-cli.md#switchboard-restart-stale--n--dry-run---all----status---check----stop).
- Sidebars still on old code after a failed reload, with the panes they're in.

## Delete a workspace from a shell

`switchboard delete` removes a workspace and everything switchboard kept for it. Preview
with `-n`, which runs every check and changes nothing:

```sh
switchboard delete -n oauth-fix
switchboard delete oauth-fix
```

It refuses rather than lose work, with one line saying why and what to do. The ones worth
retrying:

- **`[busy]`**: an agent is still working, a monitor is live, someone is attached, or a
  process left running in the folder (a dev server) is named. Wait, or stop that process,
  then retry.
- **`[process-alive]`**: even a forced delete never stops a process running in the folder
  (a dev server, a shell in another window that's `cd`'d into it). Stop it, then retry.
- **`[building]`**: its dispatch hasn't finished. Retry once it's ready.
- **`[deleting]`**: another delete of it is running. Retry; a delete whose process died is
  taken over automatically.
- **`[remove-failed]`**: git refused. Retry once, then read git's message.
- **`[partial]`**: the folder is gone but something was left. `switchboard prune` finishes
  it, except files git left in the folder: remove those yourself (doctor names the
  `rm -rf`), then prune.

On success the report has one line for each line `-n` printed. `already gone:` means the
plan named it but it was gone before the delete reached it (a branch you deleted, a
session that had exited, or what an interrupted delete had already done): nothing to do.

Every token is in [Reference: CLI](reference-cli.md#switchboard-delete-name--projectname---creation-id---force--n).

## Troubleshooting

- **Moved from a clone to Homebrew and things half-work.** See
  [How to install, upgrade, or move to Homebrew](howto-install-and-upgrade.md#move-from-a-git-clone-to-homebrew).
- **`prefix-s` stopped working after a `git pull`.** The running tmux has the old
  bindings. `switchboard upgrade` reloads them from any shell (or `tmux source-file
  <your conf>`). `doctor` confirms with "NOT bound — running tmux is stale".
- **A session won't go away with `prune`.** Its project is unverifiable (moved or
  unregistered repo), so `prune` deliberately spares it. Use `quit` for a full
  teardown, or re-register/fix the repo path and prune again (it then removes only sessions
  whose worktree is gone; to close the rest, press `d` on the project header).
- **Badges are frozen.** `gh` auth likely lapsed; `doctor` reports it. Run
  `gh auth login`. A PR you closed *on GitHub* needs a manual `R` in the sidebar.
- **Completion sounds fire twice.** Check `doctor` for orphaned sidebar
  processes; they self-reap within a few seconds, but a persistent one means a
  pane closed uncleanly.
- **A deleted workspace's folder came back.** A process still running in it (a dev server's
  cache) wrote it back. `doctor` names the process with the `kill` to run; stop it, then
  remove the folder.
- **Can't find a renamed workspace's folder.** A rename never moves the folder, so it
  keeps its placeholder name on disk. `switchboard path <name>` prints it:
  `p=$(switchboard path oauth-fix) && cd -- "$p"`.
- **Which workspace is this folder?** `switchboard name` prints the `project/name` of the
  workspace you're standing in (or of a path you give it), the name the sidebar shows.
- **Deleting the workspace you're in.** Safe — switchboard switches you to home
  first, then kills it, so you land on the full tree, not a bare shell.

## Related

- [Reference: CLI](reference-cli.md) — `prune`, `quit`, `doctor`.
- [Reference: config](reference-config.md) — `prune_on_launch`.
- [Explanation: architecture](explanation-architecture.md) — why `sb/` is the ownership signal.
