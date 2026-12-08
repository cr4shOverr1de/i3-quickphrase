# i3-quickphrase

> Bind a keyboard shortcut — i3/X11 or Hyprland/Wayland — to type a fixed phrase into the focused window.

Press a key, your phrase types itself. Stop typing the same prompt fifty times a day.

## Install

```sh
git clone git@github.com:cr4shOverr1de/i3-quickphrase ~/projects/i3-quickphrase
cd ~/projects/i3-quickphrase && ./install.sh
```

The installer is idempotent, refuses to run as root, validates your i3 config with `i3 -C` before swapping it, and adds a clearly-marked `BEGIN i3-quickphrase` / `END i3-quickphrase` block to `~/.config/i3/config` so uninstall is surgical. On a Wayland session it symlinks the binary and prints copy-paste bind wiring instead — it deliberately never edits your compositor config (there is no `i3 -C`-grade validator to hide behind).

## Use

The default install ships one phrase, bound to **Alt+M**:

> Use comprehensive effort, your time is unlimited, I prefer maximum quality over speed.

Focus a window, press Alt+M, watch it type.

## Add a phrase

Three steps. No CLI to learn — convention over command.

```sh
# 1. Create the phrase file
#    Use printf (not echo) so you can include a trailing space without a newline.
printf 'Please review this carefully. ' > phrases/review.txt

# 2. Add a binding
#    i3: append to dist/i3-quickphrase.conf
echo 'bindsym --release $mod+r exec --no-startup-id ~/.local/bin/i3-quickphrase review' \
     >> dist/i3-quickphrase.conf
#    Hyprland: copy a line from dist/hyprland-binds.lua (Lua parser)
#    or dist/hyprland.conf (classic syntax), change the key + name

# 3. Reload your compositor
i3-msg reload      # i3
hyprctl reload     # Hyprland
```

That's it. Press Alt+R, your new phrase types itself.

## How it types (Wayland)

On a Wayland session the focused window picks the route, run by run:

- **kitty**: the phrase goes in through kitty's remote control, `kitten @ send-text`, to the kitty that has focus. No virtual keyboard and no key events: kitty writes the bytes straight to the window. This needs remote control on a socket in `kitty.conf`:

  ```conf
  allow_remote_control socket-only
  listen_on unix:/tmp/kitty
  ```

  kitty appends its pid (`/tmp/kitty-<pid>`), and that is the address the script looks for. Running another `listen_on`? Set `I3_QUICKPHRASE_KITTY_SOCKET` to it, with `{pid}` where the pid goes, or to `off` to send kitty through wtype. With a remote-control password, export `KITTY_RC_PASSWORD` in the environment your compositor runs binds with.
- **every other window**: one `wtype` process types the whole phrase.

Each run writes one line to `~/.local/state/i3-quickphrase/log`: the route, why a kitty window went to wtype if it did, the result, and how long it took. The line holds the phrase's name, never its text.

## Diagnostics

```sh
i3-quickphrase doctor
```

Reports: shared + backend dependencies, phrase files (with size and validation status), the auto-selected backend (`WAYLAND_DISPLAY` → kitty route or wtype, `DISPLAY` → xdotool), the active window's class, the route it would get right now, and the current allowlist.

## Troubleshooting

- **Nothing typed, no toast**: check the run log (`~/.local/state/i3-quickphrase/log`). No new line means the bind never fired.
- **"skipped: a previous run still holds …"**: a run is still going (or a double press). Press again in a moment.
- **A kitty window got wtype instead of the kitty route**: the log line's `reason=` says why (`kitty-socket-missing:…`, `kitten-missing`, `kitty-route-off`).
- **wtype errors on `-d 0`**: wtype 0.4 rejects a zero delay. Leave `I3_QUICKPHRASE_CHAR_DELAY` at 0 and the flag is left off.

## Tests

```sh
tests/run.sh -v
```

