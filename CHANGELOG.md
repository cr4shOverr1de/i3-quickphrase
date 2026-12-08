# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.0] — 2026-12-08

### Changed
- **Wayland, kitty focused: the phrase goes in through kitty remote
  control, not a virtual keyboard.** When the focused window's class is
  `kitty` and its remote-control socket exists, the script runs
  `kitten @ --to unix:/tmp/kitty-<pid> send-text --match state:focused
  --bracketed-paste=disable --stdin` with the phrase on stdin. kitty
  writes the bytes to its focused window's pty: no virtual keyboard, no
  key events, no keymap change, and no `I3_QUICKPHRASE_MOD_SETTLE` wait.
  The pid is the focused window's, from `hyprctl activewindow -j`. The
  default address `unix:/tmp/kitty-{pid}` is what kitty makes of both
  `listen_on unix:/tmp/kitty` and `listen_on unix:/tmp/kitty-{kitty_pid}`.
  It needs `allow_remote_control` (`socket-only`, `socket` or `yes`) and
  `listen_on` in kitty.conf; without them, kitty windows get the wtype
  route, and the log says why.
  - **Raw text, not bracketed paste.** kitty sends the phrase as the same
    bytes typing it produces, so every program treats it as typed input,
    as it always has. With bracketed paste, a program's own paste rules
    would apply instead. Claude Code, for one, collapses a long or
    multi-line paste into a `[Pasted text #N]` placeholder.
  - **No fallback after a kitten failure.** A failed or timed-out
    `kitten` is reported (toast + log) and never retried through wtype.
    A kitten that timed out may already have delivered the text, so a
    retry could type it twice. Every route check (class, pid, socket
    exists, socket owned by you, kitten installed) happens before
    anything is sent.
- **Wayland, every other window: one wtype process per phrase.** Through
  0.2.1 the Wayland backend started one wtype per word and one per
  space. For the `clarify` phrase that meant 28 processes and 28 virtual
  keyboards, with over 60 keymap uploads. On Hyprland 0.57.1 that churn
  was followed twice in one morning by a run that stopped mid-phrase,
  and the compositor's keyboard state stayed broken: the notification
  daemon crashed on every toast, and terminal windows exited as they
  gained keyboard focus. The exact compositor defect is unknown; this
  release removes the churn that triggered it. Now one `wtype -` takes
  the whole phrase on stdin: one virtual keyboard, two keymap uploads.
  - **Spaces need no separate `-k space` on wtype.** wtype 0.4 types a
    text character and a `-k` key through the same path (press, 2 ms,
    release, 2 ms), so a space in the text is the same discrete key
    press. The separate space key was an X11 fix: `xdotool type` held
    each key longer than `xdotool key` did.
  - **`I3_QUICKPHRASE_SPACE_SETTLE` above 0 still works, inside the same
    process.** wtype accepts stdin text only once, so in this mode the
    words become text arguments with `-k space -s <ms>` between them.
    The words are then visible in wtype's argv while it runs, and a
    leading `-` in a word is typed as `-k minus`, so wtype never parses
    phrase text as an option.
  - `I3_QUICKPHRASE_CHAR_DELAY` still maps to `-d N`, placed before the
    text.
  - wtype runs under a time budget: 5 s, plus ~10 ms a key, plus every
    delay and settle. A wtype still running past it is stopped and
    reported, which frees the lock for the next press.

### Fixed
- **The single-shot lock leaked into children.** Every child (wtype,
  sleep, notify-send, xdotool) inherited the lock's file descriptor, so a
  child that outlived the script kept the lock held, and later presses
  exited without a word. Children now run without the fd, and only the
  script itself holds the lock.
- **A busy lock was silent.** A press that finds the lock held now shows
  a toast ("skipped: a previous run still holds …") and logs
  `result=busy`. It still types nothing and exits 0.
- **Toasts can no longer stall a run.** `notify-send` runs under
  `timeout 3`, after the lock is released.
- The window-class allowlist check is now plain bash. The old
  `echo | tr | grep -q` pipeline could report a match as a miss under
  `pipefail` if `tr` caught SIGPIPE.
- X11: an `xdotool` failure now ends the run loudly (toast + log)
  instead of exiting silently under `set -e`. The commands, their order
  and the timing are unchanged.
