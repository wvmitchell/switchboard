# Changelog

Notable changes per version. Format loosely follows
[Keep a Changelog](https://keepachangelog.com/); versions match the `vX.Y.Z`
prefixes in the git history and `lib/switchboard/version.rb`.

Upgrade with `switchboard upgrade` (0.52.0 and later); it re-wires tmux and your
worktrees' hooks too. See the "Upgrading" section in the README.

Issue and PR numbers cited for v0.49.1 and earlier (and in older code comments)
refer to the project's earlier, private repository; the public tracker starts at #1.

## [0.98.1] — The sidebar stops tearing (2027-01-01)

### Fixed
- The sidebar no longer flickers or shows half-drawn rows while a dot pulses, most
  visibly over SSH. Each frame now reaches your terminal in one piece on terminals and
  tmux versions that support synchronized output (tmux 3.8 with the `sync` feature).
  Elsewhere each row is drawn before the rest of it is cleared, so a row is never blank.
- A pulsing dot sends one changed row instead of the whole sidebar, and an idle sidebar
  sends nothing, so there's far less repaint traffic over a slow link. Press `C-l` to
  redraw in full at any time, and the sidebar redraws itself in full at least once a
  minute.
- A long branch name in wide characters (CJK) no longer runs past the pane's edge.

## [0.98.0] — `o` and `O` work over SSH (2026-12-16)

### Added
- Press `o` or `O` while connected over SSH and the page opens on the machine you're sitting at,
  not the one switchboard runs on. iTerm2 opens it (it asks first, once per site if you let it).
  Other terminals get the link on the clipboard, and on the status line either way.
- Over SSH the status line says what happened: no PR for the branch, `gh` not logged in, a lookup
  that timed out. Before, the key did nothing you could see.
- At the machine itself, both keys work as before. mosh and Tailscale's own SSH server aren't
  recognised, so pages still open on the remote machine there. See "Open pages over SSH" in
  `docs/howto-keybindings.md`.

### Fixed
- A Claude session whose name held half of a cut-off emoji lost its `⇅` and `◷` marks, because
  Ruby's json library refused the whole file. Its file is read again.

## [0.97.5] — A deleted folder-project session no longer comes back (2026-12-16)

### Fixed
- Delete a folder-project session that has files in it with `d` and it stays deleted. If its
  agent took a moment to exit, switchboard used to keep the folder, so the workspace came back
  in the sidebar with no session. Monitors were prone to it, because Claude leaves a lock file
  in their folder. The delete now gives the agent up to five seconds to exit.
- If something is still running in the folder after that, the folder is kept and tmux names the
  process, as before. Switchboard never stops it for you.
- If the folder disappears while the delete is waiting, it counts as deleted, and switchboard
  forgets the workspace's name and state.

## [0.97.4] — A deleted branch no longer keeps a row in the sidebar (2026-12-15)

### Fixed
- Delete a branch that never had a PR and its row under the workspace goes away on the
  sidebar's next refresh. Rows are read from the worktree's reflog, which still names every
  branch it was ever on, so a scratch branch used to stay listed after it was gone.
- A deleted branch that had a PR keeps its row and badge, so a workspace still shows the PRs
  it merged. If switchboard hasn't heard about the PR yet, the row appears along with its
  badge.
- Deleted branches with no PR no longer use up `max_branch_history`: older branches that still
  exist take those rows.
- If the branch row you have selected goes away, the cursor moves to its workspace instead of
  landing on another one. If the whole workspace was deleted somewhere else, the cursor stays in
  the same project.
- `git checkout --detach` no longer leaves a `HEAD` row under the workspace after you switch back
  to a branch.

## [0.97.3] — restart-stale reaches Remote Control sessions again (2026-12-14)

### Fixed
- `switchboard restart-stale` restarts sessions with Remote Control on again. Claude Code
  2.1.341 lowercased its Remote Control menu's footer, so every such restart had ended
  `[menu-unrecognized]` with nothing done.
- A key now goes into that menu only when the whole menu is on screen: its heading, the
  three options it always has and its footer directly below them. An old menu left above
  another dialog never gets a key, whatever that dialog's footer says.
- If Claude rewords the footer again, the menu is still closed with Esc as long as the
  footer mentions Esc, and nothing in it is chosen. A menu that looks more different than
  that gets no key at all, and the report says to press Esc there if it is still open.
- A `[menu-unrecognized]` line names the file holding the screen that attempt kept, and
  that file holds only the menu's own lines.

## [0.97.2] — Sessions started at login reach your local network again on macOS 27 (2026-12-14)

### Fixed
- On macOS 27, sessions started at login couldn't reach devices on your local network
  (`No route to host`, errno 65) though Switchboard was allowed in System Settings. macOS 27
  gives the tmux server Switchboard.app's permission only while the app is running, and the
  app used to exit once switchboard had started. The login item now stays running beside
  the tmux server it started (a small `switchboard-hold` shell) and exits when the server
  does, even when `boot` reports a failure after starting it. A server already running when
  you upgrade keeps no access: log out and in once.
- `switchboard upgrade` no longer reloads a login item that's holding the running tmux
  server, since that would end its Local Network access: it writes the new item for your
  next login. `login-item on` still reloads at once, and says what it costs first.
- `boot` no longer reports Local Network "allowed" for a server that's refused: once the
  server is up it asks again from inside it, and logs `[lan-refused]` when the server's
  answer differs. `login-item on` reports the server's answer, never `boot`'s alone.
- `doctor` shows the login item running beside its server as healthy (only when launchd's job
  is the one holding it) rather than as a login
  that never finished, and says when that hold has stopped (a reload, `login-item off`) while
  the server lives on, which on macOS 27 ends the server's access. `doctor --lan` leads its
  fix with that.

## [0.97.1] — A clone's switchboard no longer rewires your installed one (2026-12-08)

### Fixed
- Running `enable-hooks`, `install` or the sidebar's `n` from a copy of switchboard
  that isn't the one on your PATH (a clone's `bin/switchboard`, say) no longer
  repoints your global codex hooks or the shared agent-state reporter at that copy, so
  deleting the clone can't break every workspace's dots. That copy still adds a
  reporter that's missing, and says which binary ran and which one is installed when
  it leaves something alone.
- A first codex block asked of a clone while another install owns the `switchboard`
  command is refused, with the installed switchboard's own command to run instead.
- `enable-hooks` exits 1 when the path isn't inside a git worktree or folder session,
  and names the path it tried.
- An unreadable `~/.codex/config.toml` is now reported as unreadable, not as hooks
  that were never enabled.
- `install` repairing a codex block whose commands changed now reminds you to run
  `/hooks` in codex once to trust them again, as `upgrade` already did.

## [0.97.0] — `bin/test -j` runs the suite about four times faster (2026-12-07)

### Added
- `bin/test -j 4` runs the offline suite one process per test file, four at a time: about 52 s
  instead of 3 min 20 s on a laptop, with the same tests and counts. A failing file's output,
  a rerun command for it, and the five slowest files print at the end. Ctrl-C stops every
  child, including processes the tests started. `bin/test` alone still runs serially.
- `SMOKE_SHARD=i/N bin/test-smoke` runs one of N slices of the real-tmux smoke layer. A red
  slice prints the commands that rerun it and each failing file.

### Changed
- CI: the Ruby 4.0 job runs `bin/test -j 4`, and the Ruby 3.3 job stays serial so state
  leaking from one test file into another still shows up. The smoke layer runs as four
  blocking jobs of about a minute each instead of one of about four. CI runs once per push to
  a pull request (not twice) and a new push cancels the previous run.
- `restart_rc_test` drops two real waits: 13.7 s down to 1.7 s.
||||||| 68a3690
## [0.96.1] — a Claude ◆ clears when you answer it (2026-12-07)

### Fixed
- When you answer a Claude permission prompt or question, its `◆` turns to the spinner
  within a scan, instead of staying up until the approved command finishes. This works
  even when you answer between two of the sidebar's scans, and the finish still rings
  once, never twice.
- Rejecting a prompt with Esc still rests the `◆` as `●` silently, now also after
  Claude's six-second reminder rewrote the prompt's report.
- A prompt left open more than 15 minutes clears on its answer too.
- A hot reload of the sidebar keeps an answered prompt answered, so it doesn't ring
  again.

## [0.96.0] — Sessions started at login can reach your local network (2026-12-07)

### Added
- Start at login now runs through Switchboard.app, a small launcher that ships with the
  Homebrew formula. macOS gives Local Network access to the app that starts a process, and a
  login item had none to give, so sessions it started couldn't reach devices on your network
  (`No route to host`). The first login after upgrading asks once to allow Switchboard to find
  devices on your local network; after that, every session at login has it. The launcher is a
  frozen, auditable C program of about 80 lines, committed prebuilt with its source, and CI
  rebuilds it to check the bytes match.
- At login, switchboard checks Local Network access before starting tmux and waits up to 15
  seconds for you to answer the prompt. The result is in `switchboard login-item status` and
  `doctor`, with a reason and a fix when access was refused.
- `switchboard doctor --lan` tests whether the running tmux server can reach your local
  network, and says what to change when it can't.
- `switchboard login-item on --no-launcher` keeps the old shape (no app, no prompt), and
  `--launcher` puts the app back. `install --at-login --no-launcher` does the same at install.
- `login-item on` waits until the boot it started is running, and says how it went.

### Changed
- `switchboard upgrade` moves an existing login item onto the launcher and reloads it, and
  `doctor` and `login-item status` say when launchd is still running an older copy of the item
  than the file on disk.
- Folder prompts for projects in Documents, Desktop, Downloads or on an external volume now
  name Switchboard. The reload that `upgrade` or `login-item on` does lists those projects once,
  so their prompts appear while you're there to answer them; a listing still waiting on a
  prompt is stopped after ten seconds.

## [0.95.3] — The home tank's creatures are bigger, animated and have depth (2026-12-07)

### Changed
- The home tank's fish and crab are redrawn at about twice the size, with more detail and a
  second color on their fins, eyes, stripes or spines. Each creature's body keeps its own color,
  which still shows its workspace's state. It's dimmed with no agent and bold until you look.
- Tails and claws move through three poses, and how fast they go follows the state. A thinking
  agent's fish swishes fast, a resting one lazily, and a blank one slowest of all. Every
  creature keeps its own pace and resting fish sometimes coast, so the tank never beats in
  unison. Calm creatures slow down further at night.
- The tank has depth. Creatures drift nearer and farther as they swim, passing in front of and
  behind the ship, the rock, the sign, the weed and each other. Bodies, the rock and the ship's
  hull are solid, so nothing shows through them. A creature waiting on you still comes to the
  glass, in front of everything, and the one under the sidebar cursor swims forward while it wiggles.
- A crowded or small tank draws today's small, one-color creatures instead, switching back once
  there's room. `SWITCHBOARD_TANK_SCALE=big` or `small` forces a size, but a pane too small
  for big creatures still gets small ones.
- After ten quiet minutes the tank slows its frame rate unless something is thinking or waiting
  on you; an unread finished turn no longer keeps it at full speed.

### Fixed
- A crab waiting at the glass no longer drops back to the sand between taps, and two creatures
  waiting on the same side of the tank take separate rows, so both `·tap·` marks stay readable.
- A newly hatched fish no longer grows past the edge of the tank while it wiggles.
- If drawing the tank ever fails, its paused screen now says in plain text to run
  `switchboard doctor`, `switchboard reload-sidebars`, or press Enter for a shell.

## [0.95.1] — doctor stops warning about a /resume, and about folder projects' PR badges (2026-12-06)

### Fixed
- After a `/resume` inside Claude, `doctor` no longer says Claude ended a session for a reason
  switchboard doesn't know. The conversation it left was already forgotten, and the one it
  opened recorded, as before; the warning from before this release goes away too.
- `doctor` no longer lists a folder project's PR badges as "never fetched": a folder project
  has no git, so it never has any.

## [0.95.0] — Switchboard starts at login and brings everything back (2026-12-06)

### Added
- Start at login (macOS, Homebrew): `switchboard install --at-login`, or
  `switchboard login-item on|off|status`, adds a login item that starts switchboard with no
  terminal, so after a reboot every workspace that was running comes back on its own. It starts
  through your login shell, with the few settings switchboard reads taken from the shell you
  turned it on in. Coming back after a power cut with nobody there also needs macOS to start up
  and log in by itself; switchboard says so and changes none of it.
- `switchboard boot` starts switchboard without attaching a terminal (the login item runs it;
  you can too, over ssh), and starts a pending restore on one that's already running.
- A restore waits for each agent's provider to answer before resuming it, so a resumed agent's
  first turn isn't spent offline: not at all when a sidebar starts it, up to two minutes when
  you run `switchboard resume-all` (`--no-wait` skips it), as long as it takes at login.
- `doctor` shows the login item and the last start at login, workspaces still waiting to come
  back, and restored monitors that haven't started looping again.

### Changed
- Which workspaces are running is now recorded by tmux hooks when a session opens or closes,
  so it stays right with no sidebar on screen. A failed project listing never counts as a
  workspace being gone.
- What a restore couldn't finish (a provider offline, a project folder not mounted yet, a quit
  mid-run, a second power cut while waiting) stays pending for the next start instead of being
  dropped. A workspace you open by hand in between is yours again, and stays closed if you close it.
- `install` and `uninstall` refuse an argument they don't know, before changing anything.
  `uninstall` used to ignore its arguments, so a mistyped flag ran a full uninstall.
- `switchboard upgrade` keeps an existing login item pointed at the new version.

### Fixed
- Deleting the workspace you're in could leave its worktree behind: the background remover
  could be killed with the session before it got going.

## [0.94.0] — Scripts and agents can tell why add, clone, create or remove refused (2026-12-06)

### Changed
- `switchboard add`, `clone`, `create` and `remove` now exit non-zero when they refuse,
  where they used to print the reason and exit 0. A refusal is one line on stderr: a
  `[token]` that names the cause, what changed (usually nothing), and the fix. The tokens and
  their exit codes (1 for a name or path, 4 for a rule or state, 70 for a failure, 64 for
  usage) are listed in the CLI reference and won't change meaning. A setup script that runs
  these under `set -e` now stops at a refusal instead of carrying on, so add `|| true` where
  carrying on was intended.
- Running `create` or `add` again for a project that's already registered the same way is
  no longer a refusal. It says so and exits 0, so a setup script can be rerun safely.
- An empty argument (`switchboard add app ""`, say) is refused as usage instead of meaning
  the current folder.

### Fixed
- In a folder project, a session folder whose marker was lost, or one an interrupted delete
  left behind, now counts when `switchboard delete <name>` looks for a match. The name never
  resolves to a same-named workspace in another project because the real one went unseen.
- A failed `clone` never prints a password or a URL's query values. git can't stop to ask
  for HTTPS credentials, and its message is cleaned before it's shown.
- When the sidebar's `d` couldn't remove all of a folder session's files, a later
  `switchboard delete` or `prune` can now finish it; before, it read as still running until
  the sidebar restarted.
- A full disk or a read-only config makes `add`, `clone`, `create` and `remove` refuse with
  a token instead of printing a Ruby error.
- `switchboard enable-hooks` and `disable-hooks` find a folder project's root, and doctor no
  longer suggests `rm -rf` for a folder session whose delete was interrupted.

## [0.93.0] — A resumed agent knows what the restart cut short (2026-12-06)

### Added
- An agent that was mid-turn when switchboard went down is told, when it comes back, that
  its turn was cut off, and to check where it got to and carry on, instead of sitting idle
  at its prompt. One that was waiting for an approval is told to ask again rather than go
  ahead, and one that had a background agent or shell running is told that work was stopped.
  `q` notes this before it closes anything; after a crash or a reboot, the dots' last reports
  and the ◷ hold say the same.

## [0.92.1] — The dry run previews your next quit (2026-12-06)

### Fixed
- `switchboard resume-all --dry-run` with no restart pending said `skip: session-exists` for
  every open workspace. It now shows what a `q` would bring back on the next start, and which
  monitors would be told to pick their loop back up.

## [0.92.0] — Workspaces come back on their own after a restart (2026-12-06)

### Added
- When switchboard starts again after `q`, a crash, a reboot or a dead tmux server, every
  workspace whose session was running comes back on its own, its agent resuming the
  conversation it was in, with no workspace opened by hand. Monitors come back first and are
  told to pick their loop back up. A session you closed by hand stays closed until you open
  it.
- `q` and `switchboard quit` say how many agents will come back, and name any running
  workspace that won't, with the reason.
- `switchboard resume-all --dry-run` shows what would come back. The sidebar's footer reads
  "resuming 2 of 5" while a restore runs, and `doctor` reports a restore that failed.

### Changed
- An agent whose conversation started in a subfolder of its workspace resumes there.

## [0.91.0] — Opening a workspace resumes its agent's conversation (2026-12-06)

