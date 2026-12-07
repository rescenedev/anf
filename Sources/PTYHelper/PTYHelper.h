#pragma once
#include <stdint.h>
#include <sys/types.h>

/// Spawns a child process with a PTY as its controlling terminal.
/// Returns the master fd on success, -1 on error. The master is returned
/// close-on-exec and non-blocking; the child inherits only its tty on 0/1/2.
/// `pid_out` receives the child PID.
int pty_spawn(const char *executable,
              char *const argv[],
              char *const envp[],
              const char *cwd,       /* may be NULL */
              unsigned short cols,
              unsigned short rows,
              pid_t *pid_out);

/// Blocks until `pid` has exited WITHOUT reaping it: the zombie keeps the pid
/// reserved, so the caller can take its own lock before `pty_reap` and no
/// signal can ever be sent to a recycled pid.
void pty_wait_exit(pid_t pid);

/// Reaps `pid` — returns its exit code (or -1 if signalled / not our child).
int pty_reap(pid_t pid);