- `I3_QUICKPHRASE_MOD_SETTLE` is now validated. A bad value used to make
  `sleep` fail silently.
- An empty phrase file is now an error with a toast, not a silent no-op.

### Added
- **Run log**: one line per phrase run in
  `${XDG_STATE_HOME:-~/.local/state}/i3-quickphrase/log`. Each line has
  the time, pid, version, phrase name (never its text), route (`kitty`,
  `wtype` or `xdotool`) and, when a kitty window went to wtype, why. It
  also records the result (`ok`, `error` or `busy`), the elapsed ms, and
  the error message. The log rotates to `log.1` past 256 KiB.
- `I3_QUICKPHRASE_KITTY_SOCKET`: the kitty remote-control address, with
  `{pid}` replaced by the focused kitty's pid. `off` disables the kitty
  route.
- `doctor` now shows kitten, timeout and the kitty socket setting. It
  also shows the route the focused window would get right now, without
  sending anything.
- `tests/run.sh`: offline tests. Fake `hyprctl`, `kitten`, `wtype`,
  `xdotool`, `notify-send` and `sleep` sit on a sandboxed PATH under
  `env -i`, so no real desktop tool can be reached. The 24 cases cover:
  - the exact argv and stdin of both routes, plus the settle, delay and
    hyphen forms
  - route fallbacks, and kitten and wtype failures
  - the busy lock, lock release, and no inherited lock fd
  - the allowlist, the log (including invalid names), and the X11 sequence
  CI runs them.
- `tests/live-scratch-test.sh`: a live test for a person at a Hyprland
  desktop. It opens scratch kitty windows running `cat` into witness
  files and checks focus before every run. Each run is byte-compared and
  followed by a canary toast and a check that the notification daemon's
  pid is unchanged. The script stops at the first failure. It refuses to
  run without a terminal.

### Notes
- An LF inside a phrase arrives as a raw LF byte on the kitty route (a
  shell runs the line). On the wtype and X11 routes it is typed as
  Return. Phrases stay single-line by convention, and a trailing newline
  in a phrase file is never sent.
- `I3_QUICKPHRASE_SPACE_SETTLE`, `I3_QUICKPHRASE_CHAR_DELAY` and
  `I3_QUICKPHRASE_MOD_SETTLE` do not apply on the kitty route: kitty
  receives the whole phrase in one write.

## [0.2.1] — 2026-10-02

### Fixed
- **Wayland: `wtype -d 0` silently killed every phrase.** The Wayland
  speed retune set a 0 ms per-key delay, and wtype 0.4 rejects
  `-d 0` ("Invalid sleep time", exit 1). Under `set -euo pipefail`
  the script exited on the first word, so it typed nothing and showed
  no error. `emit_text` now omits `-d` when the delay is zero (wtype's
  default is no inter-key sleep) and passes `-d N` otherwise.
- **Injection failures are loud.** The Wayland `emit_text` and
  `emit_space` now call `die` when wtype fails, so the error reaches
  stderr and a desktop notification. Before, `set -e` exited without
  either, and a compositor bind has no terminal to show stderr on.

### Changed
- **Wayland defaults retuned and measured: space settle `0` (was
  0.1 s), no per-key delay (was 12 ms).** Both phrases were typed into
  a raw-mode terminal witness and byte-compared: 6/6 runs intact at
  ~0.73–0.79 s per phrase, of which 0.25 s is
  `I3_QUICKPHRASE_MOD_SETTLE`. The v0.2.0 timing (0.1 s / 12 ms) takes
  ~2.8–3.0 s. Both phrases were then confirmed by physical keypress
  into Claude Code's prompt.
- Settle and delay defaults are backend-scoped: `bin` resolves env
  `I3_QUICKPHRASE_SPACE_SETTLE`, then the injector's
  `QP_DEFAULT_SPACE_SETTLE`, then 0.1. X11 pins its proven 0.1 s and
  12 ms; only Wayland was retuned.
- New env var `I3_QUICKPHRASE_CHAR_DELAY` (Wayland, integer ms,
  default 0 = none), validated as numeric. `doctor` reports it
  alongside both settle values.
- `phrases/clarify.txt`: back to "youre" (77 → 76 bytes). That is
  the maintainer's exact phrase; v0.2.0's apostrophe "restoration" was
  a misread.

