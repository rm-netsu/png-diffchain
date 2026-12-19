#!/usr/bin/env bash
# Integration tests for png-diffchain. Run from anywhere; uses $BIN or
# ../zig-out/bin/png-diffchain relative to this script.
set -u
cd "$(dirname "$0")"
BIN="${BIN:-../zig-out/bin/png-diffchain}"

PASS=0
FAIL=0
OUT=/tmp/png_diffchain_out.json
ERR=/tmp/png_diffchain_err.txt

note() { printf '%s\n' "$*"; }
ok()   { PASS=$((PASS+1)); note "PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); note "FAIL: $1"; }

expect_exit() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1 (exit $3)"; else bad "$1: expected exit $2, got $3"; fi
}

expect_grep() { # name pattern file
  if grep -q "$2" "$3"; then ok "$1 (stderr matches)"; else bad "$1: stderr does not match '$2':"; sed 's/^/    /' "$3"; fi
}

run_json() { # name argsfile expectedjson
  local name=$1 argsfile=$2 expected=$3
  local args
  args=$(cat "$argsfile")
  eval "set -- $args"
  "$BIN" "$@" >"$OUT" 2>"$ERR"
  local ec=$?
  if [ $ec -ne 0 ]; then
    bad "$name: exit $ec, stderr:"; sed 's/^/    /' "$ERR"; return
  fi
  if python3 compare.py "expected/$expected" "$OUT" > /tmp/png_diffchain_cmp.txt 2>&1; then
    ok "$name"
  else
    bad "$name"
    sed 's/^/    /' /tmp/png_diffchain_cmp.txt
  fi
}

# --- JSON scenarios (args files are shell-quoted word lists) ---------------
run_json "seriesA"        args/seriesA.args        seriesA.json
run_json "seriesA_strict" args/seriesA_strict.args seriesA_strict.json
run_json "seriesB"        args/seriesB.args        seriesB.json
run_json "single"         args/single.args         single.json
run_json "dup"            args/dup.args            dup.json
run_json "weird"          args/weird.args          weird.json

# --- error / edge scenarios -------------------------------------------------
set -- $(cat args/seriesB.args)
"$BIN" --strict "$@" >"$OUT" 2>"$ERR"; expect_exit "seriesB --strict fails" 1 $?
expect_grep "seriesB --strict reason" "pixel format RGBA8 does not match png/B1.png (RGB8)" "$ERR"

set -- $(cat args/dup.args)
"$BIN" --strict "$@" >"$OUT" 2>"$ERR"; expect_exit "dup --strict fails" 1 $?
expect_grep "dup --strict reason" "duplicate path" "$ERR"

set -- png/A1.png png/missing.png
"$BIN" "$@" >"$OUT" 2>"$ERR"; expect_exit "missing file fails" 1 $?
expect_grep "missing file reason" "no such file or directory" "$ERR"

set -- png/A1.png png/not_png.bin
"$BIN" "$@" >"$OUT" 2>"$ERR"; expect_exit "not-a-png fails" 1 $?
expect_grep "not-a-png reason" "not a PNG file" "$ERR"

set -- png/A1.png png/truncated.png
"$BIN" "$@" >"$OUT" 2>"$ERR"; expect_exit "truncated png fails" 1 $?
expect_grep "truncated png reason" "truncated" "$ERR"

set -- png/A1.png png/empty.png
"$BIN" "$@" >"$OUT" 2>"$ERR"; expect_exit "empty png fails" 1 $?
expect_grep "empty png reason" "not a PNG file" "$ERR"

"$BIN" >"$OUT" 2>"$ERR"; expect_exit "no args fails" 1 $?
expect_grep "no args usage" "usage:" "$ERR"

"$BIN" --help >"$OUT" 2>"$ERR"; expect_exit "help succeeds" 0 $?
if grep -q "usage:" "$OUT"; then ok "help text on stdout"; else bad "help text missing"; fi

"$BIN" --frobnicate png/A1.png >"$OUT" 2>"$ERR"; expect_exit "unknown option fails" 1 $?
expect_grep "unknown option reason" "unknown option '--frobnicate'" "$ERR"

# --- summary -----------------------------------------------------------------
note ""
note "passed: $PASS, failed: $FAIL"
[ $FAIL -eq 0 ]
