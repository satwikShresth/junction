#!/bin/bash
# Installs a Postgres built with the rewritten server (pg/link.sh).
#   pg/modules.sh SRC WORK PLAIN PREFIX
# Copies the PLAIN install to PREFIX, replaces the server, rebuilds every
# server module (in SRC) for it, and checks all installed and test modules.
# libpq, which some modules load, defines names that the server also exports
# (e.g. pg_char_to_encoding), so its own calls would reach the server's
# private code. PREFIX gets a libpq linked with -Bsymbolic, and the modules
# are linked to load it from there. SRC's and PLAIN's libpq stay ordinary.
set -e
SRC=${1:?usage: pg/modules.sh SRC WORK PLAIN PREFIX} WORK=${2:?} PLAIN=${3:?} PREFIX=${4:?}
cd "$(dirname "$0")/.."
H=$PWD
[ -e "$PREFIX" ] && { echo "$PREFIX exists" >&2; exit 1; }
cp -a "$PLAIN" "$PREFIX"
cp "$WORK/postgres" "$PREFIX/bin/postgres"
PKGLIB=$("$PREFIX/bin/pg_config" --pkglibdir)
[[ $PKGLIB == "$PREFIX"/* ]] || { echo "unexpected module directory $PKGLIB" >&2; exit 1; }
export SHTEXT_SERVER=$WORK/postgres
# Every directory under these that has -fPIC objects is a module (libpq and
# ecpg, under src/interfaces, are client libraries and don't use the server).
cd "$SRC"
mapfile -t dirs < <(find src/backend src/pl src/test/regress contrib -name '*.shmod.s' -printf '%h\n' | sort -u)
echo "module directories: ${#dirs[@]}"
for d in "${dirs[@]}"; do
  find "$d" -maxdepth 1 -name '*.shmod.s' | while read -r s; do rm -f "${s%.shmod.s}"; done
  find "$d" -maxdepth 1 -name '*.so' -delete
  make -s -C "$d" -j"$(nproc)" rpathdir="$PREFIX/lib" all > "$WORK/make-module.log" 2>&1 || { echo "failed: $d"; tail -8 "$WORK/make-module.log"; exit 1; }
done
# Put the rebuilt modules in PREFIX under the same names.
for so in $(find src/backend src/pl contrib -name '*.so' -type f); do
  if [ -f "$PKGLIB/$(basename "$so")" ]; then cp "$so" "$PKGLIB/"; fi
done
# libpq: link a -Bsymbolic version, install it, then restore the ordinary one.
L=src/interfaces/libpq
relink() { rm -f $L/libpq.so*; env -u SHTEXT_SERVER "$@" make -s -C $L all >> "$WORK/make-libpq.log" 2>&1; }
relink SHTEXT_BSYMBOLIC=1
real=$(readlink -f "$PREFIX/lib/libpq.so")
cp "$L/$(basename "$real")" "$real"
relink
cd "$H"
mapfile -t mods < <(find "$PKGLIB" -name '*.so' -type f; find "$SRC/src/test/regress" -maxdepth 1 -name '*.so')
python3 shtext.py checkmod "$WORK/postgres" "${mods[@]}"
python3 shtext.py checklib "$WORK/postgres" "$PREFIX/bin/postgres" "${mods[@]}"
