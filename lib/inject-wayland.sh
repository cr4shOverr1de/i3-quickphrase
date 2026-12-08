#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# i3-quickphrase Wayland injection backend — sourced by bin/i3-quickphrase.
#
# Two routes since v0.3.0, picked per run from the focused window:
#
# 1. KITTY ROUTE. The focused window is kitty and its remote-control
#    socket exists: `kitten @ send-text` hands the phrase to that kitty,
#    which writes the bytes to its focused window's pty. No virtual
#    keyboard, no key events, no keymap change, and no modifier race, so
#    no MOD_SETTLE wait. The text lands in the kitty that was focused when
#    the bind fired, even if focus moves a moment later.
#
# 2. WTYPE ROUTE (every other window). ONE wtype process types the whole
#    phrase. Through v0.2.1 this backend started one wtype per word and one
#    per space: about 28 virtual keyboards and over 60 keymap uploads for
#    one phrase. On Hyprland 0.57.1 that churn was followed, twice in one
#    morning, by a run that stopped mid-phrase and a compositor keyboard
#    state that stayed broken (the notification daemon crashed on every
#    toast; terminal windows exited as they gained focus). One process
#    means one virtual keyboard and two keymap uploads.
#
# Why the single wtype has no `-k space` in its default (stdin) form:
# wtype 0.4 types a text character and a `-k` named key through the same
# function (press, 2 ms, release, 2 ms), so a space inside the text IS the
# discrete space press that `-k space` gave. The X11 reason for a separate
# space key (v0.1.3: `xdotool type` held each key open longer than
# `xdotool key`) has no wtype equivalent. Stdin keeps the phrase out of
# argv (`ps`) and away from wtype's option parser.
#
# wtype accepts the stdin text only once per process, so a non-zero
# I3_QUICKPHRASE_SPACE_SETTLE switches to the argv form: words as text
# arguments, `-k space -s <ms>` between them (wtype's own sleep, inside the
# same process). In that form the words are visible in argv while wtype
# runs, and a word's leading '-' is typed as `-k minus` (wtype would parse
# it as an option).
#
# Two downgrades from the X11 backend on the wtype route, both forced by
# the protocol and documented in SECURITY.md "Wayland differences":
#
# 1. NO WINDOW PINNING. The virtual-keyboard protocol has no per-window
#    addressing; keys land wherever keyboard focus is when they arrive.
#    Partial mitigation: the class allowlist is evaluated against the
#    focused window at fire time (via hyprctl, when available).
#
# 2. NO SYNTHETIC MODIFIER KEYUP. A virtual keyboard cannot release keys
#    held on another (physical) device. The bind MUST fire on key release
#    (Hyprland Lua parser: `{ release = true }`; classic syntax: `bindr`),
#    and the wtype route sleeps I3_QUICKPHRASE_MOD_SETTLE seconds (default
#    0.25) so a still-held Alt clears before the first character arrives.

INJECT_BACKEND="wayland"

QP_MOD_SETTLE="${I3_QUICKPHRASE_MOD_SETTLE:-0.25}"
if ! [[ "$QP_MOD_SETTLE" =~ ^[0-9]*\.?[0-9]+$ ]]; then
  die "invalid I3_QUICKPHRASE_MOD_SETTLE: $QP_MOD_SETTLE (seconds, e.g. 0.25)"
fi

# Wayland-scoped speed defaults (v0.2.1). This backend's measured values
# live HERE so the X11 backend's proven timing is never re-litigated.
# bin resolves: env I3_QUICKPHRASE_SPACE_SETTLE > QP_DEFAULT_SPACE_SETTLE > 0.1
# shellcheck disable=SC2034  # read by bin/i3-quickphrase
QP_DEFAULT_SPACE_SETTLE="0"

# Per-character delay handed to `wtype -d` (ms). The X11 backend keeps its
# hardcoded 12 ms; here it is env-tunable and its default is set by the
# measured speed ladder (see CHANGELOG 0.2.1).
QP_CHAR_DELAY="${I3_QUICKPHRASE_CHAR_DELAY:-0}"
if ! [[ "$QP_CHAR_DELAY" =~ ^[0-9]+$ ]]; then
  die "invalid I3_QUICKPHRASE_CHAR_DELAY: $QP_CHAR_DELAY (integer milliseconds)"
