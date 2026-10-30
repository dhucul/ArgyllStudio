#ifndef CARGYLLPTY_H
#define CARGYLLPTY_H
#include <sys/types.h>
pid_t argyll_spawn(const char *path, char *const argv[], const char *cwd, int *master);
int argyll_wait(pid_t pid);
void argyll_signal(pid_t pid, int signal_number);
#endif
