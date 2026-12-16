# How to customize keybindings

Change which tmux prefix key shows the sidebar, bind an optional one-key jump to
the home session, and remap the keys *inside* the sidebar. For the full key
surface, see [Reference: keybindings](reference-keybindings.md).

## Prerequisites

- switchboard installed (the `switchboard.tmux` fragment wired into your
  tmux.conf). See the [tutorial](tutorial-getting-started.md).

## What's bound by default

- `prefix-s` → show/hide the sidebar (the one summon/dismiss verb).
- The home key is **unbound** — opt in if you want it.

`prefix-s` collides with tmux's built-in `choose-tree`, which is the usual reason
to remap it. Remap it and `choose-tree` comes back. (An install that upgraded in place
has nothing saved for the key it already holds until tmux restarts.) Your tmux
*prefix* is whatever you've configured, default `C-b`.

## Change the sidebar toggle key

Edit your config (`switchboard config`, or `e` in the sidebar) and set
`tmux_keys.toggle`:

```yaml
tmux_keys:
  toggle: b     # now prefix-b shows/hides the sidebar
```

A key token is a single char (`b`), a named key (`Space`, `F1`, `BSpace`), or a
modifier combo (`C-s`, `M-x`).

**It takes effect on save.** When you edit config from inside tmux (via `e` or
`switchboard config`), switchboard rebinds the key immediately and flashes a
confirmation. It also lets go of the key it bound *last*: the old key stops
running switchboard, and anything it did before switchboard took it comes back.
A binding you've made on that key since is left alone.

**Verify:** press your prefix then the new key — the sidebar toggles. Or run
`switchboard doctor`, which reports `prefix-<key> bound (toggle-sidebar)`.

## Bind a one-key jump to home

Home (`sb/home`) is your anchor session. Bind a key to jump there from anywhere:

```yaml
tmux_keys:
  toggle: s
  home: S     # prefix-S jumps to home
```

Leave the `home` line out entirely to keep it unbound.

## Change the in-sidebar keys

The keys you press *inside* the sidebar (move, create, rename, …) are remapped
under `sidebar_keys`, by **action name** rather than raw key — so the config says
intent, not bytes:

```yaml
sidebar_keys:
  new_workspace: c    # press c (not n) to create a workspace
  delete: x           # press x (not d) to remove a row
  down: j             # (the default — listed here only as an example)
```

The action names are in
[Reference: keybindings](reference-keybindings.md#sidebar-keys) (the **Action**
column). Omit an action to keep its default.

**Each value is a single printable character.** That rule reserves the structural
keys for free: `↵` (the context action), `Esc`, `Backspace`, the arrows, the
resize `←`/`→`, and the `Ctrl-N`/`Ctrl-P`/`Ctrl-O` aliases are all non-printable, so
a remap can never shadow them. The movement *letters* `j`/`k` are remappable; the
arrow and `Ctrl-N`/`Ctrl-P` aliases beside them always move regardless.

**It takes effect on save** — editing config from inside the sidebar (`e`) re-reads
`sidebar_keys` immediately, and the `?` overlay then shows your actual keys. (A
config edited by hand *outside* switchboard is picked up on the next reload.)

**Verify:** open the `?` overlay — the remapped key shows in place of the default.
Or run `switchboard doctor`, which confirms `sidebar_keys: N remapped, no clashes`.

## The one exception: a fresh install needs a tmux reload

Editing `tmux_keys` from a running switchboard rebinds live. But two cases need
tmux to re-source its config:

1. The very first `install`, when you run it outside tmux (the fragment isn't loaded
   into the running server yet).
2. Editing `config.yml` by hand *outside* switchboard, then expecting it live.

In both, reload tmux:

```sh
tmux source-file ~/.tmux.conf    # or wherever your conf lives
```

You don't have to remember case 2: `switchboard doctor` names a `tmux_keys` value
that differs from what tmux has bound (`tmux_keys.toggle is t in config, but tmux has
prefix-s bound`), and `switchboard upgrade` re-applies it even when there's nothing
newer to fetch.

`switchboard doctor` flags a binding that's wired in config but not yet **live**
in the running server — the "prefix-s stopped working after a `git pull`" case.

## Clicking rows

A left click on a sidebar row selects it, and a click on the row that's already highlighted
(so a double-click too) does what `↵` does: it switches to the workspace or folds the project. It needs tmux's own mouse support on. To check, from any pane of the sidebar's
session:

```sh
tmux display -p '#{mouse}'   # 1 = on; from outside, add -t '=sb/<project>/<name>'
```

To turn it on for good, add this to `~/.tmux.conf` and reload it:

```sh
set -g mouse on
```

```sh
tmux source-file ~/.tmux.conf
```

A working click moves the highlight to the row, and a second click opens it; the `?` overlay
lists `click  select; again = ↵`, and `switchboard doctor` prints a `sidebar clicks:` line.

