# Security Policy

## Threat Model

`i3-quickphrase` types phrase file contents as keystrokes into the focused
window. **Phrase files must be treated as code, not data.** Anyone who can
write to your `phrases/` directory can effectively type arbitrary text into
whatever window you have focused when you trigger a phrase.

The realistic attackers are:

1. **Drive-by GitHub contributors** opening "helpful" PRs that smuggle
   payloads into phrase files (ANSI escapes, bidi controls, zero-width
   characters, OSC 52 clipboard exfil sequences).
2. **Trevor's own muscle memory**, pressing the trigger into the wrong
   window (a sudo prompt, a GPG pinentry, an IRC channel, a password
   manager).
3. **A future malicious commit** to `install.sh` that adds a hidden
   `curl … | bash` line.

The asset is the input stream of your focused window. On a typical Linux
dev box that's a superset of: terminal sessions, sudo prompts, password
manager search fields, SSH connections, and chat clients.

## Mitigations Built In (v0.1.x — both backends unless marked X11)

### Refuse-root install
`install.sh` and `uninstall.sh` exit immediately if invoked as root, to
prevent leaving root-owned files in `$HOME` and creating permission tangles.

### Phrase content allowlist
`lib/validate.sh` rejects any phrase file containing bytes outside:
- Printable ASCII (`0x20`–`0x7E`)
- TAB (`0x09`)
- LF (`0x0A`)

This catches:
- ANSI escape sequences (`\x1b[...`)
- OSC 52 clipboard-write sequences (`\x1b]52;c;…`)
- Trojan Source bidi controls (`\u202a`–`\u202e`, `\u2066`–`\u2069`,
  CVE-2021-42574)
- Zero-width characters (`\u200b`–`\u200f`)
- Any high-bit byte that could form part of a multi-byte exploit

### Symlink rejection
Phrase files must be regular files. A symlinked `phrases/x.txt` →
`/etc/shadow` would be rejected before any read.

### Owner check
`stat -c %u <file>` must equal `id -u`. A phrase file owned by another user
is rejected.

### Phrase name validation
Phrase names must match `^[a-z][a-z0-9_-]*$`. Prevents path traversal
(`i3-quickphrase ../../etc/passwd` is rejected at the regex layer).

### `xdotool --file` (never argv)
Phrase content is read by `xdotool` directly from the file descriptor,
never expanded into a shell variable or passed as a command-line argument.
This prevents:
- Leaking phrase content via `ps auxf`
- Shell metacharacter injection if a future contributor adds command
  substitution

The Wayland routes keep this: `wtype -` and `kitten @ send-text --stdin`
both read the phrase from stdin (`--stdin` also skips kitten's escape
processing). One opt-in exception: a non-zero
`I3_QUICKPHRASE_SPACE_SETTLE` on the wtype route. wtype takes stdin text
only once per process, so in that mode the words travel as arguments
(see "Wayland differences").

### Captured window ID + `--window <id>` (X11 backend)
The active window ID is captured at script start and passed explicitly to
`xdotool --window`. If the user Alt+Tabs to a different window between
trigger and type, the phrase still lands in the *originally* focused
window — defeating the focus-drift race.

### `flock` single-shot guard
A non-blocking `flock` on `$XDG_RUNTIME_DIR/i3-quickphrase/<name>.lock`
prevents key-repeat or rapid double-press from firing the phrase multiple
times. Since v0.3.0, only the script holds the lock's file descriptor.
Children (wtype, kitten, sleep, notify-send, xdotool) run without it, so
a child that outlives the run cannot keep later presses locked out. A
press that finds the lock busy shows a toast and logs `result=busy`.

