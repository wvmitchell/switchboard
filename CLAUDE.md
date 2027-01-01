# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Switchboard is a keyboard-first switcher/creator for git-worktree workspaces — a
terminal-native alternative to Conductor/emdash. It's pure Ruby with **zero gem
dependencies**: everything is stdlib plus shelling out to `tmux`, `git`, and `gh`. There
is no Gemfile and no build step. The one compiled piece is `launcher/Switchboard.app`, a
frozen, auditable ~80-line C launcher committed prebuilt, which the login item starts
through so its sessions get macOS Local Network permission. Ruby **>= 3.3** is required (CI runs 3.3 and 4.0);
`bin/switchboard` re-execs itself under a modern Ruby when launched on macOS system Ruby,
because tmux panes run a non-interactive shell that skips rbenv.

**This file is a map, not the manual.** The full detail lives in `docs/` (a complete
Diataxis set). Before you change an area, read the doc the table below names for it, and
keep that doc current in the same PR. Don't grow this file back into a manual: new detail
goes in the docs, and this file gets at most a pointer or a one-line invariant.
`test/docs_test.rb` holds the shape: links and anchors resolve, quoted section names (of
CLAUDE.md or any doc) exist, every doc is a Diataxis kind indexed under that kind,
contract versions live only in the list below, section pointers are anchor links, and no
doc references TODOs, issue numbers or the gitignored `thoughts/`. The docs are for humans as much as
agents: write them as readable explanation, not this file's compressed style.

## Commands

```sh
bin/test -j 4              # the offline stdlib-Minitest suite, one process per file
bin/test                   # the same suite serially, in one process (bin/test <file> for one)
bin/test-smoke             # the real-tmux smoke layer (boots its own server; needs tmux)
bin/switchboard sandbox    # dogfood THIS checkout's sidebar in a throwaway tmux, torn down on detach
bin/switchboard doctor     # check tmux/git/gh, config, install wiring, hooks, links
bin/switchboard reload-sidebars # swap every running sidebar to its own binary's current code
```

Every command and flag: [docs/reference-cli.md](docs/reference-cli.md).

