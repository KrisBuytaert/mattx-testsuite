/* shmdt.c -- shmdt() of an ordinary process must succeed (mattx#84: EINVAL on a node with MattX loaded).
 * usage: shmdt [touch 0|1] [delay_s]   exit 0 = shmdt ok, 1 = shmdt failed, 2 = setup failed */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/ipc.h>
#include <sys/shm.h>
int main(int argc,char**argv){
  int touch = argc>1?atoi(argv[1]):1, delay = argc>2?atoi(argv[2]):0;
  int id=shmget(0x4D415499,4096,IPC_CREAT|0666); if(id<0){perror("shmget");return 2;}
  char*p=shmat(id,NULL,0); if(p==(char*)-1){perror("shmat");return 2;}
  if(touch) strcpy(p,"hello");
  if(delay) sleep(delay);
  int r=shmdt(p); printf("touch=%d delay=%d shmdt=%d errno=%d (%s)\n",touch,delay,r,r?errno:0,r?strerror(errno):"ok");
  shmctl(id,IPC_RMID,NULL); return r?1:0; }