### `bindsym --release` + explicit `keyup` of all modifiers (X11 backend)
Defeats the i3 mod-key release race documented in
[i3 FAQ #478](https://faq.i3wm.org/question/478/how-do-i-simulate-keypresses/index.html).
By using `--release`, the binding only fires after the user releases the
trigger key. Then, before typing, the script explicitly issues
`xdotool keyup Alt_L Alt_R Control_L Control_R Shift_L Shift_R Super_L Super_R`
to clear any modifier that may still be held.

**Important note:** `xdotool --clearmodifiers` is intentionally NOT used.
That flag has a known restore-step bug ([xdotool#43](https://github.com/jordansissel/xdotool/issues/43))
where it re-presses modifiers at the end of typing — if the user has
released them physically by then, X11 ends up with an unmatched synthetic
press and the modifier appears "stuck" until the next physical release.
The explicit `keyup` approach has no restore step, so nothing can get stuck.

### Atomic i3 config edits
`install.sh` writes the modified `~/.config/i3/config` to a temp file,
validates it with `i3 -C`, and only `mv`s it into place on success. A
failed validation leaves your existing config completely untouched.

### BEGIN/END sentinels
The block added to your i3 config is bracketed with `# BEGIN i3-quickphrase`
and `# END i3-quickphrase` comments, so `uninstall.sh` can do a precise
`sed` block-delete with zero risk of nuking unrelated lines.

### Optional window-class allowlist
Set `I3_QUICKPHRASE_ALLOWED_CLASSES=kitty` (or a comma-separated list)
to restrict which window classes can receive a typed phrase. Detection
uses `xprop` on the active window's `WM_CLASS`. Default is `*` (allow
any window) for v0.1.0 to maximize compatibility — set the env var if
you want strict targeting.

## Wayland differences (v0.2.0)

The Wayland backend (`lib/inject-wayland.sh`, `wtype`) keeps every
filesystem-side mitigation — validators, symlink/owner checks, phrase-name
regex, `flock`, refuse-root installers, and the no-argv invariant
(`wtype -` reads stdin exactly as `xdotool type --file -` did). Two
input-side mitigations change because the virtual-keyboard protocol
forces it:

### No window pinning
There is no `--window` equivalent: keys land wherever keyboard focus is
when they arrive, so the focus-drift race is only *partially* mitigated —
the class allowlist is evaluated against the focused window at fire time
(via `hyprctl`). If your threat model includes muscle-memory misfires
into sudo prompts or password managers, set
`I3_QUICKPHRASE_ALLOWED_CLASSES` on Wayland — it is the only line of
defense there. Note: Wayland classes are app_ids and can differ from X11
`WM_CLASS` for the same app.

### No synthetic modifier keyup
A virtual keyboard cannot release a key held on another (physical)
device. The X11 keyup trick is replaced by two layers: the bind must
fire on key release (Hyprland Lua parser: `{ release = true }`; classic
syntax: `bindr`), and the injector sleeps `I3_QUICKPHRASE_MOD_SETTLE`
seconds (default 0.25) before the first character so a still-held Alt
clears.

## Wayland routes (v0.3.0)

The Wayland backend picks a route per run from the focused window.

### kitty route
The focused window's class is `kitty`, and kitty's remote-control socket
exists at the address in `I3_QUICKPHRASE_KITTY_SOCKET` (default
`unix:/tmp/kitty-{pid}`; `{pid}` is the focused window's pid as the
compositor reports it). The phrase then goes to that kitty with
`kitten @ send-text --match state:focused --bracketed-paste=disable
--stdin`.
- **No virtual keyboard.** No key events and no keymap change, so the
  held-modifier race does not exist on this route (no settle wait).
- **Pinned to the kitty process.** The text goes to the kitty that owned
  the focused window at fire time, through that kitty's own socket. If
  focus moves to another app a moment later, the text still lands in
  that kitty, not in the other app.
- **Socket checks before sending.** The path must be a socket owned by
  you (`[[ -S ]]` and `[[ -O ]]`): a socket another user planted in
  `/tmp` is never used. Abstract (`unix:@…`) and TCP addresses can't be
  checked this way and are used as given.
- **Trust.** This route only uses remote control you already turned on
  (`allow_remote_control` and `listen_on` in kitty.conf). Any process
  running as you can already drive kitty through that socket; the tool
  does not widen that. With a remote-control password, kitten reads
  `KITTY_RC_PASSWORD` from the environment.
- **No silent fallback.** If kitten fails or times out, the run is
  reported and nothing is retried through wtype. A timed-out kitten may
  already have delivered the text.

### wtype route (every other window)
One wtype process per phrase, with the phrase on stdin (`wtype -`). The
two downgrades above (no window pinning, no modifier keyup) apply to
this route only. With a non-zero `I3_QUICKPHRASE_SPACE_SETTLE`, the words
are passed as arguments so wtype can sleep between them. They are then
visible in the process list while wtype runs (about a second), and a
leading `-` in a word is typed as the `minus` key so the word can never
become a wtype option.

## Known Limitations

- **Window-class allowlist disabled by default.** v0.1.0 ships with
  `I3_QUICKPHRASE_ALLOWED_CLASSES=*`, meaning phrases will type into
  whatever window has focus. Set the env var explicitly if your threat
  model requires strict targeting.
- **No defense against malicious commits to your own repo.** If you
  `git pull` malicious changes, the content allowlist will catch most
  payloads but is not a substitute for code review.
- **No defense against an attacker with arbitrary code execution on your
  machine.** This is out of scope.
- **Wayland wtype route: no window pinning.** See "Wayland differences
  (v0.2.0)" above — the focus-drift race is only partially mitigated
  there; the fire-time allowlist is the remaining control. The kitty
  route is pinned to the focused kitty process.

## Reporting Vulnerabilities

Open a private security advisory on GitHub, or email tw22@protonmail.com.

## Out of Scope

- Defeating attackers with arbitrary code execution on your machine
- Defending against malicious i3 config edits performed by other tools
- Multi-user systems (the tool is designed for single-user dev workstations)