fi

# kitty remote-control address; {pid} becomes the focused kitty's pid.
# kitty turns `listen_on unix:/tmp/kitty` (and `unix:/tmp/kitty-{kitty_pid}`)
# into /tmp/kitty-<pid>, so the default matches the common setups. 'off'
# disables the kitty route. (The default lives in its own variable: a
# literal "{pid}" inside ${VAR:-...} would close the expansion early.)
_qp_kitty_socket_default='unix:/tmp/kitty-{pid}'
QP_KITTY_SOCKET="${I3_QUICKPHRASE_KITTY_SOCKET:-$_qp_kitty_socket_default}"
QP_KITTEN_TIMEOUT=5

# Filled by _qp_wl_capture_focus / _qp_wl_pick_route (preflight).
QP_WL_CLASS=""
QP_WL_PID=""
QP_WL_ROUTE="wtype"
QP_WL_REASON=""
QP_KITTY_TO=""
QP_WTYPE_ARGS=()

# Focused window's class and pid from `hyprctl activewindow -j`, parsed in
# bash (line-anchored, so "initialClass" cannot shadow "class"). Leaves
# both empty when hyprctl is unavailable (sway etc.) or answers nothing.
_qp_wl_capture_focus() {
  QP_WL_CLASS=""
  QP_WL_PID=""
  command -v hyprctl >/dev/null 2>&1 || return 0
  local json line
  local re_class='^[[:space:]]*"class":[[:space:]]*"([^"]*)"'
  local re_pid='^[[:space:]]*"pid":[[:space:]]*([0-9]+)'
  json="$(timeout 2 hyprctl activewindow -j 2>/dev/null)" || return 0
  while IFS= read -r line; do
    if [[ -z "$QP_WL_CLASS" && "$line" =~ $re_class ]]; then
      QP_WL_CLASS="${BASH_REMATCH[1]}"
    fi
    if [[ -z "$QP_WL_PID" && "$line" =~ $re_pid ]]; then
      QP_WL_PID="${BASH_REMATCH[1]}"
    fi
  done <<<"$json"
}