### Notes
- If Claude Code's voice-mode detector drops spaces on your setup,
  slow down in steps: `I3_QUICKPHRASE_SPACE_SETTLE=0.05` with
  `I3_QUICKPHRASE_CHAR_DELAY=6`, then `0.1` with `12` (the v0.2.0
  timing).

## [0.2.0] — 2026-07-06

### Added
- **Wayland backend** (`lib/inject-wayland.sh`) using `wtype` via the
  `zwp_virtual_keyboard_v1` protocol (Hyprland, sway, river). DESIGN.md
  slotted this as v0.3.0; it shipped early because the maintainer's
  daily driver moved from Debian/i3/X11 to Arch/Hyprland/Wayland.
  `wtype` won over `ydotool`/`dotool` (both need a daemon plus
  `/dev/uinput` privileges): daemon-free, protocol-native.
- `lib/inject.sh`: the X11 injection block extracted verbatim from
  `bin/i3-quickphrase` — the factoring that `lib/` pre-paid in v0.1.0.
  Injector contract shared by both backends: `inject_preflight` /
  `inject_prepare` / `emit_text` / `emit_space` / `inject_doctor`.
- Runtime backend selection: `WAYLAND_DISPLAY` → wtype, else `DISPLAY`
  → xdotool. A Wayland session never falls back to xdotool — that
  would reach XWayland clients only and silently miss native windows.
- New env var `I3_QUICKPHRASE_MOD_SETTLE` (default `0.25` s): Wayland
  cannot keyup a physically held modifier (no cross-device analogue of
  `xdotool keyup`), so release-triggered binds plus a settle sleep
  replace the X11 keyup trick.
- `dist/hyprland-binds.lua` (Lua config parser) and
  `dist/hyprland.conf` (classic syntax) binding snippets.
- `install.sh` is session-aware: on Wayland it requires `wtype`,
  symlinks the binary, and prints manual bind wiring — deliberately no
  compositor-config auto-edit (Hyprland configs are too personal to
  machine-edit, and there is no `i3 -C`-grade validator to hide
  behind).
- `doctor` is backend-aware: shared deps, then the selected backend's
  own section.

### Changed
- `phrases/clarify.txt`: restored the apostrophe — "youre" → "you're"
  (76 → 77 bytes). It was dropped accidentally in a61e65e (the
  98%-understand → 95%-complete rewording).

### Degraded on Wayland (protocol limitation, documented)
- **No window pinning.** The virtual-keyboard protocol has no
  `--window` equivalent; keys land wherever keyboard focus is when
  they arrive. Focus-drift protection degrades to a fire-time
  class-allowlist check via `hyprctl`. See SECURITY.md "Wayland
  differences (v0.2.0)".

### Preserved (no regression)
- X11 behavior identical: same commands, same timing, same order
  (preflight → flock → keyup → emit), now sourced from
  `lib/inject.sh`.
- The hybrid space-dance emission loop is backend-agnostic and its
  timing is unchanged — Claude Code's held-space detector lives in the
  TUI, not in X11. `SPACE_SETTLE` default 0.1 s applies to both
  backends.
- No-argv/stdin invariant: `wtype -d 12 -` mirrors
  `xdotool type --file -` (phrase bytes never hit argv or `ps`).
- All of: `lib/validate.sh` allowlists, `flock` single-shot,
  refuse-root installers, phrase-name regex, chmod 700/600 tightening.

### Context
Debian/i3 box → MS-A2 Arch/Hyprland migration, 2026-07-06. Same two
phrases, same two keys (Alt+M, Alt+period), new display server.

## [0.1.6] — 2026-04-20

### Changed
- **`SPACE_SETTLE` default lowered from `0.15` (150 ms) to `0.1`
  (100 ms).** v0.1.5's 150 ms reliably cleared Claude Code's
  voice-mode detector but added ~1.4 s of wall time to the
  `comprehensive` phrase vs v0.1.3. Live testing confirmed 100 ms is
  sufficient — worst-case inter-space gap is still ~125 ms, ~4×
  X11's default 30 ms repeat rate. Trims ~650 ms off total runtime
  (now ~1.6 s total, vs ~2.0 s at v0.1.5).
