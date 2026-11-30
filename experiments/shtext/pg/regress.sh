#!/bin/bash
# Runs Postgres's core regression tests (make installcheck) against an
# installed build, on a private server reachable only through a Unix socket.
#   pg/regress.sh PREFIX SRC OUTDIR [make target, default installcheck]
# Env: PGPORT (5440), PGOPTS (extra server options), DIRS (test directories,
# default src/test/regress; e.g. "src/pl contrib"). SHTEXT and SHTEXT_POISON
# are passed on to the server (shtext_rt.c).
set -e
PREFIX=${1:?usage: pg/regress.sh PREFIX SRC OUTDIR} SRC=${2:?} OUT=${3:?}
TARGET=${4:-installcheck}
export PGPORT=${PGPORT:-5440} PGHOST=$OUT/sock PGUSER=postgres
rm -rf "$OUT"; mkdir -p "$OUT/sock"
export PATH=$PREFIX/bin:$PATH
"$PREFIX/bin/initdb" -D "$OUT/data" -U postgres --locale=C -E UTF8 > "$OUT/initdb.log" 2>&1 ||
  { echo "initdb failed:"; tail -15 "$OUT/initdb.log"; exit 1; }
"$PREFIX/bin/pg_ctl" -D "$OUT/data" -l "$OUT/server.log" -w start \
  -o "-k $OUT/sock -c listen_addresses='' $PGOPTS" > "$OUT/start.log" 2>&1 ||
  { echo "server did not start:"; tail -15 "$OUT/server.log"; exit 1; }
trap '"$PREFIX/bin/pg_ctl" -D "$OUT/data" -m fast -w stop > /dev/null 2>&1 || true' EXIT
"$PREFIX/bin/psql" -Atc "select version()" postgres | cut -c1-40
echo "server binary: $(readlink -f /proc/"$(head -1 "$OUT/data/postmaster.pid")"/exe)"
rc=0
: > "$OUT/regress.log"
for d in ${DIRS:-src/test/regress}; do
  make -k -C "$SRC/$d" "$TARGET" >> "$OUT/regress.log" 2>&1 || rc=$?
done
grep -E "^# (All|[0-9]+ of)|^ok|^not ok|tests (passed|failed)" "$OUT/regress.log" |
  awk '/^ok/{o++} /^not ok/{n++; print} /^#/{print} END{print "ok=" o+0 " not_ok=" n+0}'
echo "make exit=$rc; crashes in server log: $(grep -cE 'was terminated by signal|PANIC|could not reattach' "$OUT/server.log" || true)"
[ -f "$SRC/src/test/regress/regression.diffs" ] && cp "$SRC/src/test/regress/regression.diffs" "$OUT/" || true
exit $rc
