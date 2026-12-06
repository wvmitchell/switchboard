# How to manage projects and worktrees

Add projects, clone new ones, create and rename worktrees, and remove what you're
done with — from the sidebar or the command line. A *project* is a registered
repo; a *worktree* (or workspace) is a separate git working directory under it,
created with its own branch — though one worktree can hold several branches over
its life (you `git checkout -b` in place), which is why a workspace can expand
into multiple branch rows. You switch between worktrees from the tree.

For an agent with no repo at all (a standing agent that watches the others, say), see
[Run agents with no repo](howto-folder-projects.md).

## Prerequisites

- switchboard installed (`switchboard doctor` is green). See the
  [tutorial](tutorial-getting-started.md).
- For PR badges and `clone`: `gh` authenticated and a GitHub remote.

## Register a repo you already have

From the sidebar: press `a`, choose to register a local repo, type its path.

From the shell:

```sh
switchboard add <name> <path> [base-ref]
```

- `name` — what shows in the tree and prefixes its sessions (`sb/<name>/…`).
- `path` — the repo's working directory.
- `base-ref` — optional; the ref new worktrees branch from. Omit to use the
  global `base` (default `origin/main`).

```sh
switchboard add myapp ~/code/myapp
switchboard add api ~/code/api origin/develop   # this repo branches from develop
```

If you omit `base-ref`, switchboard picks a sensible one: the remote's default
branch (from `origin/HEAD`), or the local HEAD for a repo with no origin — and
drops it entirely if it just echoes the global default, so the config stays clean.

**Verify:** the project appears as a header in the sidebar, or run
`switchboard doctor` and check the config path it reports.

## Clone a repo and register it in one step

```sh
switchboard clone <git-url> [name]
```

Clones under `projects_root` (default `~`) as `<projects_root>/<name>`,
then registers it. `name` defaults to the URL's basename.

```sh
switchboard clone git@github.com:me/myapp.git
switchboard clone https://github.com/me/api.git my-api
```

The sidebar's `a` offers the same clone path interactively.

## Create a new worktree

