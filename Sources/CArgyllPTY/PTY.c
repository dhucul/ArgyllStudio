#include "CArgyllPTY.h"
#include <util.h>
#include <unistd.h>
#include <termios.h>
#include <sys/wait.h>
#include <signal.h>
#include <fcntl.h>
#include <errno.h>

pid_t argyll_spawn(const char *path, char *const argv[], const char *cwd, int *master) {
    // forkpty gives Argyll a controlling terminal, including /dev/tty and key input.
    // All arguments are allocated by the caller before the fork. No shell is used.
    pid_t pid = forkpty(master, NULL, NULL, NULL);
    if (pid == 0) {
        if (chdir(cwd) != 0) {
            const char message[] = "Cannot enter working directory\r\n";
            write(STDERR_FILENO, message, sizeof(message) - 1);
            _exit(126);
        }
        execv(path, argv);
        const char message[] = "Cannot execute Argyll tool\r\n";
        write(STDERR_FILENO, message, sizeof(message) - 1);
        _exit(127);
    }
    if (pid > 0) {
        fcntl(*master, F_SETFD, FD_CLOEXEC);
        struct termios term;
        if (tcgetattr(*master, &term) == 0) {
            term.c_lflag &= ~ECHO;
            tcsetattr(*master, TCSANOW, &term);
        }
    }
    return pid;
}

int argyll_wait(pid_t pid) {
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) { if (errno != EINTR) return 255; }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 255;
}

void argyll_signal(pid_t pid, int signal_number) {
    // forkpty creates a new session/process group. Include any child processes.
    if (pid > 0) kill(-pid, signal_number);
}
