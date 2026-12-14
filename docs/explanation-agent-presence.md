# Explanation: agent presence (dots, sounds, bold)

The single most useful thing the sidebar shows is a small dot beside each
workspace telling you whether an agent there is **thinking**, **done**, or
**waiting** for you. This explains how switchboard knows that, why it uses two
different mechanisms to find out, and how the same signal fans out — to the dot,
the completion sound, the bold name, even the PR-badge and diff-count refresh.

For how to turn the exact signal on, see
[How-to: agent state & sounds](howto-agent-state-and-sounds.md). For the field
list, see [Reference: config](reference-config.md#sounds).

## The problem

You run several agents in parallel, one per worktree, and you can only watch one
window at a time. The question you keep asking is "which of these needs me right
now?" — which finished, which is blocked on a permission prompt, which is still
grinding. Without a signal you tab through every session to check. With a *wrong*
signal (a finished agent still shown as working) you ignore the one that actually
needs you.

So presence has to be both **correct** (don't say "working" when it's blocked)
and **available for every agent** (not just the one you configured). Those two
goals pull in opposite directions, which is why there are two signals.

## Two presence signals, merged

`AgentState#scan` (`agent_state.rb`) merges two independent answers to "is an
agent here, and what's it doing?" For each worktree, either signal counts as
presence:

### 1. Hook state — exact, opt-in

Claude Code *and Codex* can run a hook command on each lifecycle event.
Switchboard installs a tiny POSIX-sh reporter (`HookFile::SCRIPT`) that writes one
line — `<state>\t<cwd>\t<epoch>` — into the state dir. The sidebar reads those
files. The reporter is agent-neutral; what differs per agent is the event→state
map and the file it's wired into (see [hook delivery](#hook-delivery-splits-by-agent-claude-per-worktree-codex-global) below).

Claude's mapping (`ClaudeHook::EVENTS`) is the interesting part (Codex's, which has no
`Notification` event, is covered in the per-agent section below):