**Tests.** Every `bin/test` test runs **offline**: `SandboxTest` (`test/test_helper.rb`)
walls off config, XDG dirs, git global, `HOME` and `TMUX` into a tmpdir, and
`temp_git_repo` makes throwaway repos (tmux/gh shell-outs are stubbed). The smoke layer
(`test/smoke/`, `SmokeCase`, four blocking CI jobs, one `SMOKE_SHARD` each) drives the real binary on an
isolated tmux socket through a PTY client — the bug class the stubs can't reach. It stays
out of `bin/test` so the offline suite is the inner loop. Env overrides for running
locally without touching real state:
[docs/reference-config.md](docs/reference-config.md#filesystem-locations).

## Where the detail lives

| Area | Read |
|---|---|
| Git as runtime truth, the model/tree, the worktree ⇆ `sb/` session mapping, `session_command` | [explanation-architecture](docs/explanation-architecture.md) |
| Which layer a file belongs to, and the layer test (`test/layers_test.rb`) | [explanation-architecture § Layers](docs/explanation-architecture.md#layers) |
| `install` / `uninstall` / `doctor` / `prune`, the tmux fragment and its five hooks | [explanation-architecture § Install, doctor and prune](docs/explanation-architecture.md#install-doctor-and-prune) |
| Configurable tmux keys (`tmux_keys`) | [explanation-architecture § Configurable tmux keys](docs/explanation-architecture.md#configurable-tmux-keys), [howto-keybindings](docs/howto-keybindings.md) |
| `switchboard sandbox`, `IsolatedServer` | [explanation-architecture § The sandbox](docs/explanation-architecture.md#the-sandbox) |
| `n` → task → ↵ background dispatch, `switchboard new` (same/cross-project), `Creation` records, the setup script, deferred naming | [explanation-background-dispatch](docs/explanation-background-dispatch.md) |
| Per-session visibility, off-screen dormancy, pre-warming, warm broadcasts, recycled pane ids | [explanation-sidebar-lifecycle](docs/explanation-sidebar-lifecycle.md) |
| Hot reload of running sidebars, the resume payload | [explanation-sidebar-lifecycle § Swapping in new code](docs/explanation-sidebar-lifecycle.md#swapping-in-new-code-without-a-restart) |
| Agent-state dots, Claude/Codex hook delivery, the global codex block | [explanation-agent-presence](docs/explanation-agent-presence.md), [§ Inside the global codex block](docs/explanation-agent-presence.md#inside-the-global-codex-block) |
| The rename nudge, the agent-dispatch instruction, completion sounds, bold until viewed, `KeyedMarkerStore` | [explanation-agent-presence § One edge, four consumers](docs/explanation-agent-presence.md#one-edge-four-consumers), [§ The self-naming nudge](docs/explanation-agent-presence.md#the-self-naming-nudge), [§ The agent-dispatch instruction](docs/explanation-agent-presence.md#the-agent-dispatch-instruction) |
| ∞ monitoring + `monitoring notify`, ⇅ remote links + QR, ◷ background work | [explanation-agent-presence § Background monitors](docs/explanation-agent-presence.md#background-monitors-the-), [§ ◷](docs/explanation-agent-presence.md#waiting-on-background-work-the-), [§ ⇅](docs/explanation-agent-presence.md#remote-links-the-) |
| `switchboard delete`, the `Leftovers` inventory, delete receipts | [explanation-architecture § Deleting leaves nothing behind](docs/explanation-architecture.md#deleting-leaves-nothing-behind), [reference-cli](docs/reference-cli.md) |
| Folder projects (no git): markers, `WorkspaceList`, `create --folder`, `has-files` | [explanation-architecture § Folder projects](docs/explanation-architecture.md#folder-projects-the-filesystem-is-the-truth), [howto-folder-projects](docs/howto-folder-projects.md) |
| Workspace names (`Names`), rename that never moves a folder, `switchboard path` / `name` | [explanation-architecture § A rename never moves the folder](docs/explanation-architecture.md#a-rename-never-moves-the-folder), [reference-cli](docs/reference-cli.md) |
| Session-name sync (typing `/rename` into Claude's pane) | [explanation-session-name-sync](docs/explanation-session-name-sync.md) |
| Resuming a workspace's conversation after a restart, and restoring live workspaces at start (`ResumeRecord`, `Resume`, `Restore`, `resume-check`, `resume-all`) | [explanation-agent-presence § Coming back after a restart](docs/explanation-agent-presence.md#coming-back-after-a-restart) |
| Switchboard.app (the frozen launcher in `launcher/`), the Local Network check in `boot` (`LanProbe`), `doctor --lan`, rebuilding the app | [explanation-agent-presence § After a reboot](docs/explanation-agent-presence.md#after-a-reboot-starting-at-login), [reference-release § The launcher](docs/reference-release.md#the-launcher-switchboardapp) |
| Start at login: `LoginItem` (the LaunchAgent), `boot` and its hold, `BootStatus`, the network wait (`NetWait`), the pending ledger, `note-live` | [explanation-agent-presence § After a reboot](docs/explanation-agent-presence.md#after-a-reboot-starting-at-login), [§ Coming back on its own](docs/explanation-agent-presence.md#coming-back-on-its-own) |
| `restart-stale` (typing `/restart` into stale sessions), its Outcomes, the ∞ owner store | [explanation-agent-presence § Restarting stale sessions](docs/explanation-agent-presence.md#restarting-stale-sessions), [reference-cli](docs/reference-cli.md) |
| Folds, full header, width, diff counts, `/` search, `?` overlay, `sidebar_keys`, clicks | [explanation-sidebar-views](docs/explanation-sidebar-views.md) |
| How the sidebar paints: sync-output batches, the line diff (`@painted`), the three writers (`paint_frame`, `paint_untracked`, `write_modes`; `test/sidebar_writer_guard_test.rb`) | [explanation-sidebar-views § How a frame reaches the pane](docs/explanation-sidebar-views.md#how-a-frame-reaches-the-pane), [howto-release § the SSH paint check](docs/howto-release.md#check-a-change-to-how-the-sidebar-paints-over-ssh) |
| `o` / `O` over SSH (`OpenLink`, `Tmux.acting_client`, `Iterm`): the page opens on the machine you're at | [explanation-sidebar-views § Opening a page where you are](docs/explanation-sidebar-views.md#opening-a-page-where-you-are), [howto-keybindings](docs/howto-keybindings.md#open-pages-over-ssh) |
| The home tank (aquarium): `TankSnapshot`, `Tank`, `HomeTank`, the launcher, restarts | [explanation-sidebar-views § The home tank](docs/explanation-sidebar-views.md#the-home-tank-aquarium) |
| Bracketed paste (`PasteFrame`): a paste is never keys, in the tree, a search or a prompt | [reference-sidebar § Pasting](docs/reference-sidebar.md#pasting), [explanation-background-dispatch](docs/explanation-background-dispatch.md) |
| Baked paths (`StablePath`), releases, the update line, `switchboard upgrade` | [explanation-distribution](docs/explanation-distribution.md), [reference-release](docs/reference-release.md) |
| Config keys | [reference-config](docs/reference-config.md) |
| What each sidebar row shows | [reference-sidebar](docs/reference-sidebar.md) |

## Invariants that bite

The ones that broke something before. Each doc above explains why.

- **Git is the source of truth at runtime; the config is only a project registry.**
- **Multi-process state lives on disk, written atomically.** Every window's sidebar is its
  own process, so shared state (dots, bold, folds, width, the config) is files written by
  temp+rename (`KeyedMarkerStore`, `MarkerBlock.atomic_write`). A plain `File.write`
  truncates first, and a peer reading the empty file gets valid empty YAML (zero projects),
  not an error.
- **Never touch the developer's real tmux server** from tests, smoke runs or the sandbox:
  `SandboxTest`, `IsolatedServer`, the ppid-scoped sidebar reap and `SWITCHBOARD_SANDBOX`.
- **Only announcing, on-screen scans ring.** Catch-up and off-screen scans re-baseline
  silently, so a completion is heard once. `warm_reload` is not `reload` with flags.
- **Only the installed binary replaces shared wiring** (the codex block, the reporter;
  `Installer.ownership`, which `install` reads before it touches PATH). Any other binary
  only adds what's missing (`test/shared_wiring_guard_test.rb`), and `HookFile.refresh`
  only updates, never adds or clobbers.
- **The global codex block is consent-only.** Codex writes its trust approvals and its own
  tables inside our markers: carry them, refuse (`:unsafe`) what a line move could change,
  and never advise deleting the block by hand.
- **Undocumented upstream files fail closed** (Claude's sessions file): an unrecognized
  shape is no signal, never a wrong one.
- **A workspace's folder never moves.** Every agent keys its history by the cwd, so rename
  changes only the stored name (`Names`), the branch, the tmux session and Claude's title.
  A name comes from `Worktree#display_name`, never the folder (`test/name_folder_guard_test.rb`),
  and a session belongs to the workspace whose folder it was created in (`#{session_path}`).
- **Dispatch never starts an agent on an un-set-up tree, and never destroys work**: the
  agent starts only through `Creation.authorize_launch`, and rollback removes only what it
  can prove is its own.
- **A login item boot that started the server never exits while it lives** (`Boot#held`):
  macOS 27 ends Switchboard.app's Local Network credit when the app exits.
- **Delete never signals a process outside its tmux session**, forced or not: it names it
  and refuses (`[process-alive]`).
- **A delete leaves nothing:** every per-workspace store is a row in `Leftovers`, which
  delete, doctor and prune all read (`test/leftovers_test.rb`, `test/no_trace_test.rb`).
- **A folder project's sessions are its marked subfolders**: the marker, not the config,
  says what's a session. List workspaces only through `WorkspaceList`
  (`test/git_listing_guard_test.rb`), and never remove a folder session's files unasked.
- **Session-name sync: at most one Enter per session per worker.** Don't add a retry.
- **Hook commands print only JSON or nothing, and exit 0** (`rename-nudge`): a stray byte
  poisons Claude.
- **Switchboard.app is its users' Local Network grant**: change anything in `launcher/`
  (binary or Info.plist) only on purpose, because a changed bundle re-prompts every user,
  and never change its bundle ID (observed on macOS 26.6.2).
- **Cross-version contracts**: a newer sidebar accepts every older resume payload;
  `@sb_reload`, `@sb_reload_failed`, `@sb_caps`, `@sb_folders`, `SIGUSR1`, the reporter's
  `sb-agent-hook <state>` (argv only; any state written verbatim) and the
  `.switchboard-project`/`.switchboard-session` markers (one JSON object each, `v: 1`;
  new keys only) never change meaning; `Creation`
  records stay readable by older launchers. The refusal tokens of `delete`, `add`/`clone`/
  `create` and `remove`, and their exit codes, never change meaning; new ones are only
  added (`test/docs_test.rb`). New `Keymap::ACTIONS` go LAST. A tank shows
  scenery for any `tank-*.json` version it doesn't know; `@sb_tank`, the `sb-tank` title and
  the tank launcher's exit codes (0 regrow, 75 shell) never change meaning. Switchboard.app
  almost never changes, so every Ruby release honours its interface: the argv shape
  `[app, shell, -l, -c, …]`, the `[launcher-spawn-failed]` line with exits 127/126, and the
  `-` fallback (an argv[1] starting with `-` runs `/bin/zsh`). The login item's
  `SWITCHBOARD_LAUNCHER` (`off`) and `SWITCHBOARD_LAUNCHER_ID` keys, and `doctor --lan`'s
  result tokens and exit codes, never change meaning.

## Upstream contracts, last verified

The security monitor ([docs/howto-security-monitor.md](docs/howto-security-monitor.md))
tracks these lines; update them when you re-verify one.

- **Hooks:** last verified live against **Claude Code 2.1.301–2.1.303** and **codex-cli
  0.163.0** (v0.51.1): payload fields, linked-worktree delivery, the nesting-guard env, and
  a silent PermissionRequest hook leaving the prompt to the user. **codex-cli 0.164.0**
  (v0.55.2), **0.165.0** (v0.60.7), **0.167.0** (v0.66.12) and **0.171.0** (v0.80.0) re-passed the real-Codex smoke only: linked-worktree
  delivery, hook ordering, untrusted-block silence. On 0.167.0 an open approval held
  `waiting` with no later hook overwriting it (checked live).
- **Codex is global:** Codex (verified 0.142 through 0.171) doesn't load a *linked*
  worktree's own hooks, so switchboard writes one `[hooks]` block into
  `~/.codex/config.toml`. An empty `CODEX_HOME` means `~/.codex` to Codex (checked live on
  0.167.0) and to us.
- **⇅ remote link** (`bridgeSessionId`, `procStart` in `~/.claude/sessions/<pid>.json`):
  verified live on Claude Code 2.1.308 (`doctor`'s canary still clean on 2.1.319).
- **◷ sessions-file `status`:** last verified live against **Claude Code 2.1.308–2.1.310**
  (v0.56.0), re-checked live on 2.1.311–2.1.312, 2.1.314, 2.1.316, 2.1.318 and 2.1.319 (a background
  agent's hand-off held its chime). Its `waiting` status (an open permission dialog, which a
  subagent's hook can't overwrite; idle within a second of an Esc) verified live on
  2.1.327. Answering a dialog (a permission prompt or AskUserQuestion) flips `waiting` →
  `busy` ~100ms later and holds it while the approved tool runs, a background subagent's
  too; an open AskUserQuestion reads `waiting` (`waitingFor: input needed`); no other status is
  written while a dialog is open; `statusUpdatedAt` moves only on a change; session `waiting` lands ~100ms before the
  `PermissionRequest` hook runs; the ~6s `permission_prompt` Notification fires only while
  the dialog is open; no hook fires on the decision: verified live on 2.1.337.
- **History is keyed by the cwd** (why rename never moves a folder): Claude stores
  transcripts under its encoded real cwd, and `codex resume` filters by the recorded real
  cwd; both read it with `getcwd`, so a symlinked launch path keys by the target. Verified
  live on Claude Code 2.1.322 and the installed codex-cli (2026-11-10).
- **`/restart`** (restart-stale): re-execs in place (same pid and `procStart`, `version`
  moves within seconds, `SessionStart` source `startup` or `resume`, no `SessionEnd`; a session with a
  conversation reports `resume` and keeps its `session_id`, an empty one `startup` with a new id,
  checked live on 2.1.337), refuses while
  Remote Control is connected, and the command list highlights the exact match first.
  `/remote-control` on a connected session opens a menu (Disconnect this session / Show QR
  code / Continue, the cursor on Continue, status `waiting` while open) and on a
  disconnected one reconnects at once with a new bridge id. Verified live on Claude Code
  2.1.335 → 2.1.337. Since 2.1.341 the menu's footer is lowercase (`↑/↓ to navigate · enter
  to select · esc to close`), its heading, options and cursor unchanged (checked live on
  2.1.346, 2026-12-13).
- **Resume** (`ResumeRecord`): `claude --resume <id> '<prompt>'` and `codex resume <id> <flags>
  '<prompt>'` reopen a killed conversation and deliver the prompt; `--remote-control` goes
  BEFORE `--resume` (its optional name swallows a following prompt). Claude's SessionEnd
  reason is `other` for a killed pane, tmux server or SIGTERM, and `prompt_input_exit` for
  `/exit`, Ctrl-D, Ctrl-C twice, `resume` for the conversation a `/resume` leaves (then SessionStart
  source `resume` for the one it opens; checked live on 2.1.337, 2026-12-06); Codex sends SessionEnd (`other`) for `/quit`, Ctrl-C, Ctrl-D,
  none on a kill or SIGTERM, and none for `/quit` of a resumed, never-prompted session. Codex's
  SessionStart fires at the first prompt. A session resumed with `--remote-control` is reachable
  from the phone (same bridge id). Verified live on Claude Code 2.1.337 and codex-cli 0.174.0
  (2026-12-06).
- **Opening a page over SSH** (`OpenLink`): iTerm2 opens a URL on its own machine for `OSC 1337 ;
  OpenURL=:<base64> BEL`, asking once per host ("Never allow" covers every host) and never replying;
  `load-buffer -w -t <client>` reaches the laptop's clipboard and exits 0 even when it sends
  nothing; `display-message` freezes its client's panes unless `-C` (tmux 3.6+); a control-mode
  client's keys don't move `client_activity`. The code and the copy verified live on iTerm2 3.7.9
  over macOS sshd with tmux 3.8a (2026-12-16). `gh` 2.107.0: no PR starts `no pull requests found`
  on stderr, and a bad or missing login mentions `gh auth login`.
- **Folder trust** (folder projects): trusting a parent folder covers its new child
  folders, hooked or not, and hooks and `--continue` work there; trusting one child doesn't
  cover its sibling; `claude /exit` exits once its trust question is answered; the answer
  is `projects[<path>].hasTrustDialogAccepted` in `.claude.json`: verified live on Claude
  Code 2.1.337. codex-cli 0.173.0 shows no trust dialog in a non-git folder, its global
  hooks fire there, and `codex resume --last` filters by cwd (checked live, 2026-12-04).
- **Local Network permission** (Switchboard.app): launchd running an app's executable
  directly makes it the responsible app, ad-hoc signing is accepted, and a tmux server
  started under it keeps the permission after the app exits (macOS 26 only) and across a reboot. The
  permission follows the executable's LC_UUIDs and Info.plist: a rebuild is asked about
  again, even with the same bundle ID, while a re-sign or a new path isn't. A prompt is raised
  only while the app is alive, then waits on screen indefinitely (one per binary, however
  often it relaunches), and an answer reaches running servers; switching a denied app off
  and on in Settings doesn't reach a running server. The default gateway is exempt; with VM
  bridges present an offline mDNS send returns 0; an unanswered folder prompt blocks the
  listing call. Verified live on macOS 26.6.2 (2026-12-07). The released v0.96.0 launcher,
  across three reboots: a launcher-started server reaches the LAN with no new prompt, a
  `--no-launcher` item's server is refused (errno 65), and a login with no network boots
  (`lan` offline) and reaches the LAN once Wi-Fi returns (2026-12-07). **macOS 27.2.1
  (26B131) changed this**: the credit lasts only while the app lives. When it exits, the server,
  its panes and new windows become responsible for themselves and are refused (errno 65), even
  processes started while it lived; tmux 3.8a doesn't disclaim (imports only fork/forkpty/
  setsid). So boot holds the app open beside the server it started (`switchboard-hold`, a `tmux
  wait-for` client), which kept a server sending; a bootout ends that server's access for good
  and leaves it running (checked live with a LaunchAgent, 2026-12-14). The released v0.97.2,
  after a real login start: the hold runs beside the server, and the server reaches the LAN
  (`doctor --lan` sent; 2026-12-14).
- **launchd and tmux at login** (start at login): a RunAtLoad LaunchAgent runs at
  `bootstrap`; the tmux server it starts daemonizes and outlives the job and a later `bootout`;
  it isn't throttled (same priority as a terminal-started server); through `zsh -l -c` its panes
  get Homebrew's `PATH`, the launchd `SSH_AUTH_SOCK`, and (interactive panes) `.zshrc`.
  tmux 3.8 fires `session-closed` for a hand `kill-session`, none on SIGTERM, and on
  `kill-server` too late for a hook to reach the server. Verified live on macOS 26 (Darwin 25.6),
  tmux 3.8 (2026-12-06).
- **Session-name sync** (Claude's screen and `/rename`): pinned by real 2.1.310 captures in
  `test/fixtures/session_name` and confirmed live on 2.1.312, 2.1.314, 2.1.316, 2.1.318 and 2.1.319
  (the sidebar's `r`, the pane in view).

## Conventions

- Docs carry no issue or PR numbers. In code comments and `TODOS.md`, numbers from before
  v0.50.0 refer to the private `switchboard-archive` repo. The public tracker restarted from
  one, so such a number can also name an unrelated public issue.
- Every file starts with `# frozen_string_literal: true`.
- Stateless helpers are `module_function` modules (`ClaudeHook`, `CodexHook`,
  `MarkerBlock`, `Tmux`, `Installer`, …); only `Model`, `Config`, `Sidebar` (with its
  `Edges`, `UpdateCue`, `Reloader`, `Search` and `PasteFrame` collaborators), `AgentState` and the
  tank's `Tank::Model`, `Runner` and `Renderer` are classes (they hold state).
- One stateful class may split across **concern files** when it outgrows a
  single one (`Sidebar` + `lib/switchboard/sidebar/*`): nested modules
  `include`d into the class, state ownership staying in the class; a cohesive
  state-owning cluster becomes a collaborator class instead (`Sidebar::Edges`).
  The load-order rule that keeps it safe: a file's constant initializers only
  reference same-file constants, and the parts are required at the BOTTOM of
  the core file. Genuinely stateless pieces remain `module_function`.
- All shell-outs escape args with `Shellwords` and swallow stderr; failures
  degrade gracefully (return `[]`/`{}`/`nil`) rather than crash the UI.
- Code is meant to be self-documenting; the existing comments explain *why* a
  non-obvious thing is done (the re-exec, the TTL, the capture-hash). Match that
  density — terse, only where the reason isn't on the surface.
- Formal implementation plans live in `thoughts/` (one markdown file per effort,
  e.g. `thoughts/126-sandbox-command.md`). The directory is **gitignored** — plans
  are local working notes, drafted before the code and reviewed there, never
  committed.