# Route for this run. Every check happens before anything is sent: once
# kitten has been asked to send, a failure is reported, never retried
# through wtype (a timed-out kitten may already have delivered the text).
_qp_wl_pick_route() {
  QP_WL_ROUTE="wtype"
  QP_KITTY_TO=""
  QP_WL_REASON=""
  local placeholder='{pid}' to sock
  if [[ "$QP_KITTY_SOCKET" == "off" ]]; then
    QP_WL_REASON="kitty-route-off"
  elif [[ -z "$QP_WL_CLASS" ]]; then
    QP_WL_REASON="class-unknown"
  elif [[ "$QP_WL_CLASS" != "kitty" ]]; then
    QP_WL_REASON="not-kitty"
  elif ! [[ "$QP_WL_PID" =~ ^[1-9][0-9]*$ ]]; then
    QP_WL_REASON="kitty-pid-unknown"
  elif ! command -v kitten >/dev/null 2>&1; then
    QP_WL_REASON="kitten-missing"
  else
    to="${QP_KITTY_SOCKET//"$placeholder"/$QP_WL_PID}"
    sock="${to#unix:}"
    if [[ "$to" == unix:/* && ! -S "$sock" ]]; then
      QP_WL_REASON="kitty-socket-missing:$to"
    elif [[ "$to" == unix:/* && ! -O "$sock" ]]; then
      QP_WL_REASON="kitty-socket-not-owned:$to"
    else
      QP_WL_ROUTE="kitty"
      QP_KITTY_TO="$to"
    fi
  fi

  local cls="${QP_WL_CLASS:-?}"
  # shellcheck disable=SC2034  # QP_PATH/QP_DETAIL are logged by bin
  if [[ "$QP_WL_ROUTE" == "kitty" ]]; then
    QP_PATH="kitty"
    QP_DETAIL="class=${cls// /_} to=$QP_KITTY_TO"
  else
    QP_PATH="wtype"
    QP_DETAIL="class=${cls// /_} reason=$QP_WL_REASON"
  fi
}

inject_preflight() {
  _qp_wl_capture_focus

  # Optional window-class allowlist (fire-time check — see header note 1).
  # NOTE: Wayland classes are app_ids and can differ from X11 WM_CLASS
  # (kitty stays "kitty"; ghostty becomes "com.mitchellh.ghostty").
  local allowed="${I3_QUICKPHRASE_ALLOWED_CLASSES:-*}"
  if [[ "$allowed" != "*" ]]; then
    if [[ -z "$QP_WL_CLASS" ]]; then
      die "I3_QUICKPHRASE_ALLOWED_CLASSES is set but the focused window's class could not be determined (is hyprctl available?)"
    fi
    if ! qp_class_allowed "$QP_WL_CLASS" "$allowed"; then
      die "focused window class '$QP_WL_CLASS' not in allowlist '$allowed'"
    fi
  fi

  _qp_wl_pick_route
}

# Seconds (already validated by bin as ^[0-9]*\.?[0-9]+$) to integer ms.
_qp_wl_seconds_to_ms() {
  local s="$1" int frac=""
  int="${s%%.*}"
  [[ "$s" != *.* ]] || frac="${s#*.}"
  frac="${frac}000"
  echo $(( 10#${int:-0} * 1000 + 10#${frac:0:3} ))
}

# Append one space-free word to QP_WTYPE_ARGS as wtype text (argv form).
# wtype reads any argument starting with '-' as an option ("-" is its
# stdin placeholder, "--" ends options), so leading hyphens are typed as
# the named key `minus` and only the rest goes in as text.
_qp_wl_push_word() {
  local word="$1"
  while [[ "$word" == -* ]]; do
    QP_WTYPE_ARGS+=(-k minus)
    word="${word#-}"
  done
  if [[ -n "$word" ]]; then
    QP_WTYPE_ARGS+=("$word")
  fi
}

# Argv form (only when a space settle is set): words as text, each space a
# discrete `-k space` followed by wtype's own `-s <ms>` (none after a final
# space). Words never sit next to each other in argv, so wtype's habit of
# joining adjacent text arguments with a space never applies.
_qp_wl_build_argv() {
  local phrase="$1" settle_ms="$2" len="${#1}" i ch word=""
  for (( i = 0; i < len; i++ )); do
    ch="${phrase:i:1}"
    if [[ "$ch" == " " ]]; then
      _qp_wl_push_word "$word"
      word=""
      QP_WTYPE_ARGS+=(-k space)
      if (( i < len - 1 )); then
        QP_WTYPE_ARGS+=(-s "$settle_ms")
      fi
    else
      word+="$ch"
    fi
  done
  _qp_wl_push_word "$word"
}

_qp_wl_send_kitty() {
  local phrase="$1" rc=0
  # Raw text, no bracketed paste: kitty writes the phrase as the same bytes
  # typing it produces, so every program treats it as typed input. With
  # bracketed paste the program's own paste rules apply instead (some
  # collapse a long or multi-line paste into a placeholder). --stdin sends
  # the bytes as they are, with no escape processing and nothing in argv.
  qp_exec "$QP_KITTEN_TIMEOUT" kitten @ --to "$QP_KITTY_TO" send-text \
    --match state:focused --bracketed-paste=disable --stdin \
    < <(printf '%s' "$phrase") || rc=$?
  if (( rc == 124 || rc == 137 )); then
    die "kitten @ send-text timed out after ${QP_KITTEN_TIMEOUT}s ($QP_KITTY_TO); it may have typed, so it was not retried"
  elif (( rc != 0 )); then
    die "kitten @ send-text failed (exit $rc, $QP_KITTY_TO): ${QP_ERR:-no error output}; nothing retried through wtype"
  fi
}

_qp_wl_send_wtype() {
  local phrase="$1" settle_ms rc=0 nospace nspaces budget_ms timeout_s
  if ! command -v wtype >/dev/null 2>&1; then
    die "wtype is not installed (Arch: sudo pacman -S wtype; Debian: sudo apt install wtype)"
  fi
  settle_ms="$(_qp_wl_seconds_to_ms "$2")"

  # wtype 0.4 rejects `-d 0` ("Invalid sleep time"), so no delay means no
  # flag (its default is no inter-key sleep).
  QP_WTYPE_ARGS=()
  if ! [[ "$QP_CHAR_DELAY" =~ ^0+$ ]]; then
    QP_WTYPE_ARGS+=(-d "$QP_CHAR_DELAY")
  fi

  # Time budget: 5 s plus ~10 ms a key plus every delay and settle. A wtype
  # still running past it is stuck (no compositor answer), and killing it
  # frees the lock for the next press.
  nospace="${phrase// /}"
  nspaces=$(( ${#phrase} - ${#nospace} ))
  budget_ms=$(( 5000 + ${#phrase} * (10 + 10#$QP_CHAR_DELAY) + nspaces * settle_ms ))
  timeout_s=$(( (budget_ms + 999) / 1000 ))

  # See the header: give the human time to get off the modifier.
  qp_run sleep "$QP_MOD_SETTLE"

  if (( settle_ms == 0 )); then
    QP_WTYPE_ARGS+=(-)
    QP_DETAIL+=" mode=stdin"
    qp_exec "$timeout_s" wtype "${QP_WTYPE_ARGS[@]}" \
      < <(printf '%s' "$phrase") || rc=$?
  else
    _qp_wl_build_argv "$phrase" "$settle_ms"
    QP_DETAIL+=" mode=argv"
    qp_exec "$timeout_s" wtype "${QP_WTYPE_ARGS[@]}" </dev/null || rc=$?
  fi

  if (( rc == 124 || rc == 137 )); then
    die "wtype timed out after ${timeout_s}s and was stopped; the phrase may be partly typed"
  elif (( rc != 0 )); then
    die "wtype failed (exit $rc): ${QP_ERR:-no error output}"
  fi
}

inject_phrase() {
  if [[ "$QP_WL_ROUTE" == "kitty" ]]; then
    _qp_wl_send_kitty "$1"
  else
    _qp_wl_send_wtype "$1" "$2"
  fi
}

inject_doctor() {
  local cmd
  echo "Backend:     $INJECT_BACKEND (kitty: kitten @ send-text | other windows: one wtype)"
  for cmd in wtype kitten hyprctl; do
    if command -v "$cmd" >/dev/null 2>&1; then
      echo "  [ok]      $cmd: $(command -v "$cmd")"
    else
      case "$cmd" in
        wtype)   echo "  [MISSING] wtype" ;;
        kitten)  echo "  [absent]  kitten (kitty route off; kitty windows get wtype)" ;;
        hyprctl) echo "  [absent]  hyprctl (needed for the class allowlist and the kitty route)" ;;
      esac
    fi
  done
  echo "WAYLAND_DISPLAY: ${WAYLAND_DISPLAY:-(unset — wtype will not work)}"
  echo "Mod settle:  ${QP_MOD_SETTLE}s (I3_QUICKPHRASE_MOD_SETTLE, wtype route only)"
  echo "Space settle: ${I3_QUICKPHRASE_SPACE_SETTLE:-${QP_DEFAULT_SPACE_SETTLE}}s (I3_QUICKPHRASE_SPACE_SETTLE)"
  echo "Char delay:  ${QP_CHAR_DELAY}ms (I3_QUICKPHRASE_CHAR_DELAY)"
  echo "Kitty socket: $QP_KITTY_SOCKET (I3_QUICKPHRASE_KITTY_SOCKET)"
  _qp_wl_capture_focus
  _qp_wl_pick_route
  echo "Active class: ${QP_WL_CLASS:-unknown} (pid ${QP_WL_PID:-unknown})"
  if [[ "$QP_WL_ROUTE" == "kitty" ]]; then
    echo "Route now:   kitty via $QP_KITTY_TO"
  else
    echo "Route now:   wtype ($QP_WL_REASON)"
  fi
}
