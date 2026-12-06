# Tutorial: from install to your first worktree switch

By the end of this tutorial you'll have switchboard installed, one project
registered, a brand-new worktree created from the keyboard, and an agent session
running in it — with the sidebar showing a live status dot. About ten minutes,
all from the terminal.

This is the learning path. Once you're comfortable, the
[how-to guides](howto-manage-projects.md) cover specific tasks and the
[reference](reference-cli.md) has the full surface.

## What you'll need

- **Homebrew** (macOS or Linux). It brings tmux, git, gh, and Ruby along with
  switchboard, so there's nothing else to install first.
- A local git repo with a GitHub remote to play with. Any repo works; PR badges
  need a GitHub `origin`.

## Step 1: Install switchboard

Install it from the tap, then wire it into tmux:

```sh
brew tap wvmitchell/switchboard
brew trust wvmitchell/switchboard   # Homebrew 7+ asks you to trust a tap
brew install switchboard
switchboard install
```

`switchboard install` adds one line to your tmux.conf and writes a starter config.
Homebrew already put `switchboard` (and the short `sb` alias) on your PATH, so it
reports `on PATH via Homebrew`.

Authenticate `gh` if you haven't (this powers the PR badges):

```sh
gh auth login
```

Confirm it's healthy:

```sh
switchboard doctor
```

You want green checks for `tmux`, `git`, `gh`, the config, and the PATH entries.
A couple of items may be yellow notes (the agent-state reporter not created yet, hooks
not enabled here) — that's expected on a fresh install.

> Installing from a git clone instead (to hack on switchboard itself)? You'll need
> tmux ≥ 3.0, git, gh, and Ruby ≥ 3.3; then `git clone` the repo and run
> `bin/switchboard install`, which symlinks `switchboard` into `~/.local/bin`.
> See [How to install, upgrade, or move to Homebrew](howto-install-and-upgrade.md#install-from-a-git-clone).

## Step 2: Launch into the home session

Just run it:

```sh
switchboard
```

You land in the **home session** with the sidebar focused — a narrow pane on the
left headed `◖═◗ Switchboard`. It's empty except for a hint to add a project.
This is your anchor: a stable base you can always get back to. The footer at the
bottom of the pane shows what to press next.

The wide pane beside it is the **home tank**, an aquarium. It's empty for now; once
you have workspaces, each one is a creature there that moves the way its dot reads
(one tapping the glass is waiting on you). Press Enter in it if you ever want a plain
shell instead. From anywhere else, `~` in the sidebar brings you back here.

You've now seen the sidebar. Everything from here is keys inside it. The footer
only has room for the most common ones, so whenever you forget a key, press
**`?`** for the full map — on a short pane it splits into pages (`→`/`Space` next, `←` back), and any other key closes it.

## Step 3: Add your first project

Press **`a`**. A menu appears on the bottom row: **`l`** registers a repo you
already have on disk, **`c`** clones one from a URL, and **`n`** creates a new one.
To register an existing repo, press **`l`**, then type or paste its path (e.g.
`~/code/myapp`) and press Enter.

The project appears in the tree as a header row, with its existing worktrees
listed beneath it. (If the repo only has its main checkout, you'll see just the
header — the canonical trunk is never shown as a switch target.)

> Prefer the command line? `switchboard add myapp ~/code/myapp` does the same,
> and `switchboard clone <git-url>` clones then registers. See
> [How-to: manage projects](howto-manage-projects.md).

## Step 4: Create a new worktree

Highlight your project header with the arrow keys, then press **`n`**. The bottom
row asks for a task (`myapp task ›`). Type what you want the agent to do — or just
press **`↵`** for an empty workspace.

You stay right where you are. In the background, switchboard cuts a new branch from
your base ref (`origin/main` by default, fetching it first so it's current), creates
a git worktree under `~/switchboard/worktrees/<project>/<name>`, and opens a tmux
session for it. Its row shows a yellow `◌` while it's being built; when it's ready
you hear a chime and the row goes bold. Press **`↵`** on it to switch in — you're
now in the new worktree's shell.

The name is a **placeholder**, a random `adjective-noun-hex` like
`wandering-finch-3f9a`, so you can start working before you've decided what the work
is. Name it once you know: press `r` on its row, or run `switchboard rename
<name>` from inside it (it renames the branch to match too). With `auto_rename` on
(the default), the agent you start here even renames it for you once it
understands the task.

The placeholder is also the worktree's folder name, and it stays that way: renaming
changes only what the workspace is called, so the agent's conversation history stays
where it was. To find a renamed workspace's folder from a shell, run
`switchboard path <name>`. See
[How-to: manage projects](howto-manage-projects.md#rename-a-workspace).

That's the core loop: `n` makes work, `↵` switches between it. (Once you've got a
pile of workspaces, press `/` and type a few letters of a name in an unfolded project
to jump to it. With one
match, `↵` switches right away. With more, `↵` keeps the matches highlighted, `n` and
`N` step through them, `↵` again switches, and `Esc` ends the search.)

## Step 5: See the status dot

Press `prefix-s` (your tmux prefix, then `s`) to bring the sidebar back if it
isn't showing, and look at your new workspace row. If you start Claude Code in the
session, a dot appears next to the workspace:

- `⠹` **blue** spinner — it's thinking.
- `◆` **magenta** diamond — it's waiting on you (a permission prompt or question).
- `●` **green** dot — it's done; your move.

Since switchboard created this worktree, it already wired the exact agent-state
hooks for you (that's the green "thinking/waiting/done" precision). For a worktree
you made *outside* switchboard, you'd run `switchboard enable-hooks` inside it
once. See [How-to: agent state & sounds](howto-agent-state-and-sounds.md).

Now switch away (open a new tmux window with `prefix-c` and run `switchboard home`) and
keep working elsewhere — when the agent finishes a turn you'll
**hear a short train horn** and its name in the sidebar goes **bold** until you
look. That's switchboard's whole reason to exist: run several agents at once and
let the dots, sounds, and bold names tell you who needs you.

## Step 6: Clean up

When you're done experimenting, delete the practice worktree: highlight its row
and press **`d`**, then confirm. That removes the worktree and its local branches, and
closes its session.

To shut everything down at once:

```sh
switchboard quit
```

This closes every `sb/` session (the one you're in last) and clears agent state.
Your config and registered projects stay — `switchboard` brings it all back.

## What you built

You now have switchboard installed and wired into tmux, one project registered,
and the muscle memory for the core loop: `a` to add a project, `n` to create a
worktree, `↵` to switch, the dots/sounds/bold to know who needs you, `d` to clean
up. All without leaving the keyboard.

Where to go next:

- [Reference: reading the sidebar](reference-sidebar.md) — every dot, badge, and mark you just saw.
- [How-to: manage projects](howto-manage-projects.md) — add, clone, rename, remove.
- [How-to: run agents with no repo](howto-folder-projects.md) — a folder project for a standing agent.
- [How-to: agent state & sounds](howto-agent-state-and-sounds.md) — tune the dots and sounds.
- [How-to: keybindings](howto-keybindings.md) — remap `prefix-s`, bind a home key.
- [How-to: housekeeping](howto-housekeeping.md) — `prune`, `quit`, and `doctor`.
- [Explanation: architecture](explanation-architecture.md) — why it works the way it does.