### Added
- After `q`, a reboot, a crash or a dead tmux server, opening a workspace again resumes the
  conversation its agent was in (`claude --resume` or `codex resume`, with your
  `session_command`'s flags) instead of starting fresh. Remote Control comes back for a
  Claude session that had it, and a session that was running a background monitor or loop
  is told to pick it back up. An agent you end yourself (`/exit`, Ctrl-D, Codex `/quit`)
  stays ended, and so does a deleted workspace.
- When a workspace can't resume (its agent is still running, its conversation file is
  gone, the worktree was recreated, the last two resumes didn't come up, or
  `session_command` can't be extended safely), the new pane says why before the fresh
  start, and `switchboard doctor` lists it.
- `resume_on_restart: false` (globally or per project) turns it off.

## [0.90.0] — Projects with no git, for agents that don't work on code (2026-12-06)

### Added
- **Folder projects.** `switchboard create --folder ops` (or `a`, then `f`, in the sidebar)
  makes a project with no repo behind it, for a standing agent that watches your other
  workspaces or tidies notes. Each session is its own subfolder and gets everything a
  workspace has: a dot, a sound when it finishes, a name it can choose, a tmux session and
  a clean delete. There's no branch, PR badge or diff count, and the global setup command
  doesn't run there. See `docs/howto-folder-projects.md`.
- After making one, switchboard prints the command to trust its folder once in Claude, so
  its sessions start without the trust dialog. In the sidebar, `o` opens a pane there to
  answer it.
- **A folder session's files are never deleted unasked.** If its agent left anything,
  `switchboard delete` refuses with `[has-files]` (exit 5) and lists what's there, naming
  any git repository inside first; `--force` is the override. The sidebar's `d` shows how
  many files, how big, and the newest before it asks. A git checkout inside that's linked to
  a folder outside it stops the delete even when forced (`[linked-worktree]`).
- `switchboard add <path>` with just a path re-adds a folder project you removed, sessions
  and all.
- `switchboard doctor` lists each folder project with its session count, and names a lost
  marker file with the one-line command that restores it. Prune never stops the agent in
  a session whose marker went missing.

### Changed
- Project names that would share a folder or tmux sessions with one already registered
  (`Ops` beside `ops`, `a.b` beside `a-b`) are refused when you add, clone or create.
- Delete output escapes tabs and newlines in file names, so a name can't fake extra lines.

## [0.89.1] — Working crabs kick up sand (2026-12-06)

### Fixed
- In the home tank, a crab whose agent is working now kicks up sand as it scuttles, the
  way a working fish trails bubbles. Before, a working crab left no trail, so counting the
  creatures with a trail undercounted your running agents.

## [0.88.1] — Tank creatures spread out when the pane grows (2026-12-06)

### Fixed
- When the home tank opened in a pane that hadn't reached its full size yet, every creature
  started in the left part of the tank and only drifted across over the next minute. A
  resize now keeps each creature at the same place across the width, so they fill the tank
  from the first frame, and a shrink no longer piles them against the right edge.

## [0.88.0] — Restart Remote Control sessions too (2026-12-06)

### Added
- `switchboard restart-stale` now restarts Claude sessions with Remote Control on. Claude
  won't restart a connected session, so switchboard turns Remote Control off, restarts the
  session, and turns it back on, after every session without it and one at a time. It waits
  until the session has been quiet for five minutes, so nobody using it from their phone is
  cut off, and it never turns back on Remote Control you turned off yourself. If anything
  goes wrong, Remote Control is turned back on and `doctor` says which session to check.

### Fixed
- A restart only counts once the session runs the installed version, not just a newer one.
- A session started as plain `claude` on a machine with more than one Claude install on PATH
  is now skipped and named, rather than restarted against whichever install PATH finds first.
- With Claude installed more than one way, one install's successful restart no longer
  unguards the sessions of another.
- Running `restart-stale` again while it runs now retries a session it gave up on earlier.
- A monitor's `∞` now survives a restart that Claude reports as a resume of the same session.

## [0.87.0] — Home is an aquarium of your workspaces (2026-12-05)

### Added
- **Home's work pane is now an aquarium.** Every workspace is a fish or a crab, and it
  moves the way its sidebar dot reads. It swims fast laps while the agent works, taps the glass
  when it's waiting on you, blows a big bubble when a turn finished and you haven't
  looked, and patrols evenly while a monitor runs. Each workspace keeps the same creature and
  color for life. A failed workspace leaves the tank (the sidebar's red `✘` is where
  failure shows) and comes back as an egg when a retry rebuilds it. A sunken ship and a
  town-limits sign (`◖═◗ Switchboard`, `pop. N`) hang in the water, the scenery dims after
  dark, and it all reads on light and dark terminals. The tank does no scanning of its own:
  the home sidebar shares what it already drew.
- **`~` in the sidebar takes you home** from any session.
- **Moving home's cursor onto a workspace makes its creature wiggle,** so you can learn
  which is which.
- **Enter in the tank gives you a login shell.** Every other key is ignored, and pasted
  text never runs.
- `home_tank: false` keeps a plain shell in home; run `switchboard reload-sidebars` to
  turn a running tank back into one.
- `switchboard doctor` shows a `home tank:` line saying what home's pane is running and
  what to do about it.

### Changed
- **Upgrading never replaces the shell your home already has.** The upgrade prints a line
  instead: type `exit` in home's shell to get the tank.
- **`e` leaves the tank as a one-row waterline** under the config editor, saying how to get
  back, and the tank fills back out when you quit the editor.
- `switchboard reload-sidebars` and `upgrade` also restart the tank on new code. They
  test-run its binary first, and they never touch a shell you opened from it.
- `switchboard sandbox` boots home with the tank.

## [0.86.2] — Workspace listing moved, no behavior change (2026-12-05)

### Changed
- Internal only. Listing a project's workspaces, and finding which repo a folder's agent
  hooks belong to, each go through one place now instead of asking git directly from a
  dozen. Nothing you run behaves differently; it's groundwork for folder projects.

## [0.86.1] — Ready for folder projects (2026-12-05)

### Changed
- Groundwork for folder projects, projects with no git behind them that a coming release
  adds. This release can't create one, but it recognizes one and leaves it alone: it lists
  no workspaces for it, never prunes its sessions, never calls its folders strays or their
  state leftovers, and leaves its delete receipts for the newer release to finish. A
  folder project inside some other git repo is never mistaken for that repo, including
  by a command run from inside it or a path that reaches it through a symlink.
- `switchboard create --folder` (either position), `switchboard add` on a folder project or
  any folder inside one, and a new workspace in one (`n` in the sidebar, `switchboard new`)
  refuse and point at `switchboard upgrade`, instead of creating anything with git. A
  project name can no longer start with `-`, so an option is never read as a name.

## [0.86.0] — Restart out-of-date Claude sessions in one command (2026-12-05)

### Added
- `switchboard restart-stale` restarts every Claude session still running an older version
  than the one installed. It types `/restart` into each, in the background, only between
  turns, with nobody at the pane and nothing typed in its prompt. One session goes first and
  must come back on the new version before the rest are touched; the session that ran the
  command goes last. `-n` shows the plan, `--status` what it's doing, and `doctor` lists any
  session it couldn't restart, with the fix. Sessions with Remote Control on are listed with
  the steps to do by hand for now.

### Changed
- A monitor's `∞` now survives an in-place `/restart`: the same Claude process restarting
  keeps the loop it declared, so it keeps the dot.

## [0.85.1] — Groundwork for restarting out-of-date agent sessions (2026-12-04)

### Changed
- No change in what you see. The code that types `/rename` into a Claude session after a
  workspace rename, and the checks that keep it from typing while you're at the pane, now
  live in a part of switchboard that other commands can share. A coming command that
  restarts out-of-date sessions will type through the same checks, and the two can never
  type into the same session at once.

## [0.85.0] — New workspaces appear at the bottom of their project (2026-12-01)

### Changed
- Workspaces in each project are now listed oldest first, so a new one lands at the bottom
  of its project instead of the top. A workspace you dispatch with `n` shows its `◌` row at
  the bottom from the moment you press `↵`, and stays there once git lists it. `J`/`K`
  work as before, and a workspace created after you move one still lands below it.
- A workspace whose creation time can't be read, such as a worktree whose folder was
  deleted outside switchboard, sorts last in its project.
- An order you set earlier with `J`/`K` now shows mirrored, once: a workspace you moved to
  the top sits near the bottom. Move it again, or delete the files in the order folder to
  go back to plain oldest-first.

## [0.84.0] — Click a sidebar row to pick it, click again to open it (2026-11-22)

### Added
- With tmux's `mouse` on, the sidebar takes clicks. A left click selects a row, so `r`,
  `p` and `↵` act on it. A click on the row that's already highlighted does what `↵` does
  (switches to the workspace or branch, or folds the project), so a double-click on any
  row opens it too. The `?` overlay lists `click  select; again = ↵`.
- An open waits about a third of a second after your last click, so tmux's own
  double-click handling runs first and focus lands on the agent you opened, not on the new
  session's sidebar. A key you press or leaving the pane in that moment cancels it.
- `switchboard doctor` prints a `sidebar clicks` line. It says whether clicks are on, which
  switch turned them off, and any `sb/` session whose own `mouse` setting differs from the
  global one.
- A `sidebar_mouse` config key (default `true`). Set `sidebar_mouse: false` to get the
  old sidebar back: no clicks, and its text selects natively, while the rest of tmux keeps
  the mouse.

### Changed
- While clicks are on, the mouse wheel over the sidebar does nothing instead of scrolling
  it into copy-mode, and dragging there no longer selects text. Your terminal's selection
  modifier (often ⌥ or ⇧) still selects. `sidebar_mouse: false` restores both.

## [0.83.1] — A paste is never keys in the sidebar (2026-11-22)

### Fixed
- A bracketed paste into the sidebar no longer runs as keystrokes anywhere. The sidebar
  turns bracketed paste on for its whole life (it used to, only while the `n` task prompt
  was open), so a paste into the tree is dropped with a notice to press `n` first instead of
  firing its letters (`d` … `y`, `q` … `y`, `e`, `o`, moves). A `/` search being typed takes a
  paste as query text, and a `y/N` confirm or the `a` menu reads one as no. This covers
  tmux's `prefix ]` and your terminal's own paste; tmux's pane-menu Paste (`prefix >`) isn't
  bracketed and still arrives as typed keys. A paste whose end marker is lost ends after 5
  seconds without input, and a notice says so when one stays open.
- A newline in a bracketed paste no longer submits any prompt: the rename and `a` prompts
  now fold it to a space, as the task prompt did. Press `↵` to submit.
- F1 to F4 no longer act as `P`, `Q`, `R` and `S` in the tree (F3 refreshed PRs) or type a
  letter into a prompt. Refresh is still `R`. A modified arrow such as Ctrl-← drops whole in
  a prompt instead of leaking `;5D` into a name.



## [0.83.0] — doctor and `switchboard name` use the names the sidebar shows (2026-11-20)

### Added
- `switchboard name [path]` prints the `project/name` of the workspace a folder belongs to,
  the other direction from `switchboard path`. It defaults to the folder you're in, works
  from any subfolder or file inside a workspace, and its output is what `path` and `delete`
  take, so `switchboard path "$(switchboard name)"` gives back the folder. Failures follow
  `path`'s format: `[not-found]` (exit 1), `[names-unreadable]` (3), and `[primary]` (4)
  for a project's own checkout.

### Changed
- `doctor` names a workspace the way the sidebar does. A renamed workspace keeps its
  placeholder folder, so each line about one workspace now leads with its `project/name`
  and puts the folder after it, `app/oauth-fix (~/worktrees/app/brave-finch-9468)`.
  The "hooks here" rows say which workspace "here" is, and a folder no workspace owns
  says it has no name. Commands inside a line still use full, escaped paths.

## [0.82.0] — Delete refuses while something still runs in the folder (2026-11-20)

### Added
- `switchboard delete` now finds every process whose working folder is in the workspace,
  not only its tmux session. A dev server left running in the background used to survive
  the delete and write the folder back. Now delete refuses and names it, `[busy]` when
  unforced and the new `[process-alive]` (exit 8) when forced, because delete never signals
  anything outside its session. You stop it (`kill 4242`) and retry. A process under the
  session's panes still goes with the session, an agent session with a terminal is left
  running, and a tmux server started in the folder is ignored.
- `doctor` names a process still running in a folder it suggests removing, with the `kill`
  to run first, so the folder doesn't come straight back.

### Changed
- After closing the session, delete waits only for the session's own processes, so an idle
  agent running in the folder from another terminal no longer holds it for 5 seconds.

## [0.81.0] — Workspaces list newest first, and J/K move them (2026-11-20)

### Added
- `J`/`K` in the sidebar move the highlighted workspace down or up within its project,
  and take a count (`3K`). On a branch row they move that row's workspace; on a project
  header they move the project. A moved workspace keeps its place across restarts, and
  every other sidebar repaints in the new order straight away. A move that can't be
  saved says which folder failed in the tmux status line.
- Remap them with `move_row_down` and `move_row_up` under `sidebar_keys`.

### Changed
- Workspaces in a project now list newest first (by when git created the worktree),
  instead of A–Z by their folder's original name. The order changes on upgrade, and
  there's no setting to restore A–Z; move rows with `J`/`K` instead.
- A workspace you dispatch with `n` shows at the top of its project while it builds,
  not at the bottom.
- The project order you set with `J`/`K` is saved in its own file; `config.yml` is
  never rewritten.

### Upgrading
- If you already mapped `J` or `K` to another action in `sidebar_keys`, it keeps that
  action; remap `move_row_down`/`move_row_up` to clear doctor's collision note.
- Run `switchboard reload-sidebars` so every open sidebar picks up the new order.

## [0.80.0] — Delete reports everything its plan promised (2026-11-19)

### Changed
- `switchboard delete`'s report now has one line for every line of its `-n` plan, in the
  same order: the folder, each session, each branch, the record, the stored name, the
  markers (a count per store), any ignored files, and Claude's history. Each line says
  `removed:`, `kept:` (with why), or the new `already gone:` (named in the plan but gone
  before the delete reached it, such as a branch deleted by hand or what an interrupted
  delete had already done). `no session`, `no stored name` and `no markers` read the same in
  both. Every line the report printed before keeps its exact text, except that a resumed
  delete now says `already gone: folder` instead of `removed: folder`. When finishing
  an interrupted delete, a session the dead run never closed reads `kept:` unless tmux no
  longer lists it, and a folder whose files are left stays `[partial]`
  (doctor names the `rm -rf`, and prune finishes it once they're gone).
- The dry run lists the stored name and the markers on their own lines instead of the
  combined "its name and every marker" line.

### Fixed
- `switchboard delete` now removes its Claude agents' rename-sync typing locks instead of
  leaving them for `prune` (doctor flagged them within the hour). It records the
  workspace's agents at preflight, waits up to 5 seconds after closing the session for them
  to exit, and drops a lock only once its agent is provably gone. An agent that may still be running keeps its
  lock, with a `kept: session lock` line. Locks are now only ever unlinked while holding
  them, by delete, prune or the worker's own sweep, so a worker typing for a reused pid
  never loses its lock.

## [0.79.0] — `/` searches only what's on screen (2026-11-19)

### Changed
- The `/` search now matches only rows you can see. A workspace inside a folded project is
  no longer found, and the project no longer unfolds to show it, so `/` stays a quick way
  to jump to a row in view and leaves your folds alone. A folded project's header still
  matches its own name.
- `Esc` no longer leaves a folded project open after a search, since a search never opens
  one.
- To search inside a folded project, end the search, press `↵` on the project's header to
  unfold it, then `/` again. (`↵` on a header during a search only ends the search.)

## [0.78.0] — An idle agent no longer blocks a delete (2026-11-18)

### Changed
- `switchboard delete` no longer refuses `[busy]` just because a
  workspace's agent finished more than 15 minutes ago. An agent counts as idle when its
  newest hook report is `done` and was written after the agent started, however old that
  report is. An agent whose hooks never report still needs `--force`.
- Delete now also reads Claude's own session for each running Claude, found by its
  command line or session file even when it runs under `node` or a wrapper like `npx`. An
  open permission dialog, background work Claude started (a background agent or shell),
  an idle only a moment old, or a session it can't read refuses `[busy]`, even when the
  hook says `done`. An agent a wrapper script restarted is judged by its own start time.
- An MCP server or hook command an agent starts after its last report no longer makes the
  workspace read busy: only the agents themselves are judged, not the helpers under them.
- The sidebar no longer deletes a tracked workspace's hook report after 24 hours, so the
  report delete relies on stays until the folder goes. Anything under the config's
  worktree root is kept too, even on a scan where git briefly fails to list that project.
  Only `done` and `waiting` are kept: a killed agent's `thinking` still goes after a day,
  and the sidebar now draws a workspace's freshest report rather than its deepest
  folder's. Reports from directories
  switchboard doesn't track are still cleaned up after a day. An agent that went idle more
  than a day before you upgrade has lost its report, so its workspace reads busy until the
  agent finishes another turn.

## [0.77.0] — A folded project shows what's waiting inside it (2026-11-18)

### Added
- A folded project header now shows, after its dim `(N)` count, the strongest thing its
  hidden workspaces want from you: `▸ switchboard (5) ◆`. A `◆` (a prompt is waiting) wins
  over a `✘` (a failure you haven't seen), which wins over a `●` (a finish you haven't
  viewed). Each one is drawn in its row's color. Working and resting rows add nothing.
- The glyph follows the hidden rows every frame. It appears within one scan of a new
  prompt and goes the moment you answer or view it. It doesn't blink, it never counts the
  workspace you're already in, and a narrow pane drops the count before the glyph.

## [0.76.0] — A waiting ◆ stays until you answer it (2026-11-18)

### Changed
- A magenta `◆` no longer fades into a plain bold `●` while the question is still open.
  For Claude, the sidebar now reads Claude's own session status, so a background subagent
  finishing a tool call during a permission dialog can't overwrite the `◆`. That overwrite
  no longer plays a chime or bolds the workspace either; the real finish after you answer
  still does.
- A permission prompt left open longer than 15 minutes keeps its `◆` as long as the agent
  is still running, for Codex and hook-only Claude too. A crashed agent's `◆` doesn't
  linger: a hidden sidebar drops it at its next visible scan, and an abandoned prompt's
  report is cleaned up after a week.
- Rejecting a Claude dialog with Esc settles the row to a resting `●` about two seconds
  later, with no chime, in hidden sidebars as well as the one you're looking at.

## [0.75.0] — A delete takes its PR badges with it and sends other clients home (2026-11-17)

### Changed
- `switchboard delete` and the sidebar's `d` drop the PR badges of the branches they deleted,
  unless another workspace still shows that branch in its history. This lifts 0.74.0's first
  known limit.
- `switchboard refresh` (and the sidebar's own refreshes) drop a cached badge once its branch
  is gone: no longer a local branch and no longer shown as a history row. When git can't be
  read, nothing is dropped. The final write takes a lock on the cache, so a refresh racing a
  delete can't write a deleted branch's badge back.
- A `--force` delete, and `d`, move anyone else attached to the session to `sb/home` before
  closing it, so they land back in switchboard instead of being detached. This lifts 0.74.0's
  second known limit.

## [0.74.0] — `switchboard delete`: remove a workspace from a shell, leaving nothing behind (2026-11-17)

### Added
- `switchboard delete <name> | <project>/<name> [--creation <id>] [--force] [-n]` removes a
  workspace's session, folder, its own branches, its stored name, its dispatch record and every
  marker switchboard kept for it. Built for an agent cleaning up after itself, it refuses
  anything that could lose work: uncommitted or untracked changes, commits on neither the base
  nor a remote (including ones only the workspace's history log or a submodule holds), and
  anyone still using it (an agent working, another attached client, a live ∞ or ◷). An agent
  idle at its prompt doesn't block it. Each refusal is one stderr line with a `[token]`, what
  changed (nothing, for a check) and the fix; `--force` is a human's override for those four
  and nothing else. `-n` prints the plan and changes nothing.
- `switchboard new` prints a `delete:` line under `id:`. `delete --creation <id>` deletes only
  the very tree that dispatch built, proven by a token in the tree's git admin folder.
- An interrupted delete leaves a receipt: the next `delete`, or `prune`, finishes it, and
  `doctor` names one that stopped while git still lists the workspace.

### Changed
- The sidebar's `d` now forgets everything switchboard kept for a deleted workspace too (its
  markers and dispatch record), not just its name and branches.
- A `switchboard new` record stays until its workspace is deleted, so `--creation` still finds
  it after you've looked at the row. After upgrading, run `switchboard reload-sidebars` before
  relying on `--creation`.
- `switchboard rename` refuses while a delete of that workspace is running.

### Known limits
- A deleted branch's PR badge stays in the PR cache, and a `--force` delete detaches other
  attached clients rather than sending them home. Both change in a follow-up release.
- Ignored files (build output, a `.env`, notes in a gitignored folder) go with the folder, as
  with `git worktree remove`; `-n` lists them first.

## [0.73.0] — doctor and prune find what deleted workspaces left behind (2026-11-17)

### Added
- `switchboard doctor` reports files a deleted workspace left in switchboard's own stores (a
  bold or ∞ marker, an agent's last state, a rename-sync note, a dispatch record), once
  they're over an hour old, and points at `switchboard prune`. It also names folders under the
  worktree root that git no longer lists as a workspace, with the `rm -rf` to run. A folder
  that still holds any git checkout is never named.
- `switchboard prune` clears those files and reports them by store:
  `cleared 3 leftover file(s) from deleted workspaces (attention 1, agents 2)`.

### Changed
- `doctor` changes no file. Its rename-sync check used to delete notes for workspaces that
  were gone; those are now leftovers `prune` clears.
- A rename-sync worker that outlives its workspace no longer leaves a note behind for it.

## [0.72.2] — Plain check marks when output isn't a terminal (2026-11-16)

### Fixed
- `doctor`, `install` and `upgrade` color their ✓ / – / ✗ / ! marks only on a terminal. Piped,
  logged or captured output now shows the plain mark instead of `[32m✓[0m`. Set `NO_COLOR` to
  keep them plain on a terminal too.

## [0.72.1] — A name with stray bytes no longer crashes rename (2026-11-16)

### Fixed
- `switchboard rename` drops bytes that aren't valid UTF-8 from the new name, like any other
  character a name can't use. Before, such a name stopped the command with a Ruby error.

## [0.72.0] — Renaming a workspace never moves its folder (2026-11-13)

### Changed
- `r` and `switchboard rename` change what a workspace is called (the sidebar row, the tmux
  session, the branch while it's unpushed, and Claude's session title) and never move its folder.
  Claude and Codex both find a workspace's history by its folder, so `claude --continue`, `/resume`
  and `codex resume` keep working after a rename, for both agents. Before, Codex lost its history
  on every rename and Claude's was carried by copying links into its private folders.
- The folder keeps its placeholder name for life, so `git worktree list`, your shell prompt and
  editor titles show it. The chosen name is stored in `~/.local/state/switchboard/names`
  (override `SWITCHBOARD_NAMES_DIR`); back it up like your config.
- `switchboard rename` no longer prints a `cd` line: nothing moved. Every failure is one stderr
  line led by a stable token (`[exists]`, `[stale-peers]`, `[partial]`, ...) saying what happened,
  what changed and what to do.
- tmux sessions are matched to a workspace by the folder they were started in, so a rename can't
  make prune kill a live session. If a rename couldn't rename the session, switching to the
  workspace finishes the job.
- Switchboard no longer reads or writes Claude's history folders; prune and doctor lost their
  history lines. Doctor now reports stored-name problems, each with the command that fixes it.

### Added
- `switchboard path <name>` prints the folder of the workspace with that name (or
  `<project>/<name>`, or its folder name): `p=$(switchboard path oauth-fix) && cd -- "$p"`.

### Upgrading
- `switchboard upgrade` reloads every sidebar. Until a sidebar runs this version, renames refuse
  with `[stale-peers]`; run `switchboard reload-sidebars`.
- Before running an older switchboard again, rename workspaces back to their folder names (a
  renamed one shows a name in the sidebar that differs from its folder; `switchboard path` shows
  the folder) or close them: an older prune matches sessions by name and could close a renamed
  workspace's session.

## [0.71.0] — New workspaces never reuse an old workspace's folder name (2026-11-13)

### Changed
- Placeholder names now end in a random four-digit hex suffix (`brave-otter-3f9a`). Claude and
  Codex key a workspace's history by its folder, so a name reused after its workspace was deleted
  could hand a new workspace an old one's conversations. The word lists also grew from 1,406 to
  about 15,000 pairs, for roughly a billion possible names. Existing suffixless placeholders still
  read as placeholders for the rename nudge, but a two-word name using any of the new words is
  treated as one you chose, so the nudge leaves it alone.

## [0.70.0] — Renamed workspaces keep their Claude history in real folders (2026-11-09)

### Changed
- Renaming a workspace now carries its Claude Code history by hard-linking every file into a real
  folder at the new path, instead of leaving a symlink in `~/.claude/projects`. Both the old and the
  new folder stay real directories, so tools that refuse a symlinked transcript folder (gstack's
  transcript guard) keep working in a renamed workspace, and `claude --continue` there finds the
  conversation.
- `switchboard prune` links files a renamed workspace's old session wrote after the rename, and cleans
  up the history symlinks older versions left: one with no running session is deleted (its target
  keeps the data), one a session still writes through becomes a real folder. `--dry-run` previews
  this, and it runs even with no tmux server.
- A new workspace no longer inherits an earlier workspace's history symlink at its name.

### Added
- `switchboard doctor` reports history symlinks left to clean up, files not yet linked, split
  transcripts, reused names and logged history errors.
- A rename whose history wasn't fully carried says so, and points at `switchboard doctor`.

## [0.69.1] — Keys that land with `n` or `r` can't submit the prompt by themselves (2026-11-09)

### Fixed
- A pasted or fast-typed line that holds `n` or `r` no longer starts an agent or renames a workspace before
  you've seen the prompt. The text waits in the prompt for your `↵`, and anything after its newline is dropped.
- Keys batched around a confirm's answer no longer fire on the tree once it closes.

## [0.69.0] — `↵` opens a lone workspace match, and `Tab` stops on it (2026-11-09)

### Added
- `Tab` while typing a `/` search stops on the matches, as `↵` used to. It's the way to use `o`, `r` or `d` on a
  unique name: `/name` `Tab` `o` opens that workspace's PR. It replaces `/name` `↵` `o` from 0.68.3, which now
  switches you away instead.

### Changed
- With the cursor on the only match, `↵` opens that workspace on the first press, and the footer says `↵ open`
  when it will. Anything you type after it goes to the agent, not the sidebar.
- A lone project header, a row still being built, and a workspace waiting on a prompt (`◆`) still stop on the
  first `↵`. A blind second `↵` on a permission prompt approves it, so a prompt left open keeps that stop for up
  to a day, even after its `◆` has aged out.
- Keys queued behind any `↵` that opens a row are dropped, so `n` `↵` aimed at the sidebar you just left can't
  build a workspace. The help page lists `↵`, `↵ ↵` and `Tab` for a search.

## [0.68.3] — `/` searches names only, and branch rows stay out of the matches (2026-11-06)

### Changed
- A search matches project and workspace names only, so `n`/`N`, the count and the highlight skip branch rows.
  A branch row is history that shares its workspace's session, and `↵` on one can't take you to that branch.
- A shared branch prefix no longer lights up every branch, and `z` no longer changes the match count.
- A folded project whose only match was a branch stays folded, and a query only a branch contains reads as no
  matches.
- Branch rows stay on screen. To reach a PR from a search, use `/name` `↵` `o` for a workspace's current branch.
  For an older one, use `/name` `↵`, then `j` down to its row and `o`.

## [0.68.2] — tests: a failed reload stays visible in `doctor`, and a resumed sidebar can't freeze on its children (2026-11-06)

### Changed
- No behavior changes. New tests cover a failed sidebar reload staying listed in `doctor` until a later reload
  lands, a failed reload's old deadline not shortening the next spread, the failure flag and an owed tag landing
  on the sidebar's own pane, and a resumed sidebar clearing every zombie without blocking on a child still running.

## [0.68.1] — a `;` key spelled differently from tmux keeps your binding, and `doctor` names the right key (2026-11-06)

### Fixed
- A `tmux_keys` value ending in `;` in a spelling tmux lists differently (`M-C-;`, listed as `C-M-;`) now
  saves what was on the key and gives it back. Before, moving off the key or uninstalling deleted your binding,
  even one you made after switchboard took the key.
- `doctor`'s "replaced a prior binding" row names the key tmux holds. It used to name the configured key, which
  was wrong after a refused key's fallback, a hand edit not yet applied, or a config that won't parse.

### Changed
- Removed an unused method, and pointed its test at the check that's actually used. The `;` escape now lives in
  one helper. Uninstall keeping a key you rebound now has a test.

## [0.68.0] — `/` searches the sidebar like vim (2026-11-06)

### Changed
- `/` now highlights matches where they are, in the full tree, instead of narrowing the list. Nothing is
  hidden, and a folded project with a match opens in that sidebar only, so your shared folds never change.
- `↵` takes two presses to open a row. The first keeps the search on, and the second opens the row under the
  cursor. In between, `j`, `k`, `r`, `d` and every other key work as usual, with the matches still highlighted.
- Matching looks for a case-insensitive piece of the text on the row, meaning a workspace name, a project name
  or a visible branch row. It no longer matches scattered letters, so `afb` won't find `app-feat-branch`.
- A sidebar that reloads itself after an upgrade now puts a row that has gone on its project header, ahead of
  the workspace you're in.

### Added
- `n` and `N` step through matches while a search is on, wrapping at the ends, and take a count (`3n`). The
  footer shows your place, as in `/auth [2/5]`. `Esc` ends the search and leaves the cursor where it is, and `n`
  is new workspace again.

### Removed
- Finding a workspace by a branch name it doesn't show. A branch only matches when its row is on screen.
- Creating a workspace by pressing `↵` on a project header during a search. `↵` there now ends the search.
  Press `Esc` and then `n`, with the cursor in that project.

## [0.67.0] — how many branch rows a workspace shows is now a setting, and the default is 10 (2026-11-06)

### Added
- `max_branch_history` sets how many branch rows a workspace shows. A workspace running a long series of PRs
  can keep them all in view instead of losing the oldest row. A change reaches running sidebars without a
  restart, and `switchboard doctor` names a value it can't use.

### Changed
- The default goes from 8 rows to 10, so workspaces with more than 8 branches show up to 2 more rows, and PR
  badges are fetched for those rows too.
- Rows added above no longer push the selection onto a neighboring row when you edit the config with `e`, or
  when an off-screen sidebar refreshes.

## [0.66.14] — the code gets a folder per layer, with no change to what switchboard does (2026-11-06)

### Changed
- The files in `lib/switchboard/` moved into `support/`, `adapters/`, `state/` and `ops/`, so a folder now says
  what a file is allowed to depend on. Running sidebars pick the change up through a hot reload, and can
  swap back to an older release.

## [0.66.13] — the sidebar's code reload gets its own class, with no change to how it swaps (2026-11-06)

### Changed
- The signal handling, pane tag, deadline, test run and exec behind a sidebar's hot reload moved out of
  `lib/switchboard/sidebar.rb` into `lib/switchboard/sidebar/reloader.rb`. The resume payload, the pane
  options and the signal keep their meanings, so sidebars on older releases swap to this one and back.

## [0.66.12] — the sidebar's presence reads get their own module, with no change to what it shows (2026-11-05)

### Changed
- The reads behind the sidebar's dots, ◷, ⇅, ∞ and alerts moved out of `lib/switchboard/sidebar.rb` into
  `lib/switchboard/presence.rb`. They run in the same order, and running sidebars pick the change up
  through a hot reload.

## [0.66.11] — the update line's code gets its own class, with no change to what it shows (2026-11-05)

### Changed
- The code behind the sidebar's "newer release" line moved out of `lib/switchboard/sidebar.rb` into
  `lib/switchboard/sidebar/update_cue.rb`. The line shows, hides and checks for releases as it did,
  and running sidebars pick it up through a hot reload.

## [0.66.10] — A key switchboard took comes back when it lets go (2026-11-05)

### Fixed
- Moving your toggle or home key, or uninstalling, left the old key unbound even if it had done
  something before. It now comes back, including tmux's own `choose-tree` on `prefix-s`, and a
  binding you've made on that key since is left alone. An install upgrading in place has nothing
  saved for the key it already holds until tmux restarts.
- `doctor`'s "replaced a prior binding" note disappeared the next time tmux reloaded. It now stays
  for as long as switchboard holds the key, so new tmux servers on default installs see it for
  `prefix-s`.
- If tmux refused your configured toggle key, the fallback to `prefix-s` replaced a custom binding
  there with no record. It now records it and can give it back.
- From an install path containing a quote, `tmux-bind` bound a key that couldn't run. It now binds
  nothing, as `install` already refuses that path.
- Uninstalling always unbound `prefix-s`, even when it wasn't switchboard's. It now leaves it alone
  unless it's still bound to switchboard.

## [0.66.9] — Branch rows come back when a new workspace reuses a deleted one's path (2026-11-05)

### Fixed
- After you deleted a workspace and a new one later took the same path, sidebars that were
  already running showed it as a single branch, with no error, until they restarted or
  reloaded. Its diff counts also stopped updating after the first commit. Running sidebars
  now find the new workspace's history and counts on their next refresh.

## [0.66.8] — the keybinding code gets its own file, with no change to how keys bind (2026-11-05)

### Changed
- The code that binds your tmux keys moved out of `lib/switchboard/installer.rb` into
  `lib/switchboard/installer/keybindings.rb`. Keys bind, move and fall back as they did.

## [0.66.7] — the tmux code gets clearer homes, with no change to how it behaves (2026-11-05)

### Changed
- `lib/switchboard/tmux.rb` is now a small core plus concern files under `tmux/`. The code that
  reloads running sidebars moved into `CodeReload`, and the sidebar's `e` pane moved into `Editor`.
  Running sidebars, `reload-sidebars` and `e` work as before, and sidebars from older versions
  reload through this one and the other way around.

## [0.66.6] — `switchboard quit` works under a C locale (2026-11-05)

### Fixed
- Under a C locale, common in tmux panes started without `LANG`, `switchboard quit` reported
  closing your sessions but left them all running. Other commands that read from tmux could
  misread its output the same way. Session names with non-English characters now also read
  back correctly there.

## [0.66.5] — The delete prompt stays up until you answer it (2026-11-05)

### Fixed
- Pressing `d` could flash the delete question and take it away before you could answer. A
  background refresh landing on the open prompt counted as "no". The same went for the other
  y/N prompts, which now wait for a real key, including if you switch away and come back, the
  way `n` and `r` already do.
- Error messages and the `a` menu no longer vanish on a background refresh. They wait for a key
  while you're in the pane and close when you leave it.
- Leaving the pane while one of those prompts was open could open the repo in your browser.
- A fast double `y` on delete, read as one burst, could also answer the "uncommitted changes —
  force?" question. That question now only takes a `y` typed after it appears.

## [0.66.4] — a malformed hook payload can't leave the dot stuck (2026-11-05)

### Fixed
- A hook payload that's valid JSON but not an object, such as `[1]`, used to skip the Stop
  report, which could leave a workspace's dot on thinking, and left a SessionEnd's monitoring
  marker in place. Now it counts as an empty payload. No agent is known to send one.

### Changed
- The rest is internal. The sidebar's `q` and `switchboard quit` now share one teardown, and
  deleting a workspace shares one removal, so the two can't drift apart.

## [0.66.3] — `switchboard doctor` moved, no behavior change (2026-11-05)

### Changed
- Internal only. `switchboard doctor`'s checks now have their own file and take the config as
  an argument. It prints the same rows as before.

## [0.66.2] — agent hook handling moved, no behavior change (2026-11-05)

### Changed
- Internal only. What switchboard does when an agent's session starts or stops now has its own
  file, and "which workspace is this folder" has one answer for the commands and hooks that
  ask it. Installed hooks keep calling the same commands, so there's nothing to re-wire.

## [0.66.1] — empty install, config and Codex path variables count as unset (2026-11-05)

### Fixed
- An exported-but-empty `SWITCHBOARD_BIN_DIR` used to mean the current directory, so
  `switchboard uninstall` could remove dangling `switchboard` and `sb` links there, and
  `install` wrote them there. It now means `~/.local/bin`.
- An empty `SWITCHBOARD_CONFIG` used to read as zero projects with no error. It now means
  your real config.
- An empty `CODEX_HOME` used to mean `/config.toml`, and made Codex look installed. It now
  means `~/.codex`, which is what Codex itself does.

A redirect whose value came out empty now reaches your real files, so check a script's
variable is set before relying on it for throwaway state. If you ran an older version with
one of these empty, look in that directory for stray `switchboard` and `sb` links, or a
`[hooks]` block in a `config.toml`.

## [0.66.0] — deleting a workspace deletes its branches (2026-11-04)

### Changed
- Pressing `d` on a workspace now deletes the local branches it used, meaning the one it's
  on and any it checked out earlier. Before, branches were routinely left behind, even
  merged ones, and always when a branch had been squash-merged.
- This can delete unmerged work. When there's anything to weigh, the confirm lists the
  branches and marks with `!` any that aren't in the project's base. A squash-merged branch
  always carries that mark, so read the list before answering.
- Your base branch, `main` and `master` are never deleted. Nor is a branch another
  workspace is on or has used, until the last workspace that used it is deleted. A branch
  your project's own checkout is on or has used always stays. Branches on your remote are
  left alone.
- If there are too many branches to list in the pane, `d` offers to delete the workspace
  and keep its branches. It offers the same if another workspace's folder can't be read.

## [0.65.3] — empty path variables can't delete your files (2026-11-04)

### Fixed
- An exported-but-empty state variable, such as `SWITCHBOARD_STATE_DIR=`, used to point
  switchboard at the current directory, where `quit` and the sidebar's marker cleanup could
  delete your files. Empty now counts as unset for every state, cache and data location. An
  empty `XDG_STATE_HOME` or `XDG_DATA_HOME` now means the default under your home folder.
- A state, cache or data path with non-English characters no longer raises an encoding error
  under a C locale, which is common in tmux panes.

### Changed
- The rest is internal. Every state file's location now comes from one place, so these paths
  can't drift apart.

## [0.65.2] — internal tidy-up, no behavior change (2026-11-03)

### Changed
- Nothing you run behaves differently. The code that finds where switchboard is installed
  now works it out in one place instead of three. Hot reload, `switchboard install` and
  `switchboard sandbox` all read that one answer, so they can no longer disagree about
  where the running code lives.

## [0.65.1] — internal tidy-up, no behavior change (2026-11-03)

### Changed
- Nothing you run behaves differently. A few internal constants moved to the modules that own
  them: the git timeouts and branch-history cap now live with the git helpers, the name
  cleanup for new workspaces lives with the placeholder names, and the session kinds
  Claude writes live with the code that reads Claude's session files. `switchboard doctor`'s
  "unknown session kind" check reads the same list from its new home.

## [0.65.0] — every new workspace gets its hooks (2026-11-03)

### Changed
- Every worktree switchboard creates now gets its Claude hooks. The agent dots, the done
  chime, auto-naming, monitoring and the `switchboard new` instruction all ride them. The
  `auto_rename`, `background_presence` and `agent_dispatch` settings now only choose which
  instructions an agent gets; turning them off no longer skips installing hooks.
- `agent_state_hooks` is retired. If your config has `agent_state_hooks: false`, new
  worktrees now get hooks anyway, and `switchboard doctor` names the key as retired.
  Worktrees you already have keep whatever they had. To keep one worktree hook-free, run
  `switchboard disable-hooks` in it; to keep a whole project free of Claude hooks, add that
  line to its setup script (`worktree_creation_command`).
- `switchboard disable-hooks` now says it affects only this worktree, and exits 1 when
  switchboard's hooks are still there afterwards instead of reporting success. A malformed
  settings file of your own, with none of switchboard's hooks in it, is left alone.

### Fixed
- Switchboard no longer writes its hooks through a `.claude/settings.local.json` (or a
  `.claude` folder) that a repository commits as a symlink. Such a link could point outside
  the worktree, for example at your global Claude settings. The warning names where the
  link leads. A link you make yourself, such as into a dotfiles repo, still works.

## [0.64.0] — start a workspace from the command line (2026-11-02)

### Added
- `switchboard new <project> "task"` starts a new workspace with an agent already working
  on the task, the same way `n` does in the sidebar. Use `.` for the project you're in, or
  any registered project's name to start one in another project. It returns at once; the
  sidebar shows the `◌` row and chimes when the workspace is ready. Pipe a long brief in
  with `-` (`cat brief.md | switchboard new api -`).
- `switchboard projects` lists your registered projects and marks the one you're in with
  `*`. `--names` prints just the names.
- Agents now know about `switchboard new`, so you can ask one to "have another workspace
  research this and make a plan". A short instruction says to use it only when you ask,
  and to keep using their own subagents for their own work. Set `agent_dispatch: false`,
  globally or per project, to leave it out; the command still works.

### Changed
- `new` refuses, with a reason, anything that would reach the agent wrong. That covers an
  unknown project, an unquoted multi-word task, a task starting with `-`, a task over
  64 KiB, a brief that isn't valid UTF-8 or contains a NUL byte, a piped brief that never
  arrives, and a project whose agent command can't take a task. Nothing is built when it
  refuses.
- A workspace started by `new` never reuses an existing one, including the one you're in.
- An agent started from another agent's brief is told so, and won't start more workspaces
  because of it unless you ask directly.
## [0.63.0] — a folded project shows its workspace count (2026-11-02)

### Added
- A folded project now shows how many workspaces it's hiding, in dim grey after its name:
  `▸ personal-site (4)`. The number is what unfolding would show, so a dispatch that
  failed still counts until you clear it. An empty project shows no count, and the count
  goes away when you unfold or filter with `/`.

### Fixed
- Workspace and project names with wide characters (Chinese, Japanese, Korean, and most
  emoji) no longer push their row past the edge of the pane. Names are now measured by the
  columns they take on screen, so the diff counts and PR badges stay lined up. A long
  project name gives up its own letters before it gives up its count.

## [0.62.0] — counts on the sidebar's movement keys (2026-10-29)

### Added
- Type a count before a move key to move that many rows, as in vim: `3j` moves down three,
  `10k` up ten. It works with `j`/`k` (or your remapped keys) and with `↓`/`↑`/`Ctrl-N`/`Ctrl-P`.
  Any other key, or leaving the pane, drops a half-typed count. A digit you've bound to an
  action in `sidebar_keys` keeps doing that action.
- While you're typing a count, the footer shows it (`3… · ? help`). Set
  `count_indicator: false` to hide it; counts still work.

## [0.61.0] — a PR waiting on review shows yellow (2026-10-29)

### Changed
- A PR badge now tells you when an open PR is held by review. It turns yellow while the PR
  waits on a required review or has changes requested, and stays green once approved (or in
  a repo with no required-review rule). Drafts, which used to be yellow, are now grey.
  Merged (magenta) and closed (red) are unchanged.
- The header's "PRs open" count includes the yellow, review-held PRs and still leaves
  drafts out.
- Badges cached by an older version pick up their review state on the next refresh.

## [0.60.9] — a reload signals sidebars before its slow checks (2026-10-29)

### Fixed
- `switchboard upgrade` and `reload-sidebars` could, in a rare race, quit an unrelated program
  of yours. They read every sidebar's process id up front, then could spend seconds checking
  older sidebars' releases before signaling the rest; a sidebar that closed in that gap could
  have its id reused, and the reload signal would land on the new process. Every sidebar that
  takes the signal is now signaled before any of those checks run.

## [0.60.8] — the reload summary counts every sidebar (2026-10-29)

### Fixed
- `switchboard upgrade` and `reload-sidebars` no longer leave a sidebar out of their summary
  when it closed between being listed and being asked to reload: it's now reported as
  "closed before the reload reached it". "Failed to reload last time (asked again now)"
  counts only the sidebars that really were asked again (or are already mid-reload).

## [0.60.7] — a reload no longer swallows a "come look" alert (2026-10-28)

### Fixed
- A `switchboard monitoring notify` that landed while an on-screen sidebar was reloading was
  never rung when none of your workspaces had a hooked agent: the new code took the empty
  hand-over as "never scanned" and skipped the alert check. It now rings once, including on
  the reload from an older release. (One rare case remains on that first hop: a hand-over
  too large to carry, over 64 KiB, from an older sidebar re-rings every pending alert once.)

## [0.60.6] — status-line notices hold 2.5 seconds (2026-10-28)

### Changed
- Switchboard's status-line notices now stay up for at least 2.5 seconds (was 4), or your
  tmux `display-time` if that's longer. Four seconds lingered after you'd read them.

## [0.60.5] — an older sidebar is restarted only into a release that can run it (2026-10-28)

### Fixed
- `switchboard upgrade` restarts sidebars that can't swap code in place (from before 0.59,
  or on tmux older than 3.0). It only checked that the new release answered `version`, so
  a release that started but couldn't build a sidebar would replace a working one with an
  empty pane. It now runs the same sidebar test a newer sidebar runs on itself, on the
  exact file the pane restarts into, and leaves the old one running if that fails, or if
  brew repoints the install between the test and the restart.

## [0.60.4] — a reload runs the release it checked (2026-10-27)

### Fixed
- A sidebar test-runs new code before it swaps it in. If a `brew upgrade` landed during
  that test run, the sidebar could swap in the newer release that nobody tested, and one
  that couldn't start would close the pane. It now swaps in exactly the release it
  tested. If brew is mid-relink so the install can't be found, that reload doesn't
  happen (doctor shows it until a later one lands), and the sidebar tries again once the
  new release is in place, or on the next `reload-sidebars`.
- A sidebar that restarted while brew was relinking could stay on that release for good,
  even after brew cleaned it up. It now picks up the next upgrade.

## [0.60.3] — a sidebar whose reload tag didn't stick gets reloaded next time (2026-10-27)

### Fixed
- A sidebar marks its pane while it swaps in new code, and replaces the mark once it's up.
  If that second write failed, every later `switchboard upgrade` or `reload-sidebars` skipped
  that sidebar and left it on old code. It now retries the write a few times, and a retry
  never hides a reload that failed: `switchboard doctor` still lists that sidebar.
- A sidebar already stuck this way can't fix itself, because it's running the old code.
  Homebrew installs swap it on their own when you upgrade. On a git-clone install, press your
  sidebar toggle key twice in that session once.

## [0.60.2] — switching in during a sidebar reload catches up first (2026-10-27)

### Fixed
- Switching into a session while its sidebar was about to reload skipped the usual refresh.
  If the reload then failed, the sidebar showed the session you'd left for up to 15
  seconds. Flipping away and back within a few seconds could also replay completion
  chimes another sidebar had already played, and keys you typed right after switching
  acted on the old tree. The sidebar now refreshes quietly first, then reloads, and shows
  that refreshed tree while it checks the new code.
- After switching sessions, the sidebar's cursor stays on the workspace or branch row it
  was on. A workspace created in another session above it used to shift the cursor onto a
  different one.

## [0.60.1] — the Claude session renames while you watch (2026-10-27)

### Changed
- Renaming a workspace with the sidebar's `r` now renames its Claude session within a couple
  of seconds, with the pane still in view. Switchboard used to wait until the agent's pane was
  off screen, so you had to switch away and stay away. It now waits only while someone may be
  at that pane's keyboard: a tmux client has it focused, or any tmux client had keyboard or
  mouse input in the last 2 seconds (a click or scroll lands on the pane under the pointer, and
  a `send-keys` binding in one session can type into another). After `r` your keyboard is on the sidebar. A client that can
  type into any pane, an iTerm2-style control-mode client (`tmux -CC`) or one with its own active
  pane, makes its session wait. Every other check is
  unchanged: between turns, an empty prompt, Enter only on the exact command.
- Switchboard takes its typed line back only if nobody has touched a key since it typed it (the
  pane isn't focused and no tmux client or session had input since, counting a client that typed
  and has since detached). Otherwise it leaves the line where it is
  and shows a notice on every attached client for 10 seconds (or until your next key) saying which
  `/rename` is still in a prompt, so it never erases anything you typed. It presses Enter only on the
  same condition. After it takes a line back, it waits longer before trying that session again
  (2, 4, 8… checks, up to 30).
- The rename worker keeps checking every 2 seconds for 5 minutes (was 30 seconds) before it
  slows down, so a rename that has to wait lands soon after you move to another pane. While
  only your keyboard is in the way it keeps checking every 2 seconds the whole time, each
  check one cheap pane read instead of a full look at every session.
- Switchboard's status-line notices (the rename notice, "refreshing PRs…", config reload
  errors, the key-binding notice after a config edit) now stay up for at least 4 seconds,
  or your tmux `display-time` if that's longer (0, until a key, is kept), instead of tmux's
  default 750 ms; a session's own `display-time` counts for the sidebar's notices (the key-binding
  notice reads the global one). A keypress still clears them. On tmux older than 3.2 they show for
  `display-time`, as before.

### Fixed
- A notice's text is shown literally: tmux reads `display-message` text as a format, so a `#`
  sequence in an error message could expand, or run a command, and a `%` was read as a date code.
## [0.60.0] — Ruby 3.3 is the new minimum (2026-10-27)

### Changed
- **Clone installs now need Ruby 3.3 or newer** (was 3.0). Ruby 3.0, 3.1 and 3.2 no longer
  get security fixes upstream; 3.3 is the oldest that does. Homebrew installs are unaffected:
  the formula already brings a current Ruby. Check with `ruby -v`; if yours is older,
  install a newer one (rbenv, `brew install ruby`) before running `switchboard upgrade`.
- On a Ruby that's too old, `switchboard` still re-runs itself under a newer one it finds
  (rbenv, Homebrew). If that one is too old as well, it now stops with a message saying so
  instead of failing partway through loading.

## [0.59.0] — upgrading reloads the running sidebars (2026-10-27)

### Added
- `switchboard upgrade` now swaps the new code into every running sidebar, so there's no
  more pressing the toggle key twice in each session. A sidebar reloads itself in its own
  pane and keeps your cursor, its folds and what it knows about running agents. It waits
  until you close an open prompt, `?`, the QR code or the filter. Sidebars you aren't
  looking at reload over the next half minute, or as soon as you switch to them. A
  sidebar from before this release is restarted in its pane instead. `upgrade` prints
  how many of each, and names any it left alone because their switchboard was removed or
  won't start (#48).
- A plain `brew upgrade` reloads the sidebars too: each one notices the install moved.
  The one you're looking at swaps itself within a few seconds, the rest within about
  40 seconds or as soon as you switch to them.
- `switchboard reload-sidebars` does the same by hand: after a `git pull` in a clone, or
  inside `switchboard sandbox` to see a sidebar code edit without detaching.

### Safety
- A sidebar test-runs the new version (it builds a sidebar off screen and applies its saved
  state) before switching to it, so a release or checkout that can't start, or a config
  that's missing or won't parse, leaves the old sidebar running instead of an empty pane.
  `switchboard doctor` lists any sidebar left behind that way. Overlapping reloads can't
  kill a sidebar while it starts up. Only panes started as a switchboard sidebar are ever
  restarted, and a pane is checked again right before, so one that now runs something
  else is left alone.

## [0.58.0] — a rename renames the Claude session too (2026-10-27)

### Added
- Renaming a workspace (`r` or `switchboard rename`) now gives its live Claude session the
  new name too, so the phone's session list and Claude's resume picker stop showing the
  workspace's first name. Switchboard types `/rename <name>` into the agent's pane, and only
  between turns, while the pane is off screen, into an empty prompt. It never presses Enter
  unless the prompt reads exactly that command. It works inside tmux, waits up to an hour for
  a safe moment, and tells the agent that the "session renamed" note that follows came from
  switchboard. On by default; `sync_session_name: false` (global or per project) turns it off.
- `switchboard doctor` lists a rename it couldn't pass to Claude, with the retry (rename to the
  same name again), and warns if Claude's session files stop reporting a kind, status or name it knows.

