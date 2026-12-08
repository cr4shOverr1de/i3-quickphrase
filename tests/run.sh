#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Offline tests for i3-quickphrase. Nothing here touches a desktop:
#   - the script runs under `env -i` with PATH = a sandbox directory that
#     holds only fakes (hyprctl, kitten, wtype, xdotool, notify-send, sleep)
#     and symlinks to the plain tools it needs (flock, timeout, stat, ...);
#     the real wtype/kitten/hyprctl/notify-send are unreachable;
#   - WAYLAND_DISPLAY / DISPLAY point at names no server listens on, and
#     XDG_RUNTIME_DIR / XDG_STATE_HOME / HOME are temp directories.
# Each fake records its argv (NUL-separated), its stdin, and whether it
# inherited a file descriptor on a *.lock file.
#
# Usage: tests/run.sh [-v]     (-v prints the recorded argv of each run)

set -euo pipefail

REPO="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
VERBOSE=0
[[ "${1:-}" == "-v" ]] && VERBOSE=1

T="$(mktemp -d "${TMPDIR:-/tmp}/i3qp-tests.XXXXXX")"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT

PASS=0
FAIL=0
FAILED_NAMES=()

# ---- sandbox repo copy (bin + lib + phrases) ----
mkdir -p "$T/repo/phrases" "$T/sbin" "$T/home" "$T/run" "$T/state" "$T/sock"
cp -r "$REPO/bin" "$REPO/lib" "$T/repo/"
cp "$REPO/phrases/clarify.txt" "$REPO/phrases/comprehensive.txt" "$T/repo/phrases/"
printf '%s' '-a --b c- ' >"$T/repo/phrases/dash.txt"
: >"$T/repo/phrases/empty.txt"
chmod 700 "$T/repo/phrases" "$T/run"
chmod 600 "$T/repo/phrases"/*.txt
CLARIFY="$T/repo/phrases/clarify.txt"

# ---- sandbox PATH: plain tools the script needs, by symlink ----
for tool in bash env flock timeout stat mkdir mv cat sed head tr grep \
            readlink dirname basename wc id rm; do
  src="$(command -v "$tool")" || { echo "test setup: missing $tool" >&2; exit 2; }
  ln -s "$src" "$T/sbin/$tool"
done

# ---- fakes ----
cat >"$T/fake.sh" <<'FAKE'
#!/usr/bin/env bash
set -u
name="${0##*/}"
d="${QP_FAKE_DIR:?}"
seq=0
[[ -f "$d/seq" ]] && seq="$(<"$d/seq")"
seq=$(( seq + 1 ))
printf '%s' "$seq" >"$d/seq"
rec="$d/$(printf '%03d' "$seq")-$name"
printf '%s\0' "$@" >"$rec.argv"
lock=no
for f in /proc/$$/fd/*; do
  t="$(readlink "$f" 2>/dev/null)" || continue
  [[ "$t" == *.lock ]] && lock=yes
done
printf '%s' "$lock" >"$rec.lockfd"
printf '%s\n' "$name" >>"$d/calls"
case "$name" in
  hyprctl)
    if [[ "$*" == "activewindow -j" && -f "${QP_FAKE_HYPR_JSON:-/nonexistent}" ]]; then
      cat "$QP_FAKE_HYPR_JSON"
      exit 0
    fi
    exit 1 ;;
  kitten)
    cat >"$rec.stdin"
    if [[ "${QP_FAKE_KITTEN_RC:-0}" != 0 ]]; then
      echo "Error: fake kitten failure" >&2
      exit "$QP_FAKE_KITTEN_RC"
    fi
    exit 0 ;;
  wtype)
    cat >"$rec.stdin"
    if [[ "${QP_FAKE_WTYPE_RC:-0}" != 0 ]]; then
      echo "fake wtype failure" >&2
      exit "$QP_FAKE_WTYPE_RC"
    fi
    exit 0 ;;
  xdotool)
    if [[ "${1:-}" == "getactivewindow" ]]; then echo 4242; exit 0; fi
    if [[ "${1:-}" == "type" ]]; then cat >"$rec.stdin"; fi
    exit 0 ;;
  notify-send|sleep)
    exit 0 ;;
esac
exit 0
FAKE
chmod 755 "$T/fake.sh"
for f in hyprctl kitten wtype xdotool notify-send sleep; do
  ln -s "$T/fake.sh" "$T/sbin/$f"
done

# Two hyprctl answers, shaped like Hyprland 0.57's `activewindow -j`.
# pid 4999999 is above the kernel's pid_max ceiling (4194304), so no real
# process (and no real kitty socket) can ever have it.
write_json() {  # <file> <class> <pid>
  cat >"$1" <<EOF
{
    "address": "0x56416e3b72c0",
    "mapped": true,
    "workspace": {
        "id": 9,
        "name": "9"
    },
    "class": "$2",
    "title": "scratch",
    "initialClass": "$2",
    "initialTitle": "scratch",
    "pid": $3,
    "xwayland": false
}
EOF
}
write_json "$T/kitty.json" kitty 4999999
write_json "$T/firefox.json" firefox 4999998

# A real (unlistened) unix socket at the address the kitty route checks.
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' \
  "$T/sock/kitty-4999999"
KSOCK="unix:$T/sock/kitty-{pid}"
KTO="unix:$T/sock/kitty-4999999"

# ---- runner ----
RC=0
reset_fakes() {
  rm -rf "$T/fake" "$T/state" "$T/run"
  mkdir -p "$T/fake" "$T/state" "$T/run"
  chmod 700 "$T/run"
  : >"$T/fake/calls"
}

# run_qp <session> <phrase> [VAR=value ...]   (session: wayland | x11)
run_qp() {
  local session="$1" phrase="$2"
  shift 2
  local -a envv=(
    PATH="$T/sbin"
    HOME="$T/home"
    XDG_RUNTIME_DIR="$T/run"
    XDG_STATE_HOME="$T/state"
    QP_FAKE_DIR="$T/fake"
    LANG=C.UTF-8
  )
  if [[ "$session" == wayland ]]; then
    envv+=(WAYLAND_DISPLAY=qp-test-no-such-display)
  else
    envv+=(DISPLAY=:qp-test-no-such-display)
  fi
  RC=0
  env -i "${envv[@]}" "$@" "$T/repo/bin/i3-quickphrase" "$phrase" \
    </dev/null >"$T/out" 2>"$T/err" || RC=$?
}

calls() { tr '\n' ' ' <"$T/fake/calls" | sed 's/ $//'; }
rec_of() { # <name> [nth=1] -> record path prefix of the nth call to <name>
  local n="${2:-1}" f
  f="$(find "$T/fake" -name "*-$1.argv" | sort | sed -n "${n}p")"
  printf '%s' "${f%.argv}"
}
argv_of() { tr '\0' ' ' <"$1.argv" | sed 's/ $//'; }
log_text() { cat "$T/state/i3-quickphrase/log" 2>/dev/null || true; }

CUR=""
CUR_OK=1
begin() { CUR="$1"; CUR_OK=1; reset_fakes; }
check() { # <description> <command...>
  local desc="$1"
  shift
  if "$@"; then :; else
    CUR_OK=0
    echo "    FAIL: $desc"
  fi
}
end() {
  if (( CUR_OK )); then
    PASS=$(( PASS + 1 ))
    echo "ok   - $CUR"
  else
    FAIL=$(( FAIL + 1 ))
    FAILED_NAMES+=("$CUR")
    echo "not ok - $CUR"
    echo "    calls: $(calls)"
    echo "    stderr: $(head -c 400 "$T/err")"
    echo "    log: $(log_text)"
  fi
}
eq() { [[ "$1" == "$2" ]] || { echo "      expected: $2"; echo "      actual:   $1"; return 1; }; }
same_bytes() { cmp -s "$1" "$2" || { echo "      bytes differ: $1 vs $2"; return 1; }; }
no_lock_fd() { # every recorded child ran without the lock fd
  local f bad=0
  for f in "$T"/fake/*.lockfd; do
    [[ -e "$f" ]] || continue
    if [[ "$(<"$f")" != no ]]; then echo "      lock fd inherited by ${f##*/}"; bad=1; fi
  done
  return "$bad"
}
log_has() { log_text | grep -qE -- "$1" || { echo "      log lacks /$1/"; return 1; }; }
log_lines() { log_text | wc -l | tr -d ' '; }
lacks() { ! grep -q -- "$2" "$1" || { echo "      $1 contains /$2/"; return 1; }; }
argv_has() { tr '\0' ' ' <"$1.argv" | grep -q -- "$2" || { echo "      argv of $1 lacks /$2/"; return 1; }; }
show() { (( VERBOSE )) && echo "    $1: $2"; return 0; }

