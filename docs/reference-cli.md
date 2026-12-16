# Reference: the `switchboard` command

Every subcommand switchboard dispatches, its arguments, and what it does. The
binary is installed on PATH as both `switchboard` and the short alias `sb` (use
either). Run it from a clone as `bin/switchboard`.

Bare `switchboard` is context-aware: from a plain shell it bootstraps and
attaches the home session; inside tmux it toggles the sidebar. Everything else is
the config/worktree-management surface.

> Dispatch lives in `lib/switchboard/cli.rb`. An unknown subcommand prints the
> help and exits non-zero.

---

## User commands

### `switchboard`
Start or reach switchboard. Outside tmux: bootstrap + attach the home session
(`sb/home`). Inside tmux: toggle the sidebar (summon + focus when hidden, dismiss
session-wide when visible). The single command to launch from anywhere.

### `switchboard home`
Attach the persistent home session explicitly. Home maps to no worktree (it lives
in `$HOME`), carries its own sidebar, and is the stable launch + settings base.
When its sidebar starts, it also prunes orphaned `sb/` sessions unless `prune_on_launch: false`.

### `switchboard install [--at-login] [--no-tmux] [--print-tmux] [--tmux-conf PATH] [--codex-hooks] [--no-codex-hooks]`
Stand switchboard up from a fresh clone or a Homebrew install. Idempotent. Every flag is
checked first: one it doesn't know stops it with `[unknown-flag]` (exit 2) before anything
changes. Five steps:

1. Symlink `switchboard` (and the `sb` alias) into `~/.local/bin` (or
   `$SWITCHBOARD_BIN_DIR`). Skipped under Homebrew, which already put both on
   your PATH (reported as `on PATH via Homebrew`).
2. Add one marker-delimited line to the tmux.conf tmux actually loads, sourcing
   the self-locating `switchboard.tmux` fragment (binds the keys + sets the hooks).
3. Scaffold an annotated starter config if none exists.
4. Offer to install the global **Codex** agent-state hooks — a marker-delimited
   `[hooks]` block in `~/.codex/config.toml` (codex can't discover project-local
   hooks in linked worktrees, so its hooks are global, not per-worktree). Prompts
   for consent; default no on a non-tty. After installing, run `/hooks` in codex
   once to trust them (or start codex with `--dangerously-bypass-hook-trust`).
   If the block is already there, it's re-ensured without a prompt, and only when
   install runs as the `switchboard` on your PATH (judged before install links
   itself there); any other binary leaves it alone and says which binary is
   installed. A checkout doesn't add a first block while another install owns the
   command: it prints that install's command instead. Tables codex
   itself wrote inside the block (`[desktop]`, `[plugins."…"]`, …) are moved,
   unchanged and in order, to just above it, and your `/hooks` approvals are kept.
5. Update the Claude hooks in existing worktrees that already have them, as
   `switchboard upgrade` does (only when run as the `switchboard` on your PATH,
   judged before install links itself there).

| Flag | Effect |
|------|--------|
| `--no-tmux` | Skip the tmux.conf edit; the other steps still run. |
| `--print-tmux` | Print the tmux line instead of writing it. |
| `--tmux-conf PATH` | Target a specific tmux.conf instead of the auto-detected one. |
| `--codex-hooks` | Install the global codex hooks block without prompting. Does nothing if codex isn't on PATH and `~/.codex` (or `$CODEX_HOME`) doesn't exist. |
| `--no-codex-hooks` | Skip the codex step entirely (no prompt). An existing block is left untouched, not re-ensured. |

If a codex write is attempted and refused or fails (your own `[hooks]` outside the
block, a block switchboard can't rewrite safely, codex writing the file mid-install,
a file it can't read or write, a reporter script it can't write, or a first block
asked of a checkout while another install owns the command),
the other steps still run, the closing line reads `Done, except the codex hooks
(✗ above)`, and `install` exits 1. The ✗ line says what to fix.

If `config.yml` won't parse, or parses to something that isn't a map of settings,
`install` prints the parse error instead of refreshing your worktrees' hooks (it can't
list the projects), the closing line reads `Done, except the config (✗ above)`, and it
exits 1.

Backs up the target tmux.conf (and `~/.codex/config.toml`) to `.bak` before its
first edit. See [How-to: keybindings](howto-keybindings.md) for the wiring it
installs.

Under Homebrew, every path it writes uses the stable `<prefix>/opt/switchboard`
link rather than the versioned `Cellar` folder, so the wiring survives
`brew upgrade` + `brew cleanup` (see
[Explanation: distribution](explanation-distribution.md)).

`--at-login` also turns on [start at login](#switchboard-login-item-onoffstatus), exactly as
`switchboard login-item on` does, after the other steps. Run it over an existing install to add
just that. If start at login is refused (not macOS, not the Homebrew install), the rest of the
install still completes and it exits 1. `--at-login --no-launcher` is `login-item on
--no-launcher`; `--no-launcher` on its own is refused with `[unknown-flag]` before anything
changes.

### `switchboard upgrade`
Update switchboard and bring the setup up to date. First it checks for a newer
version: the newest release tag on GitHub for a Homebrew install, the upstream branch
for a clone. Then, if there is one, or it can't tell (a `--HEAD` install, offline, a
branch with no upstream):

1. Fetches it: `brew update` + `brew upgrade switchboard` (Homebrew), `brew upgrade
   --fetch-HEAD switchboard` (a `--HEAD` install), or `git fetch` + `git merge
   --no-overwrite-ignore --ff-only @{upstream}` (a clone; refused while tracked files
   have uncommitted changes, and git itself refuses an update that would overwrite an
   untracked or ignored file).