## [0.57.1] — failures that used to stay silent now say so (2026-10-27)

### Fixed
- A `config.yml` that won't parse no longer lets `install` and `upgrade` look successful.
  They used to skip every worktree's hooks without a word (an unreadable config lists no
  projects), and `upgrade` reported "up to date". Both now print the parse error and
  exit 1, and so does a file that parses but isn't a map of settings (a dropped colon turns
  it into one string, a bare `false` into nothing; a list used to crash all three commands).
  `doctor`'s config row also turns red instead of showing a green check above the error
  (#14). With setup left to finish, `upgrade` still repairs what doesn't need the config,
  and it (like saving a typo with `e`) now leaves your tmux keys as they were instead of
  rebinding the defaults.
- A failed workspace create can no longer delete someone else's commits. If a branch
  with the new workspace's name appeared while the worktree was being made, the cleanup
  used to force-delete it. Now the cleanup removes the branch only while it still points
  at the commit the create started from, keeps any tree that has a commit in it or changes
  made after its checkout finished (you could open the row while it built), and keeps
  anything git says was already there. It deletes only that exact branch name (never a
  branch it points to), and keeps it when it can't list the repo's worktrees to prove no
  one has it checked out. The failed row now names what it kept and why, and a tree that
  was someone else's isn't claimed by the failed build. A create that timed out halfway
  still cleans up, but a tree someone else locked is kept, and a deleted branch takes its
  config (an upstream a hook set) with it. A file git status would hide (your
  `status.showUntrackedFiles=no`) still counts, and git itself refuses to remove a tree
  that changed after the check.
- `d` on a workspace now asks before deleting files your git config hides from
  `git status` (untracked files under `status.showUntrackedFiles=no`, or a changed
  submodule); it used to remove them without asking.
- Reading git's output no longer depends on the locale: switchboard's own binary already
  read it as UTF-8 (since 0.52.0), and now every `Git` helper does, whoever loads it. A
  worktree whose path isn't valid UTF-8 (possible only on Linux) is now skipped in the
  sidebar instead of crashing it, and `prune` and a failed create's cleanup leave that
  project's sessions and branches alone (including sessions under a name another project
  shares) rather than act on a list they couldn't fully read.
