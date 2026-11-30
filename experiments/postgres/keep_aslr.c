// LD_PRELOAD shim: keeps address randomisation on for EXEC_BACKEND Postgres.
//
// pg_ctl turns ASLR off with personality(ADDR_NO_RANDOMIZE) so every
// re-exec'd backend runs at the same addresses. Ignoring that call gives each
// backend its own code addresses, as each uProc has in Junction, with
// everything else about Linux unchanged (aslr_matrix.sh).
//
// Build: gcc -O2 -shared -fPIC -o keep_aslr.so keep_aslr.c
int personality(unsigned long persona) {
  (void)persona;
  return 0;
}