To turn clicks off for the sidebar only (so its text selects natively and the wheel scrolls
it again), put `sidebar_mouse: false` in your config. `set -g mouse off` turns the mouse off
for all of tmux. Either change reaches a running sidebar when it next comes on screen or
gets focus. See [Clicking a row](explanation-sidebar-views.md#clicking-a-row) for what a
click can and can't do.

## Open pages over SSH

`o` and `O` open a page on the machine you're sitting at. When you reach switchboard over
SSH, that isn't the machine it runs on, so switchboard sends the link to your terminal
instead of opening a browser where nobody is looking. The status line says
`getting the link…` and then what happened:

| Your terminal | What `o` and `O` do |
|---|---|
| iTerm2 | iTerm2 opens the page. It asks first; **Always allow for this host** stops it asking for that site. |
| Any other | The link goes to your clipboard if the terminal accepts that, and it's shown on the status line either way. |

Both need tmux 3.2 or later on the machine switchboard runs on. With an older tmux, the link
is only shown on the status line.

Neither kind of terminal reports back, so the status line says "sent", not "opened". If the
window is too narrow for the whole link, the link is left out, because a cut link can lead to
another page.

**Nothing opens in iTerm2.** Run this in an SSH shell, outside tmux. iTerm2 should ask to
open github.com:

```sh
printf '\033]1337;OpenURL=:%s\a' "$(printf %s https://github.com | base64)"
```

If it doesn't, you may once have picked **Never allow**, which covers every site. In iTerm2 on
the machine you're sitting at, open Settings → Advanced, search for "open URLs", and set
*Disable control sequence to open URLs?* to No.

**The clipboard stays empty.** Your terminal may need permission: in iTerm2 it's Settings →
General → Selection → *Applications in terminal may access clipboard*. If tmux has
`set-clipboard off`, switchboard doesn't copy.

Nor does it when tmux doesn't know your terminal has a clipboard, which is common when
`echo $TERM`, run outside tmux, doesn't start with `xterm`. If yours has one, add this to
`~/.tmux.conf` on the machine switchboard runs on, with your own `TERM` for `alacritty`, then
reload it and reattach:

```sh
set -as terminal-features ',alacritty:clipboard'
```

**The page still opens on the other machine.** switchboard does that when it can't be sure who
pressed the key or how they're connected:

- you connect with mosh, or through Tailscale's own SSH server
- the tmux session has an iTerm2 `tmux -CC` window attached, or is grouped with another session
- two terminals on the same session were used in the same second

If you run tmux on your own machine as well, it can stop both the page and the copy; use the
link on the status line. [Who pressed the key](explanation-sidebar-views.md#who-pressed-the-key)
explains how switchboard decides.

## Troubleshooting

- **Key didn't change.** Run `switchboard doctor`. If it says the binding isn't
  live, reload tmux (above).
- **`doctor` says the value "isn't a usable key".** It fell back to the default.
  Tokens can't contain whitespace, quotes, or control chars. Fix the value.
- **`doctor` warns about a collision.** Your `home` key resolved to the same key
  as `toggle`; `home` is left unbound (the toggle wins). Pick a different home key.
- **`doctor` says a binding "replaced a prior binding".** Your key was already
  bound to something else (yours, a plugin's, or tmux's own, like `choose-tree` on
  the default `prefix-s`); switchboard took it and recorded what it displaced. The
  note stays for as long as switchboard holds the key. Choose another key and the
  old binding comes back.
- **`doctor` says a key "isn't bound (tmux refused it)".** tmux didn't accept that
  key name, so switchboard kept (or fell back to) a working toggle. For `home` the
  reason can also be "the toggle fell back onto it": your toggle key was refused, its
  fallback is the default `s`, and that's your home key too, so the toggle keeps it.
  Pick another key.
- **"can't bind keys, the install path contains a quote".** A quote in the path
  can't survive the shell a bound key runs in, so switchboard binds nothing. `install`
  refuses that path too. Move the install to a path without one.
- **Swapping keys.** Setting `toggle` and `home` to each other's old keys works in one
  step; neither unbinds the key the other now wants.
- **A malformed config.** switchboard keeps running and keeps the tmux keys already
  bound (the defaults only if none were bound yet); `doctor` reports the parse error and
  the file to fix, and `install` and `upgrade` exit 1 until it's fixed.
- **A click on a row does nothing.** Run `switchboard doctor` and read its
  `sidebar clicks:` line: it names what's off (tmux's `mouse`, a session that overrides it,
  or `sidebar_mouse: false`). After turning one on, focus another pane and come back.
- **A sidebar key didn't change.** Run `switchboard doctor`. If it says the value
  "isn't a single printable key", you used more than one character (or a named
  key) — `sidebar_keys` takes exactly one printable char. If it says the key
  "clashes with" another action, two actions resolved to the same key; the loser
  is left unbound (any arrow/ctrl aliases it has still work). Pick a free key. If
  it says an action's default "is taken by" another action, one of your remaps
  claimed that default (say `rename: p` takes `p` from `phone_link`); give the
  left-out action a free key of its own under `sidebar_keys`.

## Related

- [Reference: keybindings](reference-keybindings.md) — the full key tables (and the `sidebar_keys` action names).
- [Reference: config](reference-config.md#tmux_keys) — the [`tmux_keys`](reference-config.md#tmux_keys) and [`sidebar_keys`](reference-config.md#sidebar_keys) schemas.
- [Reference: CLI](reference-cli.md) — `install`, `config`, `doctor`.