- `doctor` and `upgrade` now notice a `tmux_keys` change made by editing `config.yml`
  by hand, for both the toggle and the home key. The key tmux still had bound worked, so
  `doctor` showed green and `upgrade` never applied the change; `doctor` now names the
  mismatch and an up-to-date `upgrade` re-applies the keys. A key tmux refused, and the
  default it fell back to, still reads as applied, and nothing is judged against a different
  `config.yml` than the one tmux bound from. Swapping the toggle and home keys now leaves
  both bound (applying the swap used to unbind the new toggle key). A key ending in `;`
  (like `C-;`) now binds: tmux read the `;` as the end of the command, so it never did.
  The tmux.conf spelling (`C-\;`) means the same key.
- The `⇅` and `◷` glyphs and `doctor`'s remote-link check now find Claude's session files
  when `CLAUDE_CONFIG_DIR` contains glob characters, like `~/cfg [work]`.
- `doctor` run outside a worktree now shows the global codex hooks rows (the trust count
  and any advice) when the block is installed. They used to appear only inside a worktree.
- `uninstall` now exits 1 when it can't remove the codex hooks block, and says "Done,
  except the codex hooks", like `install` does for the same failure (a codex config that
  turns unreadable mid-uninstall counts too). It still finishes the rest of the uninstall.

## [0.57.0] — the sidebar says when a new release is out (2026-10-26)

### Added
- On a Homebrew install, a line under the wordmark reads `↑ 0.58.0 available ·
  switchboard upgrade` on every session while a newer release is out. It clears as soon
  as the upgrade lands, even before the sidebars restart. To find out, a sidebar runs
  one `git ls-remote` of switchboard's public release tags every 4 hours, in the
  background; nothing else is sent, and offline it just keeps the last answer. Turn it
  off with `update_check: false`. Clone and `--HEAD` installs don't check (#47).

## [0.56.2] — the `?` icons read like the keys (2026-10-26)

### Changed
- The `?` overlay's glyph legend is now its own `icons` section, one glyph per row in
  the key column, laid out like the key rows below it, instead of a wrapped run of
  glyphs. The labels say what each one means (`◆ agent needs your input`, `◷ waiting
  on background work`, `◌ workspace being set up`, …) instead of one word apiece. The
  overlay is a few lines longer, so a shorter pane pages to it sooner.

## [0.56.0] — ◷: a turn that handed work off isn't "done" (2026-10-26)

### Added
- A workspace whose agent ended its turn while work it started is still running (a
  background agent, a background shell, the Monitor tool) now shows a steady blue `◷`
  instead of the green `●`. Read from Claude's own session file, so there is nothing to
  turn on; Claude Code only, in workspaces with switchboard's hooks (the default).
- When the work is a background agent, the done chime and bold for that turn wait for it:
  they arrive once, from the sidebar on screen, when the session goes idle (or when the
  follow-up turn that reports the result ends). A dispatched task (`n`) that hands work to
  a background agent on its first turn waits the same way. A background shell may never end
  (a dev server), so its turn chimes as before while the `◷` shows it's still running.

### Changed
- A background subagent's tool calls no longer turn the main dot into a spinner as if the
  main agent were working. A subagent's permission prompt still shows the magenta `◆`, and
  approving it no longer leaves the dot magenta. (The reporter script is now v6; `switchboard
  upgrade` rewrites it.)
- The sidebar reads Claude's session files once per scan for both `⇅` and `◷`, and skips
  sessions outside your tracked worktrees before checking whether they're alive, so Claudes
  running elsewhere on the machine don't slow it down.

## [0.55.2] — the QR overlay keeps the switchboard header (2026-10-24)

### Changed
- The `p` QR overlay now leads with the same header as the tree (the full one at home or
  with `H`), then the workspace's name. The session's own name is gone: Claude defaults it
  to the workspace's first name, which goes stale once the workspace is renamed. When the
  full header would cost the code or the URL, only the wordmark stays.

### Fixed
- Folder, project and branch names, and the greeting's git name, can no longer send
  terminal control codes from the tree; names keep their accents.
- An open QR stays on its session through a `/rc` reconnect.
- A tmux poke that arrives with the key closing the QR or `?` overlay still runs, and keys
  typed at the QR as a scan closes it no longer run on the tree.

## [0.55.1] — the QR overlay's edge cases (2026-10-24)

### Fixed
- With two links that share a session id (a crash leftover beside its resumed session),
  `Tab` now reaches every link instead of bouncing between those two.
- An open QR stays on its own session when its workspace is renamed, even if another
  workspace is renamed onto the old name.
- Keys typed in the same instant as the key that closes the QR or `?` overlay no longer
  run on the tree.
- A huge session name no longer slows every repaint of the QR overlay, reconnects with the
  overlay open no longer pile up old codes in memory, and control characters in a folder
  name can't reach the terminal through its header.

## [0.55.0] — the `?` overlay pages instead of cutting off (2026-10-24)

### Changed
- **`?` help splits into pages on a short pane.** The map had grown past a normal pane's
  height, and the part that got cut off was the bottom: the tmux keys, including how to
  show or hide the sidebar. Now nothing is dropped. When the map doesn't fit, the bottom
  row reads `1/2 · → more · other keys close`; `→` or `Space` turns forward, `←` back, and
  any other key closes help as before. A tall enough pane still shows one page, unchanged.
- The `filter mode` and `name prompts` sections are one `in a prompt or filter` section,
  and the `n` row reads `new workspace` (it was cut off at 40 columns).

## [0.54.0] — scan a workspace's phone link (2026-10-24)

### Added
- **`p` shows a workspace's phone link as a QR code.** On a `⇅` row, press `p` and point
  your phone's camera at the pane: that exact Claude session opens there. The overlay
  shows the workspace, the session's name, the code in your theme's own black and white,
  and the URL as text underneath. `Tab` steps through several links, `←`/`→` resize, and
  any other key closes it. If the link ends while it's open, it closes back to the tree.
  A pane too narrow or too short for the code shows the URL and says which.
- The `?` legend names the key (`⇅ on phone · p shows a QR`), following any remap.

### Fixed
- A remote link now refreshes even when a scan of the agent dots fails, so an ended
  link can't keep its `⇅`.
- A malformed Claude session file (an odd escape in any field, an out-of-range start
  time) now loses only its own link instead of hiding every `⇅`.

## [0.53.1] — a live `⇅` reads green (2026-10-24)

### Changed
- A live remote link's `⇅` is now green, the done dot's color, so it stands apart from
  an idle link's grey. Before, it used the default text color, which looked almost the
  same as the grey.
- The cursor bar no longer greys an idle `⇅`. Inside the reverse-video bar that grey
  painted the glyph's background a slightly different shade from the rest of the bar;
  the highlighted row now shows a plain `⇅`, like its dot, and the color returns when the
  cursor moves off.

## [0.53.0] — see which workspaces your phone can reach (2026-10-24)

### Added
- **`⇅` on a workspace you can reach from your phone**: a Claude session with
  `/remote-control` (`/rc`) on. It sits right after the name (`⇅2` for several), folded
  or expanded, and clears when the link ends. Nothing to set up: switchboard reads the
  session file Claude already writes, and places a session by where it really is, so a
  renamed workspace keeps its glyph.
- **A forgotten link turns grey.** A linked session idle past `remote_link_stale_after`
  (default 120 minutes; `false` or `0` turns it off) greys its `⇅` and counts in the home
  header as an **idle link**. Background Claude jobs show the glyph but never go grey.
- The home header counts `N idle links` and `N linked`; on a narrow pane it drops whole
  counts (linked, then PRs, then active) instead of cutting the line mid-word, so the
  idle-link warning always shows.
- `doctor` reports the remote links it sees and warns if a Claude update moved or
  reshaped its session files (the glyph would otherwise just stop appearing), or if
  your shell and tmux point Claude at different `CLAUDE_CONFIG_DIR`s.
- `switchboard sandbox` seeds a linked workspace (`quiet-cleanup`), and the `?` help
  legend explains both `⇅` states.

### Fixed
- A long workspace name under the cursor bar no longer hides the `▸N` branch-fold cue:
  the name gives way, the cues stay.

## [0.52.0] — `switchboard upgrade` (2026-10-23)

### Upgrading
- This one last time, upgrade the old way: `brew update && brew upgrade switchboard`
  (or `git pull` in a clone), then `switchboard install`. From here on, `switchboard
  upgrade` does it. This release's `install` also brings your configured projects'
  hooked worktrees up to date, including 0.51.1's new hooks.

### Added
- **`switchboard upgrade`** updates switchboard the way you installed it (Homebrew,
  Homebrew `--HEAD`, or a fast-forward pull in a clone) and then finishes the job:
  - reloads switchboard's tmux bindings and hooks, even from a shell outside tmux;
  - updates the agent hooks in every existing worktree that has them;
  - refreshes the codex hooks if you installed them.

  On the newest release already, it says so and stops; if an earlier upgrade didn't
  finish, it finishes it. In a clone it won't update over uncommitted changes, or over
  an untracked or ignored local file the update would replace. A freshly tagged release
  that Homebrew doesn't have yet is reported as such, and if `brew update` fails and
  nothing moved, it says so and exits 1.
- **`doctor` says when a newer release is out** (a Homebrew install; a clone or `--HEAD`
  install says which branch it follows), and flags a worktree whose Claude hooks
  an older release wrote (it used to show ✓ as long as any switchboard hook was there).

### Changed
- `switchboard install` now updates the Claude hooks in your configured projects'
  existing worktrees too, so moving from a clone to Homebrew no longer needs
  `enable-hooks` in each of them (a hooked repo you never added still does).
- `switchboard enable-hooks` exits 1, instead of saying "enabled", when it couldn't
  write the Claude hooks (a settings file it can't read or parse, or can't write) or
  the reporter script.
- A worktree settings file switchboard can't use (invalid JSON or UTF-8, a malformed
  `hooks` section, no read permission, or not a regular file under 4 MiB) is reported by
  `install`, `upgrade` and `doctor` with the reason and left untouched, instead of
  crashing them, hanging on it, or being skipped silently.
- Rewriting a worktree's `.claude/settings.local.json` is atomic. When `upgrade` or
  `install` finds the file changed while it was updating it (Claude saving a permission,
  say), it leaves that worktree alone and asks you to re-run, instead of overwriting.

## [0.51.1] — agent hooks for Claude Code 2.1.30x and Codex 0.163 (2026-10-22)

### Upgrading
- Run `switchboard install`, then `switchboard enable-hooks` in each **existing** worktree:
  the new Claude permission-prompt hook and SessionEnd timeout reach a worktree only when
  it's created or re-enabled, and `doctor` still shows ✓ for one on the old set.
- If codex dots don't move after upgrading (or after switching between a brew and a clone
  install), run `/hooks` in codex once and approve the switchboard hooks. `doctor` counts
  approvals but can't tell whether codex still accepts an old one.
