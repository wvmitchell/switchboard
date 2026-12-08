# How to set up agent-state dots and completion sounds

Get the exact thinking/waiting/done dots, and tune the sounds that play when an
agent finishes or asks for input. For *why* it works this way, see
[Explanation: agent presence](explanation-agent-presence.md).

## Prerequisites

- switchboard installed and a worktree to work in. See the
  [tutorial](tutorial-getting-started.md).
- For exact dots: Claude Code or Codex. Other agents (Aider) get a coarser
  observed dot with zero setup.
- For sounds: an audio player on PATH — `afplay` (macOS, built in) or
  `paplay`/`aplay`/`ffplay` (Linux).

## Understand the two levels of dot

You get *something* for free and *something better* by opting in:

- **Observation (default, zero-config).** Switchboard watches the agent's tmux
  pane and infers busy-vs-idle. Works for any agent, installs nothing. It can't
  tell "waiting" from "done".
- **Hooks (exact).** Claude Code and Codex report their state precisely, so you
  get the magenta "waiting on you" dot and accurate done/thinking. Delivery splits
  by agent: **Claude** is scoped per worktree (`.claude/settings.local.json`,
  never your global `~/.claude`); **Codex** is one global block in
  `~/.codex/config.toml`, because codex can't discover project-local hooks in a
  linked worktree (and switchboard worktrees are all linked). For Claude the dot
  turns magenta the moment it asks for permission, and turns back the moment you
  answer. For Codex the magenta
  "waiting" dot rides its permission gates, so it shows whenever the agent blocks on
  you for approval; a session command that bypasses *all* approvals won't surface it.

## Enable exact hooks

**Claude (per worktree).** Every worktree switchboard *creates* gets the Claude hook
automatically. For a worktree you
made elsewhere, run this once from inside it. A running `claude` picks it up on
its own (Claude Code watches its settings files; if a dot doesn't move, run `/hooks`
in it once):

```sh
switchboard enable-hooks
```

To undo for that worktree: `switchboard disable-hooks`.

**Codex (once, globally).** Codex hooks live in one block in your global
`~/.codex/config.toml`, so they're installed once — with your consent — not per
worktree. `switchboard install` offers it (or run it up front):

```sh
switchboard install --codex-hooks     # or just answer the install prompt
```