- If your setup needs more margin, bump via the env var (e.g.
  `I3_QUICKPHRASE_SPACE_SETTLE=0.15`). 150 ms remains the proven-
  reliable value; 100 ms is the proven-minimum.

### Preserved (no regression)
- All v0.1.5 / v0.1.4 / v0.1.3 / v0.1.1 / v0.1.0 invariants unchanged.

### Found by
Trevor in live A/B testing of v0.1.5 → dial-down to 0.1, 2026-04-20.

## [0.1.5] — 2026-04-20

### Changed
- **`SPACE_SETTLE` default raised from `0.05` (50 ms) to `0.15`
  (150 ms).** Live testing of v0.1.4 showed that 50 ms still tripped
  Claude Code's voice-mode detector on some setups — the worst-case
  inter-space gap (~75 ms, after a single-character word like "I")
  appears to be inside the detector's sensitivity window, which
  looks closer to 100 ms than to X11's 30 ms key-repeat rate.
  150 ms lifts the worst case to ~175 ms — comfortably outside.
  Total phrase runtime rises to ~2.0 s (was ~1.6 s at v0.1.4,
  ~1.0 s at v0.1.3).

### Tuning guide (if 150 ms still isn't enough)
- Bump via the env var without editing code:
    `I3_QUICKPHRASE_SPACE_SETTLE=0.2 ~/.local/bin/i3-quickphrase comprehensive`
- To persist in the i3 binding, edit
  `~/projects/i3-quickphrase/dist/i3-quickphrase.conf` and change:
    `bindsym --release $mod+m exec --no-startup-id ~/.local/bin/i3-quickphrase comprehensive`
  to:
    `bindsym --release $mod+m exec --no-startup-id env I3_QUICKPHRASE_SPACE_SETTLE=0.2 ~/.local/bin/i3-quickphrase comprehensive`
  Then run `i3-msg reload`.
- Step up in 50 ms increments: `0.2`, `0.25`, `0.3`. Each 50 ms
  adds ~0.65 s to the 13-space `comprehensive` phrase runtime.

### Preserved (no regression)
- All v0.1.4 / v0.1.3 / v0.1.1 / v0.1.0 invariants unchanged.

### Found by
Trevor in live Alt+M / Alt+. re-testing of v0.1.4, 2026-04-20.

## [0.1.4] — 2026-04-20

### Fixed
- **Residual voice-mode triggering after v0.1.3.** v0.1.3's hybrid
  emission (`xdotool type` for words, `xdotool key --delay 0 space`
  for spaces) reduced the dropped-space rate from "more often than
  not" to ~30 %. The remaining failures were reproducibly localized
  to phrase positions where a single-character word ("I" in
  `comprehensive`, "I" and "me" in `clarify`) sits between two spaces:
  the gap between consecutive space events there collapses to
  `type("I")` + xdotool process startup ≈ 25 ms, which is inside
  X11's default 30 ms key-repeat rate and reads to Claude Code's
  voice-mode detector as a held-space event. The dwell itself was no
  longer the problem — `xdotool key --delay 0 space` emits a
  press+release pair separated only by one `XFlush` (sub-millisecond),
  which is the tightest dwell possible without switching tools.

### Changed
- `bin/i3-quickphrase`: added a `$SPACE_SETTLE`-seconds sleep after
  each `xdotool key space` emission so that consecutive space events
  are always separated by more than X11's repeat rate, regardless of
  the word between them. Default `SPACE_SETTLE=0.05` (50 ms) lifts the
  worst-case inter-space gap to ~75 ms, safely outside the detection
  window. Total extra runtime for the 13-space `comprehensive` phrase
  is ~650 ms.
- New env var `I3_QUICKPHRASE_SPACE_SETTLE` overrides the default at
  runtime. Set to `0.1` if 50 ms still triggers voice mode on your
  setup, or `0` to disable the settle entirely (useful for target
  apps that don't have Claude Code's voice-mode debouncing).
- `VERSION` bumped to `0.1.4`.

### Preserved (no regression)
- All v0.1.3 fixes: hybrid emission, `xdotool key --delay 0` for
  spaces, per-run `--file -` (stdin), pure-bash character loop.
- All v0.1.1 / v0.1.0 invariants: explicit modifier keyup, 30 ms
  propagation sleep, `flock -n` single-shot, `--window` on every
  xdotool call, validation allowlist.
