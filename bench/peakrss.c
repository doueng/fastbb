// peakrss: run a command, then print its wall time and peak RSS.
// Output, on stderr, one EDN map: {:wall-us N :maxrss-kb N :exit N}.
// Used by bench/run.clj so budgets need no GNU time.
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static long long now_us(void) {
    struct timespec t;
    int rc = clock_gettime(CLOCK_MONOTONIC, &t);
    assert(rc == 0);
    return (long long)t.tv_sec * 1000000LL + t.tv_nsec / 1000;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: peakrss CMD [ARG...]\n");
        return 2;
    }
    long long start = now_us();
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        execvp(argv[1], argv + 1);
        perror("execvp");
        _exit(127);
    }
    int status = 0;
    struct rusage ru;
    pid_t got = wait4(pid, &status, 0, &ru);
    assert(got == pid);
    long long wall = now_us() - start;
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    fprintf(stderr, "{:wall-us %lld :maxrss-kb %ld :exit %d}\n", wall, ru.ru_maxrss, code);
    return code;
}