# ======================================================================
echo "# i3-quickphrase offline tests ($(bash "$T/repo/bin/i3-quickphrase" --version))"

begin "version is 0.3.0"
check "--version" eq "$(bash "$T/repo/bin/i3-quickphrase" --version)" "i3-quickphrase 0.3.0"
end

# ---- kitty focused: kitten @ send-text, nothing else ----
begin "kitty focused -> kitten @ send-text to that kitty's socket"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK"
r="$(rec_of kitten)"
check "exit 0" eq "$RC" 0
check "only hyprctl + kitten ran (no wtype, no settle sleep, no toast)" eq "$(calls)" "hyprctl kitten"
check "kitten argv" eq "$(argv_of "$r")" \
  "@ --to $KTO send-text --match state:focused --bracketed-paste=disable --stdin"
check "kitten stdin = phrase bytes (no newline)" same_bytes "$r.stdin" "$CLARIFY"
check "no lock fd in children" no_lock_fd
check "log: one line, path=kitty, result=ok" log_has "phrase=clarify path=kitty class=kitty to=$KTO result=ok ms=[0-9]+$"
check "log: one line" eq "$(log_lines)" 1
check "log never holds the phrase text" lacks "$T/state/i3-quickphrase/log" clarifying
show "kitten argv" "kitten $(argv_of "$r")"
end

