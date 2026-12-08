#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# i3-quickphrase X11 injection backend — sourced by bin/i3-quickphrase.
#
# Extracted verbatim from the v0.1.6 inline injection block (DESIGN.md
# pre-paid this factoring — it is why lib/ exists). xdotool, window-pinned,
# explicit modifier keyup. See SECURITY.md for the race-by-race rationale.
# v0.3.0: the emission loop moved here from bin (same commands, same
# timing); children run without the lock fd; an xdotool failure is loud.
#
# Injector contract (implemented by every lib/inject-*.sh):
#   inject_preflight              — backend deps + focus capture + class
#                                   allowlist (+ the route on Wayland)
#   inject_phrase <text> <settle> — type the whole phrase; set QP_PATH /
#                                   QP_DETAIL for the run log; die on failure
#   inject_doctor                 — backend-specific section of `doctor`

INJECT_BACKEND="x11"

# Captured by inject_preflight; every xdotool call targets this id.
QP_ACTIVE_ID=""

# X11-scoped settle default — the hard-won v0.1.6 value (see the tuning
# history in bin). The Wayland backend carries its own measured default;
# this pin means Wayland retuning never re-litigates X11 timing.
# shellcheck disable=SC2034  # read by bin/i3-quickphrase
QP_DEFAULT_SPACE_SETTLE="0.1"

