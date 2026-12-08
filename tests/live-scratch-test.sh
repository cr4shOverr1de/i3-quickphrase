#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# LIVE test of i3-quickphrase on a real Hyprland session. A human runs
# this from a terminal; it is never part of CI or any automation.
#
# What it does
#   Opens two scratch kitty windows on the CURRENT workspace (which must be
#   empty apart from the terminal running this script). Each runs `cat` in
#   raw mode into a witness file, so every byte that reaches it is recorded:
#     QP-KITTY  class "kitty", remote control on  -> the kitty route is used
#     QP-WTYPE  class "qp-scratch-wtype"          -> the wtype route is used
#   Phase 1 (kitty route), then, only if you answer y, phase 2 (wtype
#   route). Each phase: you get up to 60 s to click into the named
#   window, then hands off. The script fires `bin/i3-quickphrase <phrase>`
#   from THIS checkout (not ~/.local/bin) N times. Before every run it
#   checks that the focused window is the scratch window and refuses to
#   fire otherwise. After every run it checks:
#     - the witness grew by exactly the phrase bytes, and they match
#     - the run log's last line says the expected path and result=ok
#     - no wtype process is left running
#     - canary: notify-send works and the notification daemon's MainPID is
#       unchanged and active
#     - both scratch kitties are alive
#   It stops at the first failure. Evidence (witness files, the run log
#   lines, a transcript) stays in the evidence directory it prints.
#
# If a canary fails (the notification daemon died, or a scratch window
# vanished), the script leaves every window where it is: closing a window
# moves keyboard focus to another one, and in the incident this tool was
# changed for, terminal windows exited as they GAINED focus. Do not click
# into other terminal windows until you have looked at it.
#
# Usage
#   tests/live-scratch-test.sh [--runs N] [--phrase NAME] [--delay SECONDS]
#                              [--phase kitty|wtype|both] [--notify-unit UNIT]
#   Defaults: --runs 20 --phrase clarify --delay 60 --phase both (--delay = longest wait for your click)
#             --notify-unit dunst.service
#   Run it from a fresh terminal on an otherwise empty workspace.

set -euo pipefail

REPO="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
QP="$REPO/bin/i3-quickphrase"
RUNS=20
PHRASE=clarify
DELAY=60   # longest wait for your click into the named window
PHASES=both
NOTIFY_UNIT=dunst.service
GAP=1.5

while (( $# )); do
  case "$1" in
    --runs)        RUNS="$2"; shift 2 ;;
    --phrase)      PHRASE="$2"; shift 2 ;;
    --delay)       DELAY="$2"; shift 2 ;;
    --phase)       PHASES="$2"; shift 2 ;;
    --notify-unit) NOTIFY_UNIT="$2"; shift 2 ;;
    -h|--help)     sed -n '2,40p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ "$RUNS" =~ ^[1-9][0-9]*$ ]] || { echo "--runs must be a positive integer" >&2; exit 2; }
[[ "$DELAY" =~ ^[0-9]+$ ]] || { echo "--delay must be whole seconds" >&2; exit 2; }
[[ "$PHASES" =~ ^(kitty|wtype|both)$ ]] || { echo "--phase must be kitty, wtype or both" >&2; exit 2; }

# ---- refuse anything that is not a human at a terminal ----
if [[ -n "${CLAUDECODE:-}" || -n "${CI:-}" ]]; then
  echo "Refusing: this live test types into windows and must be run by a person from a terminal." >&2
  exit 2
fi
if ! [[ -t 0 && -t 1 ]]; then
  echo "Refusing: stdin and stdout must be a terminal." >&2
  exit 2