# ---- non-kitty focused: one wtype, phrase on stdin ----
begin "firefox focused -> one wtype process, phrase on stdin"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/firefox.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK"
r="$(rec_of wtype)"
check "exit 0" eq "$RC" 0
check "hyprctl, settle sleep, ONE wtype" eq "$(calls)" "hyprctl sleep wtype"
check "settle sleep argv" eq "$(argv_of "$(rec_of sleep)")" "0.25"
check "wtype argv" eq "$(argv_of "$r")" "-"
check "wtype stdin = phrase bytes" same_bytes "$r.stdin" "$CLARIFY"
check "no lock fd in children" no_lock_fd
check "log path=wtype mode=stdin" log_has "path=wtype class=firefox reason=not-kitty mode=stdin result=ok"
show "wtype argv" "sleep $(argv_of "$(rec_of sleep)"); wtype $(argv_of "$r")"
end

begin "comprehensive phrase on the wtype route: still one wtype"
run_qp wayland comprehensive QP_FAKE_HYPR_JSON="$T/firefox.json"
r="$(rec_of wtype)"
check "exit 0" eq "$RC" 0
check "one wtype" eq "$(grep -c '^wtype$' "$T/fake/calls")" 1
check "stdin = phrase bytes" same_bytes "$r.stdin" "$T/repo/phrases/comprehensive.txt"
end

begin "CHAR_DELAY=12 -> wtype -d 12 - (delay before the stdin text)"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/firefox.json" I3_QUICKPHRASE_CHAR_DELAY=12
check "wtype argv" eq "$(argv_of "$(rec_of wtype)")" "-d 12 -"
end

begin "SPACE_SETTLE=0.1 -> one wtype, argv form, -k space -s 100 between words"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/firefox.json" I3_QUICKPHRASE_SPACE_SETTLE=0.1
r="$(rec_of wtype)"
check "exit 0" eq "$RC" 0
check "one wtype" eq "$(calls)" "hyprctl sleep wtype"
check "wtype argv" eq "$(argv_of "$r")" \
  "Ask -k space -s 100 me -k space -s 100 clarifying -k space -s 100 questions -k space -s 100 until -k space -s 100 youre -k space -s 100 95% -k space -s 100 sure -k space -s 100 you -k space -s 100 can -k space -s 100 complete -k space -s 100 the -k space -s 100 task. -k space"
check "stdin empty" eq "$(wc -c <"$r.stdin" | tr -d ' ')" 0
check "log mode=argv" log_has "mode=argv result=ok"
show "wtype argv (settle 0.1)" "wtype $(argv_of "$r")"
end