inject_preflight() {
  if ! command -v xdotool >/dev/null 2>&1; then
    die "xdotool is not installed"
  fi
  if [[ -z "${DISPLAY:-}" ]]; then
    die "DISPLAY is unset (no X server)"
  fi

  # Capture active window NOW (defeats focus drift between check and type)
  QP_ACTIVE_ID="$(xdotool getactivewindow 2>/dev/null || true)"
  [[ -n "$QP_ACTIVE_ID" ]] || die "no active window detected"

  # Optional window-class allowlist
  local allowed="${I3_QUICKPHRASE_ALLOWED_CLASSES:-*}"
  if [[ "$allowed" != "*" ]]; then
    if ! command -v xprop >/dev/null 2>&1; then
      die "I3_QUICKPHRASE_ALLOWED_CLASSES is set but xprop is not installed"
    fi
    # WM_CLASS is reported as: WM_CLASS(STRING) = "instance", "class"
    # We grab the second quoted string (the class).
    local active_class
    active_class="$(xprop -id "$QP_ACTIVE_ID" WM_CLASS 2>/dev/null \
                    | sed -n 's/.*"\([^"]*\)"$/\1/p')"
    if [[ -z "$active_class" ]]; then
      die "could not determine active window class"
    fi
    if ! qp_class_allowed "$active_class" "$allowed"; then
      die "focused window class '$active_class' not in allowlist '$allowed'"
    fi
  fi

  # shellcheck disable=SC2034  # QP_PATH/QP_DETAIL are logged by bin
  QP_PATH="xdotool"
  # shellcheck disable=SC2034
  QP_DETAIL="window=$QP_ACTIVE_ID"
}

# Defeat the held-modifier race: explicitly release any modifier keys
# before typing. This is more reliable than xdotool's --clearmodifiers,
# which has a known "restore" bug (xdotool#43) where it re-presses
# modifiers at the end of typing — leaving them stuck if the user has
# already released them physically.
_qp_x11_prepare() {
  qp_run xdotool keyup Alt_L Alt_R Control_L Control_R Shift_L Shift_R Super_L Super_R 2>/dev/null || true

  # Tiny propagation delay so the synthetic keyup events land before
  # xdotool starts pumping characters into X11's event queue.
  qp_run sleep 0.03
}

# Non-space runs: `xdotool type` at 12 ms/char, stdin-fed (`--file -`) so
# the byte-literal / no-argv-leak invariant holds per-run.
emit_text() {
  qp_run xdotool type --delay 12 --window "$QP_ACTIVE_ID" --file - < <(printf '%s' "$1") \
    || die "xdotool failed typing a word (exit $?)"
}

# Spaces: `xdotool key --delay 0` emits KeyPress+KeyRelease back-to-back
# via a single XTEST call pair — sub-millisecond dwell, below Claude
# Code's voice-mode detection window.
emit_space() {
  qp_run xdotool key --delay 0 --window "$QP_ACTIVE_ID" space \
    || die "xdotool failed typing a space (exit $?)"
}

# v0.1.3 split emission into two paths: non-space runs through
# `xdotool type` (12 ms/char) and each space through
# `xdotool key --delay 0 space`. This was to defeat Claude Code's
# push-to-talk voice mode, which retroactively removes the 1-2 most
# recent spaces from its prompt buffer when it detects a "held space."
# `xdotool type` holds each synthetic KeyPress open for several
# milliseconds (xdotool v3.20160805.1's chardelay floor plus X11
# XSync + XkbLockGroup + XFlush roundtrip); `xdotool key` emits
# KeyPress and KeyRelease back-to-back through a single XTEST call
# pair with no intra-pair sleep, so the press-release dwell drops to
# sub-millisecond.
#
# v0.1.4 added a post-space settle sleep of $settle seconds to the
# emission loop. The failure mode is not the press-release dwell
# (already tightest possible with xdotool) — it is the gap between
# adjacent SPACE EVENTS. For a single-character word typed at
# --delay 12 plus xdotool process-startup overhead, consecutive
# spaces arrive about 25 ms apart, which is inside X11's default
# 30 ms key-repeat window and looks like a held key to Claude Code's
# repeat-based detector.
#
# v0.1.5 raised the default settle from 0.05 s to 0.15 s after 50 ms
# proved too tight (inter-space gap of ~75 ms was still inside the
# detector's window). v0.1.6 trims the default to 0.1 s (100 ms) —
# verified sufficient in practice and ~650 ms faster per phrase than
# 0.15. Worst-case inter-space gap at 100 ms: ~125 ms. Tune further
# via the I3_QUICKPHRASE_SPACE_SETTLE env var.
#
# Per-run `--file -` (stdin) keeps the byte-literal, no-argv-leak
# invariant from v0.1.0 for every word. The character loop preserves
# leading spaces, trailing spaces, and back-to-back spaces exactly
# (`awk RS=" "` drops the trailing empty field on some awks, so a
# pure-bash loop is used instead).
#
# Refs:
#   https://github.com/anthropics/claude-code/issues/37932
#   https://github.com/jordansissel/xdotool/blob/v3.20160805.1/xdo.c#L958
#   https://code.claude.com/docs/en/voice-dictation
inject_phrase() {
  local phrase="$1" settle="$2"
  local len="${#phrase}" buffer="" ch i

  _qp_x11_prepare

  for (( i=0; i<len; i++ )); do
    ch="${phrase:$i:1}"
    if [[ "$ch" == " " ]]; then
      if [[ -n "$buffer" ]]; then
        emit_text "$buffer"
        buffer=""
      fi
      emit_space
      qp_run sleep "$settle"
    else
      buffer+="$ch"
    fi
  done
  if [[ -n "$buffer" ]]; then
    emit_text "$buffer"
  fi
}

inject_doctor() {
  local cmd
  echo "Backend:     $INJECT_BACKEND (xdotool)"
  for cmd in xdotool xprop i3-msg; do
    if command -v "$cmd" >/dev/null 2>&1; then
      echo "  [ok]      $cmd: $(command -v "$cmd")"
    else
      echo "  [MISSING] $cmd"
    fi
  done
  if [[ -n "${DISPLAY:-}" ]]; then
    echo "DISPLAY:     $DISPLAY"
  else
    echo "DISPLAY:     (unset — xdotool will not work)"
  fi
  if command -v xdotool >/dev/null 2>&1; then
    local id
    id="$(xdotool getactivewindow 2>/dev/null || true)"
    if [[ -n "$id" ]]; then
      echo "Active id:   $id"
      if command -v xprop >/dev/null 2>&1; then
        local wmclass
        wmclass="$(xprop -id "$id" WM_CLASS 2>/dev/null || true)"
        echo "Active class: ${wmclass:-unknown}"
      fi
    fi
  fi
}
