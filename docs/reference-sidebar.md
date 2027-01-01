# Reference: reading the sidebar

Everything the sidebar draws and what each mark means. The pane is narrow (~40
cols), so it leans on **glyphs and color** instead of words — this is the key to
those glyphs. For *why* the agent dots work the way they do, see
[Explanation: agent presence](explanation-agent-presence.md); for the keys that
act on what you see here, see [Reference: keybindings](reference-keybindings.md).

---

## Anatomy

```
 ◖═◗ Switchboard                 ← header: the wordmark, on every session.
 good evening, sam                 Home (or H everywhere) adds the dim
 4 worktrees · 2 active            greeting + console + rule below it.
 ─────────────────────

 ▾ myapp                         ← project header (▾ expanded / ▸ folded)
   ● oauth-refresh     +42 −7  #128     dot · name · diff count · PR badge
 » ⠹ snug-thistle      +5       #131    » = the session you're in (cyan name)
   ◆ flaky-tests       +18 −3           ◆ magenta = waiting on you
   ● api-rework                         expanded ↓ — its own diff + PR move
     ├ spike                    #61       down onto the branch-history rows
     └●main-path        +9      #74     ● before a branch = checked out now
 ▸ personal-site (4) ◆           ← folded project (children hidden, dim count,
                                    and what's waiting inside)

 nav · ? help                    ← footer (one line; ? opens the full map)
```

Left to right, a **workspace row** is four parts: the *gutter pointer* (`»` or
blank), the *agent dot*, the *name*, then two right-flushed columns — the *diff
count* and the *PR badge*. The diff and PR columns align across every visible row
so the numbers stack instead of staircasing.

---

## The header

| Form | Shown | Contains |
|------|-------|----------|
| **Wordmark** | every non-home session | just `◖═◗ Switchboard` (bold cyan) |
| **Full header** | the home session always; every session when toggled with `H` | wordmark + a time-of-day greeting (`good evening, sam`) + a one-line console (`4 worktrees · 1 idle link · 2 active · 3 PRs open · 2 linked`, zero clauses dropped; on a narrow pane whole clauses drop, `linked` then `PRs` then `active`, instead of cutting the line, so the worktree count and idle links always show) + a rule |

When a newer release is out (Homebrew installs, [`update_check`](reference-config.md)), a line sits
right under the wordmark on **every** session: `↑ 0.58.0 available · switchboard upgrade`
(the message yellow, the command dim). It clears as soon as the upgrade lands, even
before the sidebars restart. A narrow pane drops the command half first. There's no
dismiss: it shows until you upgrade, or until you set `update_check: false`.

`H` toggles the full header onto **all** sessions at once. It's a shared on-disk
view preference, so every window follows and it survives a restart. See
[`H` in the keybindings](reference-keybindings.md) and
[`FullHeader`](explanation-sidebar-lifecycle.md).

---

## The tree

Three row kinds, indented by depth:

- **Project header** — `▾ name` when expanded, `▸ name` when folded (its
  workspaces hidden). Rendered **bold**. A folded header adds a dim `(N)`: the
  number of workspace rows unfolding would show, a failed dispatch's row included.
  An empty project shows no count. After the count comes the strongest thing a hidden
  row wants from you, drawn in that row's color: `◆` (one is waiting on you), else `✘`
  (a failure you haven't seen), else `●` (a finish you haven't viewed). Working and
  resting rows add nothing. It doesn't blink, and it goes the moment the row it stands
  for does. A narrow pane drops the count before the glyph. `↵` on it folds/unfolds; `n` creates a
  workspace in it. The fold is shared on disk and durable across restarts.