fi
if [[ -z "${WAYLAND_DISPLAY:-}" || -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
  echo "Refusing: needs a Hyprland session (WAYLAND_DISPLAY and HYPRLAND_INSTANCE_SIGNATURE)." >&2
  exit 2
fi
for cmd in hyprctl kitty kitten wtype notify-send systemctl timeout cmp stat pgrep; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "missing: $cmd" >&2; exit 2; }
done
PHRASE_FILE="$REPO/phrases/$PHRASE.txt"
[[ -f "$PHRASE_FILE" ]] || { echo "no phrase file: $PHRASE_FILE" >&2; exit 2; }

STATE="${XDG_STATE_HOME:-$HOME/.local/state}/i3-quickphrase"
RUN_LOG="$STATE/log"
EVID="$STATE/live-test-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$EVID"
exec > >(tee -a "$EVID/transcript.txt") 2>&1

printf '%s' "$(<"$PHRASE_FILE")" >"$EVID/expected.bin"
PLEN="$(stat -c %s "$EVID/expected.bin")"

say()  { printf '[%(%H:%M:%S)T] %s\n' -1 "$*"; }
bold() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# ---- the workspace must be empty apart from this terminal ----
ws_json="$(hyprctl activeworkspace -j)"
re_windows='"windows":[[:space:]]*([0-9]+)'
[[ "$ws_json" =~ $re_windows ]] || { echo "cannot read the active workspace" >&2; exit 2; }
if (( BASH_REMATCH[1] > 1 )); then
  echo "This workspace has ${BASH_REMATCH[1]} windows. Run this from a fresh terminal on an EMPTY workspace." >&2
  exit 2
fi

focused_pid() {
  local json re='"pid":[[:space:]]*([0-9]+)'
  json="$(hyprctl activewindow -j 2>/dev/null)" || return 1
  [[ "$json" =~ $re ]] && printf '%s' "${BASH_REMATCH[1]}"
}
focused_desc() {
  local json re_c='"class":[[:space:]]*"([^"]*)"' re_p='"pid":[[:space:]]*([0-9]+)' c="?" p="?"
  json="$(hyprctl activewindow -j 2>/dev/null)" || true
  [[ "$json" =~ $re_c ]] && c="${BASH_REMATCH[1]}"
  [[ "$json" =~ $re_p ]] && p="${BASH_REMATCH[1]}"
  printf 'class=%s pid=%s' "$c" "$p"
}
unit_pid()   { systemctl --user show -p MainPID --value "$NOTIFY_UNIT" 2>/dev/null || echo 0; }
unit_state() { systemctl --user show -p ActiveState --value "$NOTIFY_UNIT" 2>/dev/null || echo unknown; }

# ---- scratch windows ----
KITTY_PID=""
WTYPE_PID=""
LEAVE_WINDOWS=0
cleanup() {
  if (( LEAVE_WINDOWS )); then
    bold "Windows left open on purpose (see above). Evidence: $EVID"
    return
  fi
  local p
  for p in "$KITTY_PID" "$WTYPE_PID"; do
    [[ -n "$p" ]] && kill "$p" 2>/dev/null || true
  done
  say "scratch windows closed. Evidence: $EVID"
}
trap cleanup EXIT

open_scratch() {  # <class> <title> <witness> <background> <label> -> prints pid
  local cls="$1" title="$2" wit="$3" bg="$4" label="$5"
  : >"$wit"
  # The label is printed before cat starts, so it never reaches the witness file.
  # shellcheck disable=SC2016  # "$1" and "$2" are expanded by the inner sh
  kitty --class "$cls" --title "$title" \
    -o allow_remote_control=socket-only \
    -o 'listen_on=unix:/tmp/kitty-{kitty_pid}' \
    -o confirm_os_window_close=0 \
    -o "background=$bg" -o font_size=18 \
    sh -c 'printf "\n\n  %s\n\n" "$2"; stty raw -echo; exec cat >>"$1"' qp-witness "$wit" "$label" \
    >/dev/null 2>&1 &
  local pid=$! i
  for (( i = 0; i < 50; i++ )); do
    [[ -S "/tmp/kitty-$pid" ]] && break
    sleep 0.2
  done
  [[ -S "/tmp/kitty-$pid" ]] || { echo "scratch kitty $title did not come up" >&2; exit 1; }
  printf '%s' "$pid"
}

fail() {  # <message> [leave-windows]
  bold "FAIL: $1"
  echo "Run log tail:"
  tail -n 5 "$RUN_LOG" 2>/dev/null | tee "$EVID/run-log-tail.txt" || true
  if [[ "${2:-}" == leave ]]; then
    LEAVE_WINDOWS=1
    bold "STOP. Same symptom as the incident. Do NOT click into other terminal windows."
    echo "Leave this workspace as it is. Check with: systemctl --user status $NOTIFY_UNIT"
  fi
  exit 1
}

canary() {  # <label>
  timeout 5 notify-send -a qp-live-test -t 1500 "qp live canary" "$1" \
    || fail "canary notify-send failed after $1" leave
  sleep 0.7
  local now state
  now="$(unit_pid)"
  state="$(unit_state)"
  if [[ "$state" != active || "$now" != "$NOTIFY_PID" ]]; then
    fail "$NOTIFY_UNIT changed after $1: MainPID $NOTIFY_PID -> $now, state $state" leave
  fi
}

alive_check() {  # <label>
  local p
  for p in "$KITTY_PID" "$WTYPE_PID"; do
    kill -0 "$p" 2>/dev/null || fail "scratch kitty pid $p is gone after $1" leave
  done
}

run_phase() {  # <route> <pid> <witness> <window title> <colour>
  local route="$1" pid="$2" wit="$3" title="$4" colour="$5" n before after waited line rc w=0
  bold "Phase: $route route, $RUNS runs of '$PHRASE' into $title"
  echo "Click inside the $colour window labelled $title (up to $DELAY s)."
  echo "Then take your hands off the keyboard and mouse until the phase ends."
  until [[ "$(focused_pid || true)" == "$pid" ]]; do
    (( w >= DELAY * 5 )) && fail "no click on $title within $DELAY s ($(focused_desc)); nothing was fired"
    (( w % 5 == 0 )) && printf '\r  waiting for your click: %2d s left ' $(( DELAY - w / 5 ))
    sleep 0.2
    w=$(( w + 1 ))
  done
  printf '\r  got it: hands off now, starting in 2 s            \n'
  sleep 2
  for (( n = 1; n <= RUNS; n++ )); do
    if [[ "$(focused_pid || true)" != "$pid" ]]; then
      fail "focus is not on $title before run $n ($(focused_desc)); nothing was fired"
    fi
    before="$(stat -c %s "$wit")"
    rc=0
    env -u KITTY_WINDOW_ID -u KITTY_LISTEN_ON -u KITTY_PID -u KITTY_PUBLIC_KEY \
      "$QP" "$PHRASE" || rc=$?
    (( rc == 0 )) || fail "$route run $n: i3-quickphrase exited $rc"
    waited=0
    while (( $(stat -c %s "$wit") < before + PLEN && waited < 30 )); do
      sleep 0.1
      waited=$(( waited + 1 ))
    done
    sleep 0.3
    after="$(stat -c %s "$wit")"
    tail -c +"$(( before + 1 ))" "$wit" >"$EVID/got-$route-$n.bin"
    if (( after != before + PLEN )) || ! cmp -s "$EVID/got-$route-$n.bin" "$EVID/expected.bin"; then
      fail "$route run $n: witness got $(( after - before )) bytes, expected $PLEN (see $EVID/got-$route-$n.bin)"
    fi
    rm -f "$EVID/got-$route-$n.bin"
    line="$(tail -n 1 "$RUN_LOG")"
    [[ "$line" == *" path=$route "*" result=ok "* ]] || fail "$route run $n: log line is: $line"
    if pgrep -x wtype >/dev/null; then fail "$route run $n: a wtype process is still running" leave; fi
    canary "$route run $n"
    alive_check "$route run $n"
    say "$route run $n/$RUNS ok (${line##* ms=} ms)"
    sleep "$GAP"
  done
  bold "Phase $route: $RUNS/$RUNS ok"
}

# ---- go ----
bold "i3-quickphrase live scratch test: $("$QP" --version)"
say "repo: $REPO   phrase: $PHRASE ($PLEN bytes)   runs per phase: $RUNS"
say "evidence: $EVID"

# Wake the notification daemon (it may be started on first use), then pin
# its pid as the canary baseline.
timeout 5 notify-send -a qp-live-test -t 1500 "qp live canary" "baseline" || { echo "notify-send failed before the test" >&2; exit 1; }
sleep 0.7
NOTIFY_PID="$(unit_pid)"
[[ "$(unit_state)" == active && "$NOTIFY_PID" != 0 ]] \
  || { echo "$NOTIFY_UNIT is not active (pass --notify-unit for another daemon)" >&2; exit 1; }
say "$NOTIFY_UNIT MainPID $NOTIFY_PID"

KITTY_PID="$(open_scratch kitty QP-KITTY "$EVID/witness-kitty.bin" "#1e3a8a" "QP-KITTY (BLUE): phase 1, click inside this window when asked")"
WTYPE_PID="$(open_scratch qp-scratch-wtype QP-WTYPE "$EVID/witness-wtype.bin" "#7c2d12" "QP-WTYPE (ORANGE): phase 2 only, leave it alone until asked")"
say "scratch windows: QP-KITTY pid $KITTY_PID, QP-WTYPE pid $WTYPE_PID"

if [[ "$PHASES" == kitty || "$PHASES" == both ]]; then
  run_phase kitty "$KITTY_PID" "$EVID/witness-kitty.bin" QP-KITTY blue
fi

if [[ "$PHASES" == wtype || "$PHASES" == both ]]; then
  if [[ "$PHASES" == both ]]; then
    bold "Phase 2 uses a virtual keyboard (one wtype per run). Click back into THIS terminal and answer."
    read -r -p "Run the wtype phase now? [y/N] " answer
    [[ "$answer" == [yY] ]] || { say "wtype phase skipped"; exit 0; }
  fi
  run_phase wtype "$WTYPE_PID" "$EVID/witness-wtype.bin" QP-WTYPE orange
fi

bold "All phases passed."
