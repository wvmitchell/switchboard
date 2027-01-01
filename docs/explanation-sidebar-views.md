# Explanation: the sidebar's views and keys

How the sidebar decides what to show: folds, the full header, the pane width and the order
of workspaces and projects, which every window's sidebar shares, and the diff counts, the
search and the `?` overlay, which each sidebar keeps to itself. It also covers how the
in-sidebar keys are remapped, and what a mouse click on a row does.

## Shared view state lives on disk

Every window's sidebar is its own process (see
[the sidebar's lifecycle](explanation-sidebar-lifecycle.md)). A fold or a width kept in
one process's memory would leave every other pane, and every respawn (toggling the
sidebar off and on, a new window, a reconcile), showing the old view. So the view
preferences you'd expect to stick are files on disk, the same way the agent dots and
bold names are.

Four pieces of view state work this way: project folds, the full header, the branch
fold and the width. They share one pattern:

- **Hydrated on every rebuild.** `rebuild` reads the value from disk on every reload.
  A fold or header toggle reaches the other windows at once, through the `C-w` broadcast (a
  hidden pane only with `prewarm` on). A width change is read on their next rebuild (a
  switch-in, the ~15-second tree tick or a warm reload), and a hidden pane resizes on switch-in.
- **Written through, and applied at once.** The toggle writes the file *and* updates the
  in-memory copy, so the pane you pressed the key in redraws in the same frame. (Width
  batches the write: see [below](#the-width-a-file-holding-a-number).)
- **Durable.** These are view preferences, not alerts, so `quit` doesn't clear them. A
  folded project stays folded across restarts.
- **Located by env var or `XDG_STATE_HOME`.** Each store has its own override variable,
  named below, and [`Paths`](explanation-architecture.md#where-state-files-live) resolves
  them all.

What differs is the shape of the file, and that decides how careful the write has to be.

### Project folds: one file per project

Pressing ↵ on a project header folds it (▸/▾), hiding its workspace rows. `Collapse`
(`collapse.rb`) keeps one file per collapsed project, named by a digest of the project
name and holding the name (`SWITCHBOARD_COLLAPSE_DIR`). A fold or unfold is then a single
atomic create or delete (`collapse` / `expand`), with no read-modify-write race. It's
built on the shared `KeyedMarkerStore`, like `Attention`.

`toggle_collapse` writes through and updates `@collapsed`.

A folded header shows a dim `(N)`, the count of workspace rows the fold hides. It's
built the way the branch fold's `▸N` is (below): `visible_tree` swaps the header for a
shallow clone carrying the count in `folded`, the same field that means "N child rows
are hidden here" on a folded workspace, so `@nodes` stays untouched and no new field or
on-disk state is needed. The count is what unfolding would show: in-flight and failed
dispatch rows count, a workspace being deleted and every branch row don't.

Folding used to hide the one thing worth unfolding for: a `◆` or a bold name inside
went out of sight, and the chime gave no hint which project it came from. So after the
count, the header draws the strongest state among the rows it hides: `◆` over an unseen
`✘` over an unviewed `●`, each in its row's color. Unlike the count, the glyph isn't
stored on the clone. `fold_state` works it out every frame from the hidden rows'
`render_state`, `@attention` and `unseen_failure?`, the same live state each row's own
dot reads. Like the rows, it skips the bold of the workspace you're in, since you're
already looking at it. The tree is rebuilt only every few scans, so a stored glyph would lag a new
prompt by up to 15 seconds and linger after you'd viewed the row. The header `◆` doesn't
blink. `pulsing?` only scans visible rows, and a blinking header would keep a folded
sidebar on the pulse cadence for as long as a prompt sat open.

`collapsed` cleans up a fold whose project is no longer configured, but only when it's
handed a non-empty project list. The key is a name, not a path it could check, so a
config that's briefly empty or fails to load can't wipe your folds.

### The full header: a file whose existence is the flag

The home session's sidebar always shows the full brand header: the wordmark, greeting,
console and rule (`Sidebar#header`). Every other session shows just the wordmark. `H`
puts the full header on *all* sessions.

`FullHeader` (`full_header.rb`) is a single marker file whose existence is the flag
(`SWITCHBOARD_FULL_HEADER_FILE`), handled by the shared `ViewFlag` (`view_flag.rb`). A
toggle is one idempotent create or delete. Since only
existence is ever read, never the contents, it doesn't need the temp+rename write that
`Collapse` uses for names.

`toggle_full_header` writes through and flips `@full_header`.

### The branch fold: one flag for the whole tree

A workspace that has held several branches expands into inline branch rows
(`Tree.nodes` / `Git.branch_history`), which covers the case of several PRs from one
workspace. A deleted branch stays in the list only
[for its PR](explanation-architecture.md#a-deleted-branch-keeps-its-row-only-for-its-pr).
[`max_branch_history`](reference-config.md#max_branch_history) caps how many it
shows. Those rows are useful now and then and noise most of the time. `z`
folds *every* workspace's branch rows at once, wherever the cursor is: one "toggle
branches" key, not a per-row fold.

So it's modeled like `FullHeader`, not like `Collapse`: a single global existence flag
(`BranchFold`, `branch_fold.rb`, `SWITCHBOARD_BRANCH_FOLD_FILE`), also on `ViewFlag`. It defaults to off,
so branches show until you press `z`.

`toggle_branch_fold` writes through, flips `@fold_branches`, then puts the cursor back on
the row it was on, by path. Folding from a branch row lands you on its workspace.

**The fold is a row transform, not a rebuild.** It happens in `recompute_rows`
(`visible_tree`), so `z` is instant, and the delicate logic in `Tree`, the console and
the expanded-row diff suppression stays untouched. When folded, `visible_tree` drops every `br`
row and replaces each expanded `ws` row with a shallow clone marked `expanded: false`.
The clone carries its active branch's PR (precomputed in `fold_lookup` from the branch
rows it's hiding) and a `folded:` count.

That clone renders through the existing code with no special cases:

- `expanded: false` un-suppresses its own diff and PR badge, since that suppression
  only applies while the branches are visible;
- the restored `pr` shows the badge;
- `diff_for` reads the `[path, branch, "br"]` entry `refresh_diffs` already computes for
  its active branch row, so the folded row recomputes on a merge just as that row does.

`@nodes` is left intact. `recompute_rows` reuses it, and `console` and `refresh_diffs` still
walk the original tree, so the PR count and the diff cache don't change; the clone lives
only in `@rows`.

The dim `▸N` cue (`fold_cue`) trails the folded workspace's name in both `plain` and
`colored`. Its width is taken from the name's budget, so the two render paths stay the
same visible width, which the `line` and right-region alignment depend on.

That rule lives in one place, `cue_budget`, shared by workspace rows (the `⇅` and `▸N`
cues) and project headers (the `(N)` count and fold glyph). A long name gives up name
columns, never its cues; only when not even one name column would remain do the cues
drop. A header gets one extra step: if the count and glyph don't fit, it tries the glyph
alone, since the glyph is the reason to unfold and the count isn't. Only
`fit_plain` applies it. `colored` doesn't decide again: it reads `fit_plain`'s decision
back off the plain text (`kept_cues`, which checks whether the text still ends with the
cues). Working it out a second time from the text's width would get one case wrong: a
name made only of combining marks takes no columns of its own, so the width math would
see no room and drop cues that `fit_plain` kept. It measures in terminal columns (`columns` / `fit_columns`, the
same rule as the task note), so a wide CJK name is cut by the columns it takes and can't
push its row past the pane. Branch rows, the footer and the help overlay still measure in
characters.

### The width: a file holding a number

`pin_if_resized` re-asserts the sidebar's width, so a plain `resize-pane` is undone by the
next pin. To change it, `←`/`→` in the tree step the width by `WIDTH_STEP` columns per press,
and the pin *respects* the width you chose.

`Width` (`width.rb`) is a single global file like `FullHeader` (`SWITCHBOARD_WIDTH_FILE`),
but it holds an integer. That value is *read*, so a torn write could misread, which is why
it's written atomically by temp+rename, through `MarkerBlock.atomic_write`. `resolved` clamps it to `[MIN, MAX]` and falls back
to `DEFAULT` (40) on a missing, garbled or torn file, so a bad read just sizes the pane
normally.

Where the width gets applied:

- **`Tmux.pin(pane, width = Width.resolved)`** defaults to it, so every cross-session
  caller pins to the saved width with no flash.
- **The sidebar's per-tick `pin_width`** passes its hydrated `@width`, to skip a disk read
  in the hot loop.
- **`spawn_sidebar`'s `-l`** uses the saved width too, but clamped by `fit_width` to the
  target window's `window_cols`, keeping `RESERVE_COLS` for the work pane. Otherwise a
  width chosen on a wide client would make `split-window` fail and leave a narrow client
  with no sidebar at all.

When the hydrated width has *changed*, `rebuild` clears `@geom` so the next
`pin_if_resized` actually re-pins. Otherwise that throttle would compare against the peer
pane's unchanged geometry, skip the pin, and leave the pane at the old width until some
cross-session re-pin.

**Holding an arrow key resizes smoothly.** `resize` only sets flags: it clamps `@width`
and sets `@resized`, with no I/O. `handle` drains a whole autorepeat burst, calling it
once per key, and then the run loop calls `commit_resize` *once* (one `Width.set` and one
`resize-pane`). `render` reflows to the new `winsize` on the next pass. So holding `←`/`→`
doesn't spawn a subprocess and write the disk on every repeat. `@geom` fixes itself on the
next `pin_if_resized`, which pins to the same `@width` and so never fights the resize.

While you type a `/` search, `←`/`→` do nothing. Their escape sequences aren't printable,
so `search_key` ignores them. Once the search is committed they resize as usual.

## Workspace and project order

Within a project, workspaces are listed oldest first, so a new one lands at the bottom, and
`J`/`K` move the highlighted workspace (or project header) down or up, taking a count like
`j`/`k`.

### Oldest first, by when git made the worktree

A workspace's folder keeps the placeholder name it was born with, so sorting by name would
sort by something you can't see. Instead each workspace has a rank, and the default rank is
the moment git created the worktree: the birth time of its admin folder
(`.git/worktrees/<id>`), or, where the filesystem has no birth time, the time of the
`commondir` file git writes there once. `Git.created_at` reads it with a file read and a
stat rather than a git call, because every rebuild and every hook command builds this
order. A workspace dispatched with `n` shows at the bottom from the moment you press ↵, and
stays there when git starts listing it.

A copy or restore that resets file times (`cp -R`, some backup tools) gives every
workspace the same rank, and the order falls back to A–Z by folder until you move some.
A workspace whose creation time can't be read at all (its folder was deleted outside
switchboard) sorts last in its project, out of the way, until a `J`/`K` move next to it gives it a rank.

### A move is one file, written once

`J`/`K` give the moved workspace a rank halfway between its new neighbours and store it in
`Order` (`order.rb`): a `KeyedMarkerStore` file per moved workspace, holding its realpath
and rank (`SWITCHBOARD_ORDER_DIR`). One keypress is one atomic write, so two sidebars never
read-modify-write a shared list, and delete clears the file like any other per-workspace
store. A moved workspace keeps its rank over its creation time; a workspace created later
still lands below it. When repeated moves use up the room between two ranks, the move first
respaces the whole project above its highest rank, bottom to top, so a failure halfway
leaves the visible order as it was. A rank whose folder has gone missing is kept for 30
days, in case the folder is on a volume that's only unmounted.

Project order is a view preference too, so it lives in its own file
(`SWITCHBOARD_PROJECT_ORDER_FILE`), one project name per line, and `config.yml` is never
rewritten by a keypress. Projects the file doesn't name, such as one you just added, follow
in config order. A project hidden because its folder is missing keeps its place when you
move another, but one you rename by hand in `config.yml` loses it.

Every move broadcasts a warm reload, so other windows' sidebars repaint in the new order at
once, and a background reload keeps each sidebar's highlight on the row it was on. A save
that fails says so on the tmux status line, naming the folder and the reason.

To try it, highlight the second workspace in a project and press `K`; `J` puts it back. To
go back to plain oldest-first, delete the files in the order folder (by default
`~/.local/state/switchboard/order`) and the `project_order` file beside it, then run
`switchboard reload-sidebars`. Both are view preferences and safe to delete.

## Workspace diff counts

Each workspace and branch row shows `+adds −dels` for its branch against its base, just
left of the PR badge. It's the committed difference, `base...HEAD`, not your
working tree.

### Why they're computed off the paint loop

A `git diff` per worktree is too slow to run while drawing, for the same reason the model
skips a per-worktree `git status` (`with_dirty: false`). So diff counts get the same
treatment as the agent dots and PR badges: a per-process `@diffs` cache, keyed
`[path, branch, kind] => [logs/HEAD mtime, resting?, adds, dels]`, refreshed by
`Sidebar#refresh_diffs` outside the paint loop. The key includes the row's kind because an
expanded workspace's `ws` row and active `br` row share a branch but not a PR, and one
entry between them would recompute forever.

The cache isn't shared on disk, since a count isn't a view preference. And it isn't on
the every-3-second scan. It refreshes on these triggers:

- **`reload`:** a switch-in, idle, or a tree tick;
- **the off-screen warm reload,** so the warm frame's counts match a switch-in's;
- **the agent edge:** a finished turn has likely just committed;
- **`R`,** below.

`Git.diff_counts` uses `--numstat` rather than `--shortstat`, whose summary is localized
and would slip past a word regex on a non-English git. It uses `Git.range(base, ref)`, so
an inline branch row diffs its *own* ref, not HEAD.

### When the cache is trusted

The cache is keyed on the worktree's `logs/HEAD` mtime, stat'd fresh in `refresh_diffs`.
It deliberately doesn't reuse `@branch_cache[path][1]`, which refreshes only on
`rebuild`. The agent-edge caller has no rebuild, so a cached mtime would compare stale to
stale and miss the commit that just landed. Only the gitdir (`@branch_cache[path][0]`) is
reused. It's absolute, so it doesn't depend on the process's working directory. A new
worktree can take a deleted one's path under a different admin directory, so
`Git.branch_history` resolves the gitdir again on `rebuild` whenever the cached one has no
`logs/HEAD`.

`refresh_diffs` computes a value or nil, and deletes the entry on nil, so a row that
loses its cache slot, its base or its ability to diff clears instead of painting a ghost
count.

Two cases get past the cache:

- **A row whose PR just merged or closed recomputes once.** When origin fast-forwards past a
  merged branch, `base...HEAD` drops to zero without `logs/HEAD` moving, which is a blind
  spot the PR badge has too. The `resting?` flag in the entry catches that transition without
  re-running `git diff` on every reload.
- **`R` (`refresh_prs_now`) clears `@diffs`** as the manual catch-all.

### Drawing the counts

`View.diff_label` (plain, for width math) and `diff_tag` (green adds, red dels) mirror
the `pr_*` pair. They abbreviate counts of 1000 or more (`1.5k`), so a huge diff can't
swallow the name in a narrow pane.

**The counts and badges line up in fixed columns**. Alignment is a property
of all the visible rows, not one row, so `line` can't size it alone. Flush-righting one
`[diff, id]` block per row would make the `+/−` and `#n` numbers staircase, so
`Sidebar#column_widths(@rows)` measures three widths once per `render`:

- the `+adds` sub-column,
- the `−dels` sub-column,
- the `#pr` column.

It measures over the full `@rows`, which respects folds, not just the
rows on screen, so columns hold steady while you scroll; folding a noisy project tightens
them. The widths are passed into every `line`. Each cell right-justifies (`rjust`) into its column
(`right_region` → `diff_cell` / `pad_cell`), padding by the *plain* width and then
wrapping the ANSI, the same split `line` uses. The `+adds`, `−dels` and `#n` columns stay
flush to the right edge.

A missing cell becomes aligned blanks, not a gap that shifts its neighbor, so the
expanded-workspace suppression reads as clean empty columns. Single-row callers (tests)
don't pass the widths and fall back to the row's own, so a one-row column equals the row
and the output is unchanged.

On a narrow pane, the whole diff column is dropped first, keeping `MIN_NAME_COLS` for the
name. The decision is the same for every row, since `cols` and the widths are shared, so
columns can never split. `←`/`→` change `cols` live, so the columns are recomputed
on every render. Nothing here is shared on disk: each pane measures its own `@rows`,
which is all that matters, since you look at one pane at a time.

### When a row shows a count at all

One predicate decides, `Sidebar#diff_visible?`, which combines two gates `line` reads:

- **The `diff_counts` setting** (`Config#diff_counts?`, on by default, off only when
  set to `false`). When it's off, `refresh_diffs` returns early with
  `@diffs.clear`, so there are no `git diff` shell-outs at all, not just a hidden label.
  Turning it off live drops the cached counts on the next reload.
- **Expanded workspaces.** When a workspace expands into per-branch rows, the
  `ws` row's count would just repeat its active branch row right below it, since the
  `ws` row diffs HEAD, which is the active branch. So `diff_visible?` drops it on the
  `ws` row, using the same `expanded` condition (carried on the `Tree::Node`) that
  already drops the PR badge there.

The redundant `git diff` for an expanded workspace is still *computed*, just never shown.
That was the deliberate trade: gate it at render, and leave the mtime-checked
cache logic alone.

## Vim-style search

`/` searches the tree the way vim searches a buffer: matches light up where they are, and
`n`/`N` step through them. Only rows on screen are searched, so a folded project's
workspaces aren't. It replaced an fzf-style filter that narrowed the list and turned
every key into query text. That filter broke the habit it was meant to serve, because `j`
and `k` typed letters, and hiding rows took away the tree you navigate by.

A search has two states, and `Sidebar::Search` (`sidebar/search.rb`) holds them. While you
type, every printable key extends the query, and the cursor previews the first match at or
after where you started. Each query previews from that fixed origin, so typing more can't
drift through matches. `↵` or `Tab` commits. From then on the normal keys work with the
matches highlighted, so `↵` opens the row and `j`, `k`, `r` and `d` do what they always do.
`Esc` while typing goes back to the origin; `Esc` once committed leaves the cursor where it
is. The class owns the state, the query and the origin. The rows and the cursor stay with
`Sidebar`, in the `Input` and `Rows` concerns.

A paste into a search you're typing becomes query text: its printable ASCII is added in
one edit, and its newlines are dropped, since one would commit the search. Once the search
is committed, a paste is dropped like anywhere else in the tree.

**With one workspace to go to, `↵` opens it.** There's nothing to step through, so a second
press would only delay you, and `Tab` remains the way to the normal keys. Two kinds of lone
match still stop. A project header does, so `↵` `↵` can't write a fold every window shares. A
workspace waiting on a prompt (`◆`) does too, because the old `↵` `↵` habit would land the
second press on that prompt, and a blind `↵` on a Claude permission prompt approves the tool
call. That check reads the hook reports the last scan saw, so it keeps stopping after a row
has lost its `◆` (its agent exited, or Claude's session file shows the dialog closed) or a
scan has failed, until the report is replaced or goes with its workspace. A
prompt that appeared a moment ago isn't covered, and neither is an agent without hooks, which
never reports one. The footer says `↵ open` only when `↵` will open the row.

The cost is that the same keys act differently by count. Focus moves to the work pane on an
open, so anything typed after it goes to the agent, where the sidebar can't see it. Typing
blind after a `↵` that stopped fails the other way, since the text runs as sidebar keys.

**Matching is a literal, case-insensitive substring of a name:** a workspace's or a project's.
Fuzzy matching suited a list that narrowed, but with every row still on screen a short query
would stop `n` on nearly everything. Branch rows stay out because they're history: every branch
of a workspace shares its session, so a match on one would promise a branch that `↵` can't take
you to. Once the search is on, `j` and `k` still reach them, and `o` there opens that branch's
PR. `search_text` decides what matches and `name_spans` finds the same name in the drawn row.
Each leaves branch rows out with its own check, so `test/sidebar_search_test.rb` pins the two
together. A name truncated past its match is still a stop; it just shows no highlight.

### `n` means two things, and only a key switches it

`new_workspace` owns `n`, the tool's most-used key, so `n` and `N` aren't entries in
`Keymap::ACTIONS`. A committed search takes them as literal keys ahead of the keymap, and
they aren't configurable. A `filter` key bound to `n` or `N` starts a search but is
shadowed once one is committed.

The rule that shapes everything else: **on screen, only a key you press ends a search.** The
prompt `n` opens accepts an empty task, so `n` then `↵` builds a real workspace and starts an
agent. If a search could end by itself between those two keys, stepping through matches could
do that. So a search whose last match disappears stays on: `n`/`N` do nothing, the footer
says `no matches`, and matches returning pick up where it was.
A query that matches nothing when you press `↵` is different, since you pressed a key: it
ends the search and goes back to the origin.

Opening a row carries the same risk from the other side. Keys queued behind a `↵` that opens
a row, whether they came in the same read or arrived during the switch, were aimed at a
sidebar you've just left, and `n` then `↵` among them would build a workspace you never saw.
So `switch` drops them. The tmux pokes among them still run, since they aren't keys.

A hot reload is the one exception. The new image starts with no search and the resume
payload doesn't carry one, so `n` then `↵` during an upgrade can still create a workspace.
The highlights going away is the cue, and an upgrade landing in those seconds is rare enough
not to justify growing a cross-version contract.

### A search sees what you see

`/` is for getting quickly to a row you can already see, not for finding one you can't. A
fold says you don't want a project's rows in front of you right now, and a search shouldn't
overrule that. So a fold hides rows from the search the same way it hides them from you:
`@search_hits` is worked out over the drawn rows only. A folded project's header is drawn,
so it still matches its own name. When something hidden needs you, the folded header's
glyph (`◆`, `✘` or `●`) is what tells you, not the search. Only folds limit a search: a row
scrolled out of a short pane is still drawn, so it still matches and `n` scrolls to it.

With `api` folded and `auth-fix` in an unfolded project:

- `/th` stops only on `auth-fix`, though the folded `oauth` contains "th" too.
- `/oauth` says `no matches`.
- `/api` stops on the folded `api` header.

So `no matches` can mean the row is inside a folded project. To search there, end the
search (`Esc`), press `↵` on the folded header to unfold it (for every window), then `/`
again. `z` doesn't help, since it folds branch rows, not projects.

Folds are shared on disk across every window, and a search is a private act in one pane, so
a search never writes them. `↵` on a project header during a search ends the search and
stops. `/name` `↵` `↵` lands there easily, and toggling would write a shared fold. A further
`↵` folds or unfolds as usual.

A search follows folds made in other windows. An unfold there makes its rows matchable, a
fold drops them, and the search stays on either way, so `n` still means next match.

While a search is on, the cursor follows its row by identity (`row_key`), since a scan or
another window's fold can move rows. If the row is gone, it goes to that row's workspace,
then a neighbor in the same project, then the project's header, then the current workspace,
then the top. `n` and `d` act on whatever it's on, so it never keeps a stale index. A
neighbor comes before the header because the header is where a repeated `d` `y` would
remove a whole project.

### A search doesn't outlive its time on screen

A search left behind in another session's sidebar would greet you later, still holding `n`.
So `end_search_if_hidden` ends it wherever visibility is sampled: `tick`,
`recheck_visibility`, and the hidden branch of `reload_and_refresh`. Visibility is sampled,
not signaled, so there's no fixed time bound, and a quick return can find the search still
on. That's fine, because the highlights and footer show it, and `Esc` is one key away. An
open prompt holds the check until it closes, since prompts block the loop. A sample reads a
failed tmux query as hidden, so before ending anything this asks `Tmux.hidden?`, which needs
a real answer: a query that fails while you're at the keys leaves your search alone.

That check repaints once, even with `prewarm` off. A hidden pane keeps its last frame until
switch-in, and the warm gate's fingerprint can't see in-memory state, so without the repaint
the old highlights would flash on the way back.

Opening a row from the search ends it at once. A row you can't switch into yet goes
nowhere, so the search stays.

Only typing holds a hot reload (`reexec_allowed?`). A committed search can sit on screen for
hours, and it mustn't block an upgrade.

### Drawing matches

Matches are black on yellow (`SEARCH_MATCH`), vim's usual look, and a background reads
differently from the bold yellow text of an unviewed row. Marking is always the last step:
`columns` counts escape bytes as width, so padding a marked string would overrun the pane
and staircase the columns. `mark_search` works by character range over the finished plain
string and then reopens the row's own style, whether that's bold, cyan, bold yellow or the
reverse-video cursor bar. Only a project's or workspace's name is ever marked, so a query of
`3` can't light up a `▸3`.

The footer stays one line in every state, so starting a search doesn't move the tree. A
narrow pane shortens the query, not the count.

## How a frame reaches the pane

The sidebar repaints often: every few seconds for a scan, and about eight times a second
while a dot animates. Each repaint used to erase every row and write it again. tmux passes
that on to your terminal as it reads it, and when one of its reads ended between a row's
erase and its text, the terminal showed that row blank for a moment. Over SSH, where the
bytes arrive in network packets, those moments were long enough to see as the sidebar
tearing. So a frame now reaches the pane in a form that can't be shown half-drawn.

### One batch per frame

Every frame goes out as one sync-output batch: `\e[?2026h`, the frame, `\e[?2026l`
(terminal mode 2026). A terminal that knows the mode holds everything between the two and
draws it at once; tmux 3.8 honours it per pane and passes the batch on to a terminal that
supports it, in-band, so it survives SSH. A terminal or tmux that doesn't know the mode
ignores it, and the next two rules still keep the tearing small there.

### Each row is written, then the rest erased

A row is written over what's already there, and only the rest of the line is erased after
it (`<text>\e[0m\e[K`), so no row is ever blank between an erase and its text. The reset
before the erase stops the cursor bar's reverse video from painting the cleared cells. A
row exactly as wide as the pane skips the erase: after its last cell the cursor waits to
wrap, and an erase there would clear that cell. Rows between the tree and the footer are
blanked one at a time rather than with one erase-to-end (`\e[0J`), which would blank the
footer too until it was written again.

### Three ways to write, and a test that holds them

Everything the sidebar draws goes through one of three helpers in `Render`:
`paint_frame` for the tree, `paint_untracked` for everything else that draws (the `?` and
`p` overlays, prompts, the `a` menu, the error line), and `write_modes` for terminal modes
that draw nothing (the cursor, focus and paste reporting, mouse mode). The two paint
helpers wrap their bytes in the batch and flush. A write that fails part-way closes the
batch it may have opened before the error goes on, and starting or stopping a sidebar
closes one too, so a sidebar that died mid-frame can't leave its pane held.
`test/sidebar_writer_guard_test.rb` fails on any other `print`, `puts` or `$stdout` write
in the sidebar's files, naming the line and the helper to use, so the next feature that
draws something can't skip the batch.

### Only the rows that changed are sent

A spinning dot changes one row, yet every frame used to resend the whole pane: about 3 KB,
eight times a second, over SSH too. Now the tree frame is a map of every screen row to what
it should show, and `paint_frame` sends only the rows that differ from the frame it last
painted (`@painted`). A frame with nothing changed sends nothing at all, so an idle tree
costs no bytes, on screen or in an off-screen warm repaint. The `?` and `p` overlays aren't
diffed: they're static and rarely open, and they repaint whole (still in one batch).

The diff also assumes each row writes only its own cells, so every tree-frame row is cut
to the pane's width in columns (`clip_columns`) before it's compared. A row one column too
wide would wrap its tail onto the row below, and a diffed frame that skipped that row would
leave the tail there.

The risk is a stale `@painted`: if anything else drew on the pane, the diff would trust a
screen that's no longer there and leave a wrong row up until its content next changed. So
anything that might have touched the screen drops `@painted`, and the next frame goes out
whole:

- **Drawing over the tree.** `paint_untracked` drops it on every call, so the overlays,
  prompts, the `a` menu and the error line all do, and the guard test keeps every such
  writer on it.
- **Coming on screen.** `set_visible`, the one place visibility changes, drops it when the
  pane comes on screen, whichever path noticed (the switch-in poke, the tick's catch-up,
  a focus report). Every poke on a visible pane drops it too, because a switch away and
  back between two visibility checks never looks like coming on screen, and because `C-l`,
  the key people press to redraw, is that same poke. A poke that lands while you type a `/`
  search still drops it.
- **A switch.** The tmux commands a switch runs share the sidebar's pane, so an error one
  prints lands on it; the sidebar drops `@painted` once they return.
- **A resize.** A change of size sends a whole frame. A resize that ends where it began
  (shrink, then restore) leaves tmux's grid reflowed at the same size, so a `SIGWINCH`
  trap flags the frame stale and wakes the loop, which repaints even if its last read was
  only ignored mouse reports. It keeps its own flag: `@resized` means a
  pending width change and would save a width.
- **A failed write.** `@painted` is cleared before a frame is written and set only once the
  write lands, so a write that fails part-way leaves the next frame whole.
- **Time.** A whole frame goes out at least every 60 seconds anyway (`FULL_EVERY`), so
  anything the rest missed heals by itself.

One thing that used to heal at once now waits for that backstop: text written to the pane
by something outside the sidebar (a Ruby warning, say). Every process the sidebar starts
sends its output to `/dev/null`, so it's rare, and it's gone within a minute or on the next
`C-l`.

A frame drawn off screen still becomes the frame you see on arrival: the diff changes how
many bytes reach tmux's grid, not what the grid holds.

To check what a sidebar actually sends, tap its pane with
`tmux pipe-pane -O -t <pane> 'cat > <file>'` for a few seconds: each frame should start
with `\e[?2026h` and end with `\e[?2026l`, and a frame where only a dot moved should write
one row.

## The `?` help overlay

`?` draws a full-pane key map over the tree (`render_help`). Any real
keystroke closes it, except `→`, Space and `←`, which turn pages when the map doesn't fit
(below). The `@help` flag is per-process and short-lived, like a search, because opening
help is an action, not a preference.

It exists because the footer is limited by the pane's width, with no room to teach every
key. Every key the footer can't fit lives in the overlay: `g`/`G`, `←`/`→`, the `^N`/`^P`
aliases, the keys for a search and a prompt, what the diff counts mean, and the tmux
keys that operate the sidebar.

### The footer points to it, in one line

Help you have to already know about isn't help, so `footer` always ends with `? help`.
And since the overlay holds the full reference, the footer doesn't list action keys. It's
one line that changes with context (`↑↓ move · ↵ open · ? help`, with `↵ open/collapse` on
a project header; on the home sidebar, the title; in an empty tree, the invitation to add a
first project; while you type a movement count, `3…`), which leaves
more rows for the tree. The `/` and `+/− vs base` hints live in the overlay.
`search_footer` is one line too, and shows the live query in place of `? help`.

### Real keys close it; background pokes don't

While `@help` is set, `dispatch` sends every key to `help_key`. A real keystroke, even
`q`, only closes the overlay; it never passes through to an action.

The input loop also receives bytes that aren't keystrokes (`POKE_BYTES`): the `C-l` poke
for a switch or background refresh, the `C-r` config poke, a peer's `C-w` broadcast, and focus in and out. Those
must *not* close the overlay, or a background PR refresh would close it while you're
reading. (`search_key` is robust against non-printables the same way.) Ignoring them is
safe:

- **`C-l` and `C-w`:** the visibility update fixes itself through the `tick` backstop within
  `REFRESH`, and the reload on the next tree tick, since tick keeps running while help is open.
- **`C-r`:** can't coincide with help. You can't open the config editor with help up
  (`e` closes help first), and `C-r` isn't broadcast.
- **Focus:** cosmetic under a full-pane overlay.

`?` can't open while you type a search (there it's a query letter), so the overlay and a
typing search are never both up. Over a committed search it opens as usual, and closing it
leaves the search on.

### It doesn't animate

`pulsing?` returns false while `@help` is set, since a static screen shouldn't repaint on
the `PULSE` cadence. Closing isn't slowed: dismissal is input-driven, so the keypress wakes
`IO.select` at once and the next pass renders the tree. The gate only lengthens the idle
wake while help is up. `render_help` paints the way `render` does (one batch, every row
written in place or blanked, never a full `\e[2J`; see
[How a frame reaches the pane](#how-a-frame-reaches-the-pane)), with a hint pinned to the
bottom row.

### A short pane pages; it never cuts

The map can be taller than a normal pane, and cutting it off would lose the tmux section,
the one that answers "how do I hide this?". So the body comes from the pure
`help_pages(rows, cols)`, which packs `help_sections` greedily into pages of `rows - 1`
lines. `help_sections` is the head block, the icon legend, then one group per `["", heading]` row of
`Keymap.help_rows` plus `tmux_help_rows`. It groups from those rows, never by re-splitting
drawn text; `help_lines` is just its flattened form.

The packing rules:

- **Sections stay whole.** A section that fits on one page is never split. One taller
  than a page splits by line, so nothing is lost.
- **No blank tops.** A separator that would land at the top of a page is dropped.
- **Tiny panes still work.** With `rows < 2` the result is `[[]]`: just the hint, since a
  zero-line page would never fill.
- **The hint says what to do.** One page reads `any key to close`. Several read
  `1/2 · → more · other keys close` / `2/2 · ← back · other keys close`.

`→` and Space go forward, `←` goes back (`HELP_PAGE_STEPS`). Paging stops at both ends,
so a double-tap can't close it. Any other real key still closes.

`help_key` computes the page count from `winsize` on every keypress instead of caching it
from the last render. `handle` processes a whole read before the next render, so a fast
`?` then `→` would otherwise see no page count and close the overlay.

That alone isn't enough. Help only repaints
every `REFRESH`, so the pane can grow to fit one page between a paint of `2/2` and your
next `→`. That `→` would then close the overlay, and the rest of a held-arrow burst would
go to the tree's resize, changing your saved width. So `@help_paged` makes the paging keys
sticky: once an overlay has shown more than one page (painted in `render_help` or keyed in
`help_key`), `→`, Space and `←` stay paging keys until it closes, and a page that has grown
back to one reads `1/1 · other keys close`. `show_help` and `dismiss_help` reset
`@help_page` and `@help_paged`, and `render_help` clamps the page, since the pane can also
shrink while help is open.

`help_sections` truncates the *plain* string before wrapping it in ANSI (the `line()`
pattern), so truncation can never cut through an escape sequence.

### It shows your keys, not the defaults

`tmux_help_rows` works out, at render time, the tmux keys that operate the sidebar:

- **the toggle and home keys,** via `Config#tmux_key`;
- **your own pane-movement keys,** via `Tmux.pane_switch_keys`. switchboard splits the
  sidebar into your window but deliberately never binds a key to move between panes, so
  this is the step you'd otherwise have to know already.

`Tmux.pane_switch_keys` parses `tmux list-keys -T prefix` for `select-pane` bindings that
*move* (directional or `-t`, leaving out the mark flags `-m`/`-M`). It draws arrow names as
glyphs, collapses a full set of arrows or `hjkl` into one token, and memoizes the result
once, so the paint loop never asks tmux again.

It's best-effort, and either right or absent. It only reads the prefix table and a
literal `select-pane`, and it leaves out unusual setups (bindings wrapped in `if-shell`,
the root table) rather than show a key it made up. If it finds nothing, the row is dropped.
It runs `String#scrub` on tmux's output first, because a non-ASCII binding in a
non-UTF-8 locale could otherwise raise mid-regex and crash the render.

## Remapping the in-sidebar keys

The keys the sidebar's own input loop handles (`j`/`k`, `n`, `d`, `/`, `?` and so on) can
be remapped with a `sidebar_keys:` config map. It's the in-pane sibling of
`tmux_keys:`.

### One table drives everything

`Keymap` (`keymap.rb`, a `module_function` module) is the single source of truth. Its
ordered `ACTIONS` list has one `Action` per command, each carrying its name, its
remappable `default` key, and its fixed structural aliases (arrows, `^N`/`^P`, `^O`) that
always trigger it too. That one list feeds all three places keys show up, so they can't
drift apart:

- `Sidebar#dispatch`, from key to action;
- the `?` overlay (`Keymap.help_rows`), from action to the key it shows;
- `doctor`.

### Only printable single characters

The rule that took the most work to get right: **only a printable single character can be
configured.** `Config#valid_sidebar_key?` accepts one byte in `0x20–0x7E`. It's stricter
than `valid_tmux_key?` on purpose, because here switchboard, not tmux, interprets the key,
and it compares raw stdin bytes.

That one rule reserves every structural key for free. `↵` (the row's action), `Esc`,
`Backspace`, the resize arrows `←`/`→`, the `C-l`/`C-r` pokes, and focus in and out are all
non-printable. A remap can't shadow them, and `dispatch` handles them ahead of the keymap
lookup: the pokes and focus reports go to `poke` before a digit can start a count, and `↵`
and the resize arrows are a literal `case`. It also means a configured key can never collide with a fixed
alias (printable and non-printable never overlap), so the only possible collisions are
between two printable keys.

### Resolving collisions

`Keymap.resolve_with_collisions`, shared by `bindings`, `dispatch_map` and `collisions`,
resolves keys in `ACTIONS` order, and the first action to claim a key keeps it. A later
action whose key is already taken becomes unbound (nil) and `doctor` reports it. A key is
never bound twice.

The structural aliases are added to `dispatch_map` unconditionally, outside that contest,
so a letter lost to a collision still leaves movement working (`↓` and `^N` work whatever
`j` is bound to). You can't lock yourself out.

Bad config degrades the same way as everywhere else: an invalid value falls back to the
default, and a malformed file falls back to all defaults plus a `load_error`.

`Sidebar` builds `@keymap` (key to action, for dispatch) and `@bindings` (action to key,
for the overlay and footer hints) in `initialize`, and rebuilds them on every `rebuild`. So
editing the config with `e` (`reload_config_and_rebuild` → `reload` → `rebuild`) re-binds
the keys live.

### Digits: a count, unless you've bound them

Digits have one job in the tree, vim's movement count: `3j` moves down three rows. No
default action uses a digit, but `valid_sidebar_key?` lets you bind one, so the count only
claims a digit nothing is bound to. If you've put `toggle_branch_fold: "3"` in your config,
`3` keeps folding branches and never starts a count. For the same reason the `?` overlay's
move row says "takes a count" rather than showing `3j`: with digits remappable, a literal
example could point at a key that does something else.

A count lives in the sidebar process between keystrokes, since `3` and `j` often arrive in
separate reads. Every real key uses it up, whether it moves or not, so `3` then `z` folds
branches and leaves nothing behind for the next `j`. The tmux pokes are the exception: a
switch-in `C-l` or a peer's warm broadcast can land between your `3` and your `j`, so they
leave the count alone. Focus leaving the pane does clear it. That can't split a count
you're typing, and it keeps a forgotten digit from turning your next `j`, an hour later,
into a jump.

## Clicking a row

The sidebar is built for the keyboard, but a hand already on the mouse (after clicking into
an agent's pane) shouldn't have to come back to `j j ↵`. So a left click selects a row, and a
click on the row that's already highlighted does what `↵` does there (switches to a
workspace or branch, or folds or unfolds a project). A double-click on any row therefore
opens it too, the way it would in a file manager. That's the whole feature: no wheel
scrolling, no clickable footer, no right-click menu.

### Two switches decide whether clicks work

Clicks need tmux's own `mouse` option on, and the `sidebar_mouse` config key not set to
`false` (it's on by default). tmux's option comes first because with it off, tmux never
passes the mouse to any pane, so the sidebar couldn't see a click anyway. But tmux's option
alone isn't a real opt-in: plenty of people turn it on only to click between panes, and some
tmux builds ship with it on. `sidebar_mouse: false` is for them. It keeps the sidebar out of
the mouse while the rest of tmux keeps it.

While both are on, the sidebar asks the terminal for mouse reports (`\e[?1006h\e[?1000h`,
the SGR format first, so a click can never arrive as raw bytes the key parser would read as
keys). That has a cost over the sidebar's pane, and it's the same cost any mouse-aware
program in a tmux pane has:

- the wheel no longer scrolls the sidebar into copy-mode; it does nothing;
- dragging, double-clicking and triple-clicking no longer select text there, and the
  right-click pane menu doesn't open (your terminal's selection modifier, often ⌥ or ⇧,
  still selects natively);
- everything else in tmux is unchanged.

With either switch off, the sidebar never asks for reports and none of this applies.

A change to either switch reaches a running sidebar the next time it rebuilds while on
screen (a switch-in, or the tree tick every ~15 seconds) or the next time you focus it,
whichever comes first. An open prompt (`n`, `r`, `a` or a y/N question) holds that off
until you finish or cancel it.

### A click selects, a click on the highlight opens

The press moves the cursor to the row under it, and a release on the same line completes the
click. On any other row, that's all a click does: the row is selected, and since tmux has
focused the sidebar's pane, the keys act on it (`r` to rename, `p` for its links, `↵` to
open). A release on another line cancels, like dragging off a button, though the cursor
stays where the press put it.

A click on the row the highlight bar was already on opens it. "Already on" means what you
saw when you clicked: the bar only shows while the sidebar is the focused pane, and focusing
it is part of the click itself (tmux selects the pane first), so a click that brings focus
to an unfocused sidebar only selects, even on the row its hidden cursor sat on. A
double-click is the same rule twice over: the first click lights the row, the second opens
it. Should both clicks reach the sidebar before it repaints, a second click on the same row
and line within half a second still counts. Extra clicks while an open is pending (the
next section) don't open it again, so a triple-click can't fold a project and unfold it.

It opens the row the press found, not whatever is on that line by the release: a reload can
repaint the tree in between, and the click must not land somewhere else. A click on another
row while an open is pending cancels it and selects that row instead, and so does any key
you press or leaving the pane: whatever you did after the click is what you meant.

Finding the row uses the frame the sidebar last painted: which rows were on screen and how
many header lines sat above them. A click on the header, the footer or the blank space below
the tree does nothing. A click in a prompt, a `y/N` question or a message you have to
dismiss never types, answers or dismisses anything, and a click under the `?` or `p` overlay
leaves it open.

### The open waits for tmux's own double-click

tmux sees a double-click too. About 0.3 seconds after the second click (it waits to see
whether a third is coming), its default `DoubleClick1Pane` binding selects the pane under
the pointer. If the sidebar had already switched sessions by then, the pane under the
pointer would be the new session's sidebar, and focus would move there instead of staying
on the agent you opened. A click on the highlighted row can't know whether a second click
is coming, so every open waits about a third of a second after the last click on its row,
until any binding of tmux's has run in the old session where it does no harm, and then
switches. A click that only selects acts at once.

### Why not a tmux binding

tmux could turn a double-click into a key (bind `DoubleClick1Pane` to send `↵`). That would mean
rewriting the user's tmux bindings, which only the installed binary may do, overriding any
mouse binding of their own, and still parsing which row was hit. Reading the report in the
sidebar keeps all of it in the one process that knows what it painted.

## Opening a page where you are

`o` and `O` ask `gh` to open a page, and `gh` opens it in this machine's browser. Over SSH
that's the wrong machine: the page opens on a screen you can't see. So when the key came over
SSH, the sidebar hands the job to a small background worker. It asks `gh` for the link alone
and sends that to your terminal. The [how-to](howto-keybindings.md#open-pages-over-ssh) covers
using it.

### Who pressed the key

A tmux session can be on several screens at once: your desk and your laptop, say. tmux
delivers a key to the sidebar without saying which screen it came from, so switchboard takes
the terminal that was used last on that session. It looks at the moment of the keypress,
because a second later it could be a different one.

The obvious test for SSH is the `SSH_CONNECTION` variable, but tmux keeps one per session, and
it outlives the connection that set it. A session you once opened over SSH still says so when
you're back at your desk. Instead, switchboard looks for an `sshd` among the parents of that
terminal's own tmux process.

Both answers can be unknowable, and then `o` opens the page on this machine. A wrong guess would put
a page on someone else's screen. The reverse holds too: once a key is known to have come over
SSH, nothing opens on this machine, even if the worker can't start. The status line says what
went wrong.

### Why it writes to the terminal itself

iTerm2 opens a page when it receives a certain escape code. tmux doesn't pass that code on
unless an option is turned on, and then it goes to every screen showing the pane. So the worker
writes it to the one terminal that asked. tmux is writing to that terminal too, so the code
goes out in a single write that is never resumed.

The clipboard is used only when that code can't be sent. Copying every time would be a backup
for a page that didn't open, but it would also replace whatever you had copied.

## The home tank (aquarium)

Home's work pane used to be a plain shell in `$HOME` that nothing used. It kept whatever
ran there last, usually what was left of a config edit from `e`, so home looked like a
settings page. Now it runs `switchboard tank`: an aquarium where every workspace is a
creature, and the way a creature moves is the way its sidebar dot reads. The tank shows
no text; the sidebar beside it already names everything. It's there to be glanced at,
the way you'd glance out a window.

### The tank reads; it never scans

A workspace's state isn't a plain file. The sidebar combines hook reports, a process
scan, pane sampling and Claude's sessions file to draw each dot, and the home sidebar
already does all of that. So the home sidebar, while it's on screen, writes one
snapshot of what it drew: every workspace in its tree (folded and searched-out ones
included), each with its state, whether it's sparkling, whether it's unviewed, and its
look. The tank only reads that file. A creature therefore can't disagree with its dot by
more than one refresh, and the tank costs no scans of its own.

The snapshot is written whole (temp file, then rename), one per tmux server, and only
when something changed, plus a heartbeat every 30 seconds. A sidebar's scan that fails
publishes nothing, and moving the cursor or switching back in republishes the last good
scan rather than recomputing, because a failed scan leaves no states to recompute from.

### What each state looks like

Every workspace gets one of five creatures (four fish and a crab) and a color, chosen
from a hash of its folder, so it looks random but stays the same creature for its whole
life, across renames and restarts. The home sidebar hands out the looks, so no two live
workspaces share one until there are more workspaces than looks. Every creature acts out
every state:

| Sidebar shows | Fish | Crab |
|---|---|---|
| spinner (thinking) | fast laps, trailing bubbles | scuttles fast, claws clacking, kicking up sand |
| `◆` (waiting on you) | swims to the nearer side of the glass and taps it (`·tap·`) | climbs the nearer side of the glass and taps it |
| a sparkle (a turn just landed) | a quick leap and flip | a hop |
| `●`, bold (done, unviewed) | blows one big bubble every few seconds | the same |
| `●` (done, seen) | cruises, turning at the glass | wanders the sand |
| `∞` (monitoring) | patrols one lane end to end, never stopping | patrols the sand |
| `◷` (background work) | slow loops around the weed | digs by the weed |
| `◌` (being built) | an egg that hatches into a fry | the same, hatching as a tiny crab |
| `✘` (failed) | not in the tank: it swims off, and comes back as an egg when a retry rebuilds it | the same |
| blank | drifts, dimmer, in the lower half | wanders, dimmer |

Everything moves, because the resting states are the common ones and a still tank would
look dead. What needs you stands out by how it moves, and a creature waiting on you
comes forward to the glass, so nothing in the tank can hide it. A failed workspace simply
leaves; the sidebar's red `✘` is where failure shows, and the tank stays placid.

Moving the home sidebar's cursor onto a workspace makes its creature wiggle once in
place, with a small bubble, and swim to the front for a moment. That's how you learn
which creature is which. It has its own move so it can never be mistaken for the
sparkle leap, which only ever means a turn landed.

### Fins, tails and depth

Each creature has three poses, and its tail and fins swing through them as it swims. The
tempo follows the state: a thinking creature sweeps a full stroke in about two-thirds of
a second, one waiting on you in a second, a resting one in two, and a blank one in four.
Every creature starts at its own point in the stroke and keeps its own pace, and a
resting fish sometimes coasts for a moment, so the tank never beats in unison. The
tempo is a second way to read the state, after how the creature moves.

After ten minutes with no change in the tank, it slows to two frames a second, unless a
creature is thinking or waiting on you. A finished turn you haven't viewed doesn't keep
it at full speed, since one can sit unread for days.

Fins, eyes, stripes and spines carry a fixed accent color per species. The body is the
creature's own color, and it alone carries the state rules: dimmed for a blank
workspace, bold while a finished turn is unviewed. An accent never takes its body's
color, so a red fish still has visible fins.

The tank has depth. The sign, the ship, the rock and each clump of weed sit at their own
distance from the glass, and every creature drifts slowly nearer and farther as it
swims, so over time it passes in front of and behind the scenery and the other
creatures. A creature's body is solid, so whatever is in front hides what's behind it;
only the gaps around a tail, fins or legs show the water through. Bubbles rise at the
depth of whatever blew them.

### The sign

Every good aquarium has a bubbler, and this one is a town-limits sign, right of center,
fed by an air tube that comes down from the surface into its top:
`◖═◗ Switchboard`, `pop. 21`, with a steady stream of bubbles rising off its top.
The population is the number of workspaces in the tank, so it's the one figure the tank
shows. Creatures pass in front of it and, now and then, behind it, and it dims at night with
the rest of the scenery.

### Reading rules

The first reading the tank sees (at start, or after the snapshot was missing,
unreadable or from another version) places every creature silently: no fry dropping in,
no swim-offs. After that, a new workspace drops in as a fry (or an egg), and one that
leaves the tree swims off the edge. Each snapshot carries the time of the scan behind it
(a heartbeat or a cursor move rewrites the file but keeps that time), so if no fresh scan
has landed for more than a minute, every creature eases into a calm drift, because the
tank won't act out states it can't vouch for. A snapshot from a version the tank doesn't
know shows the scenery only, until the next reload brings the two back into agreement.

### Day, night and light terminals

From 19:00 to 07:00 the scenery (surface, sand, weed, ship and rock) dims; creatures
never do, so states stay readable. Resting creatures do slow down at night: their tails
beat half again as slowly, while anything working or waiting on you keeps its pace.
Every color the tank uses is a theme color that reads on a light terminal as well as a
dark one, and the bubbles and marks use the terminal's own dim foreground rather than
white, which would vanish on a white background.

### Small panes

Scenery drops before anything overlaps. The sign goes first (it needs about 74 columns
and 14 rows to hang clear of the ship and the rock), then the ship under 60 columns, the
rock and weed under 36, and under 20 columns or 6 rows only the surface and sand are
drawn.

The creatures are big when there's room for them: the water has to be about three times
the area the creatures cover, and wide and tall enough for two of the biggest side by
side. A crowded or small tank draws every creature small instead, with the original
one-color sprites, and switches back once there's room again, with a little slack so a single new
workspace or a small resize doesn't flip it back and forth. All creatures share a size
at any moment, so size never means anything about a workspace.

To see the creatures without your own workspaces, run `bin/switchboard sandbox` from a
checkout and give the tank pane about 120 by 24 cells. `SWITCHBOARD_TANK_HOUR=23` shows
the night tank, and `SWITCHBOARD_TANK_SCALE=small` or `big` forces a size (see
[Filesystem locations](reference-config.md#filesystem-locations)).

When you press `e`, the editor takes all but one row of the tank's pane, leaving a thin
waterline under it that says how to get back (quit the editor; `:q` for vi), and the
tank fills back out when the editor closes. Nothing is
killed, so nothing can go wrong with the pane while you edit.

### A tank that can't crash-loop

The tank runs as the pane's own command through a small fixed launcher, never as keys
typed into a shell. Whatever happens, the pane ends up somewhere calm:

- an error inside the tank freezes it into a still frame that says so (`switchboard
  doctor` shows the log line), and it stays that way until the next reload;
- a signal ends it quietly, the pane closes, and the home sidebar regrows a tank;
- a tank that can't start at all (a missing binary, a broken release) leaves today's
  login shell, with one line in the log saying why;
- Enter in the tank hands you a login shell, which is the way out if you dismissed the
  sidebar and landed in the tank. Pasted text is never keys, so a paste can't run.

`reload-sidebars` (and so `upgrade`) restarts each tank on its own binary, after
checking that binary can load its code, and it never touches a shell: a tank pane holds
no work, but a shell might. A home from before the tank keeps its shell until you type
`exit` in it, and doctor and the upgrade say so. `home_tank: false` gives home a plain
shell again (run `switchboard reload-sidebars` to apply it to a running tank).

## Related

- [Explanation: the sidebar's lifecycle](explanation-sidebar-lifecycle.md) — why view state lives on disk.
- [Reference: reading the sidebar](reference-sidebar.md) — what each row shows.
- [Reference: keybindings](reference-keybindings.md) — every key, and how to remap it.