- **Workspace row** — one per worktree git reports, minus the project's primary
  (trunk) checkout, which is never a switch target. This is the row you act on. Listed
  oldest first (new ones at the bottom); `J`/`K` move it down or up, and on a project header they move the project
  (see [the order](explanation-sidebar-views.md#workspace-and-project-order)).
  A [folder project](howto-folder-projects.md)'s workspace rows are its sessions (its
  marked subfolders), oldest first the same way. They have no branch, so they never
  show a PR badge, a diff count or branch-history rows, and `d` on one asks before
  removing files the agent left there (how many, how big, the newest).
- **Branch-history row** — when a workspace has held more than one branch over
  its life (you `git checkout -b` in place), it expands into inline child rows
  read from its HEAD reflog, newest first, up to
  [`max_branch_history`](reference-config.md#max_branch_history) of them. Drawn with a
  `├`/`└` tree connector; a filled `●`
  before the branch name marks the branch **checked out right now**. `↵` on any
  of them switches to that one shared session — switchboard navigates you there,
  it doesn't check the branch out. A branch you delete loses its row within seconds
  while the sidebar is on screen, unless it had a PR: that row stays, so a merged PR
  keeps its badge after you clean up its branch. Press [`z`](reference-keybindings.md) to fold
  these rows away tree-wide: each multi-branch workspace then shows just its own
  row, its diff/PR badge restored and a dim `▸N` marking the N hidden branches.
  `z` again unfolds. The fold is shared on disk and durable across restarts.

---

## The agent dot

The leftmost glyph after the pointer. Shape **and** color both carry the state,
so it reads on any terminal theme (the colors are plain ANSI palette entries, so
they follow your light/dark background).

| Glyph | Color | State | Motion |
|-------|-------|-------|--------|
| _(blank)_ | — | no agent / idle | — |
| `⠹` | blue | **thinking** — working a turn | braille spinner cycles |
| `◆` / `◇` | magenta | **waiting** — blocked on a permission prompt or question; stays until you answer it (Codex: until the approved tool ends) | blinks filled/hollow |
| `●` | green | **done** — finished its turn (your move) | steady |
| `◷` | blue | **background** — the turn ended, but work it started (a background agent, shell or monitor) is still running | steady |
| `✦` / `✧` | bright green | **just completed** — the completion sparkle | shimmers for ~3s, then settles to the steady `●` |
| `◌` | yellow | **building** — a dispatched workspace being created and set up | steady |
| `✘` | bold red | **failed** — its build, setup or agent launch failed (reason on the right) | steady |

`◷` appears about two seconds after a turn that handed work off. When the work is a
background agent, the chime and bold wait for it: they arrive once the session goes idle
(usually at the end of the follow-up turn that reports the result). A background shell
may never end (a dev server), so its turn chimes as usual and the `◷` stays while it runs. A workspace running a declared background
monitor shows `∞` instead.

The sparkle is the visual twin of the completion sound: the instant an agent
reaches `:done`, its dot twinkles `✦`/`✧` for three seconds, then becomes the
steady green `●`. A declared `monitoring notify` sparkles too; `:waiting` doesn't,
since it already blinks for attention.

A workspace dispatched with `n` shows `◌` from the moment you press `↵` — even
before git lists its worktree — sitting last in its project (`J`/`K` don't move it), with your task dimmed
on the right. The task stays there until the workspace gets a real name. A failure
shows `✘` with a short reason (`setup exit 1`). When setup itself failed, the `✘` stays
until you delete the workspace and re-entering it opens a plain shell, not the agent; an
`agent exit` `✘` (setup was fine) clears once you have seen it. A build you
cancel — `d` on its `◌` row, or quitting while it's setting up — never starts its agent
either: `d` stops it and removes what it had made if nothing was written there yet (else it keeps the tree and says so — `d` on its row deletes it, asking first), and a quit leaves the worktree to re-enter as a
plain shell (with a note) until you delete it. The `?`
overlay opens with an `icons` section: every glyph on its own row, like the keys.

Exact `thinking`/`waiting`/`done` needs hooks: Claude's are per worktree
(automatic on switchboard-created worktrees, or `switchboard enable-hooks`), and
Codex's are one global block (`switchboard install --codex-hooks`). A hook-less
agent (Aider, un-hooked Claude, Codex without the block) still gets a coarser
busy/idle dot, but never the magenta `waiting`. See
[How-to: agent state & sounds](howto-agent-state-and-sounds.md) and
[Explanation: agent presence](explanation-agent-presence.md).

---

## The name

The workspace name, with two color states layered on top:

- **`»` + cyan name** — the workspace whose session **you're in right now**. The
  `»` gutter pointer is bold cyan (switchboard's signature accent) and the name
  is cyan, matching your shell prompt's directory color. The pointer is its own
  column, so "you are here" reads even where color is stripped (the highlighted
  row's reverse-video bar). One marker per pane.
- **Bold yellow name** — an **unviewed completion**: the agent there finished a
  turn (`:done`) or asked for input (`:waiting`) while you were looking
  elsewhere. It stays bold yellow until you actually look — switching into its
  session clears it, no input required. The workspace you're *currently in* is
  never marked (you're already watching it). This "bold until viewed" state is
  shared on disk so every window's sidebar bolds it consistently.

A normal, looked-at workspace with no running agent is plain text.

**Black on yellow inside a name** marks a match for the `/` search, on project rows too.
See [Search](reference-keybindings.md#search).

**Green `⇅` after the name** — the workspace is reachable **from your phone**: a Claude
session there has `/remote-control` (`/rc`) on. `⇅2` means several linked sessions.
It sits right after the name and before any `▸N` fold cue, on workspace rows only
(never a branch row), and clears when the link ends. A **grey `⇅`** is a link idle
past [`remote_link_stale_after`](reference-config.md#remote_link_stale_after)
(default 120 minutes), likely one you opened and forgot; background Claude jobs never
go grey. On a long name, the name is truncated before the cues are.

Press **`p`** on a `⇅` row to draw that session's link as a **QR code**: point your
phone's camera at it and that exact session opens there. The overlay reads top down:
the same switchboard header as the tree, the workspace, the code (in your theme's black and bright white),
and the URL as text underneath. `Tab` steps through several links (`1/2` in the
corner), `←`/`→` resize, and any other key closes it. If the link ends while it's
open, the overlay moves to that workspace's newest remaining link, or closes back to
the tree when none is left. A pane too narrow or too short for the code shows the
URL and says so (`→ widen` or `pane too short`). The link only opens for someone signed in to
claude.ai as you; anyone else gets the sign-in page.

---

## Diff counts

Just left of the PR badge, each workspace/branch row shows how far its branch has
moved from base:

```
+42 −7      42 lines added, 7 deleted, vs the base ref
+5          only additions
−3          only deletions
(blank)     no diff, no base, or a clean 0/0 branch
```

- **`+adds` is green, `−dels` is red** — switchboard's palette (green = open/done,
  red = closed) and the universal diff convention.
- It counts **committed** work — `base...HEAD` (the merge-base range), not the
  working tree. An inline branch-history row diffs its *own* ref, not the
  workspace's HEAD.
- Counts of 1000+ abbreviate: `1.5k` (one decimal under 10k), `12k` (whole
  thereafter), so a huge diff can't swallow the name.
- The `+adds` and `−dels` sub-columns align across all visible rows.

**When a count is hidden:** the global [`diff_counts`](reference-config.md#top-level-keys)
config knob off (it then skips the `git diff` entirely, not just the label), or
on a workspace that's expanded into branch rows (the workspace's own count would
just duplicate its active branch row right below it). A merged/closed PR's row
still recomputes — `R` forces a refresh if origin fast-forwarded past it.

The counts refresh off the paint loop (on switch-in, idle, and right after an
agent finishes a turn — a finished turn likely just committed), never blocking
the render. See [workspace diff counts](explanation-sidebar-views.md#drawing-the-counts) for the column math.

---

## PR badges

The rightmost column. The pane has no room for a state word, so a PR shows just
its **`#number`, colored by state**:

| Badge | Color | State |
|-------|-------|-------|
| `#128` | green | **open**, and approved (or the repo doesn't require reviews) |
| `#128` | yellow | **open, held by review**: waiting on a reviewer, or changes were requested |
| `#128` | grey | **draft** |
| `#128` | magenta | **merged** |
| `#128` | red | **closed** |
| _(blank)_ | — | no PR |

Across open PRs it reads like a traffic light: green is clear to merge as far as review goes,
yellow is held by review, and red is closed. Yellow only appears in repos with a
required-review rule; elsewhere every open PR stays green. A draft is grey even though GitHub
also marks it as needing review. The header's "PRs open" count includes the yellow ones and
leaves drafts out.

Badges come from `gh`, cached on disk so the UI never blocks on the network. They
refresh automatically (on agent completion, on switch-in, and on a ~2-minute idle
backstop). A PR you merged or closed **on GitHub** fires no local signal — press
`R` to catch it. On a workspace expanded into branch rows, the badge moves to each
branch row (the active branch's own PR), so the workspace row leaves the column
blank. See [Explanation: architecture](explanation-architecture.md) on why PRs are
the one cached signal.

---

## The footer

One line, ending in the `? help` gateway except during a search:

- **Normal:** the highlighted row's nav hint + `? help` — `↑↓ move · ↵ open · ? help` on
  a workspace or branch row, `↑↓ move · ↵ open/collapse · ? help` on a project. On the home session it shows the
  title; on an empty tree, the "press `a` to add a project" invite. A left click on a row
  selects it and a click on the highlighted row (or a double-click) acts like `↵` while clicks
  are live (tmux `mouse` on and `sidebar_mouse` not `false`); the `?` overlay then lists
  `click  select; again = ↵`. While you're
  typing a movement count (the `3` of `3j`), the count takes the nav verb's or title's
  place, as `3… · ? help`, until the next key uses it; `count_indicator: false` hides it.
- **During a `/` search:** one line — the query, your place among the matches and the keys:
  `/auth [2/5] · n/N · esc`, or `[-/5]` when the cursor isn't on a match. While you type it
  ends `· ↵ · esc`, and with nothing to find, `no matches`. When `↵` will open the only match,
  it reads `[1/1] · ↵ open · tab stay` while you type (a pane under 35 columns drops
  `tab stay`) and `[1/1] · ↵ open · esc` once the search is on.

The footer only has room for the common keys. Everything else — `g`/`G`, `←`/`→`
resize, the `Ctrl-N`/`Ctrl-P` movement aliases, the search and prompt keys,
the diff-count meaning, and the tmux keys that operate the sidebar — lives in the
`?` overlay. Press `?` for the full key map; when it fits on one page, any key closes it. On a
pane too short for the whole map it splits into pages (the bottom row reads
`1/2 · → more · other keys close`): `→` or `Space` turns
forward, `←` back, and any other key closes it.

---

## Pasting

The sidebar turns on bracketed paste for its whole life, so the terminal marks where a
paste begins and ends. A marked paste is never keys, wherever it lands:

| Where | What a paste does |
|---|---|
| The tree, `?` help, the `p` link view, a committed search | Dropped. A notice says so, once per paste. Help and the link view stay open. |
| A `/` search being typed | Query text: its printable ASCII is added, everything else (newlines too) dropped. |
| A text prompt (`n` task, `r` rename, the `a` path, URL and name) | Text. Newlines and tabs fold to one space, and only a `↵` you press submits. A name keeps ASCII only, so non-ASCII is dropped from a pasted name; the task prompt keeps it. |
| A one-key prompt (a `y/N` confirm, the `a` menu, an error's "any key") | No answer: a confirm reads it as no, and the `a` menu closes. |

The notices, on tmux's status line:

- `switchboard: paste ignored — press n first to paste a task` in the tree. The key
  follows a `sidebar_keys` remap of `new_workspace`.
- `switchboard: paste ignored — clear the search (Esc), then press n to paste a task` in a
  committed search, where `n` means the next match.
- `switchboard: paste ignored — close this view, then press n to paste a task` under `?`
  help or the `p` link view.
- `switchboard: paste ignored, so the prompt closed with no answer` from a one-key prompt.
- `switchboard: paste still open: stop typing, keys work again about 5s after the last one`
  when a paste is still open two seconds after it began. A tmux paste arrives in one write,
  so this means its end marker was lost or the link stalled.

A paste whose end marker never arrives ends after 5 seconds with no input at all. Every
byte restarts that wait, typing included, so stop typing and your keys work again about 5
seconds later. A keypress clears a tmux notice, so the stall notice can vanish before
you've read it.

Only marked pastes are covered. tmux's `prefix ]` and your terminal's own paste (once
tmux passes the markers on) are marked. tmux's pane-menu Paste (`prefix >`) and terminals
without bracketed paste are not: those pastes arrive as typed keys, and only the older
guards apply (a confirm drops keys batched around its answer, and a prompt's batched
newline can't submit).

---

## Home's other pane

In the home session the pane beside the sidebar is the home tank: every workspace is a
creature that moves the way its dot reads, with no text of its own. Moving the cursor
onto a workspace makes its creature wiggle. `e` opens the config editor over it, leaving
the tank as a one-row waterline that says how to get back until you quit the editor.
From any other session, `~` in the sidebar brings you home. Enter in the tank gives a
login shell. [The home tank](explanation-sidebar-views.md#the-home-tank-aquarium) has
the full table of what each creature does.

## Related

- [Reference: keybindings](reference-keybindings.md) — the keys that act on every row here.
- [Explanation: agent presence](explanation-agent-presence.md) — why the dot, sound, and bold all ride one signal.
- [Explanation: sidebar lifecycle](explanation-sidebar-lifecycle.md) — why the view preferences (fold, full header, width) live on disk.
- [Reference: config](reference-config.md) — `diff_counts`, `remote_link_stale_after`, `sounds`, and the rest.
- [How to: install and upgrade](howto-install-and-upgrade.md#the-sidebar-tears-or-shows-a-stale-row) — if the sidebar tears or shows a stale row.