begin "argv form: leading hyphens typed as -k minus, never parsed as options"
run_qp wayland dash QP_FAKE_HYPR_JSON="$T/firefox.json" I3_QUICKPHRASE_SPACE_SETTLE=.05 I3_QUICKPHRASE_CHAR_DELAY=6
check "wtype argv" eq "$(argv_of "$(rec_of wtype)")" \
  "-d 6 -k minus a -k space -s 50 -k minus -k minus b -k space -s 50 c- -k space"
end

# ---- route fallbacks decided BEFORE anything is sent ----
begin "kitty focused, no socket at the default address -> wtype (reason logged)"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json"
check "exit 0" eq "$RC" 0
check "wtype route" eq "$(calls)" "hyprctl sleep wtype"
check "default address in reason" log_has "path=wtype class=kitty reason=kitty-socket-missing:unix:/tmp/kitty-4999999 mode=stdin result=ok"
end

begin "kitty route off -> wtype"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET=off
check "wtype route" eq "$(calls)" "hyprctl sleep wtype"
check "reason" log_has "reason=kitty-route-off"
end

begin "kitten not installed -> wtype"
mv "$T/sbin/kitten" "$T/kitten.aside"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK"
mv "$T/kitten.aside" "$T/sbin/kitten"
check "wtype route" eq "$(calls)" "hyprctl sleep wtype"
check "reason" log_has "reason=kitten-missing"
end

begin "hyprctl gives nothing -> wtype (class unknown)"
run_qp wayland clarify I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK"
check "exit 0" eq "$RC" 0
check "wtype route" eq "$(calls)" "hyprctl sleep wtype"
check "reason" log_has "path=wtype class=\? reason=class-unknown"
end

# ---- failures: loud, logged, never retried ----
begin "kitten fails -> toast + log, NO wtype fallback"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK" QP_FAKE_KITTEN_RC=1
check "exit 1" eq "$RC" 1
check "kitten then toast, no wtype" eq "$(calls)" "hyprctl kitten notify-send"
check "toast names the failure" argv_has "$(rec_of notify-send)" "kitten @ send-text failed (exit 1"
check "log result=error with kitten stderr" log_has "path=kitty .* result=error ms=[0-9]+ msg=.*fake kitten failure"
check "no lock fd in children" no_lock_fd
end

begin "kitten timeout (exit 124) -> toast says it may have typed, no retry"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK" QP_FAKE_KITTEN_RC=124
check "exit 1" eq "$RC" 1
check "no wtype" eq "$(calls)" "hyprctl kitten notify-send"
check "log" log_has "result=error .*timed out"
end

begin "wtype fails -> toast + log"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/firefox.json" QP_FAKE_WTYPE_RC=1
check "exit 1" eq "$RC" 1
check "toast after wtype" eq "$(calls)" "hyprctl sleep wtype notify-send"
check "log" log_has "path=wtype .* result=error .*fake wtype failure"
end

# ---- the lock ----
begin "lock busy -> toast + log, nothing typed, exit 0"
mkdir -p "$T/run/i3-quickphrase"
exec {HOLD}>"$T/run/i3-quickphrase/clarify.lock"
flock -n "$HOLD"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK" {HOLD}>&-
exec {HOLD}>&-
check "exit 0" eq "$RC" 0
check "toast only (no kitten, no wtype)" eq "$(calls)" "hyprctl notify-send"
check "toast says skipped" argv_has "$(rec_of notify-send)" "skipped"
check "log result=busy" log_has "phrase=clarify path=kitty .* result=busy"
check "toast ran without the lock fd" no_lock_fd
end

begin "lock is released after a run (two runs in a row both type)"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK"
first="$RC"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK"
check "both exit 0" eq "$first/$RC" "0/0"
check "two kitten calls" eq "$(calls)" "hyprctl kitten hyprctl kitten"
check "two ok lines" eq "$(log_text | grep -c 'result=ok')" 2
end

# ---- validation and allowlist ----
begin "allowlist excludes kitty -> refused before any send"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK" I3_QUICKPHRASE_ALLOWED_CLASSES=foot,firefox
check "exit 1" eq "$RC" 1
check "toast only" eq "$(calls)" "hyprctl notify-send"
check "log" log_has "result=error .*not in allowlist"
end

begin "allowlist includes kitty -> kitty route"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK" I3_QUICKPHRASE_ALLOWED_CLASSES=foot,kitty
check "exit 0" eq "$RC" 0
check "kitten" eq "$(calls)" "hyprctl kitten"
end