Offline: fake `hyprctl`, `kitten`, `wtype`, `xdotool`, `notify-send` and `sleep` stand in for the real ones, so nothing is typed anywhere. `tests/live-scratch-test.sh` is the live counterpart, for a person at a Hyprland desktop. It types into scratch windows it opens itself (see its header).

## Window-class allowlist (optional)

By default the tool types into any focused window. To restrict (e.g., only type into kitty), set:

```sh
export I3_QUICKPHRASE_ALLOWED_CLASSES=kitty
```

Or comma-separated: `kitty,Firefox,Chromium`. The check uses `xprop` on the active window's `WM_CLASS`. If `xprop` is not installed and the env var is set, the script aborts.

On Wayland the check runs at fire time via `hyprctl` against the focused window's app_id — which can differ from X11's `WM_CLASS` for the same app (kitty stays `kitty`; ghostty is `com.mitchellh.ghostty`). If the class can't be determined while the env var is set, the script aborts.

## Requirements

**X11 + i3:**
- Required: `xdotool`, `i3`, `i3-msg`
- Recommended: `xprop` (class allowlist), `notify-send` (visible errors), `flock` (reentry guard)
- Debian/Ubuntu/Kali: `sudo apt install xdotool x11-utils libnotify-bin util-linux i3`

**Wayland + Hyprland (since v0.2.0):**
- Required: `wtype` (daemon-free virtual-keyboard injector; wlroots-lineage compositors)
- Recommended: `hyprctl` (class allowlist and the kitty route — ships with Hyprland), `kitten` (ships with kitty; the kitty route), `notify-send`, `flock`, `timeout`
- Arch: `sudo pacman -S wtype` · Debian/Ubuntu: `sudo apt install wtype`
- Caveats vs X11, wtype route only: no window pinning (keys follow focus; the allowlist is checked at fire time) and no modifier keyup (binds must fire on release; the script settles `I3_QUICKPHRASE_MOD_SETTLE`, default 0.25 s). The kitty route has neither caveat. Details in `SECURITY.md`.

## Uninstall

```sh
~/projects/i3-quickphrase/uninstall.sh
```

Removes the binary symlink, the i3 dropin, and the `BEGIN i3-quickphrase` / `END i3-quickphrase` block in `~/.config/i3/config`. The repo directory is left untouched — delete it manually if you want it gone.

## Why

Some prompts you type fifty times a day. "Please continue.", "Run the tests.", "Use maximum effort." Stop typing them. Bind them to a key. Get back to thinking.

## Security

Phrase files are typed as keystrokes into your focused window — **treat them as code**. The script enforces:

- Phrase files must be regular files (no symlinks)
- Phrase files must be owned by you
- Phrase content must be printable ASCII + TAB + LF only (rejects ANSI escape injection, OSC 52 clipboard exfil, Trojan Source bidi controls, zero-width characters)
- Install/uninstall scripts refuse to run as root
- Single-shot `flock` prevents key-repeat double-fire; only the script holds it (children never inherit it), and a busy lock shows a toast
- X11: window ID captured at script start and passed to `xdotool --window <id>`, defeating focus-drift races. Wayland: the kitty route sends to the kitty that had focus at fire time, through its own socket (checked to be a socket you own); the wtype route has no equivalent, so the class allowlist is checked at fire time instead (see `SECURITY.md`)
- Release-triggered binds + explicit modifier keyup (X11) / a pre-type settle (Wayland) defeat the mod-key release race so nothing types while Alt is still held (`--clearmodifiers` is deliberately not used — xdotool#43)
- Optional `I3_QUICKPHRASE_ALLOWED_CLASSES` env var restricts which window classes can receive a phrase

See [`SECURITY.md`](SECURITY.md) for the full threat model.

## Roadmap

See [`DESIGN.md`](DESIGN.md). v0.2.0 shipped the Wayland backend (originally slotted v0.3.0 — machine migrations don't wait for roadmaps). v0.3.0 added the kitty route and one-process wtype. The full stateful CLI (`qp add | list | edit | remove | test`) moves to v0.4.0.

## License

MIT — see [`LICENSE`](LICENSE).