From the sidebar: highlight the project (or any row in it) and press `n`. The
bottom row asks for a **task** — `myapp task ›` — not a name: type what the agent
should do and press `↵`, or press `↵` on an empty line for a bare workspace. `Esc`
cancels. A long task scrolls as you type, and a pasted multi-line task lands as one
line: in a prompt a paste is text, and only a `↵` you press submits. To paste a task,
press `n` first. A paste into the tree itself is dropped, and a notice says so. This
covers tmux's `prefix ]` and your terminal's own paste; tmux's pane-menu Paste
(`prefix >`) isn't bracketed, so it arrives as typed keys
([Reference: the sidebar § Pasting](reference-sidebar.md#pasting)).

You stay where you are. Switchboard builds the workspace in the background: it
fetches the base ref, cuts a new branch, creates the worktree under
`<worktree_root>/<project>/<name>` and a detached session for it. The new row shows
`◌` (yellow) while it's being built and set up, with your task beside it. When it's
ready you get a chime and the row goes bold — for a task given to a hooked `claude`,
when its first turn is done. Switch in with `↵` whenever you like. The name is a
placeholder (e.g. `wandering-finch-3f9a`) you rename later with `r` (or let the
agent name it — see [`switchboard rename`](reference-cli.md#switchboard-rename-name)); the
branch is named `<name>`, or `<branch_prefix>/<name>` if you set `branch_prefix` in
config.

On creation the new session runs the project's
[`worktree_creation_command`](reference-config.md#worktree_creation_command) — the
setup a fresh checkout needs (`.env`, `bundle install`), which a new worktree never
inherits — and then its `session_command` (e.g. `claude`), handed your task. Either
can be unset. A failing setup stops the agent starting, so it never opens on a
half-built checkout: the row turns `✘` with the reason (`setup exit 1`) and a soft
falling sound. `↵` on it shows the error (or, if the worktree was never made, why); `d`
deletes it — or dismisses it, when there's nothing to delete.
See [How-to: agent state & sounds](howto-agent-state-and-sounds.md) for the
session_command and the auto-wired hooks.

**Verify:** the new row leaves `◌` and you hear the ready chime; `git worktree list`
in the project shows the new path.

## Switch between worktrees

Highlight any workspace row and press `↵`. First switch creates the session;
later switches just attach. A workspace that has held more than one branch expands
into inline branch rows (its HEAD-reflog history, each with its PR badge) — `↵` on
any of them switches to that one worktree's session; they all share it, so this
navigates you there rather than checking the branch out.

`prefix-s` shows/hides the sidebar from any pane, so the tree is always a keypress
away.

## Rename a workspace

Highlight a workspace, press `r`, type the new name (or run `switchboard rename
<name>` from inside it). Switchboard changes what the workspace is called: its sidebar
row, its tmux session (renamed in place, so nothing running in it is interrupted) and
Claude's session title. It also **renames the branch to match**
(`<branch_prefix>/<name>`), unless the branch has been pushed or you switched it
yourself, in which case the branch is left alone.

The folder never moves. It keeps the placeholder name it was created with, which is
what lets `claude --continue`, `/resume` and `codex resume` keep finding the
conversation history after a rename (both agents file history under the folder's
path). To get from a name to its folder in a shell, use
[`switchboard path`](reference-cli.md#switchboard-path-name):

```sh
p=$(switchboard path oauth-fix) && cd -- "$p"
```

New workspaces start with a placeholder name (that's all `n` makes), so renaming is the
normal last step, and with `auto_rename` on (the default) the agent does it for you once
it understands the work. Names you give workspaces are kept in switchboard's state folder
(see [where files live](reference-config.md#filesystem-locations)); deleting a workspace
forgets its name. See [`switchboard rename`](reference-cli.md#switchboard-rename-name).

## Remove a workspace or unregister a project

From the sidebar, press `d` on the highlighted row (confirms first):

- On a **workspace** row: deletes the worktree, closes its session, and deletes the local
  branches the workspace used: the one it's on and any it checked out earlier. The
  confirm lists them when there's anything to weigh, and marks with `!` any that aren't
  in the project's base. Those are deleted too if you say yes, and a squash-merged branch
  always carries that mark, so check the list before answering. If there are too many to
  list in the pane, it offers to delete the workspace and keep its branches instead. Your
  base branch, `main` and `master` are never deleted. A branch another workspace is on,
  or has used, stays until the last workspace that used it is deleted. One your project's
  own checkout is on, or has used, stays too, since that checkout is never deleted. If
  another workspace's folder can't be read (say, it's on an unmounted disk), it offers to
  delete the workspace and keep its branches, because there's no way to tell what that
  workspace used. A workspace already being deleted doesn't count, so you can delete
  several in a row. Branches on your
  remote are left alone. If it has uncommitted changes or untracked files (even ones your
  git config hides from `git status`), it asks again before forcing the delete.
- On a **project** header: unregisters the project *and* closes its sessions. The
  repo on disk is untouched.

From the shell, `switchboard delete` removes a workspace the same way `d` does, without a
confirm, so it refuses anything that could lose work: uncommitted changes, commits that
aren't on the base or a remote, or anyone still using it. Preview first:

```sh
switchboard delete -n oauth-fix   # the plan; changes nothing
switchboard delete oauth-fix
```

For a workspace an agent dispatched with `switchboard new`, use the `delete:` line `new`
printed under its `id:`. It deletes only the tree that dispatch built:

```sh
switchboard new . "check the release notes"
#   id:   20261116135217-a1b2c3
#   delete: switchboard delete --creation 20261116135217-a1b2c3
switchboard delete -n --creation 20261116135217-a1b2c3
switchboard delete --creation 20261116135217-a1b2c3
```

Every refusal and its fix is listed in [Reference: CLI](reference-cli.md#switchboard-delete-name--projectname---creation-id---force--n).

From the shell, to unregister a project without touching sessions:

```sh
switchboard remove <name>     # alias: rm
```

The repo and worktrees on disk stay; re-add it any time. Its sessions stay open too, and
`switchboard prune` leaves them alone while it's unregistered (unless another project's name
maps to the same `sb/<name>/` prefix). To close them, re-add the project and press `d` on its
header. `switchboard quit` closes them too, but it tears down every project's sessions and
agents — see [How-to: housekeeping](howto-housekeeping.md).

## Troubleshooting

- **Project doesn't appear in the tree.** Its `path` must exist. A project whose path
  is missing is dropped from the tree on purpose (so a moved repo can't break the
  sidebar); a path that exists but isn't a git repo shows as a header with no
  workspaces. Fix the `path` in `config.yml` (`e` or
  `switchboard config`) or re-`add` it.
- **"name taken".** Project names must be unique. Pick another, or `remove` the
  old one first.
- **A dispatched workspace shows `✘`.** Its reason says which step failed:
  `setup exit N` (your `worktree_creation_command`), `agent exit N` (the agent
  died right after launch — check `session_command`), `config error` (switchboard
  couldn't read the project's config, or its `worktree_creation_command` isn't a
  string or list of strings, so setup couldn't run), `worktree add`, `no session`,
  `interrupted` or `didn't start`. `↵` shows the full message; fix the cause, then
  `d` the row and press `n` again. When a `worktree add` fails, switchboard removes
  only what it can prove that build made (a tree on its branch with no commits and no
  changes since its checkout finished, and that branch); anything else is kept and named
  in the message ("kept … (it has commits)", "(it has changes)"), so nothing of yours is
  deleted. If someone else made the same folder or
  branch mid-build, the build usually retries under a new name; when it can't tell
  whose the leftovers are, it fails instead, and the ✘ names what it kept. If others
  keep taking every new name it tries, it stops after five tries and the message shows
  git's last error with "gave up after 5 tries".
- **PR badge missing for a worktree.** Badges come from `gh` and are cached. Press
  `R` to force a refresh; run `switchboard doctor` to check `gh` auth and cache
  age. A PR merged/closed *on GitHub* needs an explicit `R` (no local signal
  fires).
- **Created a worktree outside switchboard and want exact dots.** Run
  `switchboard enable-hooks` inside it once.

## Related

- [Reference: CLI](reference-cli.md) — `add`, `clone`, `remove`, `refresh`.
- [Reference: config](reference-config.md) — `worktree_root`, `projects_root`, `base`, `branch_prefix`.
- [How-to: housekeeping](howto-housekeeping.md) — prune orphaned sessions.