- Run `install` / `uninstall` from this release, not an older one: older releases drop
  the tables codex writes inside switchboard's block in `~/.codex/config.toml`.

### Changed
- **A Claude permission prompt turns the dot magenta (and rings `waiting`) the moment
  Claude asks**, instead of ~6s later. Every prompt still open at the next scan chimes,
  the workspace you're viewing included.
- Elicitation (form and URL) dialogs and background agents asking for input also read as
  waiting; the notification type is matched exactly, so a path or message that merely
  mentions one can't turn the dot magenta.
- The rename and background-monitoring nudges are re-planted after `/clear` and on a
  forked session; a fork also clears the previous session's monitoring marker.
- Claude's SessionEnd hook gets a 10s budget, so the ∞ dot clears reliably when a session
  ends.
- `switchboard doctor` shows how many codex hooks are approved (`N/M trusted`) and tells a
  stale, unrewritable or colliding codex block apart, each with its fix.
- A refused codex write now fails the command: `install` exits 1 after its other steps (its
  closing line says so), `uninstall` stops before removing anything and exits 1, and
  `enable-hooks` exits 1. `install --no-codex-hooks` leaves an existing block untouched.

### Fixed
- **`install` and `uninstall` no longer delete tables codex itself writes into
  switchboard's block** (`[desktop]`, `[plugins."…"]`, …): they're moved, unchanged and in
  order, to just above the block. Approvals for other hook files are kept too, and so is a
  comment above the next table when one of switchboard's approvals is removed.
- Layouts a line-based rewrite could break (a multi-line string, a `[[…]]` table, keys
  right after the block, a missing end marker) are refused with the file untouched and
  advice that says what to move or restore, instead of being silently mangled.
- If codex writes `config.toml` while switchboard is writing it, switchboard stops and asks
  you to re-run instead of restoring an old copy over codex's change.
- Install and uninstall work under `LC_ALL=C` / an unset `LANG`, and with a byte-order mark
  at the top of `config.toml`.
- Upgrading the hook reporter can no longer break a hook that is running at that moment.

## [0.51.0] — `n` builds new workspaces in the background and pings you (2026-10-22)

### Changed
- **Creating a workspace no longer blocks you.** `n` now asks for a task — what the
  agent should do — instead of creating and switching you in. Type it and press `↵`
  (or `↵` on an empty line for a bare workspace; `Esc` cancels) and you stay where you
  are. The fetch, `git worktree add`, your `worktree_creation_command` and the agent
  launch all run in the background; the new row shows a yellow `◌` while it builds,
  with your task beside it, and you get a chime and a bold row when it's ready — for a
  task given to `claude`, when its first turn is done. Still no name prompt: it gets a
  placeholder name the agent (or `r`) renames.
- **A failed setup shows up as `✘` with a soft falling sound** (the new `failed`
  built-in, configurable under `sounds:`) and its reason (`setup exit
  1`, `agent exit 127`, …). Your agent never starts on a half-built checkout — and
  that now holds for a compound `session_command` like `export X=1; claude` too.
  Re-entering a workspace whose setup never finished (it failed, or you quit or canceled
  mid-build) opens a plain shell with the reason, not the agent.
- **`d` on a building (`◌`) workspace cancels it** and removes what it had made — unless
  something was already written there, which it keeps for you to delete. Renaming
  waits until the workspace's agent has started, and `quit` run inside tmux only
  cancels builds on its own tmux server.
- **The agent runs in your pane's own interactive shell**, so a `session_command` that's
  an alias or function from your rc keeps working.
- **A `worktree_creation_command` switchboard can't run now fails the build** (`✘ config
  error`) instead of being skipped. The usual cause is a list step with an unquoted
  `: `, which YAML reads as a map — quote that step.
- **After upgrading, refresh your sidebars** (`prefix-s` twice in each session, or
  `switchboard quit`): a sidebar started before the upgrade keeps running the old code.

### Added
- **Your task reaches the agent as its first prompt.** Appended automatically for a
  plain `claude` or `codex` command; anywhere else put `{task}` where it goes
  (`aider --message {task}`, `claude "fix: {task}"`) and it arrives as one argument,
  byte-exact. Setup scripts see it as `$SWITCHBOARD_TASK`. The task prompt keeps
  non-ASCII text, and a pasted multi-line task can never submit early or act as keys.
- **The `?` overlay opens with a legend** of every row glyph (`⠋ ◆ ● ∞ ◌ ✘`).
- The task prompt scrolls as you type a long task.

### Fixed
- A new workspace no longer picks a placeholder name held by a leftover tmux session
  or a dangling rename bridge.

## [0.50.1] — uninstall removes old codex blocks; install keeps codex trust (2026-10-07)

### Fixed
- **`uninstall` could leave the codex hooks block behind while reporting ✓.** A block
  written by an older release carries text after its begin marker; the presence check
  matched it but the removal didn't, so the file was rewritten unchanged. Marker lines
  may now carry trailing text, and `uninstall` (codex and tmux) reports a ✗ with the fix
  if a block it found couldn't be removed. `install` also replaces an old-format block
  instead of refusing it as a foreign `[hooks]` table.
- **Re-running `install` no longer voids codex `/hooks` trust.** Codex stores each
  approval as a `[hooks.state…]` table right after switchboard's `[hooks]`, inside its
  markers, so every `install` (run after each upgrade) wiped them and codex asked for
  approval again. `install` now carries those tables into the rewritten block;
  `uninstall` still removes them with it.

## [0.50.0] — Homebrew distribution and automated releases (2026-10-07)

### Added
- **Homebrew formula** (`packaging/homebrew/switchboard.rb`): `brew install
  wvmitchell/switchboard/switchboard` installs `switchboard` and `sb` with Homebrew
  Ruby, tmux, git and gh. Caveats walk through `switchboard install`, moving over
  from a clone, and uninstalling in the right order (#9).
- **Automated releases** (`.github/workflows/release.yml`, `packaging/release.rb`):
  once `test` and the new macOS `formula` job pass on main's tip, a merged version
  bump is tagged, gets a GitHub Release from its CHANGELOG entry, and is pushed to
  the tap. All decisions live in the table-tested `Release.plan`; tags are matched
  exactly, created atomically, and pinned to the verified commit, whose tarball id
  is checked before the formula is published (#9; toward #8).
- **`formula` CI job**: installs the formula from a local tap on macOS and runs
  `brew audit --strict` and `brew test` on every push to main and on packaging PRs.
- **`doctor` names the install tmux is wired to** (this one, another one, or a
  missing one), and under Homebrew checks that `switchboard` and `sb` on PATH are
  Homebrew's, saying exactly how to fix a shadowing clone link or directory.
- Docs: install/upgrade/move-to-Homebrew how-to, release how-to and reference, and
  a distribution explanation.

### Changed
- **Baked paths survive `brew upgrade`.** Every path written into tmux.conf, tmux
  hooks/bindings, Claude hooks and the codex block goes through `StablePath`, which
  uses Homebrew's `opt/switchboard` link instead of the versioned keg, so upgrades
  and cleanup never strand them (and codex `/hooks` trust survives).
- Under Homebrew, `install`/`uninstall` leave PATH to brew and skip the
  `~/.local/bin` symlinks.

### Fixed
- Flaky tests: git's detached auto-maintenance raced temp-repo teardown, and smoke
  teardown raced zsh writing its history file.

## [0.49.1] — PR badges never disappear while their row renders (2026-08-24)

### Fixed
- **A PR badge no longer vanishes as newer PRs pile up.** The badge cache was
  rebuilt from scratch on every refresh out of gh's *newest-200* window, so on an
  active repo a merged PR's badge silently dropped once 200 newer PRs existed —
  even though the worktree was still sitting right there (#156 had already
  rescued *open* PRs; merged/closed ones still fell off). The cache is now
  **sticky**: a fetched badge is only ever updated, never dropped — it goes away
  when you remove the branch or the workspace, not because the repo got busier.
- **Badges that were already lost come back on their own.** Branches the sidebar
  renders (worktrees and their branch-history rows) that have no cached badge get
  a targeted per-branch lookup, a few per refresh — so a badge that fell off
  before this fix, or a fresh worktree on an old branch, recovers without a
  manual `R`.
- **Stale badges self-correct.** The sweep is now ordered by *update* recency, so
  a state flip on an old PR (finally merged, closed, reopened) re-enters the
  window and fixes its badge; a cached OPEN badge for a branch the open query no
  longer lists is re-checked (it provably can't still be open); and if GitHub's
  search API is unavailable the refresh degrades to the old query instead of
  freezing.

### Changed
- The badge cache write is atomic under concurrent refreshers (a torn write
  could previously wipe cached badges), and a project name re-registered for a
  different repository no longer inherits the old repo's badges.

### Added
- **A third add-project mode: create a brand-new empty repo.** The sidebar's `a`
  (add) menu was `[l] local · [c] clone`; it's now `[l] local · [c] clone · [n] new`.
  `[n]` prompts for a name and stands up a fresh git repo under `projects_root`,
  registers it, and drops it into the tree — no existing checkout or URL required.
  There's a matching `switchboard create <name>` CLI verb. The new repo is born with
  an empty initial commit so it's **immediately worktree-able** (`n` works right away
  — a bare `git init` leaves an unborn HEAD that `git worktree add` refuses). It
  honors your `init.defaultBranch`, cleans up after itself if creation fails, and the
  name is validated to a filesystem-safe charset.

## [0.48.0] — a new worktree can set itself up (2026-07-13)

### Added
- **`worktree_creation_command`: the setup a fresh worktree needs, run before your
  agent.** A new worktree is a clean checkout — it has none of the untracked,
  git-ignored files your main one accumulated (`.env`, `node_modules`, build caches),
  so you'd repopulate them by hand before the workspace was usable. Now a global (or
  per-project) setup script runs **once, in the new worktree, before `session_command`**:

  ```yaml
  worktree_creation_command:
    - cp "$SWITCHBOARD_PROJECT_PATH/.env" .
    - bundle install
  ```

  It's a shell script (one line, a multi-line script, or a list of steps) handed to
  `sh -ec`, so an `if`/loop/heredoc survives intact and it stops at the first failing
  step. It rides the same seam that types `session_command` into a new session's window
  — composed as `sh -ec '<script>' && <session_command>` — which means it never blocks
  the sidebar (a `bundle install` runs in the work pane, not the TUI), its output lands
  where you're already looking, and a **failed setup stops the agent from starting**: you
  land at a shell with the error on screen instead of an agent working a broken checkout.
  Setup rides the *create* path only, so switching back into a workspace never re-runs it.

  A worktree lives under `worktree_root` while its project's checkout lives wherever you
  registered it — two unrelated trees — so the script is handed
  **`$SWITCHBOARD_PROJECT_PATH`** and **`$SWITCHBOARD_WORKTREE_PATH`**; without them there
  is no way to name the checkout you want to copy out of, and one global setup script
  couldn't serve every project. Resolution is three-state: a per-project key overrides the
  global, and `worktree_creation_command: false` turns setup **off** for that project
  rather than inheriting the global. Closes the setup-script half of #83.

  Don't copy `.claude/settings.local.json` wholesale — switchboard writes its agent-state
  hooks there before your script runs, so a broad `cp -R .claude .` clobbers them.

## [0.47.6] — long-lived open PRs keep their badge (2026-07-10)

### Fixed
- **An older-but-still-open PR silently lost its sidebar badge.** The PR cache was
  populated by a single `gh pr list --state all --limit 200` — the 200 *newest* PRs
  across all states. On an active repo that window fills with merged/closed PRs, so an
  open PR more than ~200 PRs old fell off the edge and rendered no badge, even though
  it was backing a live worktree. Open PRs are the ones that matter for active
  worktrees and are few, so they now get their own `--state open --limit 500` query
  that's merged in on top of the recent all-states sweep (the sweep stays — it's what
  gives merged/closed branches their MERGED/CLOSED badge). A reused head branch
  resolves to the OPEN badge since the open query is applied last, and the fetch still
  fails as a whole (no half-populated cache) if *either* query fails.

## [0.47.5] — deleting a workspace no longer freezes the sidebar (2026-07-10)

### Fixed
- **Deleting a workspace could hang the whole TUI for seconds.** `d` ran
  `git worktree remove` synchronously on the sidebar's input loop, and that does an
  inline `rm -rf` of the entire working tree — including gitignored `node_modules` /
  `vendor/bundle` / build output. A workspace with deps installed (100k+ files) froze
  every keystroke for the duration; a light one was instant, which is why it only bit
  sometimes. Delete now hides the row immediately (a shared `PendingDelete` marker, so
  every window's sidebar hides it at once) and hands the removal to a detached
  `reap-worktree` daemon (`Process.daemon`, so it outlives the session kill when you
  delete the workspace you're *in*) that runs `git worktree remove --force` off the
  loop, then repaints every pane from git truth. git still owns the removal's
  correctness (dirty/locked/submodule checks, freeing the branch); the up-front
  `Git.clean?` is fail-closed, so an undeterminable `git status` still prompts before a
  force-delete instead of silently skipping the guard. Falls back to the old
  synchronous removal when it can't self-invoke, so delete always lands.

## [0.47.4] — a new project reaches every session, not just the one that added it (2026-07-08)

### Fixed
- **Adding/removing a project only updated the sidebar you did it in.** Each
  session's sidebar caches the config in memory and only re-read it in the
  session that made the change, so a project registered in one session stayed
  invisible in the others until that sidebar's process was respawned. The reload
  chokepoint (`rebuild`) now re-reads config when the file's mtime changed —
  mtime-gated, so the frequent switch-in reload stays a single `stat` when
  nothing changed — the config file joins the off-screen warm fingerprint, and
  the add/remove/`e`-edit verbs broadcast a repaint so peer sidebars pick the
  change up instantly instead of only on their next switch-in.
- **The config-reload poke raised on every real call.** `Tmux.poke_sidebar_of`
  called a method that no longer existed (`sidebar_pane`, renamed to
  `window_sidebar_pane`), so the `e`-editor reload trailer and remove-project's
  home poke both crashed with `NoMethodError` — invisible offline because the
  unit tests always stubbed the method.
- **A racing config write could blank a peer's tree.** Now that sidebars read
  config concurrently, `add_project`/`remove_project`/`scaffold` write atomically
  (temp+rename, via the existing symlink- and mode-aware writer) — a plain
  `File.write`'s `O_TRUNC` window could otherwise be read as an empty (but valid)
  YAML and silently adopted as a zero-project config.

## [0.47.3] — the dot settles when you interrupt a turn (2026-07-06)

### Fixed
- **The agent dot kept spinning after a cancel.** Interrupting a turn (Esc/Ctrl-C)
  fires no Claude hook, so the workspace's last `:thinking` report lingered and the
  dot spun blue for up to the 15-minute presence TTL — even though the agent was
  sitting idle at the prompt. A fresh `:thinking` is now corroborated against the
  agent's work pane: Claude's TUI animates every second while it works and freezes
  at the prompt, so a pane gone **static** means the report is stale and the dot
  settles to a resting green within a scan cycle (~3–6s). A long think or a long
  silent tool run keeps its pane animating, so it correctly stays blue. The
  downgrade is render-only (it never rings a false completion chime), and every
  uncertain case — an ambiguous pane layout, an off-screen sidebar, a flaky tmux
  read — keeps trusting the exact hook rather than guessing. The work pane is
  identified by the absence of the `sb-sidebar` title marker, because an agent's
  pane reports its version (e.g. `2.1.201`), not `claude`, as its command.

## [0.47.2] — the test suite stops closing your sidebar (2026-07-06)

### Fixed
- **`prune` (and the smoke suite it drives) never reaps the developer's REAL
  sidebars.** `Reconcile.reap_sidebars` found sidebar processes with a machine-global
  `ps` but compared them against only the current server's pane ttys, so a throwaway
  smoke/sandbox server running a prune flagged every real sidebar on the box as an
  orphan and `SIGTERM`'d it — running `bin/test-smoke` closed the developer's live
  sidebar out from under them. `Tmux.sidebar_processes` now scopes to **this server's
  own children by parent pid** (a sidebar is a direct child of the tmux server that
  split-window'd it), so a different server's sidebar is structurally out of range, not
  merely env-gated. `SmokeCase` also exports `SWITCHBOARD_SANDBOX` as a belt over that
  structural guard.
- **Throwaway tmux servers can no longer leak.** A tmux daemon outlives its socket, so
  the old socket-only `kill-server` teardown stranded socketless daemons that
  `kill-server` (path-based) could never reach again — they piled up from interrupted
  `bin/test-smoke` runs. Teardown/sweep now go through one primitive,
  `IsolatedServer.kill_server`, which `kill-server`s AND pid-kills a `server.pid`
  recorded at boot as a guarantee, removing the dir only once the server is confirmed
  dead. The recorded pid is **identity-checked** (pid + start-time) so a recycled pid is
  never trusted, and the SIGKILL only ever targets a still-live `tmux` process — so it
  can never reach the developer's real server.

## [0.47.0] — a background monitor can say "come look" (2026-07-06)

### Added
- **`switchboard monitoring notify` — the declared alert.** A workspace running a
  background monitor shows the steady `∞`, and its routine per-cycle `:done` ticks are
  silent by design — but a cycle that actually *finds* something (the monitor woke, ran
  its check, printed a result) used to pass with no cue at all, indistinguishable from an
  idle tick. The agent now declares that moment with `switchboard monitoring notify`: the
  workspace name goes **bold** and plays a distinct **`alert`** sound (a two-tap-then-leap,
  unmistakable from the done horn and waiting chime) — the one exception to the otherwise
  silent ticks. It's an independent "come look" channel, so it can fire mid-turn, not only
  at a stopping point. The bold is the durable signal — it persists until you look, even if
  no sidebar was on screen when the alert landed — while the sound rings when you're
  watching. Gated to a monitored workspace, and taught to the agent automatically via the
  background-presence nudge (fire it *after* the cycle's output exists). Configure the
  sound per project or globally with `sounds: { alert: ... }`; audition it with
  `switchboard sound alert`.

## [0.46.3] — the sidebar is one class in seven files (2026-07-05)

### Changed
- **`sidebar.rb` split into concern files (#57).** The 2,362-line module is now a
  703-line run-loop core plus six focused files under `lib/switchboard/sidebar/`:
  `edges.rb` (a collaborator class owning the agent-edge fanout — the sticky
  hook-state baseline, sparkle deadlines, and PR-spawn debounce), and the
  `render` / `input` / `actions` / `prompt` / `rows` concern mixins. Pure
  refactor: zero behavior change, every load-bearing comment moved with its
  code, and the deferred-naming/monitoring/warm invariants are pinned exactly
  where they were. Navigating or extending the sidebar no longer means paging
  through a 2.4k-line file.
- The class header now carries a file-ownership map + scan-flow diagram, and the
  conventions doc codifies the concern-file pattern (including the constant
  load-order rule that keeps the split boot-safe).

### Added
- Permanent split guards in the suite: a public-API pin, a no-module-shadowing
  tripwire, core constant/singleton pins, and seam-integration tests proving
  `refresh_agents` threads live monitoring state into the edge fanout and rides
  the returned edges into the diff-count refresh (from the pre-landing review).
- The test suite mirrors the split: seven `test/sidebar_*_test.rb` files over a
  shared `test/support/sidebar_case.rb` white-box base (974 offline runs).

## [0.46.2] — monitoring: the background-presence nudge is silent plumbing (2026-07-02)

### Changed
- **The `SessionStart` background-presence nudge is reworded.** It now tells the agent to
  flip `switchboard monitoring on/off` *silently* — as operator-facing UI plumbing, not
  something to announce to the user or wait to be asked to turn off — and to run
  `monitoring on <seconds>` sized to the loop's own cycle (the agent-declared TTL from
  v0.46.0 / #146), replacing the old "~10-min default, pass the seconds only if longer"
  framing. The `∞` glyph is dropped from the agent-facing message: the agent *declares*
  monitoring, the sidebar renders the dot. No change to `Monitoring` / CLI behavior — nudge
  wording only. The test swaps the glyph assertion for `each cycle` + `silently` and adds a
  `refute_includes "∞"` so the glyph can't leak back in.

## [0.46.1] — sandbox: don't let claude's self-updater hijack the global launcher (2026-07-02)

### Fixed
- **`switchboard sandbox` now disables Claude Code's self-updater** inside the throwaway
  session (`DISABLE_UPDATES` + `DISABLE_AUTOUPDATER`). Before, if an auto-update fired
  while dogfooding the sandbox, claude installed into the sandbox's redirected
  `XDG_DATA_HOME` and repointed the **global** `~/.local/bin/claude` launcher symlink
  there — which teardown then deleted, leaving `command not found: claude` in every new
  shell until the symlink was manually repointed. The sandbox isolated claude's data dir
  but not its launcher; passing claude its own opt-outs closes that third escape (the
  self-updater is neither a `SWITCHBOARD_SANDBOX`-gated op nor something switchboard can
  gate in its own code). Recovery for an already-bitten install:
  `ln -sf ~/.local/share/claude/versions/<latest> ~/.local/bin/claude` (#145).

## [0.46.0] — monitoring: agent-declared liveness TTL (2026-07-02)

### Added
- **`switchboard monitoring on [ttl_seconds]` — the declaring agent sizes its own
  liveness window.** The `∞` dot ages out after a fixed ~10-min TTL when it isn't
  re-affirmed, which a monitor on a slower cycle can't keep lit — a 30-min tick goes
  dark 10 min in and stays dark until the next cycle. Since the agent knows its own
  cadence, it now owns the window: `monitoring on 2400` sizes it to a 30-min loop. The
  ttl is persisted in the marker and honored at read time by the sidebar/status; absent
  or invalid falls back to the ~10-min default, so a bare `monitoring on` is unchanged.
  The `SessionStart` nudge teaches the arg for long cycles.

### Changed
- Monitoring markers encode an optional per-marker TTL (`<realpath>` bare, or
  `<realpath>\t<seconds>`); legacy bare markers read identically, and `Monitoring.carry`
  preserves a declared TTL across a workspace rename. Decode splits on the **last** tab
  and requires digits, so a realpath that itself contains a tab is never truncated.

## [0.45.0] — background-agent presence: the ∞ dot (2026-07-02)

### Added
- **A steady green `∞` for a workspace running a background monitor / recurring loop.**
  A `/loop`, a self-paced wakeup, the Monitor tool, or a background bash task used to
  read as a resting `●`, indistinguishable from finished-and-idle — so you could close
  a workspace whose agent was actually mid-loop. Hooks can't tell the two apart (a
  background loop fires the same `SessionStart`/`Stop` events as an interactive turn,
  and there's no `source: routine` / `is_autonomous` signal), so presence here is
  **declared, not detected**: `switchboard monitoring on|off` (bare = status;
  agent- or human-invoked) marks the workspace and the sidebar draws the `∞` at rest.
  The dot is a render overlay — active states still win (`thinking`/`waiting > ∞ > done`)
  so you see live work and input requests; only the *resting* dot becomes `∞`.
- **Liveness is honest: `∞` up ⇒ monitoring right now.** The mark carries a
  marker-mtime clock; the agent re-affirms `on` each cycle to keep it lit, and a
  stopped/crashed/resumed agent stops re-affirming so its dot ages out on its own
  (`Monitoring::TTL`, ~10 min) — no generic hook-heartbeat that would keep it falsely
  lit from unrelated activity. A monitored workspace's routine per-tick `:done` is
  suppressed from the completion chime **and** the attention-bold (a background loop
  shouldn't ring every tick); `:waiting` still surfaces.
- **`background_presence` config knob (global + per-project, default on).** When on,
  the agent-state hooks nudge a running agent to `switchboard monitoring on` if it
  starts background work, and clear the marker on session boundaries — a per-session
  declaration: a resumed agent (its old loop dead) re-declares (`SessionStart`, on
  `startup`/`resume`, never `compact`), and a session that ends can't still be
  monitoring (`SessionEnd` auto-off). A rename carries the marker (and, via the same
  shared helper, fixes a latent bug where a rename silently dropped an unviewed
  completion's bold). Cloud routines remain invisible — they never reach the local
  reporter, a hard limit stated rather than worked around.

## [0.44.2] — `e` reuses its editor pane instead of stacking new ones (2026-07-02)

### Fixed
- **Pressing `e` repeatedly opened a new editor split every time.** `e` opens
  `$EDITOR` in a dedicated pane in the home session and expects you to `:q` back.
  But if you returned to the tree without quitting the editor and pressed `e`
  again, `Tmux.edit_in_home` split *another* editor pane — they piled up one per
  press, and closing one still left the rest. `e` is now idempotent: it stashes
  the editor pane on the home session (`@sb_editor_pane`) and re-focuses it while
  it's still live, only spawning a fresh one once the editor is `:q`'d. The gate
  filters dead panes (`#{pane_dead}`), so a user's `remain-on-exit on` can't leave
  `e` re-focusing a closed editor's corpse. Covered by a real-tmux smoke test
  (press `e` twice → one editor pane, not two) plus a unit test for the reuse gate.

