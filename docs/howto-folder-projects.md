# How to run agents with no repo: folder projects

Some agents don't work on code. A standing agent that watches your other workspaces,
or a caretaker that tidies notes, has no repo to branch from, but it still wants what a
workspace gives it: a dot, a sound when it finishes, a name, a session you can switch to
and a clean delete. A *folder project* is that: a project with no git behind it, whose
sessions are its own subfolders.

## Prerequisites

- switchboard installed and `switchboard doctor` green. See the
  [tutorial](tutorial-getting-started.md).
- Every running sidebar on a version that knows folder projects. If one isn't, creating
  a folder project says so; `switchboard reload-sidebars` brings them all up to date.

## Create a folder project

From the sidebar: press `a`, then `f`, and type a name.

From the shell (the flag can go either side of the name):

```sh
switchboard create --folder ops
```

The project's folder is made under your `worktree_root`, as `<worktree_root>/ops`, with
a small `.switchboard-project` marker in it. `switchboard projects` lists it with
`(folder)` in place of a base ref.

Running the same command again is safe: while the project and its marker are there, it
prints `ok, ops is already registered` and exits 0. That lets a script (or an agent) make
sure the project exists before starting a session in it. Every refusal exits non-zero
with a `[token]` that says why; [the CLI reference](reference-cli.md#refusals-of-add-clone-and-create)
lists them.

## Trust the folder once in Claude

Claude asks whether to trust a folder the first time it starts in one. A folder project's
sessions are sibling folders, and trusting one of them doesn't cover the next, so the
question is asked once for the project's own folder, which covers every session in it.

You don't do anything extra for it. The first session you start asks, the way a git
project's first workspace does. In that session's pane, Claude starts in the project
folder with the trust question. Answer it, and that Claude exits by itself and the
session's agent starts. Later sessions start without asking. switchboard never answers
for you; it reads Claude's own record to know when the folder is already trusted, and asks
whenever that record isn't one it recognizes. Decline, and that session's agent asks again
for its own folder, and the next session asks for the project again. Codex doesn't ask, so a
Codex project skips this.

## Start a session

Press `n` on the project, or run `switchboard new` from an agent or a shell inside
switchboard's tmux (it opens the session on that server):

```sh
switchboard new ops "watch the other workspaces and tell me when one is stuck"
```

A task is handed to the agent your `session_command` starts, so set one (`claude`, say)
before giving `new` a task. Unlike `create`, every `new` starts another session, so
running a setup script twice makes two.

Each session is a new subfolder of the project, named like any placeholder and renamed
later like any workspace. It holds a `.switchboard-session` marker that says it's a
session; the marker, not the config, is what makes a subfolder a session. The project's
agent starts in it with the task.

A folder project runs no setup by default, because the global `worktree_creation_command`
sets up checkouts and these aren't checkouts. A project can still set its own
`worktree_creation_command`, which then runs as usual.

Running `switchboard new .` in the project's own folder doesn't work, because that folder
isn't a session: name the project instead, as above.

## Delete a session

`d` on the session, or `switchboard delete <name>`. A session holding only what
switchboard put there goes at once. One where the agent left files is a different
matter, because there's no git to say whether they're saved anywhere:

- `switchboard delete` refuses with `[has-files]` (exit 5) and lists what's there,
  naming any git repository inside it first. Move what you want to keep out of the
  folder, then delete again. `--force` removes it all anyway, and it's a person's call,
  not an agent's.
- The sidebar shows how many files, how big, and the newest, and asks
  `delete <name> with its files?`. Saying yes removes them. When the list doesn't fit in
  the pane, it asks nothing and points you to `switchboard delete`. If the session can't
  go after all (files appeared after you confirmed, its marker can't be read, a process
  still runs there, or it holds a linked checkout), its row comes back and tmux shows
  `kept <name> (<why>)`; its tmux session is closed either way. An agent can take a moment
  to exit once its session closes, so a delete that removes files gives it up to five
  seconds before deciding a process still runs there.

Even forced, a session that holds a git checkout linked to a folder outside it (a
worktree of some repo elsewhere, or a repo with a worktree elsewhere) is refused with
`[linked-worktree]`: removing it would break the other side. Remove that worktree first.

## Remove and re-add the project

`switchboard remove ops` unregisters the project and leaves its folder, sessions and
markers on disk. Re-add it with just its path:

```sh
switchboard add ~/switchboard/worktrees/ops
```

It comes back as a folder project, named after its folder unless you give a name.

## When a marker goes missing

An agent that runs `git clean` in its session, or a hand that deletes the wrong file,
can remove a marker. Nothing is lost: prune keeps that session's tmux session running and
its name and state in place, and `switchboard doctor` names the folder. Doctor never
suggests `rm -rf` for anything in a folder project.

- A project whose `.switchboard-project` is gone lists no sessions until it's back;
  doctor prints the one-line command that restores it.
- A session folder without its `.switchboard-session` doesn't show as a workspace;
  doctor names it so you can look at what's in it.

## See also

- [Architecture: folder projects](explanation-architecture.md#folder-projects-the-filesystem-is-the-truth)
  for why markers, and why one subfolder per session.
- [`switchboard create --folder`](reference-cli.md#switchboard-create---folder-name) and
  [`[has-files]`](reference-cli.md#delete-has-files) in the CLI reference.
