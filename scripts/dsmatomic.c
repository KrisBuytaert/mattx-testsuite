/* dsmatomic.c -- cross-node atomics on DSM pages (mattx#72: lost fetch_add / non-exclusive CAS?)
 *
 * usage: dsmatomic <xadd|cas|lock|lock1> <workers> <dur_s> <wait_s> [delay_us]
 * A SysV segment (key 0x4D415458) is shared by <workers> forked processes. Each sleeps <wait_s> seconds (the window
 * in which the test script migrates some of them to another node), then runs for <dur_s> seconds (optionally
 * sleeping <delay_us> between operations) and counts its successful operations:
 *   xadd  : __sync_fetch_and_add(&counter,1)                    counter must equal sum(ops)
 *   cas   : ring of 1024 slots; read slot, CAS(slot, v, v+1)   sum of all slot values must equal sum(wins)
 *           (two workers both "winning" the same v -> sum(wins) > sum(slots): a non-exclusive CAS)
 *   lock  : CAS spinlock on page 0, plain counter++ in the section on page 1   counter must equal sum(ops)
 *   lock1 : the same with lock word and counter on one page
 * Output: "WORKER <id> node=<host> pid=<pid> ops=<n> wins=<n> secs=<s>" per worker, then the manager prints
 * "RESULT mode=... got=<counter or slot sum>"; the test script compares it with the sum over the WORKER lines.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ipc.h>
#include <sys/shm.h>
#include <sys/wait.h>
#include <sys/time.h>

#define SHM_KEY 0x4D415458
#define PAGE 4096
#define NSLOTS 1024

struct page0 { volatile unsigned long counter; volatile int lock; char pad[PAGE - 16]; };
static volatile int *slots;                       /* pages 2.. : claim slots */
static struct page0 *p0;
static volatile unsigned long *data1;             /* plain counter for the lock modes */

static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }

int main(int argc, char **argv)
{
    if (argc < 5) { fprintf(stderr, "usage: %s xadd|cas|lock|lock1 workers dur_s wait_s [delay_us]\n", argv[0]); return 2; }
    const char *mode = argv[1];
    int nw = atoi(argv[2]); int dur = atoi(argv[3]); int wait_s = atoi(argv[4]); int delay_us = argc > 5 ? atoi(argv[5]) : 0;
    int is_cas = !strcmp(mode, "cas"), is_x = !strcmp(mode, "xadd"), is_lock = !strcmp(mode, "lock"), is_l1 = !strcmp(mode, "lock1");
    if (!is_cas && !is_x && !is_lock && !is_l1) { fprintf(stderr, "bad mode\n"); return 2; }
    size_t slot_bytes = is_cas ? NSLOTS * sizeof(int) : 0;
    size_t size = 2 * PAGE + ((slot_bytes + PAGE - 1) / PAGE) * PAGE + PAGE;
    int shmid = shmget(SHM_KEY, size, IPC_CREAT | IPC_EXCL | 0666);
    if (shmid < 0) { perror("shmget"); return 2; }
    char *base = shmat(shmid, NULL, 0);
    if (base == (char *)-1) { perror("shmat"); shmctl(shmid, IPC_RMID, NULL); return 2; }
    memset(base, 0, size);
    p0 = (struct page0 *)base;
    data1 = is_l1 ? (volatile unsigned long *)&p0->pad[64] : (volatile unsigned long *)(base + PAGE);
    slots = (volatile int *)(base + 2 * PAGE);
    setvbuf(stdout, NULL, _IOLBF, 0);

    char host[64]; gethostname(host, sizeof host);
    for (int i = 1; i <= nw; i++) {
        pid_t pid = fork();
        if (pid < 0) { perror("fork"); return 2; }
        if (pid == 0) {
            sleep(wait_s);
            double t0 = now(); long ops = 0, wins = 0; long c = i * 97;
            while (now() - t0 < dur) {
                if (is_x) {
                    __sync_fetch_and_add(&p0->counter, 1); ops++;
                } else if (is_cas) {
                    int v = slots[c % NSLOTS];
                    ops++;
                    if (__sync_bool_compare_and_swap(&slots[c % NSLOTS], v, v + 1)) wins++;
                    c++;
                } else {
                    while (!__sync_bool_compare_and_swap(&p0->lock, 0, i)) usleep(0);
                    *data1 = *data1 + 1;                 /* plain read-modify-write inside the lock */
                    __sync_synchronize();
                    __sync_lock_release(&p0->lock);
                    ops++;
                }
                if (delay_us) usleep(delay_us);
            }
            char h[64]; gethostname(h, sizeof h);
            printf("WORKER %d node=%s pid=%d ops=%ld wins=%ld secs=%.2f\n", i, h, getpid(), ops, wins, now() - t0);
            _exit(0);
        }
        usleep(300000);
    }
    int st, bad = 0;
    while (wait(&st) > 0) if (!WIFEXITED(st) || WEXITSTATUS(st)) bad++;
    unsigned long got = 0;
    if (is_x) got = p0->counter;
    else if (is_lock || is_l1) got = *data1;
    else for (long c = 0; c < NSLOTS; c++) got += (unsigned)slots[c];
    printf("RESULT mode=%s manager=%s got=%lu bad_workers=%d\n", mode, host, got, bad);
    shmctl(shmid, IPC_RMID, NULL);
    return 0;
}
