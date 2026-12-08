# AGENTS.md

Guidance for AI coding agents working in this repository. This is the
tool-neutral entry point ([agents.md](https://agents.md) convention);
[CLAUDE.md](CLAUDE.md) is the canonical agent map and the two are kept in sync.
**Read CLAUDE.md before making changes** — it holds the invariants that bite, the
conventions, and which doc in `docs/` holds the full detail for each area (read that doc
before changing the area). This file is the short orientation.

## What this is

Switchboard is a keyboard-first switcher/creator for git-worktree workspaces — a
terminal-native alternative to Conductor/emdash. Pure Ruby, **zero gem
dependencies**: stdlib plus shelling out to `tmux`, `git`, and `gh`. No Gemfile,
no build step.

## Non-negotiable constraints

1. **Zero gems, stdlib only.** No Gemfile, no `bundle`. If you want a gem, don't.
2. **Ruby ≥ 3.3.** CI runs 3.3 and 4.0. No newer syntax.
3. **Degrade, never crash.** Every shell-out escapes args with `Shellwords` and
   swallows stderr; failures return `[]`/`{}`/`nil`, never a backtrace into the
   TUI.
4. **Every file starts with `# frozen_string_literal: true`.**
5. **Comments explain *why*, not *what*.** Match the existing terse density.

## Before you start

- Run the suite: `bin/test -j 4` (stdlib Minitest, fully offline, one process per
  file). One file: `bin/test test/foo_test.rb`. A failure prints the command that
  reruns it.
- Tests extend `SandboxTest` (`test/test_helper.rb`), which walls all real state
  (config, XDG, git global, `HOME`, tmux) into a tmpdir. New state must route
  through an env-overridable path so the sandbox can redirect it.
- Keep decision logic pure and split from its shell-out (e.g. `Reconcile.orphans`,
  `Installer.rebind_ops`); test the pure part directly, stub the one I/O seam with
  `stub_method`.

## Map

Files sit in a folder per layer under `lib/switchboard/` (`support`, `adapters`, `state`, `ops`), so the names below are found by name there.

- **Dispatch:** `lib/switchboard/cli.rb`; agent hook entries in `hook_commands.rb`, `doctor` in `doctor.rb`
- **Data model → tree → TUI:** `model.rb` → `tree.rb` → `sidebar.rb` (+ its
  `sidebar/` concern files: `edges`, `update_cue`, `reloader`, `search`, `paste_frame`, `render`, `input`, `actions`,
  `prompt`, `rows`, `mouse` — one class in several files)
- **Config / registry:** `config.rb`
- **tmux / global config blocks:** `tmux.rb`, `tmux/`, `switchboard.tmux` · **install/keys:** `installer.rb`, `installer/keybindings.rb` · **upgrade:** `upgrade.rb`, `latest_release.rb` · **marker-block surgery:** `marker_block.rb`
- **Agent presence:** `presence.rb` (reads every source for the sidebar's dots), `agent_state.rb`, `agents.rb`; hook adapters `claude_hook.rb` (Claude, per-worktree) + `codex_hook.rb` (Codex, global block in `~/.codex/config.toml`) on shared base `hook_file.rb`, behind registry `agent_hooks.rb`
- **Sounds / bold / collapse:** `sound.rb`, `attention.rb`, `collapse.rb` (the last two on the shared `keyed_marker_store.rb`)
- **Git / PRs / reconcile:** `git.rb`, `pr.rb`, `reconcile.rb`

## Conventions

- Stateless helpers are `module_function` modules; only `Model`, `Config`,
  `Sidebar` (plus its `Sidebar::Edges`, `Sidebar::UpdateCue`, `Sidebar::Reloader`, `Sidebar::Search` and `Sidebar::PasteFrame` collaborators),
  `AgentState` are classes (they hold state).
- Every `lib/switchboard/` file belongs to one layer (support → adapters → state →
  operations → interfaces) and references only its own layer or lower.
  `test/layers_test.rb` enforces it, so a new file goes in its layer's folder
  (see [docs/explanation-architecture.md](docs/explanation-architecture.md#layers)).
- New worktree state belongs on disk (one file per item, atomic temp+rename, GC'd)
  because every window's sidebar is a separate process — see
  [docs/explanation-sidebar-lifecycle.md](docs/explanation-sidebar-lifecycle.md). For
  a keyed marker store (digest-named files), build on `KeyedMarkerStore`
  (`keyed_marker_store.rb`) rather than re-rolling the write/scan/GC.

## Further reading

- [CLAUDE.md](CLAUDE.md) — the canonical agent map (read this first; it points into `docs/`).
- [CONTRIBUTING.md](CONTRIBUTING.md) — tests, conventions, release process.
- [docs/](docs/) — the full documentation set (tutorial, how-tos, reference, explanation).
- [docs/explanation-architecture.md](docs/explanation-architecture.md) — the design rationale.