Codex won't run the hooks until you **trust** them: run `/hooks` in codex once and
approve the switchboard hooks (or start codex with `--dangerously-bypass-hook-trust`).
After that the dots flow for every worktree. `switchboard uninstall` removes the
block (the per-worktree `disable-hooks` leaves it — it's global).

**Verify:** `switchboard doctor` shows the Claude hook status for the worktree
you're standing in *and* the global codex block status: how many of its hooks codex
has approved (`N/M trusted`), or the fix when the block is stale, can't be rewritten
safely, or collides with your own `[hooks]`. It also prints the reporter script path. Start an agent and watch the dot
become precise.

### Keep a worktree or project hook-free

Switchboard writes its hooks into `.claude/settings.local.json` in every worktree it
creates; the dots, the done chime, auto-naming and monitoring all depend on them. If one
worktree should go without, run this inside it:

```sh
switchboard disable-hooks
```

It removes only switchboard's entries, says when it couldn't (and exits 1), and affects
that worktree alone: the next one you create is hooked again.

To keep a whole project free of switchboard's Claude hooks from its agent's first moment,
put the same line in the project's setup script (`worktree_creation_command`). Switchboard
writes the hooks before setup runs and starts the agent after it, so the agent never sees
them. This covers Claude only: Codex hooks live in one global block you opted into with
`install --codex-hooks`, and only `switchboard uninstall` removes that.

```yaml
projects:
  - name: myapp
    path: ~/code/myapp
    worktree_creation_command:   # a list runs its steps in order
      - bin/setup                # whatever setup the project already had
      - switchboard disable-hooks
```

If you want the dots but not the instructions an agent gets at startup, keep the hooks
and turn off `auto_rename`, `background_presence` or `agent_dispatch` instead (see
[Reference: config](reference-config.md)).

## Set completion sounds

Sounds are on by default: a two-blast train horn when an agent is **done**, a soft
two-note chime when it's **waiting**, and a distinct two-tap-then-leap `alert` when a
monitored agent declares `switchboard monitoring notify` ("come look — this cycle
surfaced something"; see [agent presence](explanation-agent-presence.md)), and a soft
falling two-note `failed` when a workspace you dispatched with `n` fails to build (`✘`).
A dispatched workspace becoming ready plays your `done` sound. When a Claude turn ends
while a background agent it started is still running, the row shows `◷` and the `done`
sound waits until that work finishes (a background shell shows `◷` but chimes as usual).
Configure globally:

```yaml
sounds:
  enabled: true     # false mutes everything
  done: train
  waiting: chime
  alert: alert      # the declared-notify cue
  failed: failed    # a dispatched workspace failed to build (✘)
```

Audition any of them without waiting for an agent: `switchboard sound done`,
`switchboard sound waiting`, `switchboard sound alert`, or `switchboard sound failed`.

Each `done`/`waiting`/`alert`/`failed` value is one of:

- A **built-in** (synthesized, no files): `train`, `chime`, `alert`, `failed`, or the variations
  `train_1`/`train_2`/`train_3` and `chime_1`/`chime_2`/`chime_3`.
- A **file path**: `~/sounds/horn.wav` (anything with `/` or `~`).
- A **macOS system sound** name: `Glass`, `Ping`, etc. (a bare name).

```yaml
sounds:
  done: train_2                 # a different horn timbre
  waiting: ~/sounds/ping.wav    # your own file
```

## Audition a sound

```sh
switchboard sound          # plays the `done` sound
switchboard sound waiting  # plays the `waiting` sound
```

If nothing plays, it tells you why (muted / no player on PATH / unresolvable
spec) — so silence is never a mystery.

## Override sounds per project

Same shape as the global `sounds`, nested under a project. A per-state key that's
absent inherits the global one; only `enabled: false` (or a bare `sounds: false`) mutes.

```yaml
sounds:
  done: train
  waiting: chime
projects:
  - name: myapp
    sounds:
      enabled: false                  # this repo stays quiet
  - name: client-work
    sounds:
      done: ~/sounds/celebrate.wav    # custom done; waiting inherits the global chime
```

A distinct horn per repo is the point — you learn to tell which project finished
without looking.

## Sounds and hooks are linked

Sounds ride the **same hooks** as the exact dots. So a worktree needs hooks
enabled to make sound — for Claude that's automatic on switchboard-created
worktrees or `switchboard enable-hooks` in an existing one; for Codex it's the
one-time global install above. Observation-only agents show a dot but stay silent
(the coarse signal is too noisy to ring on).

## Troubleshooting

- **No sound at all.** Check `switchboard doctor` for "audio player" — with none
  on PATH, sounds stay silent by design. Install one (`afplay` ships with macOS).
- **Dot never goes magenta (waiting).** That state only comes from hooks. For
  Claude, run `switchboard enable-hooks` in the worktree (a running claude picks it
  up on its own); for Codex,
  install the global block (`switchboard install --codex-hooks`) and `/hooks`-trust
  it. (Codex's waiting also needs a permission gate to fire — a bypass-all session
  command suppresses it.)
- **Claude's dot turns magenta only seconds after a permission prompt opens.** That
  worktree's hooks predate the instant permission-prompt hook. Run `switchboard
  upgrade` (or `switchboard enable-hooks` there); `doctor` flags such a worktree as
  `claude hooks here (<project>/<name>) are out of date`.
- **The ◆ stays after I approve.** For Claude it should turn to a spinner within one
  scan (about three seconds). Codex, and a Claude whose session file switchboard can't
  read, keep the ◆ until the approved tool finishes; that's expected. If a Claude
  worktree keeps it, run `switchboard doctor` from inside that worktree. A spinner
  while a question is still open is the other rare case: the pane shows the prompt.
- **Codex dots don't move.** Check `doctor`. If it says the block is stale, re-run
  `switchboard install` from the install you use first. Then run `/hooks` in codex
  and approve the switchboard hooks. Do that even when `doctor` shows every hook
  trusted: it counts the approvals on file but can't tell whether codex still
  accepts an old one (say, after switching between a brew and a clone install).
- **Sounds fire twice.** Usually an orphaned sidebar process — `switchboard
  doctor` flags it. See [Explanation: sidebar lifecycle](explanation-sidebar-lifecycle.md).
- **A stale dot after `quit`.** `quit` clears agent state, so this shouldn't
  happen; if a dot lingers, it ages out within the presence TTL (15 min) or when
  the agent re-reports on restart.
- **`doctor` says "no such system sound" or "macOS-only name".** That's a macOS
  system-sound name that doesn't exist, or you're not on macOS (`switchboard sound`
  says "no system sound named X"). Use a built-in or a file path.

## Related

- [Explanation: agent presence](explanation-agent-presence.md) — the two-signal merge and the edge consumers.
- [Reference: config](reference-config.md#sounds) — the full `sounds` field reference.
- [Reference: CLI](reference-cli.md) — `enable-hooks`, `disable-hooks`, `sound`.
