# How to install, upgrade, or move to Homebrew

Install switchboard with Homebrew or from a git clone, keep it up to date, move a
clone install over to Homebrew, or remove it cleanly.

## Prerequisites

- macOS or Linux with **tmux ≥ 3.0**, **git**, and **gh**. Homebrew installs all
  three (plus Ruby) for you; for a clone install on macOS, `brew install tmux git gh`.
- For a clone install, **Ruby ≥ 3.3** (`ruby -v`). No gems.

## Install with Homebrew

1. Add the tap once, trust it, then install by the short name:

   ```sh
   brew tap wvmitchell/switchboard
   brew trust wvmitchell/switchboard
   brew install switchboard
   ```

   Recent Homebrew refuses to load formulas from a third-party tap until you trust
   it. If yours says `Unknown command: trust`, it's older and doesn't need the step.

   This puts `switchboard` and the short alias `sb` on your PATH. With the tap
   added, `brew upgrade switchboard` and `brew uninstall switchboard` work by the
   short name too.

2. Wire it into tmux and write a starter config:

   ```sh
   switchboard install
   ```

   Under Homebrew, `install` reports `on PATH via Homebrew` and skips the
   `~/.local/bin` symlinks.

## Install from a git clone

```sh
git clone https://github.com/wvmitchell/switchboard
cd switchboard && bin/switchboard install
```

`install` symlinks `switchboard` and `sb` into `~/.local/bin`. If it warns that
`~/.local/bin` isn't on your PATH, add the line it prints to your shell profile.

## Upgrade

```sh
switchboard upgrade
```

On a Homebrew install the sidebar tells you when to: a line under the wordmark reads
`↑ 0.58.0 available · switchboard upgrade` once a newer release is out. To find that out,
a sidebar runs one `git ls-remote` of switchboard's public release tags every 4 hours,
in the background; nothing else is sent. Set `update_check: false` in your config to turn
it off. Clone installs don't check: `git` already tells you when your branch moved.

`upgrade` fetches the new version the way you installed it:

- **Homebrew:** `brew update`, then `brew upgrade switchboard`. A `--HEAD` install
  runs `brew upgrade --fetch-HEAD switchboard` and follows `main`.
- **Clone:** `git fetch`, then a fast-forward-only merge of the upstream of the
  branch your clone tracks (`git merge --no-overwrite-ignore --ff-only @{upstream}`).
  It refuses if tracked files have uncommitted changes. Untracked and ignored files
  are fine, unless the update would overwrite one: then git refuses and names the file.

Workspaces renamed by an older version keep the folder that rename gave them, and show
that folder name until you rename them again. From now on a rename changes only a
workspace's name, never its folder.

**Before going back to an older version,** rename your renamed workspaces back to their
folder names, or close them. An older switchboard doesn't know about stored names: it
shows folder names, and its `prune` matches tmux sessions by name, so it could close a
renamed workspace's live session as an orphan. A renamed workspace is one whose name in
the sidebar differs from its folder's; `switchboard path <name>` shows its folder.

Then the new version finishes the setup:

- reloads switchboard's tmux bindings and hooks in the running server, even from a
  shell outside tmux (only if your tmux.conf sources this install);
- updates the agent hooks in every worktree of your configured projects that already
  has them, including primary checkouts. A running Claude picks the change up on its own;
- refreshes the global codex hooks if you installed them. If their commands changed it
  tells you to run `/hooks` in codex once.

- swaps the new code into every running sidebar, which keeps its pane and its place.
  A sidebar from 0.59.0 on reloads itself in place, keeping your cursor, its folds and
  what it knows about running agents. It waits until you close an open prompt, the `?`
  overlay or the QR code, or finish typing a search. Sidebars you aren't looking at reload over the next
  half minute, or as soon as you switch to them. An older sidebar is restarted in its
  pane. It reports how many of each (`sidebars: 12 asked to reload in place, 3
  restarted`). A sidebar whose switchboard was deleted, won't start, or moved just as
  it was about to restart, is left running its old code, and `upgrade` says so. If a sidebar's own test run of the new code fails,
  it stays on its old code, and `switchboard doctor` lists it.

A plain `brew upgrade` (without `switchboard upgrade`) reloads the sidebars too: each one
notices that the install moved. The one on screen swaps itself within a few seconds, the
others within about 40 seconds or as soon as you switch to them. For a clone, run
`switchboard reload-sidebars` after a `git pull`.