- `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure` → **thinking**.
  `PreToolUse` fires *before* a tool runs, and the permission prompt comes *after*
  it — so it can't be what clears the "waiting" state. `PostToolUse` and
  `PostToolUseFailure` fire *after* the granted tool finishes (whichever way it
  went): the earliest hook past the prompt. For Claude the session file moves the
  dot sooner, the moment you answer ([how long the ◆ lasts](#how-long-the--lasts)).
- `PermissionRequest` → **waiting**. It fires the moment Claude asks for
  permission, so the dot turns magenta without waiting for Notification's
  delayed `permission_prompt` (about 6 seconds). The reporter prints nothing, and
  a hook with no output leaves the decision to you, so it only observes the
  prompt. No hook fires when you answer, so for Claude the session file says when
  the dialog closed ([how long the ◆ lasts](#how-long-the--lasts)). Codex, and a
  Claude with no session file to read, have only the hooks: after approving a long
  command (a build, a test run) their dot stays magenta until it ends. Auto mode
  doesn't fire it for calls it approves on its own.
- `Notification` → the special **notify** mode. The reporter pulls the
  `notification_type` value out of the payload (one `sed` over stdin) and
  compares it exactly, reporting **waiting** only for a prompt that needs an
  answer: `permission_prompt`, `elicitation_dialog`, `elicitation_url_dialog` or
  `agent_needs_input`. The idle timer and everything else fall through to
  **done**. Comparing the structured type rather than the human-readable message
  holds up across Claude releases, and only the type field counts: a workspace
  path or message that merely contains a type name can't trip it. An unrecognized
  notification defaults to the calm state, so it never false-alarms magenta.
- `SessionStart` → **done**. So does `Stop`, which is off this list and has one command of
  its own ([below](#the-backstop-on-stop)).

A fresh hook file *is* presence — no process check needed. The hook only fires
from inside the worktree, so switchboard trusts it rather than second-guessing it
with a process scan (an agent's process cwd can differ from its project dir when
a wrapper launches it elsewhere; a scan would miss it). The one exception is a fresh
`:thinking` on a full scan: when its work pane has gone static, the turn was probably
interrupted (Esc fires no `Stop`), so the dot rests as `done`, silently.

The flip side of trusting a fresh file: a report counts only while fresh
(`PRESENCE_TTL`, 900s). After that it ages out, so a closed agent's last state
doesn't linger as a phantom live agent. The `.abs` on the age means a backward
clock step (a future epoch) still ages out rather than reading as eternally fresh. One
report is the exception: a `waiting` stays as long as its agent is alive, because a
question you haven't answered doesn't stop needing you after 15 minutes
([how long the ◆ lasts](#how-long-the--lasts)).

### 2. Process/activity — coarse, zero-config

For agents that don't report hooks (Aider, Claude before `enable-hooks`, or Codex
before its global block is installed), `Agents.active` finds agent CLIs by scanning tmux panes by
command name plus a `pgrep`/`lsof` pass (the CLIs often run as `node`, so the
pane command alone misses them). Busy-vs-idle is then inferred by hashing
`tmux capture-pane` between scans: content changed since last scan → thinking,
else → done.

This works for any agent and installs nothing, but it's coarse: it **cannot tell
"waiting" from "done"** (a blocked agent and a finished agent both look like a
still pane), so the activity path never returns `:waiting`. That's the whole
reason hooks exist.

### Why fall through rather than pick one

`scan` tries the hook first; only if there's no fresh hook does it fall back to
the process scan (fetched lazily — skipped entirely when every worktree is
hooked). So a hooked agent (Claude *or* Codex) gets exact state, an un-hooked one
(say Aider) still gets a busy/idle dot, and the two never fight. The result is
`Hash<worktree, state>`; absent means idle (no dot).


The hook signal's one weak spot is a mass kill. Because a fresh file is trusted without
a liveness check, a `quit` that kills every agent would leave their last states behind,
and a lingering `:thinking` would read as a live, working agent for up to the TTL. So
both quit paths (the sidebar's `q` and `switchboard quit`) go through `Workspaces.quit_all`,
which calls `AgentState.clear_all` to wipe the state dir before tearing down. A restarted agent re-reports on `SessionStart`.

## Hook delivery splits by agent: Claude per-worktree, Codex global

The same intents — report-state, the SessionStart rename plant, the Stop backstop
— reach each agent through a **per-agent adapter** behind a registry (`AgentHooks`,
`agent_hooks.rb`): `ClaudeHook` (`claude_hook.rb`) for Claude and `CodexHook`
(`codex_hook.rb`) for Codex. Both agents read the same hook-config shape, so what they
share — the command strings (the reporter per event, the nudge, the unified Stop), the
materialized reporter script — lives once in the shared engine `HookFile`
(`hook_file.rb`, `command_entries`). The merge-safe enable/disable JSON machinery there is
Claude-only. What differs is **where each adapter delivers** — and the two agents land on
opposite sides of that:

- **Claude is per-worktree.** `ClaudeHook` merges into
  `<worktree>/.claude/settings.local.json` (it declares its `SETTINGS_REL` and `EVENTS`),
  on top of your own settings, and adds the file to the worktree's local git excludes
  (`info/exclude`) so it never dirties `git status`. Your global `~/.claude` is never
  touched. It's the only entry in `AgentHooks::ADAPTERS`, which is what `enable`/`disable`,
  `enable-hooks` and the dispatch worker (`Creator.work`) fan out over.

- **Codex is global.** Codex ([verified range](../CLAUDE.md#upstream-contracts-last-verified)) deliberately does **not**
  load a *linked* git worktree's own `<worktree>/.codex/hooks.json`: it redirects
  a linked worktree's project hooks to the main checkout's `.codex/` folder, and only when
  the worktree has a `.codex/` folder and is trusted (`config/src/loader/mod.rs` in Codex).
  Switchboard is nothing but linked worktrees, so a per-worktree file would never fire.
  A **config-level** hook
  isn't project-discovered, so it fires everywhere, including linked worktrees. So
  `CodexHook` delivers **one** marker-delimited `[hooks]` block in your global
  `~/.codex/config.toml` (`CODEX_HOME`-aware). It's written through the shared
  `MarkerBlock` (`marker_block.rb`), the same surgery that manages the tmux.conf line:
  atomic temp+rename, symlink-aware, a `.bak` on the first write, and the same
  `# >>> … >>>` markers. The block uses TOML **basic** strings (double quotes, with `\`
  and `"` escaped), since literal single-quoted strings would break on a path with an
  apostrophe.

  It covers every worktree at once, so there's nothing per-worktree to wire.
  `AgentState` only renders tracked worktrees, so the block firing for non-switchboard
  codex sessions is inert. Those sessions do leave stray state files that the
  "directory still exists" GC alone would keep forever, so an age-based GC
  (`AgentState::STALE_GC`) reaps them after a day. A tracked worktree's own `done` or
  `waiting` never ages out, and neither does one under the config's worktree root, so a
  project whose tree fails to build for one scan keeps its reports. (A `thinking` left by
  a killed agent still goes after a day, and the sidebar draws the freshest report, so a
  kept one from a subfolder the agent left can't outrank a newer one.) They're kept
  because an unanswered prompt can be older than a day, and `switchboard delete` reads an
  idle agent's last `done` however old. A report goes with its folder, or when delete
  clears it.

Because the codex block lives in your personal global config, switchboard writes
it **only with your consent** (`Installer`'s `step_codex_hooks`). `switchboard install`
prompts (default no on a non-tty, so a scripted install never silently touches it), or
`install --codex-hooks` / `--no-codex-hooks` decides up front. `--no-codex-hooks` leaves
even an already-installed block untouched, while a plain `install` re-ensures one when
it runs as the installed `switchboard` ([only the installed binary rewrites it](#only-the-installed-binary-rewrites-it)).
`uninstall` removes the block; the per-worktree `disable-hooks` deliberately leaves it
(it's global). `AgentHooks.enabled?` and `enabled_adapters` fold in
`CodexHook.installed?`, so the global block counts as "on" for every worktree, and
`doctor` reports Claude per worktree, the global codex block, and the trust note.

Two more things follow from codex being global:

- **Trust.** Codex won't run any hook until it's been approved — run `/hooks` in
  codex once and trust the switchboard hooks (or start codex with
  `--dangerously-bypass-hook-trust`). Codex records each approval, keyed by the
  command's *hash*, as a `[hooks.state."…"]` table right after switchboard's
  `[hooks]`, which puts it inside the block. Re-running `install` carries those
  tables over, so approval survives as long as the commands stay byte-stable
  (they do: deterministic paths, fixed event order). A hook whose command did
  change (say, a different install's path) keeps its old approval, which codex
  re-asks for in `/hooks`; the count below checks that an approval exists, not that
  it still matches. A present block isn't proof
  the dot moves, so `switchboard doctor` counts the approvals (`N/M trusted`) and
  warns when any hook is still unapproved. It first checks that the block on disk is
  what `install` would write: an outdated block (an older release, or one written by
  another checkout) or one `install` can't safely rewrite gets "re-run `switchboard
  install`" instead, since approving it in `/hooks` would approve the wrong commands.
- **Codex keeps its own settings in the block too.** Codex appends each new
  table it writes (`[desktop]`, `[plugins."…"]`, …) after the file's last table
  and before its trailing comments. Switchboard's block sits at the end of the
  file and ends in a comment, so those tables land inside its markers. `install`
  moves them, unchanged and in order, to just above the block, and `uninstall`
  keeps them the same way (moved to just above where the block was). With no parser available, switchboard refuses (and leaves
  the file untouched) whenever moving lines could change what a setting means: a
  multi-line string, a `[[…]]` table, or keys at the very start of the block
  (before its first table) or right after its end marker. If Codex writes the file mid-install, install stops and asks you to
  re-run it rather than overwrite that change.

Both are covered in full in [inside the global codex block](#inside-the-global-codex-block).

### Nesting

A global hook fires for *every* codex, including a nested `codex exec` launched by a
`/codex` running under Claude Code. So a `GUARD` prefixes every command:

```sh
[ -n "$CLAUDECODE" ] || [ -n "$CLAUDE_CODE_SESSION_ID" ] && exit 0
```

In sh, `||` and `&&` have equal precedence and group left to right, so this exits when
either marker is set. It suppresses the reporter when a Claude Code parent is detected,
so a subagent's codex doesn't report presence up to switchboard. A top-level codex that
switchboard launches into a plain tmux shell carries neither marker, so it fires.

Since Codex 0.149, a hook sees the environment as it was when the session
started, not the live one. Codex strips a few credential variables from that snapshot,
but not the two Claude markers, so the guard still works (verified live: both are set in
Claude 2.1.301's hook env). `codex_hook_test`'s runtime guard test pins the sh precedence
offline.

This hook contract is re-checked live when Claude Code or codex-cli changes (the [security monitor](howto-security-monitor.md) watches for that):
the payload fields, delivery in linked worktrees, the nesting-guard environment, and
a silent `PermissionRequest` hook leaving the prompt to you. The versions it last
passed on are tracked in one place,
[CLAUDE.md's upstream contracts](../CLAUDE.md#upstream-contracts-last-verified). The
opt-in `test/smoke/codex_hook_smoke_test.rb` (`SWITCHBOARD_CODEX_SMOKE=1`) checks it
against real Codex: the global block fires in a *linked* worktree (the crux of the
whole design), `PreToolUse` comes before `PostToolUse`, and the nesting guard points
the right way.

### Waiting, and what each agent can report

Both agents report `waiting` on `PermissionRequest`, the moment the prompt opens; the
reporter prints nothing, and a silent hook leaves the answer to you. Claude also keeps
`Notification` (`notify` mode) for elicitation, `agent_needs_input` and idle.

`PermissionRequest` has one side effect in Claude: [its docs](https://code.claude.com/docs/en/permission-modes#why-the-critical-path-removal-prompt-stays-on)
list any such hook as switching off `CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS`, so in a
hooked worktree dangerous `rm` commands keep their usual checks. That fails safe, and refreshing a
worktree's hooks puts the entry back if you remove it.

Codex has no `Notification` event, so `PermissionRequest` is its only `waiting` signal.
The magenta dot shows whenever Codex blocks on you for approval, which is best-effort: a
session command that bypasses *all* approvals suppresses it.

### How long the ◆ lasts

A `◆` you haven't answered should stay a `◆`. Two things used to wear it down: the
report aged out like any other after `PRESENCE_TTL`, and a background subagent working
while the dialog was open could overwrite the hook file with `done` (its next tool call,
[below](#subagents-dont-move-the-main-dot)). Either way the row slid into a plain bold
`●` that no longer said "this is waiting on you".

**For Claude, the session file is the evidence.** While a permission dialog is open,
Claude's own `~/.claude/sessions/<pid>.json` reads `status: "waiting"`, and nothing a
subagent does changes that. So `Presence.merge_waiting` draws `◆` for any worktree whose
session reads `waiting`, whatever the hook file says. It hands the edge tracker
`waiting` too, so the subagent's `done` rings nothing and bolds nothing, and the real
finish after you approve still rings once. Like every read of that file, it fails closed:
a session file it can't read changes nothing.

**Rejecting with Esc fires no hook,** so the hook file keeps saying `waiting` while
Claude sits idle. When the session file confirmed the dialog and every session now reads
a settled `idle`, the `◆` rests as `●`, silently, about two seconds after the Esc. Only a
dialog the session file reported clears this way, so it can never hide a `◆` it didn't
see. The confirmation lasts while the hook keeps saying `waiting`, even when the report
is rewritten (the six-second Notification, or a `PermissionRequest` that lands just
after a scan read `waiting`): an open dialog reads `waiting`, never `idle`, so a settled
`idle` means it closed.

**Answering clears it, even when no scan saw the dialog.** Nothing fires when you
approve, but about 100ms later the session file goes from `waiting` to `busy`, and stays
`busy` while the approved tool runs. The sidebar scans every three seconds, so a quick
approval can fall between two scans and the session is never seen at `waiting`. So the
rule doesn't need to see it: a `busy` or `shell` written after the hook report means the
dialog was answered, and the row turns to the spinner without a chime. A `busy` from
before the report is just the turn that asked, so it can't hide a `◆`. The comparison is
exact, the report file's nanosecond mtime against the session's millisecond
`statusUpdatedAt`; a filesystem that keeps only whole-second mtimes gives no evidence.
A dialog left open past the hook's 15-minute freshness still clears when you answer it,
as long as a scan saw it open: the `busy` then has to follow that very report.

The answer belongs to that one report: its file's inode and mtime, since the reporter
replaces the file on every write. Until the hook moves on, the row stays answered. A
failed session read keeps the spinner rather than ringing the dialog again, a settled
`idle` or a session that's gone (an Esc during the tool, or the agent exiting) rests it
as `●` without a chime, and a hot reload carries it into the new code. A new report is a
new request, so it draws `◆` and rings whatever came before.

The rule has a few edges, each failing toward a spinner rather than a missed `◆`:

- A background subagent's approved tool shows the spinner, not `◷`, until its own
  `PostToolUse` writes the hand-off. An Esc while background work runs reads `busy` too,
  so it spins until that work ends. And the spinner comes from the session, not a hook's
  `thinking`, so the check that rests a frozen pane's stale spinner doesn't apply: an
  approved tool you interrupt keeps spinning until its session settles.
- Only permission prompts and AskUserQuestion were checked to read `waiting` while open.
  A `waiting` from an MCP elicitation or a background agent needing input could be closed
  by an unrelated `busy` while it's still open. Switching to the pane shows the real
  prompt.
- An approval right at six seconds, as the `permission_prompt` Notification rewrites
  the report, reads as a new request: the `◆` lasts for the tool's run and rings again.
- Off screen, the session read skips the process check, so a hidden sidebar draws the
  answer to a dialog it never saw open without recording it, and the next visible scan
  records it.
- `shell` is treated like `busy`; only `busy` was seen after an approval.

Codex, a Claude with no session file, and a setup whose own hook auto-approves never
get this evidence, so their `◆` still lasts until the approved tool ends. Two hooked
agents in one worktree remain unsupported: they share one hook file. So do worktrees nested
inside another tracked one.

**For Codex and hook-only Claude** there is no session file to ask, so `AgentState`
keeps a `waiting` report past its TTL for as long as the agent's process is still
running in that worktree. When the agent is gone, so is the `◆`. Off screen, where the
sidebar skips the process scan, a stale `◆` carries on only if the previous scan held it.
A dead agent's report can stand there until the next visible scan checks it, not
forever. A sidebar that starts off screen has no previous scan, so it shows such a `◆`
only once you look at it. Where a Claude session file disagrees with a stale report, it
wins only when it reads a status switchboard recognizes; anything else is no evidence.

The warm fingerprint counts `waiting` sessions and marks when an `idle` has settled, so a
hidden sidebar re-renders when a dialog opens or closes and again once an Esc'd dialog's
idle settles. Switching to it doesn't flash a stale `◆`.

### Subagents don't move the main dot

A subagent's tool calls fire the parent worktree's Claude hooks too, with an `agent_id`
in the payload. So do Claude's internal agents (probed live, 2.1.310). Counted, they'd turn
the main dot into a spinner claiming the *main* agent was working, and it would stick after
the subagent ended.

So the reporter (`sb-agent-hook v6`) drops a `thinking` whose payload carries an
`agent_id`. That means `thinking` reads stdin, guarded by `[ ! -t 0 ]` so a manual run
can't block. The key is value-extracted the same way as `notification_type`, so an
`"agent_id"` that appears inside a string value is escaped and never matches. Two
exceptions:

- **A subagent's `PermissionRequest` still reports `waiting`,** since it wants you.
- **Its next `PostToolUse` or `PostToolUseFailure` writes `done` when the file reads
  `waiting`,** so an approved subagent prompt can't leave the dot stuck magenta. That
  `done` is a hand-off, so it shows as ◷ (below). When it's the main agent's dialog
  that's open, the session file keeps the `◆` ([above](#how-long-the--lasts)).

`report_stop_state` passes `in: File::NULL` for the same reason the reporter checks
stdin.

### The reporter script

The reporter script itself is shared by both adapters (the state-file format is
agent-neutral) and lives in the XDG **data** dir
(`~/.local/share/switchboard/sb-agent-hook`) — an install-independent path that
survives a `git pull` or `brew upgrade`, unlike the checkout. Any switchboard writes
it when it's missing, and the installed one replaces it when it's stale (versioned in
the script header), so an upgrade self-heals. Why other copies leave a stale one alone
is [below](#only-the-installed-binary-rewrites-it).

Every worktree switchboard creates gets the Claude hook: the dispatch worker runs
`Creator.work` → `enable_hooks` → `AgentHooks.enable`, with no setting in the way. The hooks
are simply part of switchboard (the dots and every instruction ride them), the instruction
settings only decide at runtime what gets planted, and `agent_state_hooks` is retired. If
those settings also decided whether hooks were installed, a new default-on instruction
would be a quiet way to re-enable hooks for someone who had turned the rest off. A worktree
opts out with `switchboard disable-hooks`;
a whole project can run it from its setup script, which goes after the hooks are written
and before the agent starts. Existing worktrees made elsewhere get the hook via
`switchboard enable-hooks`.

Because every new worktree is written, the write refuses one shape a repository controls:
a `.claude/settings.local.json` (or a `.claude` directory) that the repo itself committed as
a symlink. Following it would carry switchboard's hooks out of the worktree, wherever the
repo points it, your global Claude settings included. Git is asked in any letter case,
since macOS opens a committed `.Claude` as `.claude`. Install leaves a committed link
untouched with a warning that names where it leads, so anyone hooked through one before
this check can clean that file. `disable-hooks` exits 1 while switchboard's hooks are still
at the link's target, instead of deleting the link and reporting success. A link you made yourself,
say into a dotfiles repo, is untracked (switchboard adds the file to `.git/info/exclude`),
so it's still written through. Codex
needs no per-worktree step — its global block already covers them.

## Inside the global codex block

### Only the installed binary rewrites it

The block's commands call back into whichever binary wrote them, and the reporter they
exec is one file every hooked worktree shares. So a dogfood checkout that rewrote them
would point everyone's hooks at code that disappears with the checkout. Each command
asks once who owns `switchboard` on PATH: this binary, nothing, or another one
(`Installer.ownership`; `install` asks before it links itself onto PATH). Only the owner
replaces the block or the reporter. Anything else may add what's missing, a reporter or
a first block the user consented to (unless another install owns the command, where it
points at that install instead), and otherwise leaves both alone and says so. The writers
default to add-only, so the permission is granted at the call site, and
`test/shared_wiring_guard_test.rb` pins every grant. Two things to know:

- A binary from before this rule still rewrites both until it's upgraded; doctor's
  "reporter is from another release" row names the repair.
- `n` asks from the sidebar's tmux server, so a server started without Homebrew on its
  PATH only adds, and the reporter waits for the next `upgrade`.

### Trust survives a re-install

Codex records each approval in `config.toml` itself, as
`[hooks.state."<file>:<event>:…"]` tables holding the command's `trusted_hash`, appended
right after our `[hooks]` table, which puts them inside our markers. `install_global`
carries those tables into the rewritten block. So trust survives a re-install (which runs
after every upgrade) as long as the commands stay byte-stable: deterministic paths and a
fixed event order. That's why `command_entries` is centralized.

A command that *did* change (another checkout's bin path) keeps its old approval. Codex
re-asks for it in `/hooks`; it's valid again once the command changes back, and an
`enabled = false` stays put. So doctor's count credits that an approval *exists*, not that
its hash matches.

`remove_global` drops *our* approvals along with the block. Approvals for other hook files
stay (see [uninstall](#uninstall-keeps-what-isnt-ours)).

### What doctor counts

A present block isn't proof the dot moves. `doctor` counts approvals
(`CodexHook.trust_status` → `N/M trusted`), matching keys to our file by realpath and not
counting `enabled = false`, and warns below M. The exception is when *every*
codex-launching `session_command` (global and per-project) passes
`--dangerously-bypass-hook-trust`, where 0/M is expected. One bypassing project can't hide
the warning for the others.

The count only means something for a block `install` would leave as it is. So `doctor`
first checks `CodexHook.block_state`, which is read-only and runs install's own
`planned_install`, so the two can't disagree:

- **`:stale`** (an older release, or another checkout's bin path) and **`:unsafe`**
  (install would refuse) get "re-run `switchboard install`" instead. Approving such a
  block in `/hooks` would bless the wrong commands, since the counts are by position, not
  by command.
- **`:collision`,** your own `[hooks]` outside the block, gets "merge yours into one
  place." An `:unsafe` block outranks it, matching install's own check order.

The real-Codex smoke can't see any of this, since it passes
`--dangerously-bypass-hook-trust`. So its second case runs *without* the bypass and
asserts that an untrusted block writes no state.

### Codex's own tables, moved out of the way

Codex edits `config.toml` with toml_edit, which renders every *new* top-level table after
the document's last table but *before* its trailing comments. Our block sits at the end of
the file with a comment for an end marker, so `[desktop]`, `[marketplaces.*]` and
`[plugins."…"]` land inside our markers. Those tables aren't ours, so they have to survive
install and uninstall.

So `install_global` and `remove_global` split the region (`movable_parts`) into three
kinds of lines:

- **ours:** the note and any `hooks` table, regenerated;
- **trust:** the approval tables, carried over;
- **foreign:** everything else, moved verbatim and in order to just *above* the block,
  which stays last where `MarkerBlock.build` appends it.

With no foreign tables, the output is byte-identical to before, so trust hashes stay valid.

### What a line-based move refuses

There's no TOML parser (zero gems), so the move is line-based, and it refuses (`:unsafe`,
file untouched) whenever moving lines could change meaning or drop data:

- a multi-line string;
- a `[[…]]` array of tables;
- key lines before the region's first table or right after the end marker. A comment
  doesn't end a table, so those keys belong to a neighboring table;
- anything in *our* `[hooks]` chunk besides one-line `<Event> = [...]` arrays, since a key
  codex or you added there would be regenerated away;
- a `[hooks.<x>]` table;
- a second marker region;
- stray marker lines, which are counted and refused outright;
- a begin marker without its end line. That's checked before the collision guard, which
  would otherwise misread our own `[hooks]` as foreign.

How the splitter reads the file:

- **Only a real header opens a table.** That's a whole TOML header line (`HEADER`) at
  bracket depth 0 (`scan_lines`, ignoring strings and comments). So a multi-line array's
  `[1, 2]` or `["hooks"]` elements never split a chunk or read as a hooks table.
- **The collision guard fails closed both ways.** An unindented `[hooks…]` line collides
  even inside an open bracket, and brackets left open at the end of the file count as a
  collision. `hooks` is matched bare, double-quoted or single-quoted (`HOOKS_KEY`).
- **A line-conservation check backs up the splitter.** It discounts one copy per generated
  line, so a pasted note line outside the block still counts as kept.
- **It always reads UTF-8.** The file is read with any leading BOM dropped (`read_config`).
  Under `LC_ALL=C`, a default read is US-ASCII and every check on it misfires, and a BOM
  defeats the `\A\s*` anchors, so a `[hooks]` on your line 1 would slip past the collision
  guard.

For a block missing its end line, the `:unsafe` advice says to put the end marker back.
It never says to delete our `# >>>` line, which would orphan our `[hooks]`.

### Uninstall keeps what isn't ours

Codex files approvals for *other* hook files (a project `.codex/hooks.json`, plugins) under
the same `[hooks.state]`. So uninstall keeps those, moved out with the foreign tables, and
drops only ours. A `[hooks.state…]` table outside the block is codex's, not a competing
hooks config (though `[[hooks.state]]` still collides).

Dropping one of our approvals keeps the comments that trail it outside the block, since
they head the next table. Comments *inside* the managed block are regenerated away.

`MarkerBlock` accepts trailing text on a marker line (older releases wrote
`# >>> … >>> (managed by …)`), and `remove_global` returns whether it changed anything, so
uninstall never reports a removal that didn't happen.

### Codex can write the file at any moment

The Codex desktop app, for one, writes `config.toml` whenever it likes. So both verbs
re-read the file before writing, and return `:conflict` rather than ever restoring a
snapshot over a newer write. Temp+rename can't tear, so a read-back mismatch means someone
else wrote. It isn't a lock,
though: a write in the last instant before our rename can't be seen.

### Failures are loud, and never "delete the block"

`Installer` reports `:unsafe` and `:conflict` as failures, and never advises deleting the
block by hand, since that would take codex's tables with it. The block's own note says so
too. A refusal fails the command with exit 1: `install` after its other steps, `uninstall`
before any, and `enable-hooks` run as the installed `switchboard` (from any other copy
it leaves the block alone and never fails on it).

`uninstall` runs the codex step *first* and stops on a refusal, so its "re-run uninstall"
advice can't point at a command it has already unlinked. A write that fails instead (a
read-only config, or one that becomes unreadable mid-run) is `:failed`: the rest of
uninstall still runs, it ends with "Done, except the codex hooks", and exits 1.

## One edge, four consumers

When a worktree's hook state newly enters a resting state (`:done`/`:waiting`),
that's a *completion edge*. Four features ride the exact same edge
(`Sidebar::Edges.completion_edges`), in one place (`Sidebar::Edges#on_scan`,
`sidebar/edges.rb`, the collaborator that holds the whole fanout;
the diff refresh rides the edge list `on_scan` returns to `refresh_agents`):

1. **Bold-until-viewed** (`attention.rb`) marks the workspace name bold — on
   every scan, since which process noticed doesn't matter (see below).
2. **PR refresh** re-fetches the badge — an agent finishing a turn is the best
   moment to catch a push.
3. **Completion sound + sparkle** (`sound.rb`, and `Edges` for the sparkle) play
   next, fully rescued so a sound fault can never starve the refresh below, and
   gated so only the sidebar you're watching rings (a catch-up scan re-baselines
   silently).
4. **Diff-count refresh** repaints the row's `+adds −dels` — a finished turn
   likely just committed. It runs last, after `on_scan` returns.

The state cursor (`@prev_hook_states`, owned by `Edges`) advances in an `ensure`, so a fault in any
consumer can't corrupt the next edge diff. The PR fan-out is the one unrescued consumer; a
raise from it reaches the broad `refresh_agents` rescue, which blanks the dots for that
scan. The mark and the sound are fully rescued, so their faults never get that far.

The completion-edge consumers ride the *hook* signal only, not the coarse activity fallback — because
the capture-hash flips `:thinking ⇄ :done` every few seconds and would fire on
noise. So observation-only agents show a dot but make no sound and trigger no
badge refresh on completion.

### Completion sounds

`Sound` (`sound.rb`) plays a short sound on each completion edge. In `on_scan`, the mark and the
PR refresh run *first*, then `play_sounds_for`, fully rescued.

**Which completions ring:**

- **One per worktree per scan.** Sounds are deduped per `[worktree, state]`, so every
  distinct worktree's completion is heard, but one worktree can't double-fire in a scan.
- **Every open permission prompt.** A Claude permission prompt enters
  `waiting` the instant it opens (`PermissionRequest`, not the ~6-second
  `permission_prompt` Notification). So `waiting` rings once per prompt still open at the
  next scan, including in the workspace you're viewing, like every other sound. That's
  deliberate: an open prompt is exactly what the chime is for, and muting the viewed
  workspace would be a separate sound rule.
- **Only from the sidebar you're watching.** A catch-up scan re-baselines silently. How
  that works, and why a sidebar has to check that it still owns its pane, is in
  [the sidebar's lifecycle](explanation-sidebar-lifecycle.md#catch-up-scans-must-not-re-ring).

**The sounds themselves.** The four defaults are *synthesized* (16-bit PCM WAV via
`Array#pack`) and written into the XDG data dir on first use, atomically, so racing sidebar
processes never read a half-written file. It's the same self-healing trick as
`HookFile.ensure_script`, with no binary assets shipped. Bump `Sound::ASSET_VERSION` to
regenerate the cached WAVs.

`Config#sound_for` resolves each state (a global default plus per-project overrides, like
`session_command_for`) to one of:

- a built-in name (`train`, `chime`, `alert`, `failed`, or the variants `train_1..3` / `chime_1..3`);
- a file path;
- a bare macOS system-sound name.

The only ways to mute are `enabled: false` and a bare `sounds: false`.

### Bold until viewed

`Attention` (`attention.rb`) bolds a workspace's name from the moment its hooked agent
finishes a turn (`:done`) or asks for input (`:waiting`) until you actually look at it,
so a completion you weren't watching can't slip past unnoticed. It rides the same
`completion_edges` as the sound and the PR refresh, with two deliberate differences from
the sound.

**It lives on disk.** A completion **sound** is a one-time event — play it once, from
wherever you're watching, done. It lives only in memory. The **bold** is persistent state:
a workspace stays bold until you look at it. Because every window's sidebar is its own
process (see [sidebar lifecycle](explanation-sidebar-lifecycle.md)), that state *must* be
shared on disk, one marker file per worktree in a `switchboard/attention` sibling of the
agent-state dir, or only the one sidebar that saw the completion would render it bold.

**It isn't gated by `announce_sounds`.** Which process writes the marker doesn't matter
(an idempotent create or delete, GC'd like the hook files). So catch-up scans (`announce_sounds: false`) re-baseline
the sound state silently but *still* write the bold marker: the sound was already heard
once, while the bold is about whether *you've looked*, which doesn't depend on which
process noticed.

**Looking clears it.** The workspace you're currently in is never marked (`viewing?`
skips it on the edge), and `locate` clears the marker the instant you switch in. Viewing
is enough; no input is needed. To keep that clearing correct, `reload` runs `locate`
*before* `refresh_agents`.

**The storage is shared.** The atomic write, the crc32 filename key, the XDG `state_dir`
and the scan-with-GC aren't Attention's own: they're the shared `KeyedMarkerStore`
(`keyed_marker_store.rb`), which `Attention`, `Collapse` and the other marker
stores delegate to. Each caller supplies only its own piece as a
`scan(dir) { |content| keep? }` block, where a falsy return GCs that marker:

- Attention: a canonicalized-realpath value and a `Dir.exist?` GC check;
- Collapse: a project name and a "still configured" check.

`dir` is total, so a failure resolving a state path degrades instead of crashing.
`FullHeader` and `Width` deliberately stay off this base: a single flag and a single
integer would only share "an XDG dir."

## The self-naming nudge

A new workspace starts with a placeholder name (see
[deferred naming](explanation-background-dispatch.md#deferred-naming)), so the agent is
asked to name it once it understands the work. `HookFile.enable` wires that nudge into the
same agent-state hooks. The commands re-invoke the binary, so they carry `NUDGE_MARK` and
`HookFile.ours?` recognizes them for an idempotent merge and a clean disable. The baked bin
path is guarded with `command -v`, so a stale path after a repo move degrades cleanly
instead of erroring with "command not found."

### The soft plant, on `SessionStart`

A `SessionStart` command (`rename-nudge`) rides *beside* the sh state reporter
(`… && … rename-nudge || true`). When `auto_rename` is on (`Config#auto_rename?` /
`auto_rename_for`, global plus per-project; on by default, since placeholders are the
only way to create), `HookCommands.rename_nudge` injects a `SessionStart` `additionalContext`
instruction telling the agent to `switchboard rename` the workspace once it understands the
work. That changes the workspace's name and its branch, never its folder.

`RenameNudge.decide` is the pure gate. It fires when the setting is on, the name is still a
placeholder, and `source` is one of `startup`, `resume`, `fork`, `clear` or `compact`.
`clear` is included because `/clear` wipes the earlier instruction from context, just like
compaction.

### The backstop, on `Stop`

A `SessionStart` plant fires *before* the agent knows anything, and then never again. On
its own it leaves no reminder at the moment of most understanding (the work is done and
you're about to walk away), so a session could finish its work and leave its workspace on
the placeholder name. The `Stop` hook catches that moment.

**One command owns `Stop`.** Stop hooks run in parallel with no ordering, so a plain sh
`done` reporter racing the nudge's block could record a blocked, still-working agent as
`done`, and ring a false completion (chime and bold). So `Stop` is kept *off* the `EVENTS`
reporter list on purpose, and a single command handles both:

```sh
if command -v switchboard; then switchboard rename-nudge --stop; else <sh-reporter> done; fi
```

`HookCommands.rename_nudge_stop` reports the state *itself*: `thinking` when it blocks (accurate,
since the agent is about to keep going) and `done` otherwise (the normal completion). It
goes through the same sh reporter (`report_stop_state` → `HookFile.script_path`), and the
child inherits the hook's cwd, so its cksum key matches the file the other events write.

- **State is reported for every hooked worktree,** even ones that aren't placeholders or
  have `auto_rename` off, since the dot depends on it. Only the block is gated.
- **The `else` branch keeps `done` flowing if the binary is stale.** The script path
  doesn't need PATH.
- **It's `if/then/else`, not `&& ||`,** so a non-zero exit from the Ruby side can't *also*
  fire the fallback and write twice.

**It nudges once, never nags.** The block payload is `RenameNudge.stop_json`
(`decision: block` and an imperative reason). `RenameNudge.decide_stop` gates it on an
explicit `stop_hook_active == false`, which is Claude's own loop guard. So it blocks once
per stop chain: the agent renames (and it never fires again), or, if it genuinely can't
yet, the second stop passes through. The `== false` fails closed: a missing or garbled flag
does *not* block, because a block on an absent flag would never see a `true` to release
it, and could trap the agent unable to stop.

### Both clear themselves

Both stop the moment the workspace is renamed, because "still unnamed" is derived, not
stored: the signal is `Placeholder.generated?` on the workspace's display name (it is a generated
adjective-noun-hex, or a legacy adjective-noun from before 0.71.0), with no marker file.

The subcommand finds the worktree from the hook's stdin `cwd` (via `Model.workspace_at`), and
**always exits 0, printing only the JSON or nothing**. A stray byte on stdout poisons
Claude even at exit 0, so the whole body is rescued to silence.

## The agent-dispatch instruction

An agent can start another workspace with `switchboard new` (see
[dispatching from the command line](explanation-background-dispatch.md#dispatching-from-the-command-line)),
but only if it knows the command exists. So a session also gets a short instruction
about it, gated on `agent_dispatch` (global plus per-project, on by default).

**It rides the self-naming command, not a hook of its own.** The `rename-nudge`
`SessionStart` command is already wired in every hooked worktree and calls the stable
binary. So `HookCommands.rename_nudge` builds the rename text (if that applies) and the dispatch
text (`DispatchNudge`, if that applies) and prints them as one `additionalContext`
payload, rename first. Upgrading reaches every existing workspace with no rewiring. Each
piece is built under its own rescue, so a fault in one never drops the other, and the
whole arm still prints only JSON or nothing. `DispatchNudge.decide` uses the same
sources as the rename nudge, so the instruction comes back after `/clear` and
compaction. `agent_dispatch` only decides whether the instruction is planted, never whether
hooks are installed: every worktree switchboard creates is hooked, and one that should stay
hook-free opts out with `switchboard disable-hooks`.

**It is about workspaces for you, not subagents.** The text says to use `switchboard
new` only when the user explicitly asks for another workspace, and to keep using the
agent's own subagent tools for delegating parts of its own task. switchboard wires no
subagent hook events for Claude or Codex, and nothing here intercepts a subagent launch.
A test pins both: the wording, and that no `Subagent*` event is ever wired.

**A brief another agent wrote is labeled as one.** A workspace that `switchboard new`
started also gets the instruction, and its first message is a brief another agent wrote,
which would otherwise read as the user asking. So `new` marks its `Creation` record
`brief_from: "cli"`, the launcher exports `SWITCHBOARD_BRIEF_FROM=cli` for that agent
only, and the instruction then adds one sentence: the first message came from another
agent, so don't start new workspaces because of it. That keeps one agent's brief from
chaining further dispatches. A task you type after `n` is your own, so it gets no such
sentence, and neither does a bare `new` with no task.

The variable lives exactly as long as the agent process the launcher started, because
the launcher sets it in its own environment and only that child inherits it; the pane's
shell never has it. So within that process the sentence comes back after a `/resume`, a
fork or compaction, which all keep the conversation that opened on the brief, and it's
dropped after `/clear`, since a cleared session's next first message is the user's own.
Once that agent exits, the label is gone: a `claude --resume` you start later from the
pane's shell runs without the variable, so the resumed conversation gets the plain
instruction.

**The text can't drift from the command.** It quotes `switchboard new` examples, and a
test runs each one through `DispatchArgs.parse`, the parser the command itself uses.

## Background monitors: the `∞`

A workspace where an agent runs a background monitor, a recurring loop or a scheduled tick
(a `/loop`, a self-paced wakeup, the Monitor tool, a background bash) would otherwise look
exactly like a finished, idle one: a resting `●`.

The dot can't tell them apart because *hooks can't*. A background loop fires the same
`SessionStart` and `Stop` events as an interactive turn, and there's no `source: routine` or
`is_autonomous` signal. Cloud routines never touch the local reporter at all.

### Declared, not detected

So monitoring is *declared*. `switchboard monitoring on|off` (run by the agent or by you;
`Monitoring`, `monitoring.rb`) writes a per-worktree marker on the shared
`KeyedMarkerStore`, keyed by realpath with a `Dir.exist?` GC like `Attention`. The sidebar
draws a **steady green `∞`** for that workspace at rest.

The `∞` is a render overlay, not a fourth `@agents` value. A single `render_state` resolver,
used by *both* paint paths so the precedence can't drift, ranks
`thinking`/`waiting` > monitoring > `done`/idle. You still see live work and input requests;
only the *resting* dot becomes `∞`, so idle between ticks reads as *watching*, not
*finished*. It's steady on purpose: an animated `∞` would keep `pulsing?` true for every
monitored pane and defeat the off-screen dormancy budget.

### "The dot is up" must mean "monitoring is happening right now"

The trap: a marker only proves an agent *declared* monitoring, and a liveness check can only
prove an agent is *alive*. Neither proves it's *still* monitoring.

So liveness is the marker's mtime plus re-affirmation every cycle, not a hook heartbeat.
`monitoring on` rewrites the marker (a fresh mtime), the agent re-runs it each cycle, and
`Monitoring.monitored` shows a worktree only while its marker's age is within the window the
agent declared (`monitoring on <seconds>`, or `Monitoring::TTL`, about 10 minutes, by default),
GC'ing the stale file. Re-affirmation is the precise "still monitoring"
signal a generic heartbeat can't give: an agent that stopped, crashed, or was resumed into
other work stops re-affirming, so its dot ages out on its own. A heartbeat would keep it
falsely lit from unrelated activity. Three thought-experiment tests pin this: resume, the
user stops, and the agent stops.

### Routine ticks are quiet

A background loop must not chime and bold on every tick. So the routine `:done` per tick is
suppressed from both the completion sound and the bold (`suppress_completion?`, one check
`on_scan` applies before handing the list to `play_sounds_for` and `mark_attention_for`). `:waiting` still surfaces,
since it wants input, and the PR and diff refreshes still ride every edge.

`@monitoring` is hydrated in `refresh_agents`, before `Edges#on_scan`, so the suppression
is live on the scan that fires the edge. The monitoring dir is part of `warm_fingerprint`,
so a toggle warms off-screen panes.

### The declared alert — `monitoring notify`

Some cycles matter: the monitor wakes, finds the thing it's watching for, and prints a
result. Switchboard can't tell that tick from a "nothing new" one, since both are
byte-identical `Stop` (`:done`) events, the same wall the `∞` is built on. So the
significant tick is **declared, not detected**: the agent runs
`switchboard monitoring notify` (taught by the nudge, to run *after* a cycle's output
exists), which fires the normal bold, sound and sparkle with a **distinct `alert` sound**,
even though routine ticks stay silent.

It's an **independent alert channel**, not a hook edge, so it can fire mid-`:thinking`, with
no `Stop`:

- **The ring is read from an mtime.** `Notify` (`notify.rb`) is a `KeyedMarkerStore` like
  `Attention` (its content is the realpath), read by file **mtime**. `monitoring notify`
  re-touches the marker, and each sidebar's `Edges#@prev_notify` cursor rings once per mtime
  advance. That's the same "compare against your own cursor" trick the completion sound
  uses, so only the on-screen pane rings and catch-up scans re-baseline silently, with no
  delete race and no TTL.
- **The bold is written by the CLI.** It goes straight into `Attention`, not through the
  edge, so it persists even when no sidebar is on screen; you see it the moment you return.
  So the edge's `mark_attention_for` only ever sees the un-suppressed completions, and the
  forced alert drives only the announce-gated sound and sparkle.
- **`:alert` stays local.** It's the sound state and the `alert` built-in, distinct from
  `done` and `waiting`. It's not `:notify`, which the Notification hook owns. It lives in a
  throwaway `states` map and is never merged into `now`, `@prev_hook_states`, the returned
  `edges` (so the diff refresh still rides real `:done`s) or `render_state`.
- **It needs no fingerprint entry.** `Notify.pending`'s only shared render effect is the
  Attention bold, which the fingerprint already covers.

The verb is gated to a monitored workspace, since it's precisely the exception to
monitoring's suppression. `Notify.clear_all` runs on `quit` beside `Monitoring.clear_all`.
Cloud routines that never touch the local reporter can't declare a notify; that's a stated
limit, like the `∞` itself.

### How a stale `∞` clears

From fastest to slowest:

1. **Explicit `off`, and `quit`.** Both are instant. `quit` calls `Monitoring.clear_all`
   beside `AgentState.clear_all`, since a teardown kills every agent.
2. **Session boundaries.** Two hook commands (`MonitoringNudge` and `HookCommands.monitoring_nudge`,
   wired into both Claude's hooks and the Codex block by `HookFile.command_entries` as matcher-less `SessionStart` and
   `SessionEnd` commands, marked `MONITOR_MARK` so `ours?` can dedupe and strip them):
   - **clear on `SessionStart`** makes monitoring a per-session declaration. A resumed agent,
     whose old loop is dead, has to declare again.
   - **auto-off on `SessionEnd`:** the agent is gone, so it can't still be monitoring.
3. **A deleted worktree,** reaped by the `Dir` GC.
4. **The mtime TTL,** the floor for a crash with no clean exit.

**The clear and the nudge use different session sources.** The clear fires on `startup`,
`resume` and `fork` only. A fork is a new process (Claude 2.1.214+ and Codex 0.155+ report it
as `fork`; they used to say resume or startup). It never fires on `compact`, where the same
process continues and a live monitor's marker must survive, or on `clear`, whose `SessionEnd`
already dropped the marker; there, the re-planted nudge is what gets a still-running monitor
declared again. The nudge re-plants on `startup`, `resume`, `fork`, `clear` and `compact`,
matching `RenameNudge`, because compaction and `/clear` both push the original instruction
out of context, and `SessionStart` fires again on them precisely so a hook can re-inject it.
So an agent that starts a monitor *after* either still knows to run `monitoring on`
(`MonitoringNudge.clears_on?` vs. `nudges_on?`).

**An in-place `/restart` keeps it.** Claude's `/restart` re-execs the same process (the pid
and its start time don't change) and fires `SessionStart` with source `startup` or `resume`
(both seen live), the same sources a new or resumed session reports. The monitor's loop survives a restart (its recurring
job comes back with the conversation), so clearing its `∞` there would be wrong. So
`monitoring on` also records which Claude process declared it, by pid and start time, in a
store of its own (`monitoring-owner`, beside the markers rather than inside them, so older
readers of the marker files see nothing new). On a `SessionStart` from that very process the
clear is skipped, as long as it is still the same conversation: a restart keeps the
conversation's id, while an in-process `/resume` into another conversation leaves the old loop
behind and clears. A real resume or a fork is a new process and still clears, and so does any
case where either side is unknown, such as a marker declared from outside Claude.

**Renames leave the marker alone.** It is keyed by the workspace folder's realpath, and a
rename never moves the folder, so the marker (like `Attention`'s bold) simply stays put.

The session-boundary behavior (nudge and clears) is gated on the `background_presence`
setting (global plus per-project, on by default, like `auto_rename`). The setting only
decides at runtime whether the nudge and clears act; it doesn't decide whether the hooks are
installed, since every worktree switchboard creates gets them. Cloud routines remain invisible, since they never reach the local reporter; that's a hard
limit, stated rather than worked around.

## Waiting on background work: the `◷`

When Claude hands work to a background agent, a background shell or the Monitor tool and
ends its turn, the `Stop` hook writes `done`, which shows a green `●` and plays a chime,
for work that's still running.

No hook event means "turn over, background task outstanding." (The `Stop` payload does
carry a `background_tasks` key, seen on 2.1.310, but its values haven't been probed.) But
Claude's own per-session file, `~/.claude/sessions/<pid>.json` (the one the `⇅` reads),
does say it. After such a turn its `status` *stays* `busy` (a background agent; Claude
never rewrites it at the Stop, so `statusUpdatedAt` is the turn's start) or reads `shell`
(a background shell or Monitor) instead of going `idle`. This was probed live on 2.1.310.
The sessions-file `status` contract is tracked apart from the hook contract and the `⇅`
link ([last verified](../CLAUDE.md#upstream-contracts-last-verified)), and the
[security monitor](howto-security-monitor.md) watches it.

`ClaudeSessions` (`claude_sessions.rb`) reads that one file set for both cues.
`ClaudeSessions.activity` turns one worktree's live sessions into one of:

- **`:offstage`:** any session reads `busy` or `shell`;
- **`:idle`:** every session has read `idle` for at least `SETTLE`;
- **nil, no evidence:** a missing or unknown status, `waiting`, or an `idle` that's too
  fresh.

The file is undocumented, so only those exact strings count; any other value is no
evidence, and the row shows the normal dot.

### What the row shows

`render_state` draws `:offstage` as a steady blue `◷` (`OFFSTAGE`, exactly
`SPIN_COLORED`'s `\e[1;34m`; the spinner's blue says work is happening, and a still clock
says it isn't the main agent), off the pulse cadence. It draws it only over a resting,
hooked `done`:

- **Never over `thinking` or `waiting`.**
- **Never on a row without hooks.** A session reads `busy` through every ordinary
  foreground turn too, so without the hook's `done` there's no way to tell a hand-off from
  plain work.
- **`∞` outranks it.** A declared monitor is the more specific cue, and a monitor always
  reads `shell` anyway.

The internal name is `offstage`, not "background", because `Link#bg?` already means a
session that *is* a background job. The legend says `◷ waiting on background work`.

### The settle window

Two timing facts, probed live on Claude Code 2.1.310, shape it:

- Claude writes `done` 13–29 ms *before* `idle` on an ordinary turn end.
- A finished background agent reads `idle` for about 15 ms before its follow-up turn reads
  `busy`.

A 3-second scan lands in those windows about 1% of the time. So both edges wait out
`ClaudeSessions::SETTLE` (2 seconds):

- **`◷` draws only once the hook's report is that old** (`AgentState#last_hook_ages`). Past
  `PRESENCE_TTL` the report has no age, since a background job writes no main-agent hook,
  so `Edges#last_state`'s sticky `:done` stands in.
- **A hold matures only on an `idle` that old** (below).

Nothing on disk changes when a `done` settles, so a hidden pane learns about it from a
per-file "settled" bit in the warm fingerprint's hook term (`hook_fingerprint`).
`ClaudeSessions.fingerprint` also moves when a *tracked* session crosses between offstage
and not, opens or leaves a permission dialog, or its `idle` settles
([how long the ◆ lasts](#how-long-the--lasts)), never for a Claude outside switchboard.

### Holding the chime

When the work is a background **agent** (the session reads `busy`), the chime and bold of
that hand-off are *held* instead of dropped. A `:done` edge whose path reads `busy`, still
unsettled (the edge scan usually lands inside the window), is a hand-off to a background
agent (`ClaudeSessions::HANDOFF_STATUS`; `@offstage_raw` holds only these).

A background **shell** (`shell`) shows the `◷` but rings as usual. It may be a dev server
that never ends, and holding its chime would mute the very turn you were waiting on. No
heuristic reliably tells a long-lived shell from a short job (per-process memory, respawns
and chained turns all leak). An agent, on the other hand, always reports back with a
follow-up turn, so its hold always resolves.

**The hold lives on disk.** `Edges#on_scan` writes an `OffstageHold` marker
(`offstage_hold.rb`, a `KeyedMarkerStore` keyed by realpath, holding
`realpath\tepoch\tpid`) instead of ringing or bolding, on *every* scan, warm and catch-up
included. It's on disk because the pane on screen when the work finishes may never have
seen the hand-off: it was hidden, and its baseline already read `done`. A per-process hold
would lose it. A hold that fails to be written rings at once instead, since early beats
never.

**`Edges#settle_holds` resolves each hold on every scan, one of two ways:**

- **The follow-up turn starts** (the hook leaves `done`). That's the usual end, since Claude
  runs a normal `UserPromptSubmit` → `Stop` turn when the result arrives. The hold is
  released silently and that turn's own `Stop` rings as usual. But only an announcing scan
  releases it: an off-screen pane can catch a short follow-up turn that the on-screen pane's
  3-second scans miss, and left held, it matures for the on-screen pane instead (late, if no
  pane was on screen through the follow-up).
- **The session settles idle, or its process is gone.** A settled `idle`, or the recorded
  pid gone (`kill(0)`), matures the hold. *Anything else* (a failed read, an unknown status,
  an out-of-range pid) keeps holding, because missing evidence isn't "finished."

**Exactly one pane rings it.** Only an announcing, on-screen scan claims a mature hold, by
unlinking it, and only one unlink can succeed. Only the claimer rings *and* bolds; an
off-screen pane bolding could re-bold a workspace you'd just viewed, in the moment before
the on-screen pane claimed it.

A few more rules keep it from ringing twice or never:

- **A normal ring releases the hold.** A normal `:done` that an announcing scan rings also
  releases that path's hold (`release_rung_holds`). Otherwise a hold another pane wrote
  inside the done-before-idle race would ring that end a second time.
- **Never released by a silent pane.** A pane that sees the hand-off edge late, after the work
  ended, reads it as a plain completion and would take the only ring with it.
- **Nothing is released on a failed session read** (`sessions_ok:`).
- **Monitored and first-turn paths never hold,** since they're already suppressed.

Holds are keyed by the workspace folder, which a rename never moves, and wiped on quit (both quit paths).

### The dispatch ping waits too

A dispatched task that fans out on its first turn would otherwise ping "done" at the
hand-off. So `ring_creations` defers a `turn_done` record's ring (`dispatch_waiting?`), but
only on *positive* evidence that a background agent is still at work: `busy`, or an `idle`
too fresh to trust (`@session_fresh`, the ~15 ms before the follow-up turn). Not `shell`,
for the dev-server reason above.

Missing evidence (no session, a failed read, a drifted `status`) rings, as it did before the
`◷`. Nobody saw this ping deferred, so the hold's "missing isn't finished" rule doesn't
apply, and failing closed would silence every dispatch if the undocumented file changed.
`ready` (a launch) and ✘ never wait. The ring is durable, so it fires once the work ends.

### One read, no machine-wide forks

`Presence.scan` (`presence.rb`) runs `ClaudeSessions.scan` right after the hook read (running
it before would let its `ps` and `lsof` widen the done-before-idle race), and `refresh_agents`
gets the result before `on_scan`. A failed read comes back as nil, never `{}`, which would read
as "finished". The same result goes to `Presence.links(sessions:)` in the `ensure`.

The scan pre-filters by recorded cwd (raw or realpath) against the *tracked* workspace paths
before any `kill(0)`, `ps` or `lsof`. `same?` is one `ps` per session (batching measured no
faster), and 15 Claudes cost about 125 ms per 3-second scan. Filtering by config roots
instead would drop git-discovered worktrees outside `worktree_root`.

## Remote links: the `⇅`

A workspace you can reach from your phone, a Claude session with `/remote-control` (`/rc`)
on, shows `⇅` right after its name. Several links show as `⇅2`. It comes before any `▸N`,
folded or expanded, and appears on workspace rows only.

### Observed, not declared

Unlike the `∞`, there's nothing to declare: Claude already writes the truth. Every live
Claude session has `<claude dir>/sessions/<pid>.json` (`ClaudeSessions.claude_root`; test
seam `SWITCHBOARD_CLAUDE_SESSIONS_DIR`), and `/rc` adds a
`bridgeSessionId`. It's removed on disconnect, a *new* id appears on reconnect, and the link
is `https://claude.ai/code/<id>`. No hook or env var exposes it
([last verified](../CLAUDE.md#upstream-contracts-last-verified)).

`ClaudeSessions` (`claude_sessions.rb`) reads it, one read per scan shared with the `◷`, and
`RemoteLink` (`remote_link.rb`) is the link layer on top: the bridge id, staleness,
ordering, the URL, and `health`.

**Because the file is undocumented, everything fails closed.** An unrecognized shape is no
link, never a wrong one. `scan` is total, and the sidebar hydrates `@links` *last* in
`refresh_agents`, behind its own rescue, because a raise reaching `refresh_agents`' rescue
would blank every agent dot. Files are read as UTF-8 whatever the locale, since a
smart-quoted session name would otherwise fail to parse.

### Three rules that took the most work

**Liveness is `ProcessIdentity.same?(pid, procStart)`.** Claude writes `procStart`
byte-identical to `LC_ALL=C TZ=UTC ps -o lstart=` (double-space day padding included), so
there's no parsing. A crashed session's leftover file or a recycled pid shows nothing.
Claude removes its file on a clean exit. `kill(0)` runs first, so a dead leftover never
forks a `ps`; those files can sit there forever.

**A session is placed by its *kernel* cwd, not the file's `cwd`.** The file's `cwd` and
`tmux` fields are startup stamps, so they can name a path that has since moved (a folder
an older switchboard's rename moved, for one). One batched `lsof -a -d cwd`
(`Agents.cwds_of`, shared with `Agents.process_cwds`; about 27 ms for 4 pids, and only when
a tracked worktree has a live session) reads where the process really is. The recorded
`cwd` is only the fallback. (The agent dots may share
this flaw; that hasn't been verified.)

**The warm gate fingerprints the set of links, not directory mtimes.** Claude rewrites
*every* session's file on each busy/idle flip, hooked or not, inside switchboard or not, so a
`dir_fingerprint` would wake every hidden sidebar for unrelated work. `RemoteLink.fingerprint`
keeps a per-file (mtime, size, inode) stamp cache (`@link_fp_cache`; a `/rc` toggle within
the same tick still changes the size), re-parses only changed files (no `ps`, no `lsof`), and
moves only when a link appears, ends, or crosses the stale line.

### Off-screen panes scan cheaply

An off-screen pane runs the cheap scan (`cheap: !@visible`): `kill(0)` liveness and the
recorded `cwd`, with no `ps` or `lsof`. So hidden panes warm whenever anything in the
fingerprint moves. Its rare misses (a recycled pid) last until the
pane's next visible scan, within `REFRESH`. It follows `@visible`, not `hooks_only`, because
the on-screen reload after a delete passes `hooks_only` too.

Paths are compared as bytes. Under tmux's C locale, git's paths arrive as US-ASCII and the
JSON's as UTF-8, and comparing a non-ASCII pair would raise.

### Several links, and stale ones

All of a worktree's links are kept (`{path => [Link, …]}`), newest first by `startedAt`, then
the parsed `procStart`, then pid. A bad ordering field only demotes a link.

- **Stale links are grey.** A link idle past `remote_link_stale_after` (minutes; default 120,
  global; `false` or 0 turns it off; an invalid value means 120) draws its `⇅` grey
  (`LINK_STALE_FG`, `\e[90m`); bold looked identical to normal in a real terminal. *Any*
  stale link greys the row, so an old forgotten link can't hide behind a newer busy one.
- **Live links are green** (`LINK_LIVE_FG`, `\e[32m`), because the default foreground looked
  too close to the grey.
- **Background jobs** (`kind: "bg"`, apparently always bridged) show the glyph but are never
  stale.
- **Under the cursor bar it's uncolored,** like the dots. A color code inside the
  reverse-video `\e[7m` paints the cell's *background* (foreground and background swap),
  which shows as an off-shade block in the bar.

**The name gives way, not the cues.** `fit_plain` gives up name columns, never the trailing
cues, so `⇅` and `▸N` don't vanish under the cursor bar on a long name. The cues drop only
when no name column would be left.

**The home console counts them.** It adds `N idle links` and `N linked`, and, given `cols`,
drops *whole* clauses (`linked`, then `PRs`, then `active`) before it would cut mid-word. The
idle-link warning always fits at 40 columns.

### `doctor` is the canary

Because the file is undocumented, `doctor` watches for it changing (`RemoteLink.health`):

- **No files while a Claude process runs:** the directory moved. No files with nothing open
  is normal, since Claude removes its file on exit.
- **Files, but none in the expected shape:** the format changed.
- ***Every* live Claude pid failing the start-time match:** the `procStart` format drifted.
  A single mismatch is just a recycled pid.

Only pids whose process *is* Claude count (`claude_pids`: argv[0], or the node script named
`claude`, not a substring match). It also warns when this shell's `CLAUDE_CONFIG_DIR` differs
from tmux's, since sidebars never read your rc. A *renamed* `bridgeSessionId` key can't be
detected; it reads as "nothing linked." `RemoteLink.health`'s `odd_status`, `unnamed` and
`unknown_kind` also watch the fields [session-name sync](explanation-session-name-sync.md)
depends on.

The sandbox seeds a link on `quiet-cleanup` (`Sandbox.seed_link`: a `sleep` parked in the
worktree, in a detached non-`sb/` session, so its kernel cwd is right and it dies with the
server). A real `claude /rc` inside the sandbox writes your real `~/.claude`, so it isn't
shown. Codex has no per-session equivalent (`codex remote-control` is a separate app-server
process). `test/smoke/remote_link_smoke_test.rb` proves it end to end.

### `p` draws the link as a QR code

`p` opens the link as a QR code (`@link_view`, short-lived like `@help`). `p` on a row
without a link does nothing; the missing `⇅` already says so.

**The encoder.** `QR` (`qr.rb`) has zero gems: byte mode, error-correction level M, versions
1 to 6. A link URL is at most 95 bytes, so there are no version-information blocks. It's
pinned module for module against `qrencode -8` fixtures with each mask forced. Which mask it
*picks* is pinned by hand-worked penalty cases, not by another encoder's choice, because
encoders legitimately differ on rule 3, and segno pads differently (an
extra `0x00` before the `0xEC/0x11` run), so neither is a bit-exact reference for that.

**The overlay.** It leads with the tree's own `header` (the full one at home or with `H`, but
only the wordmark when the full one would cost the code or the URL), then the workspace
name. There's no session name, since Claude defaults that to the workspace's *first* name,
which goes stale after a rename. The code is drawn in half blocks in the theme's ANSI colors
0 and 15 (picked by eye and scanned; the fixed 256-color 16/231 pair looked wrong in a
themed terminal), with a quiet zone as wide as fits up to 4, never under 2, centered in a
wider pane. A pane that can't fit it shows the URL instead.

**Following the right session.** The link is held by pid plus `bridge_id`, not by position,
since a crash leftover can share its resumed session's bridge id. Every scan re-checks it
(`revalidate_link_view`):

- the same session stays through a re-sort and a reconnect (same pid, new bridge id);
- a rename doesn't disturb it, since the workspace's folder stays where it was;
- an ended session falls back to the newest one left;
- the last one ending closes the overlay.

**Rules around the overlay:**

- **Closing drops the rest of that read's keys.** Whatever closes an overlay (a key, or a
  scan finding the link ended) drops the rest of that read's keys, but not its tmux pokes.
- **Names are sanitized.** Every name the sidebar draws (projects, workspaces, branches, the
  greeting's git name, the QR header) goes through `shown`, which strips controls and bidi
  characters and keeps accents.
- **No `flash` here.** It blocks on a keypress inside the scan.
- **Links refresh even when the dot scan fails.** For the re-check to mean anything, `@links`
  is hydrated in `refresh_agents`' `ensure`.
- **Pokes keep running.** Unlike the `?` overlay, the tmux pokes keep running under it
  (`poke`), so switching back to a session re-checks its link at once.
- **A bad frame closes the QR, not the pane.** Building the overlay frame is rescued
  (`link_view_frame`): an input nobody foresaw closes the QR and repaints the tree instead of
  killing the pane. Every specific hardening still has its own test.

**The URL isn't a bearer link.** It's gated on your account: opened in a logged-out browser,
it lands on the claude.ai sign-in page (checked 2026-10-24). So a QR on screen only helps
someone already signed in as you.

`:phone_link` sits *last* in `Keymap::ACTIONS`, because an earlier action's default beats a
later one's remap. Added mid-list, `p` would take the key from anyone who had remapped
`rename` (or any later action) to it.

## Restarting stale sessions

Claude installs its updates in the background, but every running session keeps the binary
it started with until someone types `/restart` in it. A machine running a dozen long-lived
sessions, monitors especially, ends up mostly on older versions than the one installed:
they miss fixes, they nag about the update in their footer, and the version a monitor
checks its contracts against is not the one its own sessions run.

`switchboard restart-stale` finds those sessions and types `/restart` into each. It reads
the running version from each session's Claude sessions file and asks that session's own
launcher (`claude --version`) for the installed one, so a session started from another
install is compared with its own. Only a launcher you own, in a known install location and
outside every workspace, is ever run: a repository can ship a script called `claude`.
A session whose launcher can't be asked is listed for a restart by hand, unless it already
runs the newest version any trusted launcher reports. Then it's listed as unverified:
skipping it would flag it forever, and counting it current could hide an update installed
only for its own launcher.

The typing is done by a detached worker, one per tmux server (keyed by the server's
socket), which types only into that server's panes. A stale session in another server's
pane is counted and left for a run from that server.

**The typing follows the session-name sync's rules**, through the same shared gates and the
same per-session lock, so a rename and a restart never type into one session at once (see
[the session-name sync](explanation-session-name-sync.md)). One rule is new. Typing a `/`
opens Claude's command list, and Enter runs whichever row is highlighted, which is not
always the text in the box. So the worker presses Enter only when the highlighted row reads
exactly `/restart`, and otherwise takes its text back out.

**A restart is confirmed from the sessions file, not the screen.** `/restart` keeps the same
process, so the same pid and start time report the new `version` within a few seconds. Only
reaching the installed version counts; a newer one that still falls short of it doesn't.
Not reaching it after two tries is reported; the process exiting is reported with the
`claude --resume` command that reopens its conversation.

**One goes first.** Until one restart confirms, only one session is in flight (one per
install, when sessions were started from different launchers), and if that one fails the
run stops: its version never moves, it exits, its `/restart` sticks in the
prompt, Remote Control comes on, or its hour runs out. A broken update then costs one
session, not all of them. The
session that ran the command goes last, so a monitor that triggers the run finishes its turn
before its own restart.

**Remote Control is turned off, and back on.** Claude refuses `/restart` while a session is
connected through Remote Control, and its restart doesn't bring Remote Control back. So for
those sessions the worker tries `/restart` anyway (it refuses at once and changes nothing,
so the day Claude keeps Remote Control across a restart this whole step simply stops
happening), then types `/remote-control`, moves the menu that opens to Disconnect, restarts
the session, and types `/remote-control` again, which reconnects at once. Keys go into that
menu only when it has the menu's whole shape: the heading, exactly the options it always has
with one cursor, and its footer directly below them as the last thing on screen. An old menu
left in the scrollback above some other dialog never has that shape, so that dialog gets no
key, whatever its own footer says. If Claude rewords the footer again, the menu is still
closed with Esc as long as the new footer mentions Esc, but nothing in it is chosen; a menu
without that shape gets no key at all. Either way the run reports it, and whatever of the menu
is still on screen is kept, cropped to its own lines and without its links, to become the next
test fixture; the report names the file.

Turning someone's Remote Control off is the one step that could cut a person off, so it is
the most guarded. It waits until the session has been quiet for five minutes, so a phone
conversation isn't interrupted. Only one session is ever without Remote Control at a time,
and once it is off, that session comes first, with sessions that never had Remote Control
restarted alongside it. Before pressing Disconnect, the worker
records that it is about to, so a worker that crashes and a successor that picks up know
whether Remote Control went off by its hand: one the owner turned off is never turned back
on, and neither is a session that has since switched to another conversation (that one is
reported left off instead). If the restart doesn't happen within half an hour, Remote Control is turned back on and
the session is reported. If it doesn't reconnect, the run stops touching other Remote
Control sessions. A run that has to stop for any other reason (a failed update elsewhere, an
hour unable to read the sessions) first finishes the session it left without Remote Control;
only `--stop` or a crash leaves one off, and doctor names it.

## Coming back after a restart

Quitting switchboard (`q`, `switchboard quit`) kills every workspace's session, and a
reboot, a crash or a dead tmux server does the same without asking. Before, opening a
workspace again started its agent from scratch: the conversation was still on disk, but
getting back to it meant a `/resume` by hand, and a monitor also had to be re-armed.

Now each workspace remembers which conversation its agent is in, and the workspaces that
were running come back on their own the next time switchboard starts, each resuming that
conversation: `claude --resume <id>` or `codex resume <id>`, built on
the project's own `session_command` so its flags come along. A Claude session that had
Remote Control gets it back, and one that was running a background monitor or loop (it had
declared a [`∞`](#background-monitors-the-)) is told so in one line and picks it back up:

> Switchboard restarted and resumed this session. You were running a background monitor or
> recurring loop here before the restart. If it isn't still scheduled, pick it back up where
> you left off.

Claude brings back a fixed-interval `/loop` on resume but not a self-paced one, and a
Codex loop lives in its turn, so the agent is asked rather than assumed.

The same goes for anything else a restart cuts short. An agent that was in the middle of a
turn (its dot was thinking) is told the turn was cut off and to check where it got to and
carry on. One that was waiting for you to approve something is told to ask again rather than
go ahead. And one that had left a background agent or shell running (the
[`◷`](#waiting-on-background-work-the-)) is told that work was stopped, so it can start it
again if it's still needed. Several of these become one message. `q` notes what it's about to
cut short before it closes anything; after a crash or a reboot, the dots' files and the `◷`
hold are still on disk to say the same.

### What gets recorded, and when it's forgotten

The agent's own `SessionStart` hook (the `monitoring-nudge` entry both agents already
carry) records the conversation id from the event, along with the agent's process and the
worktree it's in. Only an interactive agent running in a pane of the workspace's own session
counts. Headless runs in the same folder, such as `codex exec` from a code review or
`claude -p`, never touch it. That is also why the conversation is pinned by id instead of
resuming "the latest one in this folder": headless runs would usually be the latest.

**An agent you end stays ended.** Its `SessionEnd` hook forgets the conversation when you
`/exit`, press Ctrl-D, or Ctrl-C twice (Codex: `/quit`, Ctrl-C, Ctrl-D). A Claude `/clear` or
`/resume` ends the conversation it leaves too, and the one it opens is recorded in its place. A killed session,
whether by `q`, a closed tmux session, a dead server or a reboot, reports Claude's reason
`other` and Codex sends nothing at all, so the record survives exactly the endings that
weren't yours. A reason switchboard doesn't know counts as an ending, so a new one can only
cost a fresh start, never revive a conversation you closed, and `doctor` names it. A Codex
that was resumed and never prompted sends no hook when you `/quit` it, so the sidebar
forgets that one when it sees the pane back at a shell. Deleting a workspace removes its
record like every other per-workspace store.

### Coming back on its own

Switchboard keeps a small file per tmux server listing which workspaces have a session: the
"live set". It has to be right even when nobody is looking at a sidebar, because after a
reboot at login nothing is drawn at all. So the set is written from what tmux and git say,
never from what a sidebar happens to have drawn: two tmux hooks (`session-created` and
`session-closed`) run `switchboard note-live` whenever a session opens or closes, and visible
sidebars refresh it as they scan. `q` writes it one last time before it closes anything, and
prints how many agents will come back. After a crash or a reboot, the last write is the one
that counts.

If a project can't be listed when the hook fires (its folder isn't mounted yet, or the config
doesn't parse), the hook writes nothing: a workspace missing from a failed listing isn't a
closed one. A dying tmux server (logout, `kill-server`) doesn't answer the hook, so shutting
down never empties the set. A monitor's `monitoring on` keeps its workspace's "last seen"
fresh, so one that runs for weeks with no sidebar on screen still counts as running.

Each set belongs to a generation: the tmux server's pid and start time, plus a counter `q`
bumps. When a sidebar starts and finds a set from another generation, the previous run of
switchboard went down, so it spawns `switchboard resume-all`. That run takes a lock (many
sidebars start at once after a restart, but one run restores), and first moves every earlier
set into a per-server pending list, one entry per workspace. Then it recreates each pending
workspace's session detached with its sidebar and types the resume command, monitors first
and a couple of seconds apart. The sidebar's footer reads "resuming 2 of 5" meanwhile.

An entry leaves the pending list when its workspace comes back, when it shouldn't come back
(no conversation recorded, opted out, the workspace is gone), or when any later session of
switchboard sees it running: if you opened it by hand, it's yours again, and closing it by
hand keeps it closed. Anything the run couldn't decide stays for the next start: a provider
that isn't reachable yet, projects that couldn't be listed, a session tmux failed to create,
or a `q` mid-run. That's why a second power cut while the first restore is still waiting
doesn't lose anything.

The counter is what makes `q` count even when the tmux server stays up (another tmux
session can keep it alive): the next start sees the set as the previous generation's. A
`q` during a restore stops it before the next workspace, and so does a tmux server that
dies mid-run.

Only workspaces in the set come back: one whose session you closed by hand dropped out of
the set, and comes back when you open it. A workspace not seen running for two weeks
doesn't come back on its own either.

#### Waiting for the network

A resumed agent that starts its first turn offline wastes it, so a restore checks that each
agent's provider answers before launching it: a connection to `api.anthropic.com` for Claude
and `api.openai.com` for Codex (or to your `HTTPS_PROXY`, when one is set and `NO_PROXY`
doesn't cover the provider). A connection only means trying is worthwhile; the agent still has
to sign in. Agents whose provider is up come back at once, the others wait.

How long it waits depends on who started it:

| Started by | Waits |
|---|---|
| A sidebar starting (you're at the keyboard) | Not at all, as before |
| `switchboard resume-all` by hand | Up to about two minutes, saying so on stderr; `--no-wait` skips it |
| A start at login, with no terminal | As long as it takes, checking every 30 seconds |

A wait that's cut short (a `q`, a new tmux server) or runs out leaves those workspaces pending
for the next start. Running `switchboard resume-all --no-wait` while another run is waiting
tells that run to go ahead now. `SWITCHBOARD_RESTORE_NET_WAIT` (seconds, `0` for none)
overrides the wait for every kind of start, and `SWITCHBOARD_NET_PROBE=host:port` picks a
different address to check.

### After a reboot: starting at login

Everything above starts when switchboard does: the first sidebar to start runs the restore.
After a reboot nothing starts a sidebar until you open a terminal, so on a machine that should
look after itself (an always-on Mac running monitors, say) the monitors would stay down until
someone sat down at it. `switchboard login-item on` (or `switchboard install --at-login`) closes
that gap with a macOS login item, a LaunchAgent that runs `switchboard boot` at login.

`boot` does everything a plain `switchboard` does except attach a terminal: it starts the tmux
server and home, and hands the restore to a run that waits for each provider for as long as it
takes, since nobody is there to retry it. Only then does home get its sidebar, so that
sidebar's own start finds the restore already running rather than starting one that doesn't
wait. When you open a terminal later, `switchboard` attaches to what's already there.

**Why it starts through your login shell.** launchd starts programs with almost no
environment. The tmux server `boot` starts is the parent of every sidebar, hook and agent, so
what it lacks they all lack. The item runs `boot` through your login shell, which supplies the
`PATH` and settings from your login files, and each pane still starts your interactive shell
as usual. A login shell doesn't read `.zshrc`, though, so the item also carries the few
variables switchboard itself reads, captured from the shell you turned it on in: where its
config and state live, where Claude and Codex keep theirs, and a proxy. Your `PATH` is
captured too, minus anything inside a project or a temporary folder: a program found there
would run unattended at every login, chosen by whatever that folder holds.

**Why it starts through Switchboard.app.** Since macOS 15, a program needs permission to reach
devices on the local network, and macOS credits that permission to the *responsible* app: the
one a command-line process was started from. Started from iTerm, tmux borrows iTerm's. Started
by launchd through a login shell, it has no app at all, so every tool in a restored session
(Homebrew's Python, a NAS client, a dev server) fails with a misleading `No route to host`
(errno 65). So the item starts with a tiny app, `Switchboard.app`, whose only job is to start
the login shell and wait for it. launchd running an app's executable directly makes that app
responsible, and the tmux server started under it, with every pane, inherits it. The first
time, macOS asks once, in Switchboard's name, on the Mac's own screen; the prompt waits there
until someone answers, and the answer reaches sessions that are already running.

**Why Switchboard.app keeps running.** On macOS 26 the server kept the permission after the
app exited. macOS 27 credits it only while the responsible app is alive: the moment the app
exits, the server and every process in it become responsible for themselves, and each send
to the local network is refused. The app lives exactly as long as the command it started, so
`boot` doesn't exit once it has started the server. It turns itself into a small shell that
waits on the server (a `tmux wait-for` client, which isn't an attached client and returns
when the server exits), and the app waits on that. So the login item stays running for as
long as the server it started, and ends cleanly when the server does. It holds on every macOS
version, since it costs nothing on 26. It holds only a server it started: one that was
already running (started from a terminal, say) has whatever access the app it was started
from gives it.

A running process can't be credited again. So anything that stops the item ends the access
of the server it started, for good: `switchboard login-item off`, a `login-item on` that
reloads the item, or a `launchctl bootout`. The server and its sessions keep running, but
they can't reach the local network until the login item starts the tmux server again (the
next login). `doctor` says when that has happened. That's why `switchboard upgrade` never
reloads an item that's holding the running server: it writes the new file and leaves it for
the next login to load. `login-item on` still reloads at once when you ask, and says first
what that costs. The hold doesn't depend on how `boot` ended, either: a server it started
whose restore or sidebar didn't come up is held all the same.

Before it starts the tmux server, `boot` checks the answer by sending one mDNS query (the
router is exempt from the permission, so it can't be the test), from the Mac's Wi-Fi or
Ethernet interface: VM bridges keep routes when Wi-Fi is off, and a query through one would
look allowed with no network at all. While macOS is still asking, it waits up to 15 seconds,
so a server started right after a "yes" is born with it; it never stops `boot` from starting.
That send is `boot`'s own, though, and says nothing certain about the server its sessions
run in: a server that was already running has its own access. So once the server is up,
`boot` asks again from inside it, the way `doctor --lan` does, and the server's answer wins:
`boot` reports `refused` when its own send got through but the server's didn't. It asks
before writing its result, so `login-item on`, which reports that result, never shows the
first answer alone.

macOS ties the permission to the app's exact bytes, its Mach-O UUID and its Info.plist: a
rebuilt app is a new app, asked about again, even with the same bundle ID. So the app is built
once and committed prebuilt, with its source and a manifest beside it, and changes only on
purpose. When it does change, `switchboard upgrade` reloads the item while you're at the
keyboard, so the one new prompt lands then rather than at an unattended login, unless the
item is holding the running server: reloading would end that server's access, so the new app
waits for the next login (`login-item on` reloads it at once, at that cost). The app runs
whatever command it's given, so any program running as you could start it and borrow
Switchboard's permissions, Local Network and any folder access you granted it, just as it
could script a terminal app that holds them; these permissions aren't a boundary against your
own code, and the app sits where anyone who could replace it could already replace
`switchboard` itself. `switchboard login-item on --no-launcher` leaves it out, for a Mac
whose policy won't run an ad-hoc signed app at login.

Folder prompts change name too: a session started at login that opens a project in Documents,
Desktop, Downloads or on an external volume is now asked about in Switchboard's name, not
zsh's. During the reload an upgrade or `login-item on` does, `boot` lists (never reads) any of
your projects in those places, so those prompts appear while you're there; a listing still
waiting on an unanswered prompt is stopped after ten seconds.

**What it doesn't do.** It brings switchboard back once you're logged in, so the promise is
"at login". Coming back after a power cut with nobody there also needs macOS to start up after a
power failure and to log in by itself, and macOS allows automatic login only with FileVault off.
Whether to make that trade is yours; switchboard changes none of these settings and says so
when it writes the item.

`switchboard doctor` shows the item's state and what the last start at login did, and after a
restore it names any monitor that came back but hasn't declared its loop again. A start at login
that never finished, usually a login file waiting for input, shows as the item still running;
one that finished and is holding its server shows as running beside it (only when launchd's
job is the very one that started the hold, so a reload stuck in its login shell isn't
mistaken for it), and a hold that ended while its server lives on (a reload, say) is named,
with `doctor --lan` to test the server.

### When it starts fresh instead

A resume needs the conversation to be safely the same one. Opening a workspace starts a
fresh agent, today's behavior, when:

| Code | Meaning | What to do |
|------|---------|------------|
| `agent-alive` | The recorded agent is still running somewhere | Find it, or end it first |
| `agent-unknown` | `ps` couldn't say whether it is | Usually transient; open the workspace again |
| `transcript-gone` | Its conversation file was deleted | Nothing; the next agent is recorded |
| `worktree-changed` | The worktree was removed and recreated at the same path | Nothing; it's a different checkout |
| `resume-failed` | The last two resumes didn't come up (about ten seconds after launch, the agent wasn't running) | Start the agent by hand; its next conversation is recorded |
| `command-not-plain` | `session_command` can't be extended safely (shell syntax, or flags like `claude -p`, `--continue`, `codex exec`) | Put the extra setup in a wrapper script on your `PATH` and make `session_command` call it plainly |

Restoring on start adds a few of its own: `session-exists` (the workspace already has a
session), `stale-record` (not seen running for two weeks), `worktree-gone`, `deleting` (a
delete is in progress) and `not-set-up` (a dispatched build whose setup hasn't succeeded).
These leave the workspace pending for the next start instead: `canceled` (a `q` or a new tmux
server stopped the run), `awaiting-network` (its provider never answered), `projects-unreadable`
(a project couldn't be listed, so "gone" can't be told from "not mounted yet"),
`config-unreadable` and `launch-failed` (tmux couldn't create the session).
`switchboard resume-all --dry-run` shows the code for each workspace.

The new pane prints the code before the fresh agent starts, and `doctor` lists every
workspace that won't resume. A workspace with no recorded conversation, or with
`resume_on_restart: false`, just starts fresh without a note.

A project that runs one agent can still have a workspace where you ran the other: that
workspace resumes with the bare `claude --resume` or `codex resume`, since the project's
settings are for the other agent. Primary checkouts (project roots) are left alone, as
everywhere else hooks are concerned.

### Turning it off

```yaml
resume_on_restart: false          # everywhere
projects:
  - name: scratch
    path: ~/code/scratch
    resume_on_restart: false      # or just one project
```

With it off, nothing new is recorded and nothing resumes, but ending an agent still
forgets its conversation, so turning it back on can't revive one you ended meanwhile.
It doesn't affect `switchboard restart-stale`, which restarts running sessions in place.

### Try it

Start an agent in a workspace and send it a message you'll recognize. Press `q` in the
sidebar (or run `switchboard quit`), then run `switchboard`: within a few seconds the
workspace is back in the tree, and opening it shows the agent in the same conversation, with
your message above the prompt. For
Codex, trust the hook block in Codex's `/hooks` first: until then Codex runs none of
switchboard's hooks, so there is nothing recorded to resume.

Conversations already running when you upgrade are recorded at their next `SessionStart`:
a new or resumed session, or `/clear`.

## The dot glyphs

The shape *and* color both carry meaning, so it reads on any background:

```
(blank)    no agent
⠹ blue     thinking  — a braille spinner cycles while it works a turn
◆ magenta  waiting   — a blinking diamond; blocked on a question/permission
● green    done      — a steady dot; finished its turn (or idle), your move
◷ blue     background — a steady clock; the turn ended, but work it handed off still runs
∞ green    watching  — a steady loop; a declared background monitor
```

Colors are plain ANSI palette entries (blue/magenta/green), so they follow your
terminal's light/dark theme. The motion is in the glyph, not a brightness ramp,
so the spinner reads the same on any background.

## Trade-offs, named

- **Trusting a fresh hook file without a liveness check** makes presence instant
  and accurate, but means a mass kill (`quit`) leaves stale `:thinking` files
  that would read as live agents for up to `PRESENCE_TTL`. Both quit paths call
  `AgentState.clear_all` to wipe them; a restarted agent re-reports on
  `SessionStart`, so the wipe self-heals.
- **Capture-hash activity** gives free presence for any agent but can't
  distinguish waiting from done, and would be too noisy to drive sounds or badge
  refreshes — hence the hook-only gating on the edge consumers.
- **Split delivery** (Claude per-worktree, Codex global) is forced by codex not
  discovering project-local hooks in linked worktrees. Claude's per-worktree file
  keeps your global config clean at the cost of a wiring step per existing
  worktree (automatic only for ones switchboard creates); codex's global block is
  wired once, with consent, and covers every worktree — at the cost of touching
  your personal `~/.codex/config.toml` and a one-time `/hooks` trust step.

## Related

- [Reference: reading the sidebar](reference-sidebar.md) — the dot glyphs, the sparkle, and the bold name as they render in the row.
- [How-to: agent state & sounds](howto-agent-state-and-sounds.md) — enable hooks, pick sounds.
- [Explanation: sidebar lifecycle](explanation-sidebar-lifecycle.md) — why state is multi-process on disk.
- [Reference: config](reference-config.md#sounds) — the `sounds` knob and the retired `agent_state_hooks`.
