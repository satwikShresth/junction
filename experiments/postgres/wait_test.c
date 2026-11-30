// Checks that waitpid reports signal deaths (WIFSIGNALED/WTERMSIG) and exit
// codes (masked to 8 bits) as Linux does. Run natively and under Junction.
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static int check(const char *what, char *const argv[], int want_sig,
                 int want_code) {
  pid_t pid;
  if (posix_spawn(&pid, "/proc/self/exe", NULL, NULL, argv, environ)) {
    perror("posix_spawn");
    return 1;
  }
  int st;
  waitpid(pid, &st, 0);
  int ok = want_sig ? (WIFSIGNALED(st) && WTERMSIG(st) == want_sig)
                    : (WIFEXITED(st) && WEXITSTATUS(st) == want_code);
  printf("  %-4s %-28s status=0x%x signaled=%d sig=%d exited=%d code=%d\n",
         ok ? "ok" : "FAIL", what, st, WIFSIGNALED(st),
         WIFSIGNALED(st) ? WTERMSIG(st) : 0, WIFEXITED(st),
         WIFEXITED(st) ? WEXITSTATUS(st) : 0);
  return !ok;
}

int main(int argc, char **argv) {
  if (argc > 1) {
    if (!strcmp(argv[1], "term")) raise(SIGTERM);
    if (!strcmp(argv[1], "kill")) kill(getpid(), SIGKILL);
    if (!strcmp(argv[1], "segv")) *(volatile int *)0 = 1;
    if (!strcmp(argv[1], "exit")) exit(atoi(argv[2]));
    pause();
    return 0;
  }
  int f = 0;
  f += check("raise(SIGTERM)", (char *[]){argv[0], "term", NULL}, SIGTERM, 0);
  f += check("kill(self, SIGKILL)", (char *[]){argv[0], "kill", NULL}, SIGKILL, 0);
  f += check("NULL dereference", (char *[]){argv[0], "segv", NULL}, SIGSEGV, 0);
  f += check("exit(3)", (char *[]){argv[0], "exit", "3", NULL}, 0, 3);
  f += check("exit(256+7) -> 7", (char *[]){argv[0], "exit", "263", NULL}, 0, 7);
  printf("%s\n", f ? "FAILED" : "all passed");
  return f;
}
