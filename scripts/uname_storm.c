// uname_storm: two non-leader threads call uname() back to back (no sleep) so that a migration or
// recall nearly always catches one in flight. Prints "ok N" per 500 successes and "ERR errno" per
// failure. Used by test-uname-storm.sh to force the interrupted (-EINTR / -ERESTARTSYS) path of the
// ticketed uname() proxy (mattx#92) with a fast migrate/recall ping-pong.
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/utsname.h>
#include <unistd.h>

static volatile long total_ok;

static void *worker(void *arg) {
    (void)arg;
    for (;;) {
        struct utsname u;
        if (uname(&u) < 0) { printf("ERR %d (%s)\n", errno, strerror(errno)); fflush(stdout); usleep(1000); }
        else if (__sync_add_and_fetch(&total_ok, 1) % 500 == 0) { printf("ok %ld\n", total_ok); fflush(stdout); }
    }
    return NULL;
}

int main(int argc, char **argv) {
    int total = argc > 1 ? atoi(argv[1]) : 600;
    pthread_t t[2];
    for (int i = 0; i < 2; i++) pthread_create(&t[i], NULL, worker, NULL);
    printf("uname_storm pid=%d started\n", getpid()); fflush(stdout);
    for (int i = 0; i < total; i++) sleep(1);   // loop of short sleeps (clock_nanosleep restart, mattx#93)
    return 0;
}
