#include "PTYHelper.h"
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <util.h>        /* openpty */
#include <sys/ioctl.h>
#include <termios.h>
#include <sys/wait.h>
#include <sys/resource.h>
#include <fcntl.h>
#include <errno.h>

/* Upper bound for the child's close-everything sweep. RLIMIT_NOFILE can be
 * "unlimited"; the kernel's per-process ceiling is OPEN_MAX-ish, so clamp
 * rather than loop over billions of descriptors between fork and exec. */
#define PTY_MAX_FD_SWEEP 10240

static int fd_sweep_limit(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0 || rl.rlim_cur == RLIM_INFINITY
        || rl.rlim_cur > PTY_MAX_FD_SWEEP) {
        return PTY_MAX_FD_SWEEP;
    }
    return (int)rl.rlim_cur;
}

int pty_spawn(const char *executable,
              char *const argv[],
              char *const envp[],
              const char *cwd,
              unsigned short cols,
              unsigned short rows,
              pid_t *pid_out)
{
    int master = -1, slave = -1;
    struct winsize ws = { .ws_row = rows, .ws_col = cols };
    if (openpty(&master, &slave, NULL, NULL, &ws) != 0) return -1;

    /* Close-on-exec: without it every later child of the app (the next
     * terminal's shell, fd/rg/ssh helpers) inherits this master, and closing
     * our copy then never hangs up this terminal's shell. */
    fcntl(master, F_SETFD, FD_CLOEXEC);

    /* Computed before fork: getrlimit is not on the async-signal-safe list. */
    int max_fd = fd_sweep_limit();

    pid_t pid = fork();
    if (pid < 0) { close(master); close(slave); return -1; }

    if (pid == 0) {
        /* Child: become a new session so we can take the PTY as ctty */
        setsid();
        ioctl(slave, TIOCSCTTY, 0);
        dup2(slave, STDIN_FILENO);
        dup2(slave, STDOUT_FILENO);
        dup2(slave, STDERR_FILENO);
        /* Drop every other descriptor the app had open (the slave and master
         * originals, plus any socket or file not marked close-on-exec): the
         * shell must hold nothing but its tty on 0/1/2. */
        for (int fd = STDERR_FILENO + 1; fd < max_fd; fd++) close(fd);
        if (cwd) chdir(cwd);
        execve(executable, argv, envp);
        _exit(127);
    }

    /* Parent */
    close(slave);
    /* Non-blocking master: the app reads and writes it from dispatch sources
     * and must never park a thread on a child that stopped reading. This flag
     * lives on the master's open file description only — the child's slave
     * side stays blocking as shells expect. */
    int fl = fcntl(master, F_GETFL);
    if (fl >= 0) fcntl(master, F_SETFL, fl | O_NONBLOCK);
    *pid_out = pid;
    return master;
}

void pty_wait_exit(pid_t pid) {
    siginfo_t info;
    while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) != 0) {
        if (errno != EINTR) return;   /* ECHILD etc: nothing left to wait for */
    }
}

int pty_reap(pid_t pid) {
    int status = 0;
    pid_t r;
    do { r = waitpid(pid, &status, 0); } while (r < 0 && errno == EINTR);
    if (r < 0) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
