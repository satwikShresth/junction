#!/bin/bash
# Runs Postgres's regression tests against a server on Junction. The client
# runs on the same machine (some tests share files with the server), over
# Junction's TAP network.
#   pg/regress_junction.sh PREFIX SRC OUTDIR "ENV..."
# ENV: settings for Postgres, e.g. "SHTEXT=tree SHTEXT_POISON=1".
# Env: DIRS (default "src/test/regress src/pl contrib"), KTHREADS (7).
# Writes OUTDIR/results.txt: one "ok|not ok DIR TEST" line per test.
set -e
PREFIX=${1:?usage: pg/regress_junction.sh PREFIX SRC OUTDIR "ENV..."} SRC=${2:?} OUT=${3:?} PENV=$4
DIRS=${DIRS:-src/test/regress src/pl contrib}
KTHREADS=${KTHREADS:-7}
HERE=$(cd "$(dirname "$0")" && pwd)
SERVER=$HERE/../../postgres/server.sh
JR=/local/junction/build/junction/junction_run
CFG=$OUT/junction.config
sudo rm -rf "$OUT"; mkdir -p "$OUT"
"$PREFIX/bin/initdb" -D "$OUT/data" -U postgres --locale=C -E UTF8 > "$OUT/initdb.log" 2>&1
echo "host all all 192.168.127.0/24 trust" >> "$OUT/data/pg_hba.conf"
cat > "$CFG" <<CONF
host_addr 192.168.127.7
host_netmask 255.255.255.0
host_gateway 192.168.127.1
runtime_kthreads $KTHREADS
runtime_spinning_kthreads 0
runtime_guaranteed_kthreads 0
runtime_priority lc
runtime_quantum_us 0
CONF
CORES=0-7 IOK_SIBLING=16 "$SERVER" nic tap
stop() {
  sudo pkill -INT -f "[j]unction_run $CFG" || true
  for _ in $(seq 60); do pgrep -f "[j]unction_run $CFG" > /dev/null || break; sleep 0.5; done
  sudo pkill -KILL -f "[j]unction_run $CFG" || true
  "$SERVER" nic linux
  sudo chown -R "$(id -u):$(id -g)" "$OUT"
}
trap stop EXIT
# dblink and postgres_fdw connect back to the server as $PGUSER, which a
# native server inherits from pg/regress.sh. Junction doesn't pass it on.
jenv=(-E PGUSER=postgres)
: > "$OUT/server.log"
for v in $PENV; do jenv+=(-E "$v"); done
sudo -E nohup $JR "$CFG" -u "$(id -u)" -g "$(id -g)" "${jenv[@]}" -- \
  "$PREFIX/bin/postgres" -D "$OUT/data" -p 5433 -c shared_memory_type=sysv \
  -c dynamic_shared_memory_type=sysv -c "listen_addresses=*" -k /tmp \
  > "$OUT/server.log" 2>&1 < /dev/null &
for _ in $(seq 120); do
  grep -aq "ready to accept connections" "$OUT/server.log" && break
  sleep 0.5
done
export PGHOST=192.168.127.7 PGPORT=5433 PGUSER=postgres PATH=$PREFIX/bin:$PATH
psql -Atc "select version()" postgres | cut -c1-30
for d in $DIRS; do
  log=$OUT/$(echo "$d" | tr / _).log
  timeout 900 make -k -C "$SRC/$d" installcheck > "$log" 2>&1 || true
  awk -v top="$d" '
    /^make.*Entering directory/ { split($0, q, "\x27"); dir = q[2]; sub(/.*postgres-shtext\//, "", dir) }
    /^(ok|not ok) / { r = ($1 == "ok") ? "ok" : "not ok"; i = (r == "ok") ? 4 : 5
                      print r, (top == "src/test/regress" ? top : dir), $i }' "$log" >> "$OUT/results.txt"
  echo "$d: $(grep -c '^ok' "$log" || true) ok, $(grep -c '^not ok' "$log" || true) not ok"
done
echo "server crashes: $(grep -acE 'was terminated by signal|PANIC|shtext:' "$OUT/server.log" || true)"
grep -a "^not ok" "$OUT/results.txt" || true
