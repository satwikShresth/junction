// shm_test.c - checks the System V shared memory calls PostgreSQL's
// EXEC_BACKEND mode relies on, across two processes created with
// posix_spawn (fork is not available under Junction).
//
//   parent: shmget(IPC_CREAT|IPC_EXCL) -> shmat -> write -> spawn child
//   child:  shmget(key, 0, 0) -> shmat(at the parent's address) -> check,
//           write back, report nattch -> shmdt
//   parent: check child's write, IPC_STAT nattch, IPC_RMID, re-shmget fails
//
// build: gcc -O2 -o shm_test shm_test.c     run: ./shm_test

#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ipc.h>
#include <sys/shm.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
static int failures;

#define CHECK(cond, ...)                         \
  do {                                           \
    int ok_ = (cond);                            \
    printf("  %-4s ", ok_ ? "ok" : "FAIL");      \
    printf(__VA_ARGS__);                         \
    printf("\n");                                \
    if (!ok_) failures++;                        \
  } while (0)

static int child(key_t key, void *addr) {
  printf("child pid %d:\n", getpid());
  int id = shmget(key, 0, 0);
  CHECK(id >= 0, "shmget(key) finds the segment (id %d)", id);
  volatile long *p = shmat(id, addr, 0);
  CHECK(p == addr, "shmat at the parent's address %p (got %p)", addr,
        (void *)p);
  if (p != addr) return 1;
  CHECK(p[0] == 0x1234, "sees the parent's write (0x%lx)", p[0]);
  p[1] = 0x5678;
  struct shmid_ds ds;
  CHECK(shmctl(id, IPC_STAT, &ds) == 0 && ds.shm_nattch == 2,
        "IPC_STAT nattch == 2 while both attached (%lu)", ds.shm_nattch);
  CHECK(shmdt((void *)p) == 0, "shmdt");
  return failures ? 1 : 0;
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (argc == 4 && strcmp(argv[1], "child") == 0)
    return child((key_t)strtol(argv[2], NULL, 0),
                 (void *)strtoul(argv[3], NULL, 0));

  key_t key = 0x5ee00000 + (getpid() & 0xffff);
  size_t size = 64ul << 20;
  printf("parent pid %d:\n", getpid());
  int id = shmget(key, size, IPC_CREAT | IPC_EXCL | 0600);
  CHECK(id >= 0, "shmget create 64 MiB (id %d, errno %d)", id, id < 0 ? errno : 0);
  if (id < 0) return 1;
  CHECK(shmget(key, size, IPC_CREAT | IPC_EXCL | 0600) < 0 && errno == EEXIST,
        "second IPC_EXCL create fails with EEXIST");
  CHECK(shmget(key, size * 2, 0) < 0 && errno == EINVAL,
        "lookup with a larger size fails with EINVAL");

  volatile long *p = shmat(id, NULL, 0);
  CHECK(p != (void *)-1, "shmat at %p", (void *)p);
  memset((void *)p, 0, size);  // touch all of it
  p[0] = 0x1234;

  char keybuf[32], addrbuf[32];
  snprintf(keybuf, sizeof(keybuf), "%d", key);
  snprintf(addrbuf, sizeof(addrbuf), "%p", (void *)p);
  char *cargv[] = {argv[0], "child", keybuf, addrbuf, NULL};
  pid_t pid;
  int rc = posix_spawn(&pid, "/proc/self/exe", NULL, NULL, cargv, environ);
  if (rc) rc = posix_spawn(&pid, argv[0], NULL, NULL, cargv, environ);
  CHECK(rc == 0, "posix_spawn child (%s)", strerror(rc));
  int status = 0;
  waitpid(pid, &status, 0);
  printf("parent:\n");
  CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "child exited 0");
  CHECK(p[1] == 0x5678, "sees the child's write (0x%lx)", p[1]);

  struct shmid_ds ds;
  CHECK(shmctl(id, IPC_STAT, &ds) == 0 && ds.shm_nattch == 1 &&
            ds.shm_segsz == size && (ds.shm_perm.mode & 0777) == 0600,
        "IPC_STAT: nattch 1, size, mode 0600 (nattch %lu)", ds.shm_nattch);
  CHECK(shmctl(id, IPC_RMID, NULL) == 0, "IPC_RMID");
  CHECK(shmget(key, 0, 0) < 0 && errno == ENOENT,
        "key is gone after IPC_RMID (ENOENT)");
  CHECK(p[0] == 0x1234, "still readable while attached after IPC_RMID");
  CHECK(shmdt((void *)p) == 0, "shmdt");
  CHECK(shmctl(id, IPC_STAT, &ds) < 0 && errno == EINVAL,
        "segment destroyed after last detach (EINVAL)");

  printf("%s\n", failures ? "SOME CHECKS FAILED" : "ALL CHECKS PASSED");
  return failures ? 1 : 0;
}
