// uname_threads: a NON-LEADER thread calls uname() in a loop (10x a second) and the main thread
// sleeps. Prints "ok N" per 10 successful calls and "ERR errno" for each failure. Regression test
// for mattx#88: uname() from a non-leader thread was sabotaged by the entry hook but never proxied
// (-EFAULT for ever), and a recall that caught a proxied uname in flight leaked the -EFAULT.
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/utsname.h>
#include <unistd.h>

static void *worker(void *arg) {
    (void)arg;
    int n = 0;
    for (;;) {
        struct utsname u;
        if (uname(&u) < 0) { printf("ERR %d (%s)\n", errno, strerror(errno)); fflush(stdout); }
        else if (++n % 10 == 0) { printf("ok %d %s\n", n, u.nodename); fflush(stdout); }
        usleep(100000);
    }
    return NULL;
}

int main(int argc, char **argv) {
    int total = argc > 1 ? atoi(argv[1]) : 120;
    pthread_t t;
    pthread_create(&t, NULL, worker, NULL);
    printf("uname_threads pid=%d started\n", getpid()); fflush(stdout);
    // not one long sleep(): a restarted clock_nanosleep across nodes can return early (separate issue)
    for (int i = 0; i < total; i++) sleep(1);
    return 0;
}