### Changed
- **`projects_root` now defaults to `~` instead of `~/Programming`.** The old
  default (where `a`/`clone` drop fetched repos as `<root>/<name>`) baked in one
  maintainer's personal layout; a fresh install would clone into `~/Programming`
  whether or not that directory meant anything to you. Home is the neutral
  default. Anyone who set `projects_root` explicitly is unaffected — this only
  moves the fallback. `worktree_root` (where `n` creates worktrees) was already
  generic and is unchanged.

## [0.44.0] — an isolated, interactive way to dogfood the sidebar (2026-07-02)

### Added
- **`switchboard sandbox` — dogfood THIS checkout's sidebar in a throwaway, fully
  isolated tmux, without eating your real sessions (#126).** Verifying an in-flight
  sidebar change (alignment, colors, a new badge) means running the branch's code in a
  real tmux and *looking* at it — but doing that inside your working tmux lets the
  branch's self-actions (`go_home`, a reconcile, a `quit`) land on your live `sb/`
  workspaces. `sandbox` is "the smoke harness, but you're the client": it boots a
  throwaway server on its own socket (`IsolatedServer`, extracted from and now shared
  with the real-tmux smoke layer), seeds a hermetic repo with worktrees in varied visual
  states (a PR badge, a big `+/−` diff, a no-PR row, an expanded multi-branch workspace,
  agent dots), points the integration at this checkout, drops you into an attached home
  session, and tears the whole server + state down on detach. Every switchboard state
  path (`SWITCHBOARD_*`, `XDG_*`, `git`/`gh` config, `projects_root`) is redirected into
  the throwaway tree and `TMUX` is cleared, so nothing it does reaches your real state;
  real `HOME` is kept so the pane shell/tmux/ruby still work. A `SWITCHBOARD_SANDBOX`
  flag stops the two operations that would otherwise reach outside the isolated server —
  `prune`'s machine-global sidebar reap, and the background PR refresh that would clobber
  the seeded badge.

## [0.43.4] — closed draft PRs render red, not draft-yellow (2026-07-01)

### Fixed
- **A linked PR that was a draft when closed looked identical to a live draft.**
  `View.pr_state` checked `is_draft` unconditionally, but GitHub keeps `isDraft: true`
  on a draft that's closed without merging — so a closed draft returned `DRAFT` (yellow)
  and never reached `CLOSED`'s red. Draft only means anything while a PR is open (a draft
  can't be merged, and once closed it's closed), so the draft state is now gated on
  `status == "OPEN"`; a closed draft renders red like any other closed PR. Side benefit:
  the diff-cache resting flag (`MERGED`/`CLOSED`) now settles correctly for closed drafts.

## [0.43.3] — fresh-install scaffold lists every settable in-sidebar key (2026-06-30)