- Phrase file byte-for-byte integrity (87 bytes `comprehensive`, 78
  bytes `clarify`, trailing space preserved in both).

### Found by
Trevor in live Alt+M / Alt+. re-testing of v0.1.3, 2026-04-20.
Observed "~7/10 success" pattern with the voice UI (rainbow cursor)
flashing on the failing trials. Root cause re-diagnosed as
inter-space event rate rather than per-event dwell.

## [0.1.3] — 2026-04-20

### Fixed
- **Dropped spaces when typing into Claude Code's CLI prompt.** v0.1.2's
  `xdotool type --file --delay 12` held each synthetic `KeyPress` open
  for several milliseconds before the matching `KeyRelease` — xdotool
  v3.20160805.1's `CHARDELAY` floor in `xdo_enter_text_window`
  ([xdo.c:958](https://github.com/jordansissel/xdotool/blob/v3.20160805.1/xdo.c#L958))
  plus X11 `XSync` + `XkbLockGroup` + `XFlush` roundtrip per event.
  Claude Code's push-to-talk voice mode (added ~v2.1.69) interprets
  held-space as a "start recording" intent and retroactively removes
  the 1-2 most recent spaces from its prompt buffer. On phrases like
  `comprehensive` (87 bytes, 13 interior + trailing spaces) this shows
  up as random words running together — `"usecomprehensive effort,"` or
  `"your time is unlimitedI prefer"` — and a brief voice-mode UI flash.
  Other apps (kitty itself, browsers, editors) don't implement this
  retroactive-delete so they were unaffected.

  Matches upstream reports
  [anthropics/claude-code#37932](https://github.com/anthropics/claude-code/issues/37932)
  (Linux synthetic-keystroke space loss) and
  [#38620](https://github.com/anthropics/claude-code/issues/38620)
  (synthesized-paste regression).

### Changed
- `bin/i3-quickphrase`: replaced the single whole-phrase `xdotool type`
  call with a hybrid emission loop:
  - Non-space runs type through `xdotool type --delay 12 --file -`
    (stdin-fed so the byte-literal / no-argv-leak guarantee holds
    per-run, not just once).
  - Each ASCII `0x20` goes through `xdotool key --delay 0 --window
    "$active_id" space`, which emits `KeyPress`+`KeyRelease`
    back-to-back via a single XTEST call pair — sub-millisecond hold,
    below Claude Code's voice-mode detection window.
  - A pure-bash character loop drives the split so leading, trailing,
    and back-to-back spaces are preserved exactly (`awk RS=" "` drops
    the trailing empty record on many awks — would have silently eaten
    the load-bearing trailing space on both default phrases).
- `VERSION` bumped from `0.1.0` to `0.1.3` (was never updated when
  `0.1.1` and `0.1.2` landed — caught during this fix).

### Preserved (no regression)
- Explicit `xdotool keyup Alt_L Alt_R Control_L Control_R Shift_L
  Shift_R Super_L Super_R` before typing (v0.1.1 stuck-modifier fix).
- `sleep 0.03` propagation delay after keyup.
- `--window "$active_id"` on every `xdotool` call (focus-drift
  safety) — now applies to both `type` and `key` calls, strengthening
  the invariant.
- `flock -n` single-shot guard against key-repeat reentry.
- `lib/validate.sh` phrase-content allowlist (printable ASCII + TAB +
  LF) and phrase-name regex.
- Trailing-space preservation in `phrases/*.txt` (verified via
  byte-count test against both `comprehensive.txt` and `clarify.txt`).

### Found by
Trevor in live Alt+M / Alt+. testing into Claude Code running in
kitty on X11 Kali, 2026-04-20. Root cause localized to xdotool's
press-release dwell via source-level archaeology of xdotool v2016
(`xdo.c:958-1006`, `_xdo_send_key:1512`) and Claude Code's
[voice-dictation docs](https://code.claude.com/docs/en/voice-dictation)
("Claude Code detects a held key by watching for rapid key-repeat
events from your terminal, so there is a brief warmup before recording
begins"). `xdotool key` bypasses the chardelay path entirely.

## [0.1.2] — 2026-04-08

### Added
- New default phrase: `clarify` bound to `Alt+period`. Content:
  "Ask me clarifying questions until you're 98% sure you understand what
  I want. " (78 bytes exact, trailing space preserved, no trailing LF).
- Chosen after verifying Trevor's preferred Alt+N was taken by Arszilla's
  `border normal` binding at `keybinds.conf:47`. Alt+period was selected
  as the closest physically-adjacent free key to Alt+M on QWERTY.

### Framework validation
- **First real test of the "convention over CLI" extensibility claim.**
  Adding phrase #2 took exactly three commands:
  1. `printf '%s' "..." > phrases/clarify.txt`
  2. Append one `bindsym` line to `dist/i3-quickphrase.conf`
  3. `i3-msg reload`
  The Architect seat's argument against the Designer's full stateful CLI
  was vindicated — no `qp add` wizard needed at the 2-phrase scale.

## [0.1.1] — 2026-04-07

### Fixed
- **Stuck Alt modifier after typing.** v0.1.0 used
  `xdotool type --clearmodifiers`, which has a known restore-step bug
  ([xdotool#43](https://github.com/jordansissel/xdotool/issues/43)):
  it re-presses modifiers at the end of typing, leaving them "stuck" if
  the user has already released them physically. v0.1.1 replaces the
  `--clearmodifiers` flag with an explicit
  `xdotool keyup Alt_L Alt_R Control_L Control_R Shift_L Shift_R Super_L Super_R`
  before typing, plus a 30 ms propagation sleep. The keyup approach has
  no restore step so nothing can get stuck. Found by Trevor in live
  testing of v0.1.0.

### Changed
- `bin/i3-quickphrase` injection block: dropped `--clearmodifiers`,
  added explicit `keyup` of all common modifier keys with a `2>/dev/null
  || true` so the keyup never fails the script.
- `SECURITY.md` and `DESIGN.md` updated to document the new approach.

## [0.1.0] — 2026-04-07

### Added
- Initial release.
- `bin/i3-quickphrase` typing tool. Subcommands: `<phrase-name>` (type),
  `doctor` (diagnostics), `--version`, `--help`.
- `lib/validate.sh` sourced phrase file/name validators (printable ASCII
  allowlist, symlink rejection, owner check).
- `phrases/comprehensive.txt` example phrase (87 bytes exact, no trailing
  LF, mapped to `Alt+M`).
- `dist/i3-quickphrase.conf` i3 binding snippet with extension instructions.
- `install.sh`: idempotent, refuses root, validates i3 config with `i3 -C`
  before atomic swap, BEGIN/END sentinels, symlink-based file management,
  `chmod 700/600` on phrases directory and files.
- `uninstall.sh`: symmetric to install, surgical `sed` block-delete using
  the BEGIN/END sentinels, repo directory left intact.
- `xdotool type --clearmodifiers --delay 12 --window <captured-id> --file`
  injection mechanism (per Researcher and Pentester recommendations).
- `flock` single-shot guard against key-repeat and double-press reentry.
- Optional `I3_QUICKPHRASE_ALLOWED_CLASSES` env var allowlist (default
  `*` = allow any window).
- `.editorconfig`: `trim_trailing_whitespace = false` and
  `insert_final_newline = false` for `phrases/*.txt` to protect the
  trailing-space convention.
- `.gitattributes`: `phrases/*.txt -text` to prevent git LF normalization.
- `.github/workflows/ci.yml`: shellcheck on all shell scripts plus
  phrase-content allowlist and bidi-control detection.
- `README.md`, `SECURITY.md`, `DESIGN.md`, `LICENSE` (MIT).

### Security
- Strict ASCII allowlist on phrase content rejects ANSI escapes, OSC 52
  clipboard exfil, Trojan Source bidi controls, and zero-width characters.
- Phrase names validated against `^[a-z][a-z0-9_-]*$` to prevent path
  traversal.
- `xdotool --file` mode (never argv) prevents content leaking via
  `ps auxf` and prevents shell metacharacter injection.
- Captured-window-ID + `--window` defeats focus-drift races.
- Refuse-root install/uninstall.

[0.1.0]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.1.0
[0.1.1]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.1.1
[0.1.2]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.1.2
[0.1.3]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.1.3
[0.1.4]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.1.4
[0.1.5]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.1.5
[0.1.6]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.1.6
[0.2.0]: https://github.com/cr4shOverr1de/i3-quickphrase/releases/tag/v0.2.0