begin "invalid phrase name -> logged as phrase=-, the raw name kept out of the log"
run_qp wayland '../x"y' QP_FAKE_HYPR_JSON="$T/firefox.json"
check "exit 1" eq "$RC" 1
check "toast only" eq "$(calls)" "notify-send"
check "log" log_has 'phrase=- path=- result=error ms=[0-9]+ msg="invalid phrase name"$'
check "raw name not logged" lacks "$T/state/i3-quickphrase/log" 'x.y'
end

begin "empty phrase file -> error, nothing typed"
run_qp wayland empty QP_FAKE_HYPR_JSON="$T/firefox.json"
check "exit 1" eq "$RC" 1
check "toast only" eq "$(calls)" "notify-send"
check "log" log_has "phrase=empty path=- result=error .*empty"
end

begin "invalid MOD_SETTLE -> error"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/firefox.json" I3_QUICKPHRASE_MOD_SETTLE=abc
check "exit 1" eq "$RC" 1
check "no wtype" lacks "$T/fake/calls" "^wtype$"
end

begin "log rotates past 256 KiB"
mkdir -p "$T/state/i3-quickphrase"
head -c 300000 /dev/zero | tr '\0' 'x' >"$T/state/i3-quickphrase/log"
run_qp wayland clarify QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK"
check "old log moved to log.1" test -s "$T/state/i3-quickphrase/log.1"
check "new log has one line" eq "$(log_lines)" 1
end

# ---- X11 regression: same xdotool sequence as v0.2.1 ----
begin "X11: keyup, 30 ms, then type-per-word / key-per-space / 0.1 s settle"
run_qp x11 clarify
check "exit 0" eq "$RC" 0
check "keyup first" eq "$(argv_of "$(rec_of xdotool 2)")" \
  "keyup Alt_L Alt_R Control_L Control_R Shift_L Shift_R Super_L Super_R"
check "first word" eq "$(argv_of "$(rec_of xdotool 3)")" "type --delay 12 --window 4242 --file -"
check "first word bytes" eq "$(cat "$(rec_of xdotool 3).stdin")" "Ask"
check "first space" eq "$(argv_of "$(rec_of xdotool 4)")" "key --delay 0 --window 4242 space"
check "settle after a space" eq "$(argv_of "$(rec_of sleep 2)")" "0.1"
check "13 words typed" eq "$(find "$T/fake" -name '*-xdotool.stdin' | wc -l | tr -d ' ')" 13
check "13 spaces keyed" eq "$(grep -c ' space$' <(for f in "$T"/fake/*-xdotool.argv; do argv_of "${f%.argv}"; echo; done))" 13
rebuilt="$(for f in $(find "$T/fake" -name '*-xdotool.argv' | sort); do
  a="$(argv_of "${f%.argv}")"
  case "$a" in type*) printf '%s' "$(cat "${f%.argv}.stdin")" ;; *space) printf ' ' ;; esac
done)"
check "words + spaces rebuild the phrase" eq "$rebuilt" "$(cat "$CLARIFY")"
check "no lock fd in children" no_lock_fd
check "log path=xdotool" log_has "path=xdotool window=4242 result=ok"
end

begin "doctor reports the kitty route without sending anything"
reset_fakes
RC=0
env -i PATH="$T/sbin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" XDG_STATE_HOME="$T/state" \
  QP_FAKE_DIR="$T/fake" WAYLAND_DISPLAY=qp-test-no-such-display \
  QP_FAKE_HYPR_JSON="$T/kitty.json" I3_QUICKPHRASE_KITTY_SOCKET="$KSOCK" \
  "$T/repo/bin/i3-quickphrase" doctor </dev/null >"$T/out" 2>"$T/err" || RC=$?
check "exit 0" eq "$RC" 0
check "route line" grep -q "Route now:   kitty via $KTO" "$T/out"
check "no kitten/wtype call" eq "$(calls)" "hyprctl"
check "doctor does not log" eq "$(log_lines)" 0
end

echo
echo "# passed: $PASS  failed: $FAIL"
if (( FAIL > 0 )); then
  printf '# failed: %s\n' "${FAILED_NAMES[@]}"
  exit 1
fi
