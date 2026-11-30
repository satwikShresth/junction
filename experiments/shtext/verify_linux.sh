#!/bin/bash
# Checks the rewritten test program on Linux: same output as plain GCC in
# every mode, and that the checks themselves catch failures.
#   verify_linux.sh [OPT...]    (default: -O0 -O1 -O2 -O3)
cd "$(dirname "$0")" || exit 1
fail=0
ok() { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; fail=1; }
for opt in "${@:--O0 -O1 -O2 -O3}"; do for o in $opt; do
  T=/tmp/shtext-verify$o
  echo "== $o"
  if ! OPT=$o ./build.sh "$T" 1024; then bad build; continue; fi
  want=$("$T/plain" 8 50 2>/dev/null | sort)
  [ "$(wc -l <<< "$want")" = 8 ] || bad "plain run"
  for env in SHTEXT=off SHTEXT=self "SHTEXT=self SHTEXT_POISON=1"; do
    # shellcheck disable=SC2086
    got=$(env $env "$T/shtext" 8 50 2> "$T/err" | sort)
    if [ "$got" = "$want" ]; then ok "$env: same digests as plain"; else bad "$env"; head -5 "$T/err"; fi
  done
  # Controls: these must fail.
  SHTEXT=off SHTEXT_POISON=1 "$T/shtext" child 0 1 > /dev/null 2>&1
  rc=$?
  [ $rc = 133 ] && ok "control: poisoned private code traps (SIGTRAP)" || bad "poison control rc=$rc"
  gcc $o -fPIE -fno-common -Itest -c -o "$T/ctl.o" test/ops.c
  python3 shtext.py check "$T/ctl.o" > "$T/ctl.txt" && bad "checker control" || ok "control: checker rejects plain object ($(tail -1 "$T/ctl.txt" | grep -o '[0-9]* problems'))"
done; done
exit $fail