### Changed
- **The fresh-install config scaffold now shows every remappable in-sidebar key**, not a
  three-line teaser. `Config::SCAFFOLD_TEMPLATE`'s `sidebar_keys:` block enumerates all 17
  actions (#108) at their defaults — `down`/`up`/`top`/`bottom`/`filter`/`add_project`/
  `new_workspace`/`open_pr`/`open_repo`/`rename`/`delete`/`edit_config`/`refresh_prs`/
  `toggle_branch_fold`/`toggle_full_header`/`help`/`quit` — each with an inline description,
  so a new user can discover and remap any of them without leaving the file. Still commented,
  so a fresh config parses to exactly `default_data` (effective config unchanged). A new
  `config_test` drift guard asserts every `Keymap` action appears in the scaffold, so a
  future action can't be added without surfacing it for new users.

## [0.43.2] — pre-warm covers collapse/fold/header (the view-state flash) (2026-06-29)

### Fixed
- **Collapsing a project (or folding branches / toggling the header) then switching
  sessions still flashed.** The warm fingerprint omitted shared *view-state*, so an
  off-screen sidebar never repainted a fold made in another session — and the
  switch-in reload applied it visibly on arrival. Two changes: (1) view-state
  (collapse, branch-fold, full-header, width) is now in `warm_fingerprint`, and
  (2) a collapse/fold/header toggle **broadcasts** a `C-w` "repaint now" poke to
  every other sidebar (`Tmux.broadcast_warm`), so off-screen panes reflect the new
  state within ~0.2s — before you can switch to them — instead of lagging until
  their lazy warm tick. The broadcast is event-driven (fires only on the toggle, so
  off-screen dormancy is preserved); the fingerprint entries are the backstop.
  Verified in real tmux: collapse, switch, and the destination repaints nothing.
  (Width still settles on switch-in — it resizes the pane, which a background
  repaint can't do.)

## [0.43.1] — pre-warm actually kills the flash (the » marker fix) (2026-06-29)

### Fixed
- **Pre-warming (0.43.0) didn't actually remove the switch-in flash.** The off-screen
  warm skipped `locate`, so the warm frame never drew the `»` "you are here" marker —
  and the switch-in reload added it on *every* switch, repainting a visible delta even
  when nothing else had changed (so switching to an idle session still flashed). Warm
  now runs `locate` so its frame is identical to the switch-in frame; `locate`'s
  bold-clearing is gated on `@visible` so an off-screen warm still can't erase a
  "needs attention" marker you haven't seen yet. Verified: switching to an unchanged
  off-screen session now repaints nothing.

## [0.43.0] — pre-warm off-screen sidebars to cut the switch-in flash (2026-06-29)

### Added
- **Pre-warming (`prewarm:`, default on).** Switching into a session used to flash that
  pane's stale tree until it caught up. Now each off-screen sidebar keeps its buffer warm —
  a change-gated, `WARM_TTL`-bounded, visibility-safe background reload+render — so switch-in
  shows fresh content (dots, diffs, badges, bold) with no flash, for any switch path (the
  tree, native tmux, attach). A tmux pane buffers writes even off screen, so the frame is
  already correct the moment it becomes active. Set `prewarm: false` to restore full dormancy.

### Changed
- The off-screen warm stays cheap: it's gated by a stats-only fingerprint (agent-state,
  attention, and PR-cache dirs + each worktree's `logs/HEAD`), so a fully idle pane costs
  about one visibility check per idle wake, as before. It scans agent state hooks-only
  (skipping the tmux/pgrep/lsof fallback), never rings sounds, and never fans out background
  PR refreshes — those stay on the switch-in path. A worktree added/removed in another
  session, and shared view-state (collapse/header/branch-fold/width), still refresh on
  switch-in. The agent-state hook reporter now writes atomically (temp+rename) so the warm
  fingerprint can never read a torn state file.

## [0.42.0] — `prune` reaps orphaned sidebar processes (2026-06-29)

### Added
- **`switchboard prune` now reaps orphaned sidebar *processes*, not just orphaned
  sessions.** `doctor` already flagged a `switchboard sidebar` that outlived its pane
  (an interrupted run or a hard tmux kill leaves the process running); because tmux
  recycles pane ids, such a straggler can later read a *different* live pane and
  **double-fire completion sounds**. `prune` now clears them in the same sweep —
  `--dry-run`/`-n` previews the reap, and `doctor`'s orphan line points at `prune`.
  A sidebar is reaped only when its tty matches no live pane, so one that owns a pane
  is never touched; an unreadable or empty pane list reaps nothing (degrade, never
  wipe every sidebar on a flaky `tmux` call).

### Changed
- **The real-tmux smoke harness (`bin/test-smoke`) sweeps abandoned isolated servers
  before each run.** An interrupted smoke run (Ctrl-C / kill) skips per-test teardown
  and leaves a daemon tmux server — and its sidebar panes — alive, which is how those
  orphaned processes accumulate. A pre-run sweep GCs the throwaway `sbk*` socket dirs of
  any earlier run whose owning pid is dead, so a concurrent run is never disturbed.

## [0.41.0] — user-configurable in-sidebar keybindings (#108) (2026-06-29)

### Added
- **`sidebar_keys:` — remap the keys *inside* the sidebar (#108).** The in-pane sibling of
  #15's `tmux_keys:`. Map an **action** to a key (`new_workspace: c`, `delete: x`, …) rather
  than a raw byte, so the config records intent. The full action list is in the keybindings
  reference and the `?` overlay; omit an action to keep its default. Editing via `e` re-binds
  live on save.
- A single `Keymap` source of truth (an ordered action enum) now feeds the `dispatch` loop,
  the `?` help overlay, and `doctor` — so the shown keys can never drift from what actually
  fires. The overlay and footer render *your* keys, not the defaults.

### Changed
- Values are a **single printable character**, which reserves every structural key for free
  (`↵`, `Esc`, `Backspace`, the arrows, the resize `←`/`→`, and the `^N`/`^P`/`^O` movement
  aliases stay fixed — a remap can't shadow them, and movement can't be locked out). An
  invalid value or a clash (two actions on one key) degrades to defaults and is reported by
  `switchboard doctor`; nothing crashes.

## [0.40.0] — fold every workspace's branch rows with `z` (#107) (2026-06-29)

### Added
- **`z` — a global "toggle branches" key (#107).** A workspace that has held more than
  one branch expands into inline branch-history rows; that's useful occasionally and noise
  usually. `z` now folds **every** workspace's branch rows at once — tree-wide, regardless
  of where the cursor is — and `z` again brings them back. A folded multi-branch workspace
  collapses to a single row that shows its **own** diff/PR badge again (the expanded-row
  suppression from #90 only applies while the branches are visible) plus a dim `▸N` cue
  marking how many branches are tucked away.
- The fold is a **durable, shared-on-disk view preference** (`BranchFold`, a single
  existence-flag marker beside the project folds — the same shape as the `H` full-header
  toggle), so every window's sidebar folds alike, it survives a respawn, and it is **not**
  cleared on `q`. Default is unfolded, so nothing changes until you press `z`. The `?` help
  overlay and the keybindings reference document it.

## [0.39.1] — Codex hooks actually fire (the linked-worktree fix) (2026-06-29)

### Fixed
- **Codex agent-state hooks now fire in switchboard worktrees (#110, #130).** v0.39.0
  delivered Codex's hooks as a per-worktree `<worktree>/.codex/hooks.json`, but Codex
  0.142.x does **not** discover project-local hooks in a *linked* git worktree — and every
  switchboard workspace is a linked worktree, so the feature never fired in practice (it
  degraded silently to the coarse process/activity fallback). Codex delivery now ships as
  **one marker-delimited `[hooks]` block in your global `~/.codex/config.toml`**, which is
  config-level (not project-discovered) and so fires everywhere, including linked worktrees.

### Added
- **Consented global codex-hooks install.** `switchboard install` offers to write the
  global block (prompted; default no on a non-tty), or decide up front with
  `--codex-hooks` / `--no-codex-hooks`. `uninstall` removes it; `install` re-ensures an
  existing block so it doubles as a repair path. After installing, run `/hooks` in codex
  once to trust the hooks (or start codex with `--dangerously-bypass-hook-trust`).
- **Nested-codex guard (#130).** A global hook fires for every codex, including a nested
  `codex exec` under a `/codex` running inside Claude Code. Every command is prefixed with a
  `CLAUDECODE`/`CLAUDE_CODE_SESSION_ID` guard that suppresses the reporter under a Claude
  parent, so a subagent's codex doesn't report presence up to switchboard.

### Changed
- **Hook delivery split by agent.** Claude stays per-worktree
  (`.claude/settings.local.json`); Codex becomes the global, consented,
  Installer-managed block. The shared command strings, reporter, and rename-nudge/Stop
  wiring are centralized in `HookFile.command_entries`; the marker-block file surgery
  (atomic, symlink-aware, mode-preserving) is extracted to a shared `MarkerBlock` used by
  both the tmux.conf line and the codex config block. An age-based GC reaps the stray
  state files the global hook leaves in non-switchboard codex dirs.

## [0.39.0] — Codex gets the exact agent-state experience (#110) (2026-06-27)

### Added
- **Codex agent-state hooks — exact dots, completion sounds, attention-bold, and the
  self-naming nudge for Codex-first users (#110).** Previously everything exact was wired
  to Claude Code and Codex fell through to the coarse process/activity fallback (no real
  `waiting`, no completion sound, no nudge). Now a Codex worktree gets the same precise
  thinking/done/waiting dot Claude does.
- **Per-agent hook adapter layer.** A new `AgentHooks` registry fans out over `Hook`
  (Claude, `.claude/settings.local.json`) and `CodexHook` (`.codex/hooks.json`), both on a
  shared engine `HookFile` that owns the merge-safe enable/disable, the materialized sh
  reporter, and the rename-nudge/Stop wiring. An adapter declares only its delivery file and
  its event→state map. `enable-hooks` wires both (each dormant until that agent runs there).
- **`doctor` reports hook status per adapter** and flags the Codex trust caveat (project-local
  hooks load only once the project layer is trusted — `/hooks`).
- **Opt-in real-Codex smoke** (`test/smoke/codex_hook_smoke_test.rb`, run with
  `SWITCHBOARD_CODEX_SMOKE=1`): drives a real `codex` and asserts the project hooks fire, the
  event order holds, and the Stop chain releases — a standing guard against a Codex version
  silently breaking parity.

### Changed
- **`Hook` is now the Claude *adapter*, not the only hook path.** `Creator.create`,
  `enable-hooks`, `disable-hooks`, and `doctor` route through `AgentHooks` so a new worktree
  is wired for every supported agent.

### Fixed
- **The agent-state reporter command now shell-escapes the script path.** An inherited
  footgun: a space in `$XDG_DATA_HOME`/`$HOME` would split the command and the dot would
  silently never update. Fixed once in the shared engine.

## [0.38.1] — fill documentation gaps from recent features (2026-06-27)

### Added
- **`docs/reference-sidebar.md` ("Reading the sidebar")** — a new reference for the
  sidebar's visual vocabulary, which had no single home: the agent-state dots and the
  completion sparkle, the `»` current-workspace pointer, the bold-yellow "needs attention"
  name, the `+adds −dels` diff counts (committed `base...HEAD`, green/red, `1.5k`
  abbreviation, fixed columns), the `#pr` badge colours (open/draft/merged/closed), the
  `▸`/`▾` collapse glyphs, and the wordmark-vs-full header. Linked from the docs index, the
  tutorial, the keybindings reference, and the agent-presence explanation.

### Fixed
- **The tutorial described a name prompt that no longer exists.** Step 4 told you to press
  `n` and "type a name"; since #119 `n` creates a placeholder with no prompt. Rewrote it to
  the real flow (instant placeholder, rename later with `r` or let `auto_rename` name it).
- **`explanation-architecture` claimed the sidebar surfaces a worktree's dirty state.** The
  `Worktree` struct carries a dirty flag, but the sidebar builds the model `with_dirty:
  false` (16 per-worktree `git status` calls would be too slow on the synchronous paint), so
  it's never read. Corrected to say so.

### Changed
- **`reference-keybindings`** now lists `←`/`→` to resize the sidebar pane (#82) — present in
  the in-app `?` overlay but missing from the reference table.
- **`explanation-agent-presence`** updated from "three consumers" to **four** on the
  completion edge (the diff-count refresh rides it alongside the bold mark, PR refresh, and
  sound/sparkle).
- **`howto-manage-projects`** rename section now says `rename` syncs the branch name too when
  it's unsynced-safe (not just the directory); **`howto-housekeeping`** notes `quit` also
  preserves the full-header toggle and pane width, not only folded projects.

## [0.38.0] — diff counts and PR badges align into fixed columns (2026-06-27)

### Changed
- **The `+adds`, `−dels`, and `#pr` cells on each ws/br row now stack into straight,
  right-justified columns** instead of a flush-right block that floated with each row's
  widths (the old "staircase"). Column widths are a property of the whole visible row set,
  so they're measured once per render (`Sidebar#column_widths` over the full `@rows`,
  collapse-/filter-aware) and threaded into every `line`, which right-justifies each cell
  into its column. The diff column is split into an **adds sub-column** and a **dels
  sub-column**, each right-justified, so `+` numbers stack under `+` and `−` under `−`; the
  PR numbers stay right-flush to the pane edge exactly as before. An absent cell renders as
  aligned blanks rather than a gap that shifts its neighbour, so the #90 expanded-workspace
  suppression now reads as clean empty columns. The narrow-pane backstop still drops the
  whole diff column first (uniformly across rows, so the columns never split), keeping the
  name its `MIN_NAME_COLS`. Per-process, no shared state — each pane sizes its own columns.
  (#118)

## [0.37.3] — a split escape sequence can no longer open your repo on GitHub (2026-06-27)

### Fixed
- **Creating a workspace no longer sometimes throws you to the repo on GitHub.** The
  sidebar read keys in a fixed 8-byte chunk and sliced escape sequences at a fixed 3
  bytes. 8 isn't a multiple of 3, so the focus-event flurry tmux sends on a session
  switch (3 events = 9 bytes) got capped mid-sequence, orphaning the trailing byte of a
  focus-out `\e[O` — a bare `O`, which is the "open repo" key. So right after `n` created
  a workspace, you'd land on GitHub. Input is now read in a larger chunk and parsed by the
  real terminal grammar (`Sidebar.tokenize`): an incomplete escape sequence is carried to
  the next read and reassembled instead of having its final byte read alone as a key. A
  malformed CSI no longer swallows a following control key (the `\f` reload poke, Enter,
  ^N/^P/^R), and the carry is length-capped so a junk byte stream can't grow it unbounded.

## [0.37.2] — a new workspace no longer flashes as its panes resize on create (2026-06-27)

### Fixed
- **`n` now reveals a finished layout instead of a resize flash.** A new worktree's tmux
  session was created **detached** with no size, so it was born at tmux's 80×24 default —
  the moment you switched into it tmux resized the window to your client and every pane (the
  freshly split sidebar, the just-started agent) visibly reflowed: the "creating" flash.
  `ensure_session` now builds the session at the current window's size up front
  (`new-session -x/-y`, read via `current_window_size`), so the switch shows the final layout
  with nothing to move. Off-tmux (the exec-attach launch path) the size is unknown and
  omitted — the attach sizes the window as before; a `0` dimension is dropped rather than
  passed as `-x 0` (which tmux rejects with "width too small", which would turn a create that
  used to succeed at the default into a no-op). Unit tests cover the parse, the argv assembly,
  and the zero guard.
## [0.37.1] — a trailing slash on `branch_prefix` no longer breaks every create (2026-06-27)

### Fixed
- **`branch_prefix` now tolerates a surrounding slash.** Switchboard owns the separator
  (`[prefix, name].join("/")`), so a user-typed `branch_prefix: "wvmitchell/"` built the
  branch `wvmitchell//<name>` — an **invalid git ref**. `git worktree add` rejected it
  (stderr is swallowed), so *every* `n` failed, and the auto-name path reported the
  misleading "couldn't find a free placeholder name" — pointing at the wrong thing
  entirely. `r` rename hit the same ref the same way. `Config#branch_prefix` now strips
  leading/trailing slashes (`"wvmitchell/"` ⇒ `wvmitchell/<name>`), fixing create and
  rename at one point. A config unit test and a creator integration test (which actually
  cuts a worktree through a trailing-slash prefix) lock it.

## [0.37.0] — `auto_rename` is on by default (2026-06-26)

### Changed
- **Agent self-naming (`auto_rename`) now defaults on.** With #114 making `n` create
  placeholders the *only* way, something has to name them — so the agent does, by default.
  When on, each new worktree's Claude hooks plant a `SessionStart` nudge (and a `Stop`
  backstop) telling the agent to `switchboard rename` once it understands the work, naming
  the dir and its branch; it self-clears the moment the workspace is named. This is a pure
  runtime-behavior flip: the nudge commands were already wired into every worktree (they
  ride the agent-state hooks, which already default on — `Hook.enable` writes them
  unconditionally), they were just dormant while `auto_rename` resolved false. Set
  `auto_rename: false` (global or per-project) to opt out — the placeholder then stays
  until you rename it yourself with `r`. Non-Claude agents are unaffected. (#114 follow-up)

## [0.36.2] — real-tmux smoke test layer; the sidebar stops wedging on a closed work pane (2026-06-27)

### Added
- **A real-tmux smoke test layer (`bin/test-smoke`, issue #104).** The offline suite stubs
  every tmux call — right for unit tests, but structurally blind to the bugs that actually
  bite: the lifecycle ones (pane recycling, hook firing, split/kill timing, attach/detach).
  The new `test/smoke/` layer boots a real tmux server on an isolated socket, attaches a real
  client via the stdlib `PTY` (so the sidebar actually renders instead of staying dormant),
  sources the real `switchboard.tmux` hooks, and drives the real binary end-to-end through the
  create → switch → toggle → new-window → close-pane → rename → prune → quit lifecycle. It's
  deliberately out of `bin/test` (the fast offline suite stays the inner loop) and runs as its
  own blocking CI job. A socket-path guard refuses any destructive op not pointed at the
  throwaway server, so the harness can never touch your real `sb/` sessions.

### Fixed
- **The sidebar no longer wedges the window full-width when you close the work pane (#64).** A
  window is work-pane + sidebar (a split); closing the work pane left the sidebar the sole pane,
  which tmux forces to full width and keeps open. The sidebar now detects "I'm the only pane"
  (a confirmed `window_panes == 1`, degrade-safe like the recycled-`%id` guard — a flaky reply
  never self-terminates it): from a workspace it falls home and exits so the wedged window
  closes; from the home anchor it self-heals in place by re-growing a work shell beside the
  tree. It reaps within a frame on focus-in, and an off-screen sidebar never yanks the client
  home.

## [0.36.1] — slim the README into an inviting overview (2026-06-26)

### Changed
- **The README is now a glanceable overview, not a second copy of the docs.** It had
  grown to ~450 lines that re-documented install internals, housekeeping (with a raw
  shell teardown snippet), the full `config.yml` reference, the agent-state/hooks and
  sound internals, a keybindings deep-dive, and the whole CLI usage table — all of which
  the Diataxis [`docs/`](docs/README.md) set already covers in depth. It's now ~115 lines:
  a value-first hook, a concrete picture of the sidebar tree, a three-command quickstart,
  the five-key core loop (`a`/`n`/`↵`/`/`/`?`), and a clean hand-off to the docs — a more
  inviting first impression ahead of going open source. No behavior change; docs only.

## [0.36.0] — `n` auto-creates, no name prompt (2026-06-26)

### Changed
- **`n` now creates a workspace instantly with a placeholder name — no name prompt.**
  One keystroke instead of `n` → type → `↵`. Pressing `n` (and filter-mode `↵` on a
  project header) hands `Creator.create` a blank name, which cuts a throwaway
  `adjective-noun` placeholder dir + branch and drops you in. Naming moves to *after*
  creation — `r`, `switchboard rename`, or the agent self-naming nudge — doubling down
  on deferred naming (#94) and agent self-naming (#92). Someone who knows the name up
  front trades the prompt for create-then-`r`; accepted as rare and covered by `r`.
  The now-unused custom-hint plumbing on `prompt_line`/`draw_prompt` was removed (only
  `create` used it; `a`/`r` keep the default `(esc cancel)` hint). (#114)

## [0.35.4] — shared KeyedMarkerStore for Attention/Collapse (2026-06-26)

### Changed
- **`Attention` and `Collapse` now sit on a shared `KeyedMarkerStore`**
  (`keyed_marker_store.rb`, #95). The two near-identical keyed-marker stores — crc32-keyed
  files, atomic temp+rename writes, `scan`-with-GC — shared ~40 lines of copy-paste; that
  machinery is now one module both delegate to, each caller supplying only its domain
  (Attention's canonicalized-realpath value + `Dir.exist?` GC predicate; Collapse's project
  name + config-membership predicate) via a `scan(dir) { |content| keep? }` block where a
  falsy return GCs the marker. A pure no-behavior-change refactor — the existing
  Attention/Collapse suites are untouched and green. `KeyedMarkerStore.dir` is total
  (degrades to a tmpdir sibling) so a state-path failure can't crash the sidebar paint.
  Sets up #107's per-workspace fold store as a near-trivial third instance.

## [0.35.2] — self-naming nudge steers toward fuller names (2026-06-26)

### Changed
- **The agent self-naming nudge now asks for a descriptive, few-word name.** The
  SessionStart plant and the Stop backstop (`RenameNudge.message` / `stop_message`)
  were silent on length, so the agent over-compressed — defaulting to two-token names
  off its git-branch instinct and mimicry of the two-token `adjective-noun` placeholder
  it was replacing. Both messages now name the shape they want (a few-word hyphenated
  name, with a concrete example) and tell the agent not to over-compress.

## [0.35.1] — branch-row ↵ hint tells the truth (2026-06-26)

### Changed
- **A branch row's `↵` footer/help hint now says "open", not "switch".** Pressing `↵` on
  an expanded branch row opens its workspace's session — the *same* session as the
  workspace row (one session per worktree, keyed on path, not branch), and deliberately
  never checks out the branch (swapping branches under a working agent is a footgun). The
  old "switch" label implied a checkout it never did. The branch row now reads the
  workspace verb (`open`), and the `?` overlay's `↵` line matches.

## [0.35.0] — `?` help overlay + one-line footer; cross-project PR badge fix (2026-06-26)

### Added
- **`?` help overlay (#62).** Press `?` in the sidebar for the full key map — the
  discoverable home for the keys the footer can't fit: navigation (`g`/`G` jumps, `←`/`→`
  resize, the `^N`/`^P` aliases), the selected-row actions, the filter- and prompt-mode
  keys, and — resolved from your own `tmux list-keys` — the keys that operate the sidebar
  (show/hide, and **your** pane-switch keys, the one step switchboard never binds itself).
  A real keystroke closes it; background pokes (PR refresh, focus) pass through so it can't
  be dismissed out from under you. Surfaced because a daily user never discovered `g`/`G`:
  they were invisible in-app.

### Changed
- **The footer is now a single line (#62).** With the overlay holding the complete
  reference, the footer drops its two action-key lines to one context-sensitive
  `nav · ? help`, handing the tree two more rows. The `?` gateway is always shown so the
  overlay stays discoverable (a help you must already know `?` to find would be circular).
- **PR badges are keyed by `(project, branch)` (#66).** `Model#pr_for` looked PRs up by
  bare branch name against a map merged across every project, so two registered repos
  sharing a branch name could cross-render each other's PR badge on a branch row. The map
  is now keyed per project, so a badge can't leak between repos.

## [0.34.4] — self-naming nudge: name it, don't ask (2026-06-26)

### Changed
- **The SessionStart self-naming nudge now tells the agent to pick the name itself, not to
  ask the user (#92 follow-up).** With `auto_rename` on, naming the workspace is delegated to
  the agent — but the old wording never said so, so a helpful agent surfaced it as a question
  ("what should I call this?"). That drags the user into a chore they handed off and, because
  the question ends the turn on a placeholder, exposes the **Stop backstop** — a silent guard
  the user is normally never meant to see. `RenameNudge.message` now leads with the opt-in
  framing ("This project opted into agent self-naming, so choosing the name is your job here —
  don't ask the user what to call it") and notes the rename is redoable if the user later wants
  a different name.

## [0.34.3] — rename nudge says renaming in place is safe (2026-06-26)

### Changed
- **The self-naming nudge now reassures that renaming a live workspace is safe (#101).**
  A careful agent reasoned (correctly in general, wrongly here) that `switchboard rename`
  would move the worktree dir out from under its own running shell and strand the session,
  so it **deferred** the rename — defeating the Stop backstop's "you can't miss it" intent.
  The fear is false: `Rename.perform` leaves a bridge symlink at the old path so a frozen
  cwd stays resolvable and the session is renamed in place, never restarted. Both nudge
  messages (`RenameNudge.message` / `stop_message`) now carry one terse clause —
  "switchboard re-links the old path, so the move won't strand this session" — and
  `docs/reference-cli.md` states the same where an agent reads about the dir move.

## [0.34.2] — agent self-naming backstop + create-prompt hint (2026-06-26)

### Added
- **Stop-hook rename backstop (#92).** The self-naming nudge no longer rests on a single
  SessionStart plant (which fires before the agent knows anything, then never again — so
  the moment it actually understands the work has no reminder). A `Stop` hook now catches
  the agent as it tries to end a turn still on a placeholder name and blocks **once**
  (guarded by Claude's `stop_hook_active`) with an imperative `switchboard rename`
  reminder. Gated on an explicit `stop_hook_active == false` — fail-closed, so a missing
  flag never traps the agent unable to stop — and self-clears the instant the workspace is
  renamed (`Placeholder.generated?` ⇒ false).
- **The create prompt advertises the bare-↵ auto-name path (#94).** Pressing `n` to make a
  workspace now shows a `(↵ auto-name · esc)` hint instead of the same `(esc cancel)` every
  other prompt shows, so the placeholder/auto-name shortcut is discoverable instead of
  hidden behind a bare ↵.

### Changed
- **The `Stop` event is reported by one unified command, not a separate sh reporter.** Stop
  hooks run in parallel with no ordering, so a standalone `done` reporter racing the
  backstop's block could record a blocked (still-working) agent as `done` and ring a false
  completion. The backstop now reports the state itself — `thinking` when it blocks, `done`
  otherwise — with a stale-binary fallback to the sh reporter so `done` is never lost.
  Re-enabling an existing worktree (`switchboard enable-hooks`) migrates it off the old
  racing reporter.

## [0.34.1] — toggleable git diff counts (2026-06-26)

### Added
- **`diff_counts` config knob (#88).** A global boolean (default on) that turns the
  `+adds −dels` row counts off. When `diff_counts: false`, the sidebar doesn't just
  hide the label — `refresh_diffs` early-returns, so there are **no per-worktree
  `git diff` shell-outs at all** (zero added work, as before #79). Resolves like the
  other behavior toggles (`agent_state_hooks` / `prune_on_launch`); global-only by
  design, a per-project override stays a follow-up. Documented in `reference-config.md`
  and the README.

### Changed
- **The diff count no longer renders on an expanded workspace's name row (#90).** When
  a workspace expands into per-branch rows, its HEAD count duplicated the active branch
  row right below it. The count now shows on the branch rows only — the same `expanded`
  condition that already drops the PR badge there. Both the toggle and this suppression
  flow through one `Sidebar#diff_visible?` predicate.

## [0.34.0] — the agent names its own workspace (2026-06-26)

### Added
- **Agent self-naming nudge (`auto_rename`, off by default) (#92).** Turn on
  `auto_rename` (global or per-project) and switchboard plants a `SessionStart`
  instruction in a worktree's Claude hooks telling the running agent to
  `switchboard rename <name>` once it understands the work — naming the workspace
  **and** its branch (see #94). It only fires while the workspace still has its
  generated placeholder name (`Placeholder.generated?`), so it self-extinguishes the
  moment the work is named; no on-disk marker. The instruction is advisory — the
  agent names it when ready, or not at all — so nothing is renamed behind your back.
  The whole thing replaces the stale pane-title *suggestion* removed in #93: the
  agent, which has the live conversation, is the one source that's both smart and
  current. Flip it on for existing worktrees with `switchboard enable-hooks`.

## [0.33.0] — placeholder workspace names + rename syncs the branch (2026-06-26)

### Added
- **Placeholder workspace names (#94).** Create a workspace from the sidebar (`n`)
  without typing a name — a bare `↵` — and switchboard gives it a throwaway
  *adjective-noun* name (e.g. `wandering-finch`) plus a matching branch, so you can
  start working before you've decided what the work is. A generated name that
  collides (dir or branch) just regenerates. (Esc still cancels; typing a name still
  works as before.)

### Changed
- **`switchboard rename <name>` now renames the git branch too (#94).** It rebuilds
  the branch as `<branch_prefix>/<name>` (the worktree dir stays the bare `<name>`),
  so naming a workspace late still yields a clean, convention-correct branch. It only
  syncs when safe: the branch must still be the auto-created one (its name still
  matches the old leaf) **and** unpushed (no remote-tracking ref or configured
  upstream — renaming a pushed branch would orphan its PR). A pushed or
  hand-switched branch is left intact and only the dir moves. If a branch by the
  target name already exists (a leftover from a deleted workspace), rename stops and
  moves nothing — pick another name — so the dir and branch never diverge. New worktree
  branches are cut with `--no-track` so they don't inherit the base as an upstream.

## [0.32.1] — remove the pane-title rename suggestion (2026-06-26)

### Removed
- **The `rename` name suggestion (#84/#89) is gone (#93).** It harvested Claude's
  pane title — falling back to the branch's first commit subject — into a suggested
  workspace name. But that title is the harness's one-shot `ai-title`: generated once
  from the opening message and never refreshed, so for any session that ran long or
  pivoted the suggestion couldn't beat the branch name you already started with.
  Removed `Rename.suggest` / `slugify_title`, `Tmux.agent_pane_title` /
  `glyph_titled`, `Git.first_commit_subject`, and the `suggest_names` config knob.
  The sidebar `r` prompt now opens empty, and no-arg `switchboard rename` prints
  usage plus the current workspace name (it never guesses one). The manual rename
  verb — `switchboard rename <name>` and the sidebar `r` key — is unchanged.
  Agent-driven self-naming replaces the suggestion (see #92).

## [0.32.0] — suggest a workspace name from the agent's pane title (2026-06-25)

### Added
- **`rename` suggests a name, so you rarely type one (#84).** Claude Code already
  writes a model-generated summary of the conversation to its pane title (e.g.
  `⠐ Fix tmux status bar text truncation`); switchboard now harvests it as the rename
  suggestion. The sidebar `r` prompt is **prefilled** with it (just press `↵`, or
  edit), and no-arg `switchboard rename` **prints** the candidates plus the command
  to apply one (it never renames on the no-arg form — the title drifts, so the
  suggestion is a proposal you pick). The agent's pane is found by the leading
  activity glyph on its title (a non-ASCII spinner/✳), which also filters out a plain
  shell's hostname title and the sidebar's own pane — `pane_current_command` can't be
  used because Claude reports it as its version, not `claude`. The name is
  glyph-stripped, downcased, sanitized, slash-rejected, and capped at a word boundary
  so it fits the pane. When there's no usable title it falls back to the branch's
  first commit subject (local-only, no fetch). Invalid-UTF-8 titles/subjects are
  scrubbed, never crashing the prompt.
- **`suggest_names` config knob (default on).** Set `suggest_names: false` to turn
  the whole thing off — the sidebar `r` prompt opens empty and no-arg `rename` prints
  usage.

## [0.31.1] — carry the Claude `/resume` history across a rename (2026-06-25)

### Fixed
- **Renaming a workspace no longer orphans your Claude conversation.** Claude Code
  keys each conversation transcript by the workspace's cwd
  (`~/.claude/projects/<encoded-cwd>/`), so when `switchboard rename` moved the
  worktree dir the cwd changed out from under it: mid-conversation kept working (the
  running agent froze its project dir at the old path, and the worktree bridge kept
  that resolvable), but after a restart `/resume` came up empty because every
  transcript still sat under the old path's key (#42). Rename now carries the project
  dir to the new key too (`ClaudeHistory`), mirroring `Git.move_worktree`: it moves the
  real dir and leaves a symlink bridge so an in-flight session's appends keep landing
  in the moved dir. The key is the canonicalized cwd (`pwd -P`) — symlinked ancestors
  (macOS `/var`→`/private/var`, a symlinked `$HOME`) resolved the same way the agent
  dots already do — so the carry works on symlinked roots, not just literal paths. An
  existing target is merged into, never clobbered. Best-effort throughout: a failure
  degrades to "history didn't move" rather than crashing the rename.
- **`prune` now GCs the rename bridges left in `~/.claude/projects`.** The twin of the
  worktree-bridge sweep (`Reconcile.reap_bridges`): `ClaudeHistory.reap_bridges` removes
  a history bridge once it dangles (its transcript dir is gone), so they don't accumulate.

## [0.31.0] — `switchboard rename` from inside a workspace (2026-06-25)

### Added
- **`switchboard rename <name>` renames the current workspace.** The agent inside a
  worktree has the best context for a good name — its branch, its diff, the task it's
  on — but until now renaming was UI-only (sidebar `r`). The new verb resolves the
  workspace from your cwd, moves the worktree directory, leaves a bridge symlink so a
  running agent's hooks keep resolving, and renames the `sb/` tmux session in place so
  the live agent and its conversation survive (#42). The git branch is left untouched
  (its PR link stays intact). The sidebar `r` key and the CLI now share one path
  (`Rename`). It refuses the primary checkout, a name that sanitizes to empty, and a
  name containing `/` (the leaf must be flat); it exits non-zero on failure so
  `switchboard rename x && cd …` is safe to chain, and prints the exact `cd` to run
  (the shell's cwd goes stale — the bridge keeps the old path resolvable, but `pwd`
  still reports it), preserving any subdir you were in. A case-only rename (`Old`→`old`)
  is handled correctly on case-insensitive filesystems. If the dir moves but the tmux
  session rename fails, it reports a partial result and points you at `switchboard prune`.

## [0.30.0] — show the git diff count on workspace rows (2026-06-25)

### Added
- **A `+adds −dels` diff count on each workspace/branch row**, flush-right just
  before the PR badge (issue #79). It's the branch's **committed** work versus its
  base (`base...HEAD`), green/red, abbreviated past 1000 (`+1.5k`) so a big diff
  can't crowd out the name, and hidden entirely on a clean branch. The footer
  reads `+/− vs base` while a workspace/branch row is highlighted, so the count's
  meaning is clear in place — it is NOT your uncommitted working tree, which every
  other tool's `+/−` means.
- `Git.diff_counts` (a `git diff --numstat` parse — locale-proof, unlike the
  gettext-translated `--shortstat` summary) and the `View.diff_label`/`diff_tag`
  badge helpers, mirroring the existing PR-badge pair.

### Changed
- **`R` now refreshes diff counts too** (alongside PR badges) — the manual
  "show it now" for the rare case a just-merged branch's count is briefly stale.
- The counts are computed **off the paint loop and cached** (keyed on each
  worktree's `logs/HEAD` mtime, like the PR badges and agent dots), so the per-
  worktree `git diff` never stalls a repaint. A row recomputes only when its
  reflog moves or its PR newly flips merged/closed (once), staying bounded.

## [0.28.0] — resize the sidebar pane with ←/→ (2026-06-25)

### Added
- **`←`/`→` resize the sidebar pane.** The pane was a fixed 40 columns that the
  width-pin re-asserted on every paint, so a long workspace/branch name just
  truncated and there was no way to give the work pane more room (#78). In the
  tree, `→` widens and `←` narrows the pane (2 cols/press, bounds 20–80). The
  chosen width is a **durable, global, on-disk preference** (shared by every
  window's sidebar like the `H` full-header toggle), so all panes size alike and
  it survives a respawn and restart. Holding the key resizes smoothly (the pin and
  the on-disk write are coalesced once per key-repeat burst), and `←`/`→` stay
  inert in `/` filter mode. The width persists across `quit`. The initial split is
  clamped to the client width, so a width chosen on a wide monitor can't leave a
  narrow terminal with no sidebar.

## [0.27.2] — keep the name-prompt hint inside the 40-col pane (2026-06-25)

### Fixed
- **The `(esc cancel)` hint no longer scrolls a stale prompt line into scrollback
  (#80).** `draw_prompt` truncated only the label+input to the pane width and then
  appended the dim hint *after* the budget, so a long label plus the 13-col hint
  overflowed the bottom row; the over-width character auto-wrapped (DECAWM) and
  pushed a copy of the prompt up on every cancel→reopen. The hint's display width
  is now reserved inside the truncation budget, so the whole line always fits — a
  long label is clipped while the buffer is empty and restored the moment you type.

## [0.27.1] — cancel the inline name prompts with Esc (2026-06-25)

### Fixed
- **`Esc` now cancels the `n`/`a`/`r` name prompts.** They read in cooked mode, so
  Esc was swallowed by the terminal line discipline and the only way out was a bare
  Enter (undiscoverable) or killing the sidebar (#68). The prompts now edit in raw
  mode: `Esc` or `Ctrl-C` cancels with nothing created, `↵` submits, `Backspace`/
  `Ctrl-U` edit, and the prompt advertises `(esc cancel)` until you type.
- **Pasting works in the prompts again.** The raw-mode reader handles a multi-byte
  burst (a paste, or fast key-repeat) by appending its printable bytes while still
  dropping arrow-key sequences — so a pasted clone URL or repo path lands intact,
  the way cooked-mode `gets` buffered it.

## [0.27.0] — a "you are here" pointer on the current workspace (2026-06-25)

### Added
- **A `»` pointer marks the workspace your current session is in.** Until now the
  current workspace was distinguished only by its cyan name — colour alone, which
  doesn't read for everyone. The pointer adds *shape* in the otherwise-blank
  gutter, so "you are here" is legible without relying on colour. It's one column,
  so name alignment and the PR badges don't move, and it rides the selection bar
  too, so it stays visible even when that row is highlighted. The cyan name stays —
  this is colour *and* shape, not a replacement.

## [0.26.0] — toggle the full header on every session (2026-06-25)

### Added
- **`H` seats the full header on every session.** The home sidebar always leads
  with the full brand header (the `◖═◗ Switchboard` wordmark plus a greeting, a
  one-line console of what the board is handling, and a rule); every other session
  shows just the wordmark. Pressing `H` in any sidebar flips a shared toggle so the
  full header renders on *all* sessions, not just home. It's a durable view
  preference — shared across every window's pane (like a project fold) and kept
  across restarts.

## [0.25.2] — linger the completion sparkle to three seconds (2026-06-25)

### Changed
- **The completion sparkle now twinkles for three seconds** before settling to the
  steady DONE dot (was one). More time to notice a finished agent out of the corner
  of your eye.

## [0.25.1] — restore j/k movement; filter enters on the first row (2026-06-25)

### Changed
- **`j`/`k` move in the tree again.** They were vi-style down/up until 0.24.0,
  which dropped them so they'd be free to type into the `/` filter. Now they move
  in the normal tree (alongside the arrows + `Ctrl-N`/`Ctrl-P`) and remain query
  input *only* while filtering — so any name is still reachable by typing, but
  muscle-memory vi movement works again outside the filter.
- **`/` filter mode now enters on the first row, not the first workspace.** Pressing
  `/` leaves the cursor on the top item (the leading project header); the cursor
  snaps to the first workspace match as soon as you type, so type-then-`↵` still
  jumps straight to the best match.

## [0.25.0] — a branded sidebar header + completion sparkle (2026-06-25)

### Added
- **A brand header above the tree.** Every session now leads with a
  `◖═◗ Switchboard` wordmark, so the name has presence beyond the footer. The
  home sidebar (the anchor) additionally seats a time-of-day greeting that
  addresses you by name and a one-line console of what the board is handling —
  worktrees, agents working right now, and open PRs. The header drops
  automatically on a pane too short to seat it.
- **A completion sparkle.** A brief `✦` twinkle lands on a workspace row the
  moment its hooked agent finishes a turn — the visual twin of the completion
  sound. It rides the same `announce_sounds` gate (only the sidebar you're
  watching twinkles, never a catch-up scan) and has a wall-clock lifetime, so it
  expires in real time and never replays when you switch back to a session.

## [0.24.0] — type-to-filter the sidebar (2026-06-24)

### Added
- **`/` filters the sidebar** — an in-sidebar, fzf-style incremental filter (not
  the removed external `fzf` popup). Type to narrow the tree to fuzzy
  (subsequence, case-insensitive) matches on the project + workspace name, kept
  grouped under their project headers and reaching into collapsed projects too.
  `↵` on a workspace switches to it; `↵` on a project header creates a new
  workspace there. `Esc` (or backspacing past an empty query) restores the full
  tree. A project also matches on its name alone, so one with no workspaces yet
  still appears — that's how you reach it to create its first.

### Changed
- **Movement keys are now arrows + `Ctrl-N`/`Ctrl-P` everywhere; `j`/`k` are no
  longer movers.** They were vi-style down/up before; now they do nothing in the
  normal tree and type into the query while filtering, so any name is reachable
  by typing (and the binding is identical in both modes).

## [0.23.0] — open a workspace's repo from the sidebar (2026-06-24)

### Added
- **`O` opens the highlighted row's repo in the browser** — a sibling to `o`
  (which opens the row's PR). It rides every row kind, including the project
  header. When the row has an open PR, it opens the repo at that branch;
  otherwise it opens the repo home (the default branch). Like `o`, it runs
  `gh` detached so the sidebar never blocks on the network, and quietly does
  nothing if there's no GitHub remote.

## [0.22.2] — doc fix: worktrees hold multiple branches (2026-06-24)

### Changed
- **Corrected the "manage projects" how-to's definition of a worktree.** It
  called a worktree "a branch checkout," which conflated worktree with branch and
  contradicted the multiple-branches-per-workspace model the rest of the docs
  describe. A worktree is a separate git working directory that can hold several
  branches over its life (the inline branch rows). Docs only.

## [0.22.1] — a full documentation set (2026-06-24)

### Added
- **A `docs/` directory with the complete documentation set**, organized by the
  Diataxis framework (tutorial / how-to / reference / explanation) and cross-linked
  from the README. New: a getting-started tutorial; how-to guides for managing
  projects, agent state & sounds, keybindings, and housekeeping; reference docs for
  the CLI, `config.yml`, and keybindings; and explanation docs for the architecture,
  agent presence, and the sidebar lifecycle. Plus a `CONTRIBUTING.md` (tests, the
  zero-gem/Ruby-3.0 constraints, conventions, release process) and an `AGENTS.md`
  pointer for tool-neutral AI agents. Everything that was implicit in the README and
  `CLAUDE.md` is now structured and discoverable. Docs only — no behavior change.

## [0.22.0] — shared project collapse across every sidebar (2026-06-24)

### Added
- **Folding a project header is now shared across every window's sidebar, and
  survives a respawn.** Collapse state used to live in each sidebar process's
  memory, so a project you folded in one session came back expanded everywhere
  else — and any sidebar respawn (toggle off/on, a new window, a reconcile) lost
  the fold entirely. It now lives on disk (one file per collapsed project), the
  same shared-state trick behind the agent dots and the bold "needs attention"
  markers: every sidebar hydrates the fold on reload, and a toggle writes through
  so the others pick it up on their next switch-in. Unlike the attention markers
  it is a durable view preference — a folded project stays folded across restarts
  (it is deliberately *not* cleared on `quit`).

## [0.21.2] — sidebar shows every branch a worktree has held (2026-06-24)

### Fixed
- **A worktree that cut more than one branch in place now lists them all.** The
  sidebar reads each worktree's branch history from its HEAD reflog, but only
  captured the branch each `checkout` moved *to* — so a branch you only ever
  moved *away* from (including the one the worktree was born on) was dropped, and
  the workspace collapsed to a single row. It now captures both ends of each
  checkout, so all of a worktree's branches expand as inline rows again.
- **An expanded workspace no longer shows its PR badge twice.** When a workspace
  fans out into per-branch rows, the current branch's PR (`#number`) now shows
  only on its branch row, not also on the workspace row above it. A single-branch
  workspace still shows the badge on its row, where it's the only place for it.

## [0.21.1] — a self-documenting starter config (2026-06-24)

### Changed
- **A fresh `install`/`init` now writes an annotated config**, not two bare
  lines. Every optional knob (`session_command`, `sounds`, `tmux_keys`, `base`,
  `branch_prefix`, `agent_state_hooks`, `prune_on_launch`, `projects_root`) is
  shown commented out at its default, so the options are discoverable in the
  file itself instead of only in the README. Only `worktree_root` + `projects`
  are active, so the effective config (and behavior) is unchanged. Existing
  configs are left untouched — `install` never overwrites. (The comments are
  stripped the first time you add a project, by which point you've seen them.)

## [0.21.0] — remap the sidebar toggle: configurable tmux keys (2026-06-24)

### Added
- **`tmux_keys` config: remap the sidebar toggle (and an optional home jump).**
  `prefix-s` collided with tmux's default `choose-tree`; now `tmux_keys.toggle`
  rebinds it to any key (a char, a named key like `Space`/`F1`, or a `C-`/`M-`
  combo), and `tmux_keys.home` optionally binds a one-key jump to the home
  session (unbound by default). Editing the key with `switchboard config` (or
  `e`) takes effect on save — switchboard rebinds it immediately and flashes a
  confirmation — instead of waiting for a tmux reload.
- **`doctor` reports your key wiring.** New rows show the configured toggle key,
  flag an unusable value (and the fallback it used), a `home`/`toggle`
  collision, a config that failed to parse, and a key that displaced a prior
  non-switchboard binding.

### Changed
- **The install fragment now binds via `switchboard tmux-bind`** instead of a
  hardcoded `prefix-s`. It tracks the key it bound last in tmux options
  (`@switchboard-*-key`) and cleans up exactly that on a rebind, so changing the
  key never leaves the old one live and never clobbers your own bindings.
- **A malformed `config.yml` no longer crashes anything.** It degrades to
  defaults (the sidebar keeps its last-good config; `doctor` reports the parse
  error) rather than raising.

## [0.20.0] — fresher signals: faster PR refresh + quit clears stale dots (2026-06-24)

### Added
- **`R` refreshes PR badges on demand.** A PR you merge or close *on GitHub*
  fires no local signal, so the badge could lag behind the real state. Press
  `R` in the sidebar to force a refresh of every project's badges now; the
  detached `gh` children repaint the tree as they return. The status line
  confirms the keypress (and stays quiet when there's no wrapper to spawn a
  refresh, so it never claims work it can't do).

### Changed
- **PR badges refresh faster on their own.** Lowered the idle backstop
  (`BACKSTOP_TTL`) from 10 minutes to 2, so an externally merged/closed PR
  reflects within ~2 minutes while the sidebar is on screen, without anyone
  pressing `R`.
- **`quit` now clears agent state.** Tearing down every session (the sidebar's
  `q` or `switchboard quit`) kills every agent at once, leaving their last hook
  state stale — a lingering `:thinking` would otherwise show as a live, working
  agent for up to 15 minutes, even though you'd have to `/resume` it. Quit now
  wipes those states so a torn-down agent doesn't come back looking busy. The
  "bold until viewed" markers are deliberately left intact (an unviewed
  completion is still unviewed after a quit).

## [0.19.0] — the sidebar cursor follows the workspace you're in (2026-06-24)

### Changed
- **Returning to the sidebar now selects the workspace you're in.** Switching
  into a workspace still drops you in its pane (the conversation or active
  field, as before); when you move focus back to the sidebar, the selection bar
  now lands on *that* workspace instead of wherever the cursor last sat. It's
  edge-triggered on focus-in (and on the first paint of a freshly summoned
  sidebar), so it never fights `j`/`k` while you navigate — and it's a no-op at
  home, or when the workspace's row is hidden under a collapsed project.

## [0.18.0] — doctor reports orphaned sidebar processes (2026-06-23)

### Added
- **`switchboard doctor` now reports orphaned sidebar processes.** A
  `switchboard sidebar` that outlived its tmux pane (the pane closed but the
  process didn't exit) is invisible until it misbehaves — and because tmux
  recycles pane ids, a straggler can end up reading a *different* live pane and
  double-fire completion sounds. doctor now diffs the count of running sidebar
  processes against the number of sidebar panes tmux actually has and flags the
  difference. The line is silent-skipped when `pgrep` is absent or tmux is
  unreachable (no count to compare).

## [0.17.3] — exit orphaned sidebars so they stop ringing duplicate sounds (2026-06-23)

### Fixed
- **A workspace completion no longer rings twice (or more).** When a sidebar's
  tmux pane closed, the process kept looping instead of exiting — `read_key`
  swallowed the stdin `EOFError`, and nothing checked the pane still existed.
  Because tmux **recycles `%pane-id`s**, the orphan's frozen `TMUX_PANE` would
  later name a *different, live* pane; when that pane was on the attached/active
  window the orphan read it as visible and rang completion sounds in parallel
  with the real sidebar — duplicate (sometimes triple) sounds, intermittent by
  which recycled id happened to map to the visible pane. The sidebar now exits
  when its pane goes away: `read_key` returns `:eof` (the loop exits on it) for a
  clean close, and `owns_pane?` compares the pane's current `#{pane_tty}` against
  the pty captured at startup — a **confirmed** different tty means our id was
  recycled onto someone else's pane, so `tick` returns false and the loop exits
  within one `IDLE` cycle, before it can ring. A `nil` reply (pane gone *or* a
  transient tmux hiccup) is not treated as disownership, so a flaky shell-out
  never self-terminates a healthy sidebar; a dead pane reads as not-visible
  (silent) and is reaped the moment its id is recycled onto a live pane.

## [0.17.2] — keep a symlinked tmux.conf intact on install (2026-06-22)

### Fixed
- **`install` no longer clobbers a symlinked `~/.tmux.conf`.** When your
  tmux.conf is a symlink into a dotfiles repo, the atomic write now follows the
  link and rewrites the real file instead of replacing the symlink with a
  detached copy — which silently decoupled `~/.tmux.conf` from the repo it
  pointed at, so later `git pull`s in the dotfiles never reached the live
  config. The install output now shows the resolved destination
  (`tmux: wired in ~/.tmux.conf → …`).
- **The test suite no longer touches your real tmux server.** Uninstall's live
  cleanup runs `tmux unbind-key`/`set-hook -gu` ungated by `$TMUX` by design, so
  `bin/test` was shelling those into the running server and unbinding live
  switchboard keys. Tests now redirect tmux's socket dir (`TMUX_TMPDIR`) into the
  sandbox, restoring the offline-test guarantee.

## [0.17.1] — make the unviewed-completion highlight pop (2026-06-22)

### Changed
- The "needs attention" workspace name now renders **bold yellow** instead of
  bold alone — many terminal themes barely weight bold on default-foreground
  text, so the cue was easy to miss. Yellow is distinct from the cyan
  "you are here" highlight.

## [0.17.0] — bold a workspace until you view its completion (2026-06-22)

### Added
- **Unviewed completions go bold.** When a hooked agent finishes a turn
  (done) or asks for input (waiting), its workspace name turns **bold** in the
  sidebar and stays bold until you switch into that session — so a completion
  that lands while you're working elsewhere is still flagged when you glance
  back. Viewing clears it (no input required); the workspace you're already in
  is never bolded. The dot is the live state now; the bold is the
  unviewed-since-it-finished flag (the visual twin of the completion sound).
  Shared on disk (one marker per worktree), so every window's sidebar bolds the
  same rows.

## [0.16.0] — sidebar off-screen dormancy + honest doctor (2026-06-22)

### Changed
- **Sidebar does far less work off screen.** Each window's sidebar now tracks
  whether it's actually on screen and gates rendering, animation, and the
  per-tick tmux calls on that. Off screen it drops to a long idle backstop and
  wakes instantly when you switch in (no constant repaint/poll of panes nobody
  is looking at). Switching away from a thinking agent stops the spinner
  promptly instead of fast-spinning a hidden pane.
- A session switch-in now reloads the tree once instead of twice.
- `branch_history` is cached per worktree (keyed on the reflog mtime), so a
  visible reload skips the per-workspace `git rev-parse` when nothing changed.

### Added
- A same-session window switch now refreshes that window's sidebar via a
  `session-window-changed` tmux hook (previously only session switches did).
- `switchboard doctor` now reports whether `prefix-s` and the tmux hooks are
  **live** in the running server (not just present in your config), whether `gh`
  is authenticated, and how stale each project's PR-badge cache is — so a stale
  tmux server (e.g. `prefix-s` unbound after a `git pull`) or a silently frozen
  badge set is diagnosable.

## [0.14.0] — one-command startup + `sb` shorthand
- Bare `switchboard` is context-aware: from a shell it bootstraps and attaches
  the home session; inside tmux it toggles the sidebar. Install adds a short
  `sb` alias beside the command.

## [0.13.0] — sidebar quit/hide keys
- `q` tears down every switchboard session (confirms first); `h` hides the
  sidebar session-wide.

## [0.12.x] — config editing + sound variants
- Edit config in a dedicated pane beside the home tree, resolving `$EDITOR` at
  runtime; selectable `train`/`chime` sound variants; completion-sound trigger
  fixes.

## [0.11.0] — per-session sidebar visibility
- Sidebar show/hide is per session, synced across all of its windows.

## [0.10.0] — completion sounds
- A short sound plays when a hooked agent finishes a turn or asks for input.

## [0.9.x] — session lifecycle
- `prune`/`quit` reconcile and tear down `sb/` sessions; auto-reconcile on
  landing home; session-switch poke throttled to stop a reload storm.

## [0.8.0] — animated agent-state icons
- Theme-following thinking/waiting/done dots beside each workspace.

## [0.7.1] — test suite
- Offline stdlib-Minitest suite (plus path-traversal and `branch_history` fixes).