2. Hands off to the new binary, which:
   - refreshes the agent-state reporter script;
   - updates the Claude hooks in every worktree of the configured projects that
     already has them, when the hooks differ from this version's. It never adds hooks
     where there are none. A file Claude changed mid-update is skipped and reported, and
     so is a broken (unparseable) settings file holding switchboard's hooks, with the
     specific reason;
   - re-ensures the global codex block if it's installed (never adds one);
   - runs `switchboard.tmux` in the running tmux server, from any shell, when your
     tmux.conf sources this install;
   - reloads every running sidebar (only when the running binary is the `switchboard`
     on your PATH), like `switchboard reload-sidebars`, and prints what it reached;
   - rewrites and reloads the [login item](#switchboard-login-item-onoffstatus) when it's
     out of date: a new binary, the old shape without Switchboard.app, a launcher whose bytes
     changed, or a registration launchd holds that differs from the file. It keeps the
     shell, settings and any opt-out the item was written with. Only the Homebrew install's
     own `switchboard` does this. Moving onto Switchboard.app prints a note: allow
     "Switchboard" if macOS asks now (the prompt is on the Mac's own screen). A reload that
     fails prints `[login-item-load-failed]` on stderr and the upgrade exits 1; rerunning
     `switchboard upgrade` or `switchboard login-item on` finishes it.

   The first three run only when the running binary is the `switchboard` on your PATH,
   because the hooks and the reporter call back into whichever binary wrote them; from
   any other copy (a clone's `bin/switchboard`, say) the worktree hooks are skipped with
   a note, a missing reporter is added, and an existing reporter and the codex block are
   left as they are.

Already current, it prints `switchboard X is up to date` and exits 0, unless the setup
is stale (old worktree hooks, hook slots or the toggle key not live, a `tmux_keys`
change made by editing `config.yml` by hand, an old or missing reporter, or an old
codex block, or a login item to rewrite), in which case it runs step 2, except the sidebar reload, which needs new code
(under Homebrew each sidebar notices the new install itself; otherwise run
`switchboard reload-sidebars`). If `config.yml` won't parse, it finishes
whatever setup doesn't need the config, then prints the parse error and exits 1 rather
than reporting "up to date". Exits 1 if a fetch or setup step fails,
and also when `brew update` failed and nothing was upgraded (Homebrew may not have the
newest release, so it says so instead of "nothing newer"). A `brew update` failure is
only a note when the upgrade still lands.
A release tag Homebrew doesn't have yet is reported, not treated as an error, and so is
a fetch that brought nothing new ("Homebrew has nothing newer", "already the newest
commit on your branch"); as when already current, a stale setup still gets step 2.

### `switchboard uninstall [--tmux-conf PATH]`
Reverse `install`: remove both symlinks (under Homebrew it leaves PATH to
`brew uninstall switchboard` and says so), the tmux marker block, the bound keys,
the five hook slots, the `@switchboard-*` tmux options (in a running server too: a
binding switchboard displaced comes back, and one you've made on the key since stays),
the global codex `[hooks]` block from `~/.codex/config.toml`
if present, and the [login item](#switchboard-login-item-onoffstatus). Your config and agent
state are left untouched. An argument it doesn't know stops it with `[unknown-flag]` (exit 2)
before anything is removed; to turn off only start at login, use `switchboard login-item off`.

The codex block goes **first**. Only switchboard's part of it is removed: tables
codex wrote inside it, and `/hooks` approvals for other hook files, stay (moved to
just above where the block was). If the block can't be removed safely, or codex
rewrites the file mid-run, `uninstall` stops before removing anything else and
exits 1; fix what the ✗ line names, then re-run it. If the removal itself fails to
write (or the codex config turns unreadable mid-run), the rest of the uninstall still runs, the
closing line reads `Done, except the codex hooks (✗ above)`, and it exits 1.

### `switchboard login-item on|off|status`
Start switchboard at login (macOS, Homebrew install), so that after a reboot everything that
was running comes back with nobody at the keyboard. The how and why:
[After a reboot](explanation-agent-presence.md#after-a-reboot-starting-at-login); setting it
up: [How-to: install and upgrade](howto-install-and-upgrade.md#start-switchboard-at-login).

- **`on`** writes `~/Library/LaunchAgents/com.github.wvmitchell.switchboard.plist` and loads
  it, which runs [`boot`](#switchboard-boot) once at once (a no-op while switchboard is
  running). The item starts `boot` through Switchboard.app, a small frozen launcher, and then
  your login shell, so the sessions it starts can reach your local network (see
  [After a reboot](explanation-agent-presence.md#after-a-reboot-starting-at-login)). The first
  time, macOS asks to let "Switchboard" find devices on your local network; the prompt is on
  the Mac's own screen and waits there until it's answered. The item starts `boot` through your login shell, with the variables switchboard
  reads captured from the shell you ran it in (`XDG_*`, `SWITCHBOARD_CONFIG`, `CLAUDE_CONFIG_DIR`,
  `CODEX_HOME`, `TMUX_TMPDIR`, proxies) and your `PATH` minus anything inside a project or a
  temporary folder, which it names. It warns when your login shell doesn't finish starting
  within ten seconds without a terminal, since that would hang every login. Re-running it with
  nothing changed does nothing; run it again after changing those variables. When it writes
  the item, it prints what else macOS needs for a power cut, and ends with "Check it with
  `switchboard doctor`". With no login session (over ssh), it writes the item for your next
  login. Only the installed `switchboard` writes it.

  After loading, it waits (up to 45 seconds) for this launch's `boot` and says how it went:
  `running in the background; run switchboard to attach`, or that a tmux server was already
  running, so its sessions keep whatever Local Network access that server has, each with the
  Local Network check's result (allowed, refused in the tmux server, undecided after 15s, or
  not checked while offline). A reload ends the access of a server the item started earlier
  (see [`switchboard boot`](#switchboard-boot)), so after one the result usually reads refused
  until your next login.
  A failed start prints `[boot-failed]` and exits 1; at the deadline it says it's still
  starting (perhaps waiting on the prompt) and exits 0. It says "already on" only when the
  file, the job launchd has loaded and the last start all agree; otherwise it reloads. When
  the loaded item is holding the running tmux server, it first prints that reloading ends
  that server's Local Network access until your next login, then reloads anyway: you asked.
- **`on --no-launcher`** writes the item without Switchboard.app, for a Mac whose policy won't
  allow an ad-hoc signed app in the login chain. Sessions started at login then can't reach
  the local network. A plain `on` keeps this choice, and so does `upgrade`;
  **`on --launcher`** opts back in. Giving both is refused with `[unknown-flag]`.
- **`off`** unloads and removes the item, `boot.json` and `boot.log`, and nothing else. Any
  `switchboard` can run it.
- **`status`** (or no argument) prints one line: on, on but not loaded yet, switched off in
  System Settings, or off; how it starts (through Switchboard.app with Local Network access,
  today's shape that `switchboard upgrade` moves onto Switchboard.app, opted out, or with the
  app missing and the reinstall to run); and the last start at login's result.

`switchboard upgrade` points an existing item at the new version's binary, keeping what
`on` captured. It reloads the item only when nothing depends on the loaded copy: while the
item is holding the running tmux server (see [`switchboard boot`](#switchboard-boot)), it
writes the file, says it loads at your next login, and leaves the running job alone, since a
reload would end that server's Local Network access. `doctor` then shows the file as waiting
for your next login, not as a broken registration. `switchboard uninstall` removes it. Before `brew uninstall`, run
`switchboard login-item off` (or `switchboard uninstall`): Homebrew can't remove it.

### `switchboard boot`
Start switchboard without attaching a terminal: the tmux server, the home session (sized
200×50, since no terminal sizes it), and a restore of whatever was running before, which
waits for the network as long as it takes. It hands the restore off before home's sidebar
starts, so the sidebar finds it already running. The login item runs this; you can too, over
ssh. On a running switchboard it changes nothing, except to start a pending restore. One line
on stdout:

```
switchboard started; bringing back what was running (it waits for the network first)
switchboard is already running; nothing to bring back
```

It never prompts. Exits 0, or 1 with `[boot-failed]` when tmux is missing or home or its
sidebar didn't come up. Its result goes to `boot.json` for `doctor`, and the login item's
output to `boot.log` (see
[Filesystem locations](reference-config.md#filesystem-locations)).

Started by a login item that runs through Switchboard.app, `boot` first checks Local Network
by sending one mDNS query from the Mac's Wi-Fi or Ethernet interface, before it starts the
tmux server, so the server is born after the answer. While macOS is still asking (or has
been told no; the two look alike) it retries for up to 15 seconds, then carries on; it never
stops `boot`. It logs one line to `boot.log`, below. Once the server is up it asks again from
inside the server (as [`doctor --lan`](#doctor---lan) does), and logs a second line when the
server's answer changes the result: `refused` when the server's packet was refused though
`boot`'s own got through, `allowed` when a late answer let the server's through. A `boot` you
run by hand doesn't check.

When that login item `boot` started the tmux server itself, it then doesn't exit (whatever
its result: a restore or sidebar that didn't come up still leaves a server to hold): it becomes a
small shell (`switchboard-hold`) that waits until the server exits, because macOS 27 gives the
server Switchboard.app's Local Network access only while the app runs, and the app runs as long
as `boot` does. The login item therefore shows as running for as long as its server, and exits
0 when the server does or when it's stopped. Stopping it (`login-item off`, a reload,
`launchctl bootout`) ends that server's access until the login item starts the server again.
`boot.json` records the hold's pid as `hold` and the launcher's as `launcher`. The second
check's answer is in `boot.json` before its final outcome, so `login-item on` reports it.

#### Local Network check results

Each is one line in `boot.log`, `[lan-<result>] what; waited Ns, errno E; fix: …`. They're
outcomes, not refusals: none changes `boot`'s exit code.

#### lan-check: allowed
`[lan-allowed]`. macOS lets Switchboard reach the local network; the sessions this `boot` starts can too.

#### lan-check: refused
`[lan-refused]`, logged after the server is up. `boot`'s own query got through, but one sent from inside the tmux server was refused with errno 65, so the sessions can't reach the local network. Usually that's a server the login item didn't start this time: one already running, whose access is that of whatever started it (a terminal app, or an earlier login item start whose hold has since been stopped). Fix: run `switchboard doctor --lan`, which leads with the cause it can prove.

#### lan-check: undecided
`[lan-undecided]`. After 15 seconds the query was still refused: the prompt is waiting on the Mac's screen, or "Don't Allow" was chosen. Fix: answer the prompt on the Mac's own screen (an answer reaches running sessions too). If there's none, switch Switchboard off and on in System Settings > Privacy & Security > Local Network (it can show on while denied); that applies from the next start of the tmux server, so log out and in, or restart tmux when nothing in it needs to keep running. Then check with `switchboard doctor --lan`. A deliberate "Don't Allow" costs these 15 seconds at every login; `login-item on --no-launcher` stops it.

#### lan-check: offline
`[lan-offline]`. The Mac had no Wi-Fi or Ethernet address yet, so nothing was sent and nothing checked. Fix: once the network is up, run `switchboard doctor --lan`; if it reports a refused packet, see [undecided](#lan-check-undecided).

#### lan-check: unchecked
`[lan-unchecked]`. The query failed some other way (the line names the errno). Fix: run `switchboard doctor --lan` to check again.

#### Refusals of start at login

Every failure of `install --at-login`, `login-item`, `boot` and `resume-all`'s network wait is
one stderr line in `delete`'s shape, `[token] what; changed: what changed; fix: what to do`,
and points here.

#### start-at-login: unknown-flag
`[unknown-flag]`, exit 2. `install`, `uninstall`, `login-item`, `boot` or `resume-all` got an argument it doesn't take. Nothing changed. Fix: the usage the line shows. An older `switchboard` doesn't know `login-item`, and says so without changing anything: upgrade first.

#### start-at-login: login-item-macos-only
`[login-item-macos-only]`, exit 1. Start at login uses launchd. The rest of `install` completed. Fix: drop `--at-login`.

#### start-at-login: login-item-homebrew-only
`[login-item-homebrew-only]`, exit 1. A clone install is the contributor path; the login item needs the binary Homebrew keeps at a stable path. Fix: `brew install wvmitchell/switchboard/switchboard`, then `switchboard install --at-login`.

#### start-at-login: login-item-not-installed-bin
`[login-item-not-installed-bin]`, exit 1. Run from a checkout (or a sandbox), not the `switchboard` your shell runs. Fix: run it from a plain shell.

#### start-at-login: login-item-disabled
`[login-item-disabled]`, exit 1. The item is switched off in System Settings > General > Login Items, and switchboard won't switch it back on for you. Fix: switch it on there, then rerun `switchboard login-item on`.

#### start-at-login: login-item-write-failed
`[login-item-write-failed]`, exit 1. The plist or its log folder couldn't be written; the line names the path and the error. Fix: that folder's permissions, then rerun.

#### start-at-login: login-item-load-failed
`[login-item-load-failed]`, exit 1. `launchctl bootstrap` failed in a login session; the line quotes launchctl. The item is written and loads at your next login. Fix: rerun `switchboard login-item on`, or log out and back in.

#### start-at-login: boot-failed
`[boot-failed]`, exit 1. `boot` couldn't find tmux, or couldn't bring up home or its sidebar; or, after `login-item on`, home came up but the restore didn't start. Fix: check `switchboard doctor`, then rerun `switchboard login-item on`, which reruns it through launchd (for an item without Switchboard.app, `switchboard boot` does the same). A `boot` run by hand starts tmux under your terminal, outside Switchboard.app, so its sessions get the terminal's Local Network access, not Switchboard's.

#### start-at-login: launcher-spawn-failed
`[launcher-spawn-failed]`, exit 127. Switchboard.app couldn't start the login shell (126 instead of 127 when it was found but couldn't be run); the line is in `boot.log`, and `switchboard doctor` turns it into the current fix. Nothing past the launcher ran, and the next login tries again. Fix: `switchboard login-item on`, which reruns it; if a policy blocks the launcher itself, `switchboard login-item on --no-launcher`. zsh also exits 127 when it can't find `switchboard`; doctor names the launcher only when this line is in the log.

#### start-at-login: launcher-missing
`[launcher-missing]`, exit 0. Switchboard.app is missing from the install, so `login-item on` wrote the item in today's shape, and sessions started at login can't reach your local network. The next `switchboard upgrade` moves it onto Switchboard.app once the app is back. Fix: `brew reinstall wvmitchell/switchboard/switchboard`, then `switchboard login-item on`.

#### start-at-login: restore-network-timeout
`[restore-network-timeout]`, exit 1. `resume-all` by hand waited about two minutes and some agents' providers still didn't answer. Those workspaces stay pending. Fix: rerun `switchboard resume-all` once online, or with `--no-wait` to restore now.

### `switchboard init`
Create an empty (annotated) config if none exists. No-op with a message if one
already exists. `install` runs this for you. Add your first project with `a` in
the sidebar or `switchboard add`.

### `switchboard config` (alias: `edit`)
Open `config.yml` in `$EDITOR` in the current terminal, scaffolding a stub first
so there's always a real file. On exit, re-applies `tmux_keys` immediately if
you're inside tmux. The sidebar's `e` does the same but in a dedicated pane beside
the home tree.

### `switchboard add <name> <path> [base-ref]`
Register an existing local git repo. `name` is the display/session name; `path`
is the repo working dir; `base-ref` (optional) overrides the global `base` for
that project. The repo on disk is untouched. Refuses if the path isn't a git repo
or the name is taken. Adding the same repo under the same name again is not an error: it
prints `ok, <name> is already registered` and exits 0 (a different `base-ref` is refused,
since it would silently change the project).

A folder holding a `.switchboard-project` marker (a folder project that `remove` left on
disk) is re-added as a folder project, and then the name is optional: `switchboard add
<path>` names it after its folder. A path inside a registered folder project is refused.

Every way of registering a project (`add`, `clone`, `create`) refuses a name that would
share a folder with a registered project (names that differ only in case, on a disk that
ignores case) or the same `sb/<name>/` session prefix (`app.dev` and `app-dev`), and one
whose folder under `worktree_root` is an unregistered folder project, printing the `add`
that re-adds it.

Every refusal is one stderr line in the same shape as `delete`'s,
`[token] <what>; changed: <none or what>; fix: <what to do> (reference-cli.md#register-<token>)`,
and the exit code says which kind it is: see [Refusals of add, clone and create](#refusals-of-add-clone-and-create).

### `switchboard remove <name>` (alias: `rm`)
Unregister a project from the config. The repo and its worktrees on disk stay;
re-add it any time. Unlike the sidebar's `d`, it does not tear down sessions, and `prune`
leaves them alone once the project is unregistered (unless another project's name maps to
the same `sb/<name>/` prefix). To close them, re-add the project and press `d` on its
header; `quit` closes them too, along with every other project's sessions.

A refusal is one stderr line, `[token] <what>; changed: none; fix: <what to do>
(reference-cli.md#remove-<token>)`:

| Token | Exit |
|---|---|
| [`[not-found]`](#remove-not-found) | 1 |
| [`[usage]`](#remove-usage) | 64 |
| [`[remove-failed]`](#remove-remove-failed) | 70 |

#### remove: not-found
`[not-found]`, exit 1. No project by that name. Fix: check `switchboard projects`; to delete a workspace rather than a project, `switchboard delete <name>`.

#### remove: usage
`[usage]`, exit 64. No name, a blank one, or an argument it doesn't take (an option such as `--dry-run` is never ignored). Nothing changed. Fix: `switchboard remove <name>`.

#### remove: remove-failed
`[remove-failed]`, exit 70. The config couldn't be written (a full disk or a read-only config, say), so the project is still registered. Fix: fix what the message names, then retry.

### `switchboard clone <git-url> [name]`
Clone a repo under `projects_root`, then register it. `name` defaults to the
URL's basename (`git@host:org/repo.git` → `repo`), and must be letters, digits, `.`, `_`
and `-` (not starting with `.` or `-`), so the clone always lands directly in
`projects_root`. Refuses if the name is taken or the destination exists. If the clone
fails, the folder it started is removed, and the refusal quotes git's reason with any
password and every query value in a URL masked as `***`. A repository that commits a
`.switchboard-project` marker is refused rather than registered as a folder project; the
clone stays on disk, and the refusal says so.

### `switchboard create [--folder] <name>`
Create a brand-new empty repo under `projects_root`, then register it. It starts with an
empty initial commit, so `n` works in it right away. Refuses if the name is taken, the
destination exists, or the name has anything but letters, digits, `.`, `_` and `-` (or
starts with `.`).

Running the same `create` again (the same name, already registered there) is not an
error: it prints `ok, <name> is already registered` and exits 0, so a script can make
sure a project exists before using it. `switchboard new` is different: every run starts
another workspace.

With `--folder` (before or after the name) it makes a folder project instead: a folder
`<worktree_root>/<name>` holding a `.switchboard-project` marker, registered with
`kind: folder`. Its sessions are its subfolders, made by `n` or `switchboard new`; the
first one asks Claude's trust question for the whole project
([Trust the folder once](howto-folder-projects.md#trust-the-folder-once-in-claude)). It
refuses while any running sidebar is on a release from before folder projects (run
`switchboard reload-sidebars`), and refuses a folder that already exists, pointing at
`add` when that folder is a folder project. The same `create --folder` again succeeds
while the project and its marker are still there; if the marker is gone it refuses
`[project-unmarked]`. See [Run agents with no repo](howto-folder-projects.md).

#### Refusals of add, clone and create

Each is one stderr line, `[token] <what>; changed: <none or what>; fix: <what to do>
(reference-cli.md#register-<token>)`, with control characters escaped as in `delete`.
The exit codes follow `delete`'s classes: 1 is a name or path you can change, 4 is a
rule or a state that something else (or a human) must settle first, 70 is a failure, and
64 is usage. A token never changes meaning; new ones are only added.

| Token | Exit |
|---|---|
| [`[exists]`](#register-exists) | 1 |
| [`[name-collision]`](#register-name-collision) | 1 |
| [`[invalid-name]`](#register-invalid-name) | 1 |
| [`[not-a-repo]`](#register-not-a-repo) | 1 |
| [`[marked-folder]`](#register-marked-folder) | 4 |
| [`[inside-folder-project]`](#register-inside-folder-project) | 4 |
| [`[holds-project]`](#register-holds-project) | 4 |
| [`[old-sidebars]`](#register-old-sidebars) | 4 |
| [`[tmux-unknown]`](#register-tmux-unknown) | 4 |
| [`[project-unmarked]`](#register-project-unmarked) | 4 |
| [`[create-failed]`](#register-create-failed) | 70 |
| [`[clone-failed]`](#register-clone-failed) | 70 |
| [`[usage]`](#register-usage) | 64 |

##### register: exists
`[exists]`, exit 1. The name is already a project (another path, another kind, or another base ref), or the folder it would make already exists. Fix: pick another name, or register the existing folder with `switchboard add`.

##### register: name-collision
`[name-collision]`, exit 1. The name differs from a registered project's but would share its folder (names that differ only in case, on a disk that ignores case) or its `sb/<name>/` session prefix. Fix: pick another name.

##### register: invalid-name
`[invalid-name]`, exit 1. The name has something other than letters, digits, `.`, `_` and `-`, starts with `.` or `-`, or can't be derived from the URL. Fix: pick another name.

##### register: not-a-repo
`[not-a-repo]`, exit 1. `add` was given a path that isn't in a git repo. Fix: pass the path of a git checkout.

##### register: marked-folder
`[marked-folder]`, exit 4. A folder project that isn't registered is in the way: the folder this name would use, a folder around the path, or (for `clone`) the cloned repo itself. Fix: the `switchboard add` the message names re-adds it; for a clone, ask a human.

##### register: inside-folder-project
`[inside-folder-project]`, exit 4. The path is inside a registered folder project, whose subfolders are its sessions. Fix: make sessions with `n` or `switchboard new <project>`, or pick a folder outside it.

##### register: holds-project
`[holds-project]`, exit 4. The folder project would hold a registered project. Fix: pick a folder that holds no project.

##### register: old-sidebars
`[old-sidebars]`, exit 4. A running sidebar is on a release from before folder projects and would misread one. Fix: `switchboard reload-sidebars`, then retry.

##### register: tmux-unknown
`[tmux-unknown]`, exit 4. tmux couldn't be asked which sidebars run (it didn't answer, or isn't on this PATH), so a folder project isn't made. Nothing changed. Fix: check tmux is installed and on PATH, and `tmux ls` answers, then retry.

##### register: project-unmarked
`[project-unmarked]`, exit 4. The folder project is registered, but its folder has lost its `.switchboard-project` marker. Fix: run `switchboard doctor` and follow its fix for that project.

##### register: create-failed
`[create-failed]`, exit 70. Making the folder, its marker, or the repo failed, or the config couldn't be locked or written (a full disk or a read-only config, say); the message says why, and `changed:` names anything left behind. Fix: fix what the message names, then retry.

##### register: clone-failed
`[clone-failed]`, exit 70. git couldn't clone; the message quotes git's reason with credentials masked, and `changed:` says whether a partial clone was left. Fix: fix what git said (the URL, access, the network), then retry.

##### register: usage
`[usage]`, exit 64. A name or path is missing, or there's an argument the command doesn't take (an option it doesn't know is never read as a name). Nothing changed. Fix: the usage the line shows.

### `switchboard new <project|.> ["task" | -]`
Dispatch a new workspace the way the sidebar's `n` does: reserve a placeholder name,
build the worktree in the background, run its setup, then start the project's
`session_command` with the task. It returns as soon as the build is queued, well under a
second, and the sidebar shows the `◌` row and chimes when it's ready (or `✘` if it
fails). The chime comes from a visible sidebar, so with none open it waits until one is.
This is how an agent starts another workspace when you ask it to. It is separate from
the agent's own subagents.

- **The target is always explicit.** `.` means the project the current directory is in
  (a workspace or the main checkout). Anything else is a registered project name (see
  `switchboard projects`). It never guesses: `.` outside a project, or an unknown name,
  exits 1 and lists the registered names.
- **The task is one argument.** Quote it. More than one word after the target exits 1
  rather than joining words the shell may already have changed. No task is a bare
  create. `-` reads the task from stdin, for long briefs (`cat brief.md | switchboard new
  api -`). Stdin is refused on a terminal, and any pause over 5 seconds ends with an error,
  so a pipe that never closes can't hang the caller.
- **A task that would reach the agent wrong is refused** before anything is built: one
  starting with `-` (the agent would read it as an option), one over 64 KiB, one
  that isn't valid UTF-8, one containing a NUL byte, or one the project's `session_command` can't receive (no agent
  configured, or a command that needs `{task}`).
- **It always makes a new workspace.** It never starts an agent in an existing one,
  including the one you're in.
- **It needs tmux.** Outside tmux it exits 1, since the new session belongs to the tmux
  server you're on.

The first line of output says whether the workspace went into this project or
**another** one, judged by where you ran it (run from outside any project, it just names
the project). The path and record id follow.
`$SWITCHBOARD_TASK` is never read, so an agent's own task can't leak into a dispatch.

### `switchboard projects [--names]`
List the registered projects in config order: name, path and base ref (`(folder)` for a
folder project, which has none), with `*` on the project the current directory is in. `--names` prints just the names, one per line, for
scripts. With none registered it says how to add one.

### `switchboard refresh [name] [--poke PANE]`
Re-fetch PR badges from `gh` and merge the result onto the on-disk cache (a
cached badge persists even after its PR falls out of gh's query windows, and is
dropped only once its branch no longer exists locally and no workspace's branch history
reaches it).
With a project name, just that project; otherwise all. Normally you don't run this — the sidebar
refreshes badges automatically (on agent completion, on switch-in, and on an idle
backstop). Run it to catch a PR you merged or closed *on GitHub* (which fires no
local signal). `--poke PANE` is used internally by the sidebar to redraw a
specific pane.

### `switchboard enable-hooks [path]`
Wire exact agent-state hooks for the **Claude** worktree adapter
(`<worktree>/.claude/settings.local.json`) — scoped to that worktree, never your
global `~/.claude`. Defaults to the worktree you're standing in; pass a path to
target another. A running `claude` there picks them up on its own. Every worktree
switchboard creates gets this automatically.

Codex is **not** wired here: it can't discover project-local hooks in a linked
worktree, so its hooks ship as one global block in `~/.codex/config.toml`,
installed once via `switchboard install --codex-hooks` (or the install prompt).
Run as the `switchboard` on your PATH, `enable-hooks` re-ensures that global
block if it's already present, and exits 1 if that codex write is refused (the
Claude hooks are still wired).

The block and the agent-state reporter are shared by every workspace, so only the
installed binary replaces them. Run from anything else (a dogfood checkout's
`bin/switchboard`), `enable-hooks` wires the worktree, adds the reporter only if it's
missing, and leaves the rest alone, naming the binary that ran and the installed one;
the codex line never changes its exit code. To try reporter changes, run
`bin/switchboard sandbox` from the checkout root: its reporter lives in throwaway XDG
data, so the checkout's copy is written there (codex's own config is still the real
one, and the sandbox never touches it). There's no flag to make a checkout take over
shared wiring: a clone install on your PATH already counts as installed.

`enable-hooks` exits 1 when the worktree wasn't wired: the path isn't inside a
git worktree or a folder session, the Claude hooks couldn't be written (a
settings file that isn't valid JSON or UTF-8, has a malformed hooks section,
can't be read, isn't a regular file under 4 MiB, or can't be written: fix it,
then re-run; `doctor` names the reason), or the reporter script couldn't be.

### `switchboard disable-hooks [path]`
Remove switchboard's Claude hooks from a worktree, leaving any other settings
intact. Defaults to the current worktree. This is the opt-out: every worktree switchboard
creates gets the hooks, so this affects that worktree only, and the next one you create is
hooked again (run it from a project's setup script to keep a whole project free of Claude hooks).
Exits 1 when switchboard's hooks are still there afterwards: a settings file holding them
that isn't valid JSON or can't be read or written, or one reached through a symlink the
repo committed. A malformed file of your own with none of switchboard's hooks in it is
left alone and isn't an error. (The global codex block is deliberately left; it's
not per-worktree, and `switchboard uninstall` removes it.)

### `switchboard rename <name>`
Rename the workspace you're standing in. This is the verb for an **agent to name its own
live workspace** once it knows what the work actually is; the sidebar's `r` key does the
same from the tree. A rename changes what the workspace is called:

- its stored name, which the sidebar shows;
- its `sb/` tmux session, renamed in place, so a running agent and its conversation
  survive;
- its git branch, when that's safe (below);
- the live Claude session's title (below).

**The folder never moves.** It keeps the name it was created with, so Claude's and
Codex's conversation history (`claude --continue`, `/resume`, `codex resume`) keeps
working, and so does a shell or agent standing in it. That also makes renaming mid-task
safe: an agent should rename the moment it knows the name. Use
[`switchboard path`](#switchboard-path-name) to find a workspace's folder by its name.

On success it prints:

```
renamed to oauth-fix
folder (unchanged): /Users/you/worktrees/app/gentle-lantern-3f9a
```

or `already named <name>` when the name didn't change. Renaming back to the folder's own
name simply drops the stored name.

**It also renames the git branch** to match, `<branch_prefix>/<name>`, but only when
that's safe: the branch is still the auto-created one (its name still matches the
current name) **and** it hasn't been pushed. A **pushed** branch (one with a
remote-tracking ref or a configured upstream, i.e. a likely PR) or a branch you switched
yourself is left untouched, and only the name changes. So name a fresh workspace late and
you get a clean, convention-correct branch; rename one that's already on a PR and the
branch identity is preserved.

It refuses to rename the primary checkout. Run with **no name** and it prints usage plus
the current workspace name and exits non-zero; switchboard doesn't guess a name.

#### Rename failures

Every other failure is one line on stderr, led by a stable token, and exits 1, so
`switchboard rename x && …` is safe to chain. The line says what was changed (usually
nothing) and what to do next.

| Token | Meaning |
|---|---|
| `[exists]` | Another workspace, folder, build in progress or live session in this project already uses the name. Names are compared as tmux would spell them, so `foo.bar` and `foo-bar` clash. Nothing changed; pick another name. |
| `[branch-exists]` | A branch with the target name already exists (often a leftover from a deleted workspace). Nothing changed; pick another name. |
| `[invalid]` | The name sanitizes to nothing usable, contains `/`, or isn't a valid git branch name. |
| `[building]` | The workspace is still being created in the background. Rename it once it's ready. |
| `[stale-peers]` | A sidebar pane is running code that doesn't read stored names. Run `switchboard reload-sidebars`, then retry. `switchboard upgrade` reloads sidebars, so this clears on its own after an upgrade. |
| `[panes-unknown]` | tmux is running but couldn't list its panes, so switchboard can't tell whether an older sidebar is running. Nothing changed; retry, and if it keeps happening check `tmux list-panes -a`. |
| `[names-unreadable]` | The names store can't be read. Fix its permissions and retry. |
| `[listing-failed]` | git couldn't list the project's worktrees. Nothing changed. |
| `[failed]` | The name couldn't be saved (or the branch couldn't be renamed). The branch is unchanged or was put back. |
| `[rollback-failed]` | The name couldn't be saved, and the branch couldn't be put back either. The line prints the `git branch -m` to run. |
| `[partial]` | The name was saved, but the tmux session kept its old name. Nothing else to do: switching to the workspace renames the session. |

> **New workspaces start with a placeholder name.** Create one from the sidebar
> (`n`), with no name prompt, and switchboard gives it a random
> *adjective-noun-hex* name (e.g. `wandering-finch-3f9a`) and a matching branch, so you can
> start working before you've decided what it is, then `rename` it once you know. The
> placeholder stays the folder's name for good.

> **The agent names it (on by default).** With [`auto_rename`](reference-config.md#auto_rename)
> on — the default — a `SessionStart` hook tells the running agent to `switchboard rename` a
> placeholder-named workspace once it understands the work, so you never name it by
> hand. Set `auto_rename: false` to opt out. (`switchboard rename-nudge` is the internal
> subcommand that hook runs; not for direct use.)

> **The Claude session gets the name too.** Inside tmux, a rename starts a background
> worker that types `/rename <name>` into the workspace's live Claude session once it's
> between turns and nobody is at its pane (not focused, untouched for a couple of seconds), so the phone's session list and the resume picker follow. Renaming
> to the current name retries it. See [`sync_session_name`](reference-config.md#sync_session_name).
> (`switchboard sync-session-name` is that worker; not for direct use.)

### `switchboard path <name>`
Print the folder of the workspace called `<name>`. Since a rename never moves the folder,
a renamed workspace's folder still has its placeholder name; this maps one to the other.
`<name>` can also be `<project>/<name>` (when two projects use the same name) or a
folder name.

It prints exactly one absolute path on stdout and exits 0, so it's safe in a script:

```sh
p=$(switchboard path oauth-fix) && cd -- "$p"
```

On failure stdout is empty and stderr carries one of these:

| Token | Exit | Meaning |
|---|---|---|
| `[not-found]` | 1 | No workspace by that name. |
| `[ambiguous]` | 2 | The name is in several projects; the candidates follow as `<project>/<name>` lines. |
| `[names-unreadable]` | 3 | The names store can't be read. |

### `switchboard name [path]`
The other direction: print the `<project>/<name>` of the workspace a folder belongs to.
`path` defaults to the current directory and can be anywhere inside a workspace, a file
included; the nearest git checkout above it decides. The output is the form `path` and
`delete` accept, so `switchboard path "$(switchboard name)"` gives back the folder.

It prints exactly one line on stdout and exits 0. On failure stdout is empty and stderr
carries one of these:

| Token | Exit | Meaning |
|---|---|---|
| `[not-found]` | 1 | No such folder, or no workspace owns it (a stray folder, or a repo that isn't a registered project). |
| `[names-unreadable]` | 3 | The names store can't be read. |
| `[primary]` | 4 | It's a project's own checkout, not a workspace. |

### `switchboard delete <name> | <project>/<name> [--creation <id>] [--force] [-n]`
Delete a workspace from a shell: its session, its folder, the branches that are its alone,
and everything switchboard kept for it (its stored name, its dispatch record, and every
marker), leaving nothing switchboard owns behind. Built for an agent cleaning up a
workspace it dispatched, so it refuses anything that could lose work.

- **Which workspace:** `<name>` resolves like `switchboard path` (a stored name or a folder
  name, optionally `<project>/<name>`), but from git's full worktree lists: if any project's
  list can't be read, it refuses rather than guess.
- **`--creation <id>`** (the `id:` line `switchboard new` printed): the workspace must be
  the very tree that record built, proven by a token `new` wrote into the tree's git admin
  folder. Alone, the record names the target; with a name, the two must agree. `new` prints
  the whole command for you as its `delete:` line.
- **Checks, before anything changes:** not the project's own checkout, not where you are,
  not still building, not already being deleted, not locked by you, no uncommitted or
  untracked changes, no commits that are on neither its base nor a remote (including ones
  only its own history log reaches, and its submodules' commits), and nobody using it,
  including any process whose working folder is in it outside its tmux session (a dev
  server left running in the background).
  After a rebase or amend, the commits you replaced still count until you push or
  `--force`. The last three are re-checked after its session closes, and git itself refuses a
  file written after that.
- **`--force`** is for a human: it overrides `[dirty]`, `[unpushed]`, `[branches-unknown]`,
  `[busy]` and `[has-files]` (exit 5) and nothing else. It never signals a process outside the session:
  one running in the folder (a dev server, someone's shell) refuses
  [`[process-alive]`](#delete-process-alive) even forced, named with its pid, so you stop
  it and retry.
- **`-n` / `--dry-run`** runs every check and prints the plan (folder, session, branches
  with ✓ or !, record, stored name, markers, ignored files, history kept), and exits as
  the real run would. It changes nothing.
- **Ignored files go with the folder**, as with `git worktree remove`: build output, a
  `.env`, notes in a gitignored folder. `-n` lists them first.
- **Agent history stays.** Claude's transcripts and Codex's sessions aren't switchboard's,
  and they're the record of what the agent did. Claude's folder is named in a `kept:` line.
- **A folder project's session** has no git to ask, so the git checks are replaced by one:
  anything in the folder switchboard didn't put there (its marker, its Claude hooks file
  while that holds nothing else, `.DS_Store`) is the agent's work, and refuses
  [`[has-files]`](#delete-has-files). Without `--force` only switchboard's own files are
  removed, one by one, so a file written after the check keeps the folder, with its marker
  and hooks file put back. A session whose
  marker can't be read, or is gone, is [`[not-yours]`](#delete-not-yours), and one holding a git checkout
  linked to a folder outside it is [`[linked-worktree]`](#delete-linked-worktree), forced
  or not. There are no branches to remove.

On success it prints stable lines a script can read, and exits 0:

```
removed: folder /Users/you/worktrees/app/quiet-otter
removed: session sb/app/quiet-otter
removed: branch oauth-fix
kept: branch shared-fix (another workspace uses it)
removed: record 20261116135217-a1b2c3
removed: name oauth-fix
removed: markers (attention 1, agents 1, session locks 1)
kept: history /Users/you/.claude/projects/-Users-you-worktrees-app-quiet-otter (Claude's own)
```

The report has one line for every line of the dry run's plan, in the same order: the
folder, each session, each branch, the record, the stored name, the markers (a count per
store), any ignored files, and Claude's history. Each line starts with one prefix:

- `removed:` this run removed it.
- `kept:` left on purpose, with the reason in parentheses: a branch another workspace
  uses or that moved since the check, every branch when a `--force` delete can't tell
  which are its own, Claude's history, the typing lock of a Claude
  that may still be running, or, when finishing an interrupted delete, a session it can't
  confirm closed or a folder git no longer lists but whose files are left.
- `already gone:` the plan named it, but it was gone before this run reached it: a branch
  someone deleted, a session that had exited, or anything an interrupted delete finished
  before this one took over.
- `no session`, `no stored name`, `no markers`: there was nothing of that kind, in the
  plan and the report alike.

Anything that failed isn't a line here: it's listed under `[partial]`.

Every failure is one stderr line, `[token] <what>; changed: <none or what>; fix: <what to
do> (reference-cli.md#delete-<token>)`, then up to 20 indented detail lines. A control
character in either (a tab or newline in a file name) prints escaped, as `\x09`, so every
line stays one line. Exit 5 is the
"a human's `--force` would proceed" class; its fix never tells an agent to add `--force`.

| Token | Exit |
|---|---|
| [`[not-found]`](#delete-not-found) | 1 |
| [`[ambiguous]`](#delete-ambiguous) | 2 |
| [`[names-unreadable]`](#delete-names-unreadable) | 3 |
| [`[primary]`](#delete-primary) | 4 |
| [`[inside]`](#delete-inside) | 4 |
| [`[not-yours]`](#delete-not-yours) | 4 |
| [`[building]`](#delete-building) | 4 |
| [`[locked]`](#delete-locked) | 4 |
| [`[deleting]`](#delete-deleting) | 4 |
| [`[listing-failed]`](#delete-listing-failed) | 4 |
| [`[other-server]`](#delete-other-server) | 4 |
| [`[tmux-unknown]`](#delete-tmux-unknown) | 4 |
| [`[linked-worktree]`](#delete-linked-worktree) | 4 |
| [`[dirty]`](#delete-dirty) | 5 |
| [`[unpushed]`](#delete-unpushed) | 5 |
| [`[branches-unknown]`](#delete-branches-unknown) | 5 |
| [`[busy]`](#delete-busy) | 5 |
| [`[has-files]`](#delete-has-files) | 5 |
| [`[remove-failed]`](#delete-remove-failed) | 6 |
| [`[partial]`](#delete-partial) | 7 |
| [`[session-alive]`](#delete-session-alive) | 8 |
| [`[process-alive]`](#delete-process-alive) | 8 |
| [`[changed-during-delete]`](#delete-changed-during-delete) | 8 |
| [`[usage]`](#delete-usage) | 64 |
| [`[failed]`](#delete-failed) | 70 |

An interrupted delete leaves a receipt: the next `delete` of the same workspace (or
`switchboard prune`, once git no longer lists it and no files are left in its folder)
finishes it, and `doctor` names one that stopped while git still lists the workspace. Files
git left in the folder are yours to remove: `doctor` names that folder with the `rm -rf`
to run, then `switchboard prune`.

A `--force` delete moves anyone else attached to the session to `sb/home` before closing
it, so they land back in switchboard instead of being detached (an unforced delete refuses
`[busy]` while anyone is attached). The sidebar's `d` does the same. After upgrading, run `switchboard reload-sidebars` before
relying on `--creation`: an older sidebar can still collect a `new` record you've looked at.

#### delete: not-found
`[not-found]`, exit 1. No workspace by that name. Fix: check `switchboard path <project>/<name>`.

#### delete: ambiguous
`[ambiguous]`, exit 2. The name is in several projects; the candidates follow, including a folder session that has lost its marker, one an interrupted delete left (matched by the name its receipt recorded too), or one whose delete receipt can't be read. So a lost marker in one project never makes a same-named workspace in another the only match. Fix: name it as `<project>/<name>`; if the name was already qualified, more than one folder in that project goes by it, so ask a human.

#### delete: names-unreadable
`[names-unreadable]`, exit 3. The names store can't be read. Fix: fix that folder's permissions, then retry.

#### delete: primary
`[primary]`, exit 4. That's the project's own checkout, not a workspace. Fix: ask a human.

#### delete: inside
`[inside]`, exit 4. You're inside it: your current directory, your tmux pane's session, or a parent process that's one of its panes. Fix: run it from another workspace or a shell outside this one, or press `d` in the sidebar.

#### delete: not-yours
`[not-yours]`, exit 4. The `--creation` record is missing, built a different folder or project, isn't for this tree (a tree re-created at the same path), or predates `delete --creation`; or a folder session's marker can't be read, or is gone. Fix: never fall back to deleting by name; ask a human.

#### delete: building
`[building]`, exit 4. Its build is still in flight. Fix: retry at the next check; still building after 10 minutes, ask a human.

#### delete: locked
`[locked]`, exit 4. You locked it with `git worktree lock`. `--force` doesn't override your lock. Fix: `git worktree unlock <path>` if you're done with it, else leave it.

#### delete: deleting
`[deleting]`, exit 4. Another delete of it is running (its receipt's owner is alive). A dead owner's delete is taken over automatically. Fix: retry at the next check.

#### delete: listing-failed
`[listing-failed]`, exit 4. A project's worktree list couldn't be read, so the name can't be resolved safely. Fix: run `git worktree list` in that project to see why, then retry. For a folder project (its `.switchboard-project` marker is missing, or its subfolders couldn't be read while checking none is a same-named session that lost its marker), run `switchboard doctor` instead.

#### delete: linked-worktree
`[linked-worktree]`, exit 4. A folder session holds a git checkout linked to a folder outside it, such as a worktree of some repo elsewhere, or a repo (a bare one too) with a worktree elsewhere (named, with the `git worktree remove` to run). A submodule is part of the repo it sits in, not a link. Removing it would break the other side, so even `--force` refuses. It also refuses when part of the folder can't be read, since a checkout there would go unseen; a large folder is still checked to the end. Fix: remove or move the linked worktree first, or ask a human.

#### delete: other-server
`[other-server]`, exit 4. Its record was made on another tmux server, which this command can't see. Fix: run the same command from a shell inside that server.

#### delete: tmux-unknown
`[tmux-unknown]`, exit 4. tmux is running but couldn't be asked about sessions, panes or clients. Nothing changed. Fix: check `tmux ls`, then retry.

#### delete: dirty
`[dirty]`, exit 5. Uncommitted or untracked changes, listed below the line (or status couldn't be read). Fix: commit or stash them, or ask a human.

#### delete: unpushed
`[unpushed]`, exit 5. A branch it would delete (or a detached HEAD, a commit only its history log reaches, or a submodule) has commits on neither its base nor any remote. With no base and no remotes, every commit counts. Fix: push it, or ask a human.

#### delete: branches-unknown
`[branches-unknown]`, exit 5. It can't tell which branches are its own, or git couldn't count their commits. Fix: ask a human. With `--force` the workspace goes and every branch stays.

#### delete: busy
`[busy]`, exit 5. Someone may still be using it: an agent thinking or waiting, a live agent process with no idle report since it started, a Claude session with a dialog open, background work still running, or an idle only a moment old (found by its command line or session file, however it was launched), a live ∞ monitor, a ◷ hold, another tmux client attached, or a process running in it outside its tmux session (named with its pid). A process inside one of the session's panes doesn't count: closing the session stops it. Only a process's working folder counts; one that merely has a file open in it isn't found, and neither is another user's process or, on Linux, one of yours that hides itself (`ssh-agent`, `gpg-agent`). A tmux server started in the folder doesn't count: it holds nothing there. A process scan that fails, or a Claude session it can't read, counts as busy. An agent idle at its prompt doesn't, however long ago it finished: the newest hook report is `done` and was written after every agent in it started (an agent a wrapper script restarted counts on its own). An agent whose hooks never report (Codex with its global block untrusted, or Claude with hooks off) has no such report, so it needs `--force`. Fix: wait for it and retry at the next check, or ask a human.

#### delete: has-files
`[has-files]`, exit 5. A folder project's session holds files switchboard didn't make. They're the agent's work, with no git to say whether it's saved anywhere. What's at its top is listed below the line, any git repository inside it first. Fix: move what you want to keep out of the folder, then retry, or ask a human (only a human approves `--force`, which removes it all).

#### delete: remove-failed
`[remove-failed]`, exit 6. Git refused or failed, or the folder's removal couldn't be confirmed. The session is closed. Fix: retry the same command once; fails again, ask a human with git's message.

#### delete: partial
`[partial]`, exit 7. The folder is gone but something listed below was left. The receipt is kept. Fix: `switchboard prune` finishes it, or remove each item. Files git left in the folder come first: remove them with the `rm -rf` their line names, then prune.

#### delete: session-alive
`[session-alive]`, exit 8. Its session didn't close. The record is acknowledged; the folder wasn't touched. Fix: `tmux kill-session -t =<name>`, then retry.

#### delete: process-alive
`[process-alive]`, exit 8. A forced delete found a process still running in the folder outside its session; delete never signals one. Seen before anything changed, nothing changed. Seen once the session was closed (it outlived the session's SIGHUP), the session is closed and the folder wasn't touched. A process scan that fails refuses the same way. An agent session (an agent with a terminal) running there is left alone, as an unforced delete leaves it. Fix: stop the process (or close that terminal, or `cd` out of the folder), then retry.

#### delete: changed-during-delete
`[changed-during-delete]`, exit 8. The re-check after its session closed found new changes, commits or a busy signal, or git refused an unforced removal (for a folder project's session: files appeared in it after the check). The session is closed and the record acknowledged; the workspace still shows. Fix: open it to see what changed (`claude --continue` there resumes the agent), then retry or ask a human.

#### delete: usage
`[usage]`, exit 64. No target, an unknown flag, or `--creation` without a valid id. Fix: see the synopsis above.

#### delete: failed
`[failed]`, exit 70. An unexpected error. The line says how far it got and where its trace file is. Fix: run `switchboard doctor`.

### `switchboard monitoring on [secs] | off | notify` (bare = status)
Declare (or clear) that this workspace is running a **background monitor / recurring
loop**, so the sidebar shows a steady `∞` instead of reading as idle/done. `on`
re-affirms liveness — re-run it each cycle (optional `secs` sizes the window for a slow
loop); `off` clears it; a bare `monitoring` prints the status. Agent- or human-invoked.

`monitoring notify` (from a **monitored** workspace) declares "come look — this cycle
surfaced something": the workspace bolds and plays a distinct **`alert`** sound, the one
exception to the otherwise-silent routine ticks. It no-ops with a hint if the workspace
isn't monitoring. See [agent presence](explanation-agent-presence.md#the-declared-alert--monitoring-notify).

### `switchboard restart-stale [-n|--dry-run] [--all] | --status [--check] | --stop`

Restart the Claude sessions that are still running an older version than the one
installed. Claude installs updates in the background, but each running session keeps its
old binary until someone types `/restart` in it. This command types it for you, in every
session that is behind, once it's safe to.

It prints what it found and hands the typing to a background worker, so it returns at
once. The worker restarts one session first and waits for it to come back on the new
version before touching the rest, and restarts the session you ran it from last. Each
session gets `/restart` only between turns, with nobody at its pane and nothing typed in
its prompt, the same rules the [session-name sync](explanation-session-name-sync.md)
follows. A session that stays busy for an hour is left alone and reported.

By default it looks only at sessions working in a switchboard workspace. `--all` adds
every other Claude session in a pane on this tmux server. A session in another tmux
server's pane is counted and left for a run on that server. There is one worker per tmux
server, keyed by its socket, so a run from a plain terminal and one inside tmux share it,
and `--status` and `--stop` reach the worker for the server you're on.

A session whose own launcher switchboard won't ask, but that already runs the newest
version a trusted launcher reports, is listed as unverified rather than counted as
current: check its footer, and type `/restart` in it if it says an update is installed.

Sessions with **Remote Control** on are restarted too. Claude refuses `/restart` while a
session is connected, so the worker turns Remote Control off (`/remote-control`, then
Disconnect in its menu), restarts the session, and turns it back on. These go after every
session without Remote Control, one at a time, and only once the session has been quiet
for five minutes, so nobody using it from their phone is cut off mid-conversation. The
phone app keeps the conversation, though a link you saved may change. A session whose
Remote Control someone turned off themselves is never turned back on.

```sh
switchboard restart-stale -n        # the plan, nothing typed
switchboard restart-stale           # restart in the background
switchboard restart-stale --status  # what the worker is doing, and anything it couldn't do
```

Nothing behind:

```
restart-stale: nothing to restart (5 session(s) on 2.1.337)
```

One session behind:

```
  app/fix-login (pane %41): 2.1.335 → 2.1.337
restart-stale: restarting 1 session(s) in the background [started]; follow with --status
```

`[joined]` in place of `[started]` means a worker was already running and took the
request.

| Case | Output | Exit |
|------|--------|------|
| Nothing to restart, or the request was handed to a worker | stdout, as above | 0 |
| A flag it doesn't know, or one that doesn't combine | usage on stderr | 2 |
| Claude's sessions folder can't be read | `[sessions-unreadable]` on stderr; nothing was planned | 3 |
| tmux's panes can't be listed | `[tmux-unreadable]` on stderr; nothing was planned | 3 |
| The worker didn't start | `[worker-failed]` and the cause on stderr | 4 |

`--status` prints what the worker is waiting on for each session and when it will give up,
then every session a run couldn't restart. `--status --check` exits 1 while any of those
remain, for scripts. `--stop` asks the running worker to stop before its next key; a
`/restart` it has typed but not yet entered is taken back out. It exits 1, signalling
nothing, when it can't confirm the worker is still the process it recorded.

What a run couldn't do shows in `--status` and in `doctor` as `agent restart:` lines, each
with its code, the versions, and the fix. A line goes away by itself once that session is
on the new version or has exited.

| Code | Meaning |
|------|---------|
| `[skipped-not-in-tmux]` | The session is behind but not in a tmux pane switchboard can type into. |
| `[skipped-ambiguous-launcher]` | It was started as plain `claude`, and more than one `claude` is installed on PATH, so which one it runs can't be told. Start Claude by its full path, or remove the extra install. |
| `[skipped-no-binary]` | Its `claude` launcher isn't one switchboard trusts to ask for the installed version (an executable you own, in a known install location, outside every workspace). |
| `[skipped-unknown-version]` | Claude's sessions file doesn't say which version the session runs. |
| `[skipped-unknown-cwd]` | Which folder it runs in couldn't be read. |
| `[restart-unconfirmed]` | `/restart` was sent twice, but the session never reached the installed version. |
| `[failed-send]` | `/restart` couldn't be taken back out of the prompt after a gate closed; clear it. |
| `[start-ceiling]` | No safe moment came within the hour. |
| `[lost-after-restart]` | The session exited during its restart; the line names the `claude --resume` that reopens it, and stays for a day. |
| `[canary-failed]` | The first restart for an install didn't confirm (its version never reached the installed one, Remote Control came on, or its hour ran out after the first `/restart`), so the run stopped before touching any other session. A first restart whose session exited, or that left `/restart` in its prompt, stops the run the same way, under its own code. |
| `[worker-error]` | The worker stopped on an unexpected error, or couldn't read the sessions or tmux for an hour; the line names the log. |
| `[menu-unrecognized]` | The Remote Control menu didn't look as expected, so no option was chosen and Remote Control is still on; restart it by hand. Its cursor may have been moved, and Esc pressed to close it; a menu that looked too different isn't closed, so if it is still open there, press Esc first. When the screen was kept, the line names the file it is in, under the restart state folder's `.unrecognized`. |
| `[restart-ceiling]` | Remote Control was turned off, but no quiet moment came for the restart within half an hour, so it was turned back on. |
| `[rc-reconnect-failed]` | Remote Control didn't come back after the restart; the run kept trying and touched no other Remote Control session. |
| `[rc-left-off]` | Remote Control was still off four hours after the restart; type `/remote-control` in that session. While Remote Control stays off this line stands for a day (after that, off is taken as your choice), and anything that went wrong later is added to it (`also: …`). |
| `[rc-off-interrupted]` | A run stopped while this session's Remote Control was off; run `restart-stale` again, or type `/remote-control` there. |

### `switchboard sound [done|waiting|alert|failed]`
Play a state's configured sound, for trying audio out or auditioning sounds.
Defaults to `done`. Uses the global sound config, blocks until it finishes, and
reports *why* nothing played (muted / no player / unresolvable spec) so a silent
run is never mistaken for success.

### `switchboard prune [--dry-run] [-n]`
Kill orphaned `sb/` sessions — ones whose worktree git no longer has (deleted,
moved, or crashed). Reconciles against `git worktree list`. `--dry-run`/`-n` only
reports. Works outside tmux (it talks to the tmux server). Only touches projects
it can *verify* (configured + git-readable), so a moved repo's sessions are left
alone, as are those of a project whose folder is missing, even under a session prefix
another project shares. It also reaps orphaned sidebar processes: a
`switchboard sidebar` whose pane is gone.

A session belongs to the workspace whose folder it was created in, whatever it's
called, so a renamed workspace's session is never taken for an orphan. A folder
project's sessions are its marked subfolders, and one whose folder lost its marker but
still exists keeps its session (`doctor` names the folder).

It also forgets stored names for workspaces that are gone: a name whose folder has been
missing for 30 days is dropped, reported as `dropped N stored name(s) for workspaces gone
30 days`. This part runs even with no tmux server.

Last, it clears files deleted workspaces left in switchboard's own stores (the markers,
agent states and records `doctor` counts as leftovers), reported as
`cleared N leftover file(s) from deleted workspaces (<store> N, …)`. This also runs with no
tmux server, and a dry run reports `would clear` instead. See
[How-to: housekeeping](howto-housekeeping.md).

### `switchboard quit`
Close *all* `sb/` sessions — full teardown, the one you're in killed last. Also
clears every agent-state file (so a torn-down agent doesn't read as still
working), and first cancels any workspace still being built in the background, so
no agent starts after it. Works outside tmux. The sidebar's `q` does the same (with a confirm).

Before closing anything it notes which workspaces are running, so the next start brings them
back (see [`resume-all`](#switchboard-resume-all---dry-run---no-wait)), and prints what will come back:

```
2 agents will resume the next time switchboard starts (resume_on_restart)
  api/retry-backoff won't: [command-not-plain] session_command can't be extended to resume
```

A running workspace with no recorded conversation isn't listed. A restore still running is
stopped before its next workspace.

### `switchboard resume-all [--dry-run] [--no-wait]`
Bring back the workspaces whose sessions were running when switchboard last went down (`q`, a
crash, a reboot, a dead tmux server), each resuming its agent's conversation. It runs on its own:
the first sidebar to start after a restart spawns it, and a lock keeps it to one run per tmux
server. Monitors come back first, a couple of seconds apart (ten after one that's told to pick
its loop back up).

Run by hand, it first waits up to about two minutes for each agent's provider to answer,
printing one line on stderr while it does; agents whose provider is up come back at once.
`--no-wait` restores now, online or not, and run while another restore is waiting it tells that
one to go ahead (exit 0). Workspaces still waiting when the time runs out stay pending for the
next start, and the run exits 1 with
`[restore-network-timeout] N workspaces still waiting for the network; changed: nothing for
those; fix: ...` ([refusals](#start-at-login-restore-network-timeout)). See
[Waiting for the network](explanation-agent-presence.md#waiting-for-the-network). One line per
workspace:

```
api/new-auth-flow  resumed claude
web/dark-mode  skip: agent-alive
```

`--dry-run` says what would come back and changes nothing. With no restart pending, it answers
"what would a `q` now bring back?" for every workspace that's open, and notes the monitors
that would be told to pick their loop back up. Exits 0 (ran, or nothing to do), 75 (another run holds
the lock), 2 (an unknown flag: `[unknown-flag]`, nothing changed), or 1 (no tmux server, the
network wait ran out, or an unexpected error, which is kept for `doctor`). The
skip codes are explained in
[Coming back after a restart](explanation-agent-presence.md#when-it-starts-fresh-instead).

### `switchboard doctor [--lan]`
Check the install and report anything off: `tmux`/`git`/`gh` on PATH, config
present + parseable, unrecognized top-level config keys (the misindented-nested-key
trap), PATH symlinks (under Homebrew: that `switchboard` and `sb` on PATH are this install, not
missing or shadowed by an old clone's link, a clone's `bin/` directory, or another program), which install tmux.conf is wired to (this
one ✓, another that still exists –, or one that's gone ✗), tmux wiring (bound keys +
hooks, and whether they're *live* in the running server vs only in config; a `tmux_keys` key
edited by hand that tmux hasn't applied, or one tmux refused), a bad or clashing `sidebar_keys` remap, whether a click on a sidebar row acts (a `sidebar clicks:` line: on, or which of tmux's `mouse`, an `sb/` session overriding it, or `sidebar_mouse: false` turns clicks off), a bad `max_branch_history` value,
whether a newer release is out (Homebrew installs: a `git ls-remote` to GitHub, bounded
to 5s, and it says so when it can't check; a clone or `--HEAD` install says which branch
it follows instead), the Claude hooks in the worktree you're standing in (missing,
unreadable, out of date because an older release wrote them, or unparseable, naming why), the global codex block from any shell (how many
of its hooks codex has approved, `N/M trusted`, or a fix when the block is stale, can't
be rewritten safely, or collides with your own `[hooks]`), `gh`
auth + per-project badge staleness, audio player +
sound resolution, orphaned sessions, stored workspace names (a name whose folder is gone,
with the `rename` to run if the worktree looks like it moved; an unusable entry; a name
that clashes and falls back to the folder name; a session or unpushed branch whose name
disagrees with the workspace's; an unreadable names store; sidebars that don't read stored
names, or a tmux that can't list its panes), files deleted workspaces left in its stores
(counted once they're an hour old, with `prune` as the fix) and folders under the worktree
root that git no longer lists (one a delete left files in says so, with the `rm -rf` and
then `prune`, and a process still running in one is named first, a detached one with the `kill`, one with a terminal as something to close), each folder project (its session count, a missing folder, or a missing `.switchboard-project` marker with the one-line `printf` that restores it) and any subfolder of one that has lost its `.switchboard-session` marker (named, never offered for `rm -rf`), the remote links (`⇅`) it sees (or a warning
when Claude is running but its session files are missing, none are in the shape
switchboard reads, or every live one fails the start-time check, i.e. a Claude update
moved or reshaped them), a `CLAUDE_CONFIG_DIR` that differs between your shell and tmux
(inside tmux only), orphaned sidebar processes, a rename's session-name sync that failed
(with the retry), what `restart-stale` couldn't do (`agent restart:` lines, each with its
fix), sidebars left on old code by a failed reload, and what home's work pane is running
(a `home tank:` line, below; a `home_tank` that isn't true or false is flagged). A line about one
workspace leads with its `<project>/<name>`, as the sidebar shows it, with the folder after
it in parentheses; a folder no workspace owns says it has no name. Read-only. Its
network calls are the release check (Homebrew only) and `gh`'s auth check. Hook staleness is judged
only from the installed `switchboard`; run from another copy, doctor just reports the
hooks as present.
The first place to look when something's off.

For start at login it also reports the item's shape: the old shape (`switchboard upgrade`
moves it onto Switchboard.app), a launcher whose bytes changed since the item was loaded (an
upgrade reloads it, and macOS may ask again), Switchboard.app missing or gone (the reinstall to
run, checked before the shell, so a missing app never reads as a missing shell), and a last
start that failed, naming `[launcher-spawn-failed]` only when the launcher's own line is in
`boot.log`. An opted-out item gets none of these. A login item still running after a finished
start is its hold on the tmux server it started (see [`switchboard boot`](#switchboard-boot)),
shown as a passing line; when that hold has stopped while its server is still running, doctor
says the server's Local Network access ended with it.

#### doctor --lan

`--lan` also tests whether the running tmux server can reach your local network: it sends
one mDNS query from inside the server (through `tmux run-shell`, so the test runs as the
panes do, not as the terminal doctor runs in), retrying for up to three seconds, and waits at
most five. It can make macOS ask the app that started that server, which is why plain
`doctor` never does it. Any other argument is refused with `[unknown-flag]`, exit 2. It ends
with one result line, and its exit code follows it:

#### doctor-lan: sent
`[lan-sent]`, exit 0. A test packet from this tmux server was allowed.

#### doctor-lan: refused
`[lan-refused]`, exit 1. The packet was refused with errno 65. That's usually macOS's Local Network permission, but a VPN route can do the same, so first retry your real destination. The fix lines start from what doctor knows (the old shape: `switchboard upgrade`; the launcher changed: `switchboard upgrade`; the app missing: `brew reinstall`; Switchboard.app no longer running beside the server the login item started, which on macOS 27 ends its access: log out and in, or `tmux kill-server` and `launchctl kickstart -k gui/<uid>/com.github.wvmitchell.switchboard` when nothing in tmux needs to keep running), otherwise: switch Switchboard (or, for a server you started from a terminal, that terminal app) off and on in System Settings > Privacy & Security > Local Network; that applies from the next start of the tmux server, so log out and in, or restart tmux when nothing in it needs to keep running. Restarting tmux comes last: it ends every job in the server.

#### doctor-lan: unchecked
`[lan-unchecked]`, exit 1. Nothing was tested, and the line says why: no tmux server running, not macOS, offline (no Wi-Fi or Ethernet address), an errno that isn't the permission's answer, or no answer from the probe (with the server's socket and tmux version, and a `tmux -S <socket> run-shell 'echo ok'` check). An older `switchboard` ignores `--lan` and exits 0 with none of these lines, so a script should look for the token rather than the exit code alone.

The `home tank:` line is informational, never a failure. The first state that applies:

| State | Meaning | What to do |
|---|---|---|
| `off` | `home_tank: false`. `off (tank running until next reload-sidebars; …)` while a tank still runs | `switchboard reload-sidebars` turns it into a shell |
| `no home session` | tmux is running but has no `sb/home` (with no tmux server at all, doctor prints no line here) | `switchboard home` |
| `running` | home's work pane is the tank. `running (still frame: …)` names the error that froze it | `switchboard reload-sidebars` starts it fresh |
| `shell` | home's work pane is a plain shell. `shell (start failed: …)` quotes why the tank couldn't start | type `exit` in that shell for a tank (it ends the shell); the line says when the sidebar or extra panes must come first |
| `work pane busy (…)` | something else runs there | nothing; the tank comes back the next time home's pane is born |

### `switchboard sandbox`
Dogfood **this checkout's** sidebar in a throwaway, fully-isolated tmux — a hermetic
repo seeded with worktrees in varied visual states (an open-PR badge, a big `+/−` diff,
a no-PR row, a multi-branch workspace, a monitored `∞` row, a phone-linked `⇅` row, a
`◷` row waiting on background work), on its own tmux server and
socket, torn down automatically on detach. The interactive twin of `bin/test-smoke`;
nothing it does touches your real sessions or state. It also disables Claude
Code's self-updater inside the sandbox (`DISABLE_UPDATES` + `DISABLE_AUTOUPDATER`), so an
update firing in the throwaway can't repoint your global `~/.local/bin/claude` symlink
into the tree teardown deletes. If an older sandbox already dangled your launcher
(`command not found: claude`), repoint it:
`ln -sf ~/.local/share/claude/versions/<latest> ~/.local/bin/claude`.

### `switchboard reload-sidebars`
Every running sidebar on the tmux server swaps in its switchboard's current code, in
its own pane. `upgrade` does this itself. Use it by hand after a clone's `git pull`, or
inside `switchboard sandbox` to see a sidebar code edit without detaching.

- A sidebar from 0.59.0 on gets a signal (`SIGUSR1`). It waits for its next safe moment
  (no prompt, `?` overlay or QR code open, and no search being typed). Then it test-runs the new code
  (`switchboard sidebar --check`, which builds a sidebar off screen and applies the reload's
  payload, 3 seconds
  at most) and execs it in place, keeping its pid, cursor and agent state.
  - One that's on screen goes at once. The rest are spread over 30 seconds
    (`SWITCHBOARD_RELOAD_SPREAD`), or go when you switch to them.
  - If the test run fails, the sidebar stays on its old code and marks its pane;
    `switchboard doctor` lists it. A test run that timed out counts as failed; run
    `reload-sidebars` again to retry it.
  - The test run and the exec use the same file: the one the sidebar's binary resolves
    to when the reload starts (under Homebrew, the keg `opt/` points at). If it can't
    resolve (brew mid-relink, a deleted checkout), that reload is skipped and the pane is
    marked the same way, until a later reload lands.
- An older sidebar is restarted with `tmux respawn-pane`, rerunning the command that
  started it, after a test run of that binary: `sidebar --check` for 0.59 and later,
  `version` alone for older releases. If brew repoints the binary after the test run, that
  sidebar is left for the next reload. Only a pane started as
  `<…/switchboard> sidebar` is restarted: a respawn kills whatever runs in the pane.
- A sidebar whose binary is missing, isn't switchboard (its `version` doesn't print
  `switchboard X.Y.Z`), or fails the test run is left as it is.

Home's tank is restarted too: on its own binary, after `tank --check` passes for that
binary (3 seconds at most), with an `N tanks restarted` line. A tank whose binary fails
the check keeps running its old code and gets a line naming the binary and the log. With
`home_tank: false` the tank becomes a login shell instead. A shell in home is never
touched; when home still has one from before the tank, a line says to type `exit` in it.

Each sidebar reloads its OWN binary, so running this from another checkout never
repoints a sidebar. Prints `sidebars: N asked to reload in place, M restarted`, plus a line
for any left running, any that closed before the reload reached them, and any whose last
reload failed that were asked again now (or are already mid-reload), or `no sidebars
running`. Exits 0.

### `switchboard tank [--check]`
Home's aquarium: every workspace is a creature that moves the way its sidebar dot reads
([The home tank](explanation-sidebar-views.md#the-home-tank-aquarium)). Home's work pane
runs it; you don't. It refuses to run anywhere but home's work pane, with its terminal in
the foreground: outside tmux, in another session or as a background job it prints why and
exits 2, as it does for an unknown argument. `--check` loads the code and reads the
snapshot without touching the terminal or the pane, and exits 1 with a one-line reason
when it can't (the test run `reload-sidebars` makes before restarting a tank). In the
tank, Enter hands you a login shell; any other key only flashes a `↵ shell` hint in the
corner for a few seconds, and a paste never runs.

### `switchboard version` (aliases: `-v`, `--version`)
Print the version (`switchboard X.Y.Z`).

### `switchboard help` (aliases: `-h`, `--help`)
Print a usage summary — the main user commands plus the common sidebar keys. It's
a curated subset, not exhaustive: it omits `version`, the `edit` alias, the
internal subcommands, and the less common sidebar keys (`j`/`k`, `g`/`G`, `←`/`→`, `O`,
`p`, `z`, `H`, `?`).

---

## Internal subcommands

These are invoked by tmux (via the `switchboard.tmux` fragment and its hooks) or by
switchboard itself, not typed by hand. Documented for completeness — running them manually is usually a
no-op outside the right tmux context.

| Subcommand | Invoked by | Purpose |
|------------|-----------|---------|
| `sidebar [--check]` | tmux `split-window` | Run a sidebar pane (one process per window). `--check` is a code reload's test run. |
| `toggle-sidebar` | the bound toggle key | Summon/dismiss the sidebar session-wide. |
| `poke-sidebar` | `client-session-changed` hook | Redraw the now-visible sidebar on a session switch. |
| `poke-window <window>` | `session-window-changed` hook | Redraw the sidebar on a same-session window switch (gated to `sb/` sessions). |
| `__lan-probe` | `switchboard doctor --lan`, through `tmux run-shell` | Send the Local Network test query from inside the tmux server and print one word: `0` (sent), an errno, `offline` or `timeout`. Stops itself after three seconds. |
| `note-live` | `session-created` / `session-closed` hooks | Record which workspaces have a session, for bringing them back after a restart; writes nothing when a project can't be listed. |
| `sidebar-sync <window>` | `after-new-window` hook | Give a new window its own sidebar iff the session opts in. |
| `reload-config [origin]` | the post-edit Ctrl-R poke | Re-read config and redraw after editing it from the sidebar. |
| `tmux-bind` | the `switchboard.tmux` fragment | (Re)bind the configured `tmux_keys`, letting go of the previously-bound key and giving back what it displaced. A `config.yml` that won't parse re-binds the keys already bound (the defaults only if none were). An install path containing a quote or control character binds nothing, as `install` refuses it. |
| `check-update` | a visible sidebar, at most every 4 hours (spawned detached) | Homebrew installs: reads the newest release tag and caches it for the update line under the wordmark. Does nothing under `SWITCHBOARD_NO_UPDATE_CHECK`. |
| `create-workspace <id>` | the sidebar's `n` or `switchboard new` (spawned detached) | Background worker for a dispatched workspace: fetch, `git worktree add`, wire hooks, open the session. |
| `open-link-worker <tty> <pid> <folder> pr <branch>` (or `repo [<branch>]`, `project`) | the sidebar's `o` / `O` over SSH (spawned detached) | Ask `gh` for the link and send it to that terminal. Exits 1 with the reason on stderr if it couldn't. |
| `launch <dest>` | the line the worker types into the new pane | Run the setup script, then start the agent with the task. |
| `reap-worktree <repo> <path> <branch> …` | the sidebar's `d` (spawned detached) | Remove a workspace's worktree and branches (a folder project's session: its folder) in the background, so the input loop never waits on it. |
| `sync-session-name <dest> <name>` | a rename (spawned detached) | Type `/rename <name>` into the workspace's live Claude sessions when it's safe. |
| `restart-stale-worker` | `restart-stale` (spawned detached) | Type `/restart` into each stale session when it's safe. One worker per tmux server. |
| `rename-nudge [--stop]` | the Claude `SessionStart` and `Stop` hooks, and Codex's | Print the agent's naming and dispatch instructions; on `--stop`, report the turn's state too. |
| `monitoring-nudge [--end]` | the Claude `SessionStart` and `SessionEnd` hooks, and Codex's | Teach the agent to declare a monitor, and clear stale declarations at a session boundary. Also records (or forgets) the workspace's conversation for [resuming](explanation-agent-presence.md#coming-back-after-a-restart). |
| `resume-check <path> <attempt>` | opening a workspace that resumes a conversation (spawned detached) | About ten seconds later, check that the resumed agent is running in the workspace's session; two misses in a row stop that workspace resuming. Prints nothing. |

See [Explanation: sidebar lifecycle](explanation-sidebar-lifecycle.md) for how
these hooks keep each window's sidebar fresh without it scanning while off screen.

---

## Related

- [Reference: config](reference-config.md) — what `add`/`config`/`init` read and write.
- [Reference: keybindings](reference-keybindings.md) — the sidebar keys `help` lists.
- [How-to: housekeeping](howto-housekeeping.md) — `prune`, `quit`, and `doctor` in practice.