If you're already on the newest release, `upgrade` says so and stops. If an earlier
upgrade was interrupted before it finished, running `upgrade` again finishes it, except
for reloading the sidebars, which happens only when new code arrives. Homebrew sidebars
notice the new install by themselves; otherwise run `switchboard reload-sidebars`. The
version that first ships `upgrade` (0.52.0) still has to be installed the old way:
`brew upgrade switchboard` (or `git pull`), then `switchboard install`.

`switchboard install` does the same worktree-hook update, so it still works as a
manual repair. Under Homebrew every path switchboard wrote into your config points at
`$(brew --prefix)/opt/switchboard`, which brew moves to the new version, so nothing
goes stale when the old version is cleaned up. See
[Explanation: distribution](explanation-distribution.md).

### The home tank after an upgrade

Home's work pane is now an aquarium
([The home tank](explanation-sidebar-views.md#the-home-tank-aquarium)). An upgrade never
replaces the shell your home already has, because it can't tell whether that shell holds
a half-typed command. When home holds just the sidebar and that shell, it prints a line
instead (otherwise, `switchboard doctor` says what to fix first).
When you're ready:

1. Switch to home and type `exit` in its shell. That ends the shell, and the sidebar
   grows a tank in its place.
2. `switchboard doctor` shows a `home tank:` line: `running` once it's there, or why not.

To keep a plain shell instead, set `home_tank: false` in your config and run
`switchboard reload-sidebars`.

### Folder projects and older releases

Upgrading needs nothing special. Your git projects and their workspaces carry on, and
[folder projects](howto-folder-projects.md) work as soon as the new release runs.

Going back is safe as far as 0.86.1, which knows folder projects well enough to leave them
alone: it keeps their sessions running and refuses to make new ones until you upgrade.
Before 0.86.1, switchboard reads a folder project as a git project. If the folder sits
inside some repository (a home directory that's a dotfiles repo, say), `n` there makes a
worktree and a branch of that repository inside the folder project, and `prune` stops the
folder project's sessions as orphans. Nothing in a session is deleted. To recover, upgrade
again; `switchboard doctor` then names the stray folder, and you remove it with git and
prune:

```sh
git -C ~ worktree remove ~/switchboard/worktrees/ops/<name>
git -C ~ branch -D <name>
switchboard prune
```

## Start switchboard at login

On macOS with the Homebrew install, switchboard can start on its own when you log in and bring
back every workspace that was running, with no terminal open (see
[After a reboot](explanation-agent-presence.md#after-a-reboot-starting-at-login)).

Turn it on from a normal terminal, after upgrading:

```sh
switchboard upgrade
switchboard install --at-login        # or: switchboard login-item on
switchboard doctor                    # ✓ login item: on (starts switchboard at login)
```

The first time, macOS asks whether "Switchboard" may find devices on your local network: click
**Allow**, so the sessions it starts can reach your NAS, a dev server or a smart plug. The
prompt appears on the Mac's own screen; if you ran this over ssh, it waits there until someone
answers it, and the answer reaches sessions that are already running. You'll also see macOS's
"Switchboard can run in the background" notice, and any folder prompts (Documents, Desktop,
Downloads, external volumes) now name Switchboard instead of zsh, so they're asked again once.

If you started switchboard at login before this release, `switchboard upgrade` moves the item
onto Switchboard.app for you and says when to allow the prompt; your current tmux server keeps
its access until its next start (your next login).

Run it again whenever you change where switchboard's config or state lives, or your proxy:
the item keeps the values from the shell you ran it in. To test it without logging out, quit
switchboard and start the item by hand; everything that was running should come back:

```sh
switchboard quit
launchctl kickstart -k gui/$(id -u)/com.github.wvmitchell.switchboard
switchboard login-item status
```

What it printed is in `~/.local/state/switchboard/boot.log`.

To come back after a power cut with nobody there, macOS must also start up by itself and log in
by itself. switchboard doesn't change these:

```sh
sudo pmset -a autorestart 1           # start up automatically after a power failure
```

Automatic login is in System Settings > Users & Groups, and macOS offers it only with FileVault
off. With FileVault on, the Mac waits at the password screen after a power cut, and everything
comes back once you log in.

To turn it off:

```sh
switchboard login-item off
```

Run that (or `switchboard uninstall`) before `brew uninstall switchboard`: Homebrew can't
remove the login item. The "Switchboard" entry under Privacy & Security > Local Network stays
after an uninstall; macOS keeps it, and switchboard can't remove it.

If your Mac's policy won't run an ad-hoc signed app at login, use `switchboard login-item on
--no-launcher`: the item starts as it did before this release, and sessions it starts can't
reach your local network. A plain `login-item on` and `switchboard upgrade` keep that choice;
`switchboard login-item on --launcher` undoes it.

### No route to host after login (errno 65)

A tool in a session started at login fails with `No route to host` (errno 65) reaching a
device on your network, though it works from a terminal. Start with what the item looks like:

```sh
switchboard login-item status
```

- **today's shape … (`switchboard upgrade` moves it onto Switchboard.app)**: run
  `switchboard upgrade` and allow the prompt.
- **opted out with --no-launcher**: that's your choice; `switchboard login-item on --launcher`
  undoes it.
- **through Switchboard.app**: test the running server:

```sh
switchboard doctor --lan
```

That may make macOS ask the app that started the server (your terminal, if you started it from
one). It ends with one line:

```
[lan-sent] a test packet from this tmux server was allowed (reference-cli.md#doctor-lan-sent)
[lan-refused] the test packet was refused (reference-cli.md#doctor-lan-refused)
[lan-unchecked] offline, Local Network not checked (reference-cli.md#doctor-lan-unchecked)
```

- **sent**: the permission is fine; retry your command (a VPN or the device itself may be the
  problem).
- **refused**, with a line saying Switchboard.app no longer runs beside the tmux server it
  started: on macOS 27 the server's access ends when the app stops, and the app stops when the
  login item is reloaded (`login-item on`, an `upgrade` that rewrote it) or switched off. Log
  out and in, or, when nothing in tmux needs to keep running, `tmux kill-server` and then
  `launchctl kickstart -k gui/$(id -u)/com.github.wvmitchell.switchboard`.
  If you upgraded from a `switchboard` whose login item exited after starting the server, the
  server running now lost its access when that login finished, and the upgrade can't give it
  back: do the same once.
- **refused** otherwise: answer the prompt if one is waiting on the Mac's screen. Otherwise, in System
  Settings > Privacy & Security > Local Network, switch Switchboard off and on (it can show on
  while denied). That applies from the next start of the tmux server: log out and in, or
  restart tmux when nothing in it needs to keep running. Restarting tmux ends every job in it,
  so it comes last.
- **unchecked**: the line says why (offline, no tmux server, no answer).

## Move from a git clone to Homebrew

1. From the clone, remove its wiring (PATH symlinks, the tmux.conf line, live key
   bindings and hooks, and the global codex block if you installed it):

   ```sh
   <your clone>/bin/switchboard uninstall
   ```

   Your config and agent state are left alone.

2. Install with Homebrew and wire it up. Run `switchboard install` from inside
   tmux (step 1 let go of the old keys in the running server, and install only
   reloads tmux when it runs inside it), or reload tmux afterwards with
   `tmux source-file ~/.tmux.conf`:

   ```sh
   brew tap wvmitchell/switchboard
   brew trust wvmitchell/switchboard
   brew install switchboard
   switchboard install
   ```

   Add `--codex-hooks` if you used the codex agent dots before. If the shell says
   `switchboard: No such file or directory`, it remembered the clone's deleted
   link: run `hash -r` (bash) or `rehash` (zsh), or open a new shell.

3. Check that each existing worktree's Claude hooks point at the new install.
   Hooks are written per worktree with the install path baked in. Step 2's
   `install` already repointed every worktree of the projects in your config that
   had them (it prints `worktree hooks: updated N`). For a repo you hooked that
   isn't in your config, run:

   ```sh
   switchboard enable-hooks <worktree path>
   ```

   `enable-hooks` replaces switchboard's own entries and leaves yours alone.

4. Restart the sidebars so they run the Homebrew copy. A running sidebar keeps the
   path of the binary that started it, and would keep spawning the clone's
   sidebars (and wiring new worktrees to it). In each switchboard session, press
   your sidebar toggle key (`prefix-s` unless you remapped it) twice: once to
   dismiss its sidebars, once to bring them back from the new install. (If a
   session's sidebar was hidden, the first press brings back a new one, so press
   it once more if you want it hidden again.) `switchboard reload-sidebars` won't
   move them: a sidebar reloads its OWN binary, which here is the clone. A running
   `claude` picks up the hooks from step 3 on its own.

   To restart everything at once instead, `switchboard quit` closes every
   switchboard session. **This kills every agent, editor and shell running in
   them**, so finish or save your work first; `switchboard` brings you back.

## Uninstall

Run `switchboard uninstall` **first**, while the command still exists:

```sh
switchboard uninstall                     # tmux wiring, live bindings, codex block, login item
brew uninstall switchboard                # Homebrew installs
brew untap wvmitchell/switchboard         # optional
```

If you already ran `brew uninstall`, tmux will complain about a missing
`switchboard.tmux` on every reload. Delete the block between
`# >>> switchboard install >>>` and `# <<< switchboard install <<<` in your
tmux.conf by hand, then reload tmux. Worktrees whose Claude hooks you enabled keep
switchboard entries in `.claude/settings.local.json`; they no-op once the command
is gone, or run `switchboard disable-hooks <worktree>` first to remove them.

For a clone install, `switchboard uninstall` also removes the `~/.local/bin`
symlinks; delete the clone afterwards if you like. Your config
(`~/.config/switchboard/config.yml`) is kept either way.

## Verification

```sh
switchboard version
switchboard doctor
```

`doctor` should show:

- `✓ on PATH via Homebrew: …` (Homebrew) or `✓ PATH symlink: ~/.local/bin/switchboard` (clone);
- `✓ tmux bindings wired (switchboard.tmux)`;
- `✓ tmux hooks live`, when you run it inside tmux;
- `✓ login item: on (starts switchboard at login)`, if you turned on start at login.

## Troubleshooting

### The sidebar tears or shows a stale row

Rows blinking out and back, mostly over SSH, is tearing: a frame reaching your terminal in
pieces. The sidebar sends each frame as one sync-output batch, which a terminal shows
whole only if both tmux and the terminal support it. To see which you have:

```sh
switchboard version
switchboard doctor
tmux -V
tmux list-clients -F '#{client_tty} #{client_termfeatures}'
```

tmux 3.8 honours sync output per pane, and `sync` in your client's features means your
terminal does. Without both you get the rest of the fix (only changed rows are sent, and
each row is written before the rest of it is erased), so tearing is rarer but can still
happen on a big repaint.

A row that looks stale (a dot or name that should have changed) should fix itself within a
minute. Press `C-l` in the sidebar, or switch away and back, to redraw it at once.

To measure, tap the sidebar's pane for 20 seconds and count the rows each frame writes:

```sh
out=$(mktemp)                                   # private to you
tmux pipe-pane -O -t <pane> "cat > $out"       # wait 20 s
tmux pipe-pane -t <pane>
ruby -e 'f = File.binread(ARGV[0]).scan(/\e\[\?2026h.*?\e\[\?2026l/m); p f.map { _1.scan(/\e\[\d+;1H/).size }' "$out"
rm "$out"   # pane output can hold task text and links
```

A frame where only a dot moved writes one row; a whole frame writes every row of the pane.

### Other problems

- **After going back to an older release, clicks in the sidebar type stray text or close
  menus.** The older sidebar inherited the newer one's mouse reporting. Press your toggle
  key (`prefix-s` by default) twice: the sidebar restarts on the installed code without it.

- **`Refusing to load formula … from untrusted tap wvmitchell/switchboard`.**
  Homebrew wants the tap trusted first: run `brew trust wvmitchell/switchboard`,
  then `brew install switchboard` again.
- **`– tmux is wired to another install (…)`.** Your tmux.conf still sources a
  different copy, usually the clone you moved from. Run `switchboard install`
  from the install you want to keep.
- **`✗ tmux is wired to a missing install (…)`.** The install tmux.conf points at
  is gone (a deleted clone). Run `switchboard install`.
- **`✗ … on PATH is …/.local/bin/switchboard, which shadows Homebrew's`.** A
  clone-era symlink comes first on your PATH (doctor checks `sb` the same way).
  Delete just the links it names (usually
  `rm ~/.local/bin/switchboard ~/.local/bin/sb`). Don't run the clone's
  `uninstall` now: it would also remove the tmux and codex wiring the Homebrew
  install is using (if you already did, run `switchboard install` again).
- **`✗ … which shadows Homebrew's — take <dir> off your PATH`.** A clone's own
  `bin/` directory is on your PATH ahead of Homebrew's. Remove it from your shell
  profile. Don't delete the file: it's the clone's launcher.
- **`✗ switchboard on PATH is …, another program`.** Something else named
  `switchboard` comes first. Put `$(brew --prefix)/bin` earlier on your PATH.
- **`✗ Homebrew install, but switchboard isn't on PATH`.** Run
  `brew link switchboard`. If brew reports a conflict on `sb`, another program
  owns that name; `brew link --overwrite switchboard` takes it over.
- **Workspaces stopped getting auto-named, or the ∞ monitoring dot doesn't clear,
  after the move.** That worktree's hooks still call the old install (or nothing, if
  the clone is gone): it isn't in a project in your config, or `install` reported it
  as not updated. The status dots keep working either way. Run `switchboard
  enable-hooks <worktree path>` there.
- **Codex dots stopped after the move.** The codex hook commands changed path, so
  codex wants them approved again. Run `/hooks` in codex once. (`doctor`'s
  `N/M trusted` can't help here: the old approvals are still on file, so it counts
  them even though codex no longer accepts them.)
- **`install` ends with `Done, except the codex hooks (✗ above)` and exits 1.**
  Everything else was installed; the codex block in `~/.codex/config.toml` was left
  as it was. Do what the ✗ line says (merge your own `[hooks]` into one place, move
  or restore the lines it names, or just re-run if codex wrote the file mid-install),
  then run `switchboard install` again.
- **`codex hooks: not added from here — this is …; the installed switchboard is …`.**
  You asked a copy that isn't the `switchboard` on your PATH (a clone's
  `bin/switchboard`, say) for a first codex block, which would call that copy. Run the
  command the line prints: it's the installed switchboard's own `install --codex-hooks`.
- **`uninstall` says `Stopped before removing anything else` and exits 1.** It
  removes the codex block first and stopped there, so nothing (not even the PATH
  command) was removed. Fix what the ✗ line names, then re-run
  `switchboard uninstall`. Don't delete the block by hand: codex may have written
  some of its own settings inside it.
- **`prefix-s` does nothing after an upgrade.** tmux still has the old bindings.
  Run `switchboard upgrade` (it finishes a setup an earlier upgrade left undone) or
  `tmux source-file ~/.tmux.conf`; `doctor` confirms with `prefix-s bound (toggle-sidebar)`.
- **`– claude hooks here (<project>/<name>) are out of date`.** This worktree's hooks were written by an
  older release. Run `switchboard upgrade`, or `switchboard enable-hooks` in it. If the
  worktree isn't in a configured project, `upgrade` skips it (doctor says so): run
  `switchboard enable-hooks` there.
- **`upgrade` says a version is tagged but Homebrew doesn't have it yet.** The release
  is published before the Homebrew formula is updated. Try again in a few minutes.
- **`upgrade` says `` `brew update` failed `` and exits 1.** `brew update` failed and
  nothing was upgraded, so Homebrew may not know about the newest switchboard. Read
  brew's output above the message. An untrusted tap is a common cause
  (`brew trust wvmitchell/switchboard`). Then re-run `switchboard upgrade`. (If
  `brew update` fails but the upgrade still lands, it's only a note.)
- **`upgrade` stops at `git merge` in a clone.** The update would overwrite an
  untracked or ignored file in your clone, and git names it. Move that file aside,
  then re-run `switchboard upgrade`.
- **`worktree hooks: not refreshed — … wasn't the switchboard on your PATH when this
  started`.** You ran a different copy of switchboard (a clone's `bin/switchboard`, say).
  It leaves the hooks alone so they don't end up pointing at that copy. Run
  `switchboard upgrade` instead. If that run was an `install` that just put this copy on
  your PATH, run `switchboard install` once more: the second run owns the command.

## Related

- [Tutorial: getting started](tutorial-getting-started.md)
- [CLI reference](reference-cli.md): `install`, `uninstall`, `enable-hooks`, `doctor`
- [Explanation: distribution](explanation-distribution.md)
- [How-to: housekeeping & diagnostics](howto-housekeeping.md)
