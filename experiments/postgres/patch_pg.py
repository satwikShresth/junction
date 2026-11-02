#!/usr/bin/env python3
"""Patches PostgreSQL's EXEC_BACKEND internal_forkexec to use posix_spawn."""
import sys

path = sys.argv[1] + "/src/backend/postmaster/postmaster.c"
s = open(path).read()

old = """	/* Fire off execv in child */
	if ((pid = fork_process()) == 0)
	{
		if (execv(postgres_exec_path, argv) < 0)
		{
			ereport(LOG,
					(errmsg("could not execute server process \\"%s\\": %m",
							postgres_exec_path)));
			/* We're already in the child process here, can't return */
			exit(1);
		}
	}

	return pid;					/* Parent returns pid, or -1 on fork failure */
}"""

new = """	/*
	 * Start the child with posix_spawn() instead of fork() + execv().  The
	 * child exec's right away anyway, and posix_spawn() also works where
	 * fork() does not (e.g. the Junction library OS, which only supports
	 * vfork-style process creation).  As in fork_process(), flush stdio and
	 * start the child with signals blocked so it can install its handlers
	 * before unblocking.
	 */
	{
		sigset_t	save_mask;
		int			rc;

		fflush(NULL);
		sigprocmask(SIG_SETMASK, &BlockSig, &save_mask);
		rc = posix_spawn(&pid, postgres_exec_path, NULL, NULL, argv, environ);
		sigprocmask(SIG_SETMASK, &save_mask, NULL);
		if (rc != 0)
		{
			errno = rc;
			ereport(LOG,
					(errmsg("could not execute server process \\"%s\\": %m",
							postgres_exec_path)));
			return -1;
		}
	}

	return pid;					/* Parent returns pid, or -1 on failure */
}"""

if new in s:
    print("already patched")
    sys.exit(0)
assert s.count(old) == 1, "internal_forkexec body not found"
s = s.replace(old, new)

inc = "#include <unistd.h>\n"
assert inc in s
s = s.replace(inc, inc + "#include <spawn.h>\n", 1)
open(path, "w").write(s)
print("patched", path)
