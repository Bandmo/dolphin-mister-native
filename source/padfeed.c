#define _GNU_SOURCE
// Feeds MiSTer controllers and keyboards (/dev/input/event*) to Dolphin's "Pipes" input.
// Usage: padfeed <fifo> <dolphin pid>
//        padfeed --run <program> [args...]   (runs it on all processor cores)
// Start + Select on one pad, or Esc on a keyboard, held for two seconds asks Dolphin to quit.
#include <dirent.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define MAX_DEVS 24
struct dev { int fd, num, is_pad, start, select, esc; char name[64]; struct input_absinfo abs[ABS_CNT]; };
static struct dev devs[MAX_DEVS];
static int ndevs, out;
static double stick[2][2] = {{.5, .5}, {.5, .5}};

static void say(const char *fmt, ...)
{
  char b[96];
  va_list a;
  va_start(a, fmt);
  int n = vsnprintf(b, sizeof b, fmt, a);
  va_end(a);
  if (write(out, b, n) != n) { /* pipe full: the next change corrects it */ }
}

static void button(const char *name, int down) { say("%s %s\n", down ? "PRESS" : "RELEASE", name); }

// Loading a core restarts MiSTer's menu program, which then keeps every pad and keyboard to itself, and it still
// does while the launcher has it paused. This borrows its open file for the device and lets the device go. (A pad
// plugged in later is free: the paused program never gets to take it.)
static void let_go(int fd, int num, const char *name)
{
  if (ioctl(fd, EVIOCGRAB, 1) == 0) { ioctl(fd, EVIOCGRAB, 0); return; }  // nobody holds it
  char dev[32], path[300], link[64];
  snprintf(dev, sizeof dev, "/dev/input/event%d", num);
  DIR *procs = opendir("/proc");
  struct dirent *p, *f;
  while (procs && (p = readdir(procs)))
  {
    int pid = atoi(p->d_name);
    if (pid <= 0) continue;
    char comm[32] = "";
    snprintf(path, sizeof path, "/proc/%d/comm", pid);
    int c = open(path, O_RDONLY | O_CLOEXEC);
    if (c < 0) continue;
    if (read(c, comm, sizeof comm - 1) < 0) comm[0] = 0;
    close(c);
    if (strncmp(comm, "MiSTer", 6)) continue;
    int pidfd = syscall(SYS_pidfd_open, pid, 0);
    if (pidfd < 0) continue;
    snprintf(path, sizeof path, "/proc/%d/fd", pid);
    DIR *fds = opendir(path);
    while (fds && (f = readdir(fds)))
    {
      snprintf(path, sizeof path, "/proc/%d/fd/%s", pid, f->d_name);
      ssize_t n = readlink(path, link, sizeof link - 1);
      if (n < 0) continue;
      link[n] = 0;
      if (strcmp(link, dev)) continue;
      int copy = syscall(SYS_pidfd_getfd, pidfd, atoi(f->d_name), 0);
      if (copy < 0) continue;
      if (ioctl(copy, EVIOCGRAB, 0) == 0) fprintf(stderr, "INPUT %s: MiSTer's menu had it, released\n", name);
      close(copy);
    }
    if (fds) closedir(fds);
    close(pidfd);
  }
  if (procs) closedir(procs);
}

static void scan(void)
{
  DIR *d = opendir("/dev/input");
  struct dirent *e;
  while (d && (e = readdir(d)) && ndevs < MAX_DEVS)
  {
    int num, known = 0;
    if (sscanf(e->d_name, "event%d", &num) != 1) continue;
    for (int i = 0; i < ndevs; i++) known |= devs[i].num == num;
    if (known) continue;
    char path[64], name[128] = "?";
    snprintf(path, sizeof path, "/dev/input/event%d", num);
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) continue;
    unsigned char keys[KEY_CNT / 8 + 1] = {0};
    ioctl(fd, EVIOCGBIT(EV_KEY, sizeof keys), keys);
    ioctl(fd, EVIOCGNAME(sizeof name), name);
    struct dev *v = &devs[ndevs];
    memset(v, 0, sizeof *v);
    v->is_pad = keys[BTN_SOUTH / 8] >> (BTN_SOUTH % 8) & 1 || keys[BTN_TRIGGER / 8] >> (BTN_TRIGGER % 8) & 1;
    if (!v->is_pad && !(keys[KEY_ENTER / 8] >> (KEY_ENTER % 8) & 1)) { close(fd); continue; }
    for (int i = 0; i < ABS_CNT; i++) ioctl(fd, EVIOCGABS(i), &v->abs[i]);
    snprintf(v->name, sizeof v->name, "%s", name);
    v->fd = fd; v->num = num; ndevs++;
    fprintf(stderr, "INPUT %s: %s\n", v->is_pad ? "pad" : "keyboard", name);
  }
  if (d) closedir(d);
  for (int i = 0; i < ndevs; i++) let_go(devs[i].fd, devs[i].num, devs[i].name);
}

static void key(struct dev *v, int code, int down)
{
  switch (code)
  {
  case BTN_SOUTH: case BTN_TRIGGER: case KEY_X: case KEY_ENTER: button("A", down); break;
  case BTN_EAST: case BTN_THUMB: case KEY_Z: button("B", down); break;
  case BTN_NORTH: case BTN_THUMB2: case KEY_S: button("X", down); break;
  case BTN_WEST: case BTN_TOP: case KEY_A: button("Y", down); break;
  case BTN_TR: case KEY_C: button("Z", down); break;
  case BTN_TL2: case KEY_Q: button("L", down); say("SET L %d\n", down); break;
  case BTN_TR2: case KEY_W: button("R", down); say("SET R %d\n", down); break;
  case BTN_START: case KEY_SPACE: button("START", down); if (code == BTN_START) v->start = down; break;
  case BTN_SELECT: v->select = down; break;
  case BTN_DPAD_UP: case KEY_UP: button("D_UP", down); break;
  case BTN_DPAD_DOWN: case KEY_DOWN: button("D_DOWN", down); break;
  case BTN_DPAD_LEFT: case KEY_LEFT: button("D_LEFT", down); break;
  case BTN_DPAD_RIGHT: case KEY_RIGHT: button("D_RIGHT", down); break;
  case KEY_ESC: v->esc = down && !v->is_pad; break;
  }
}

static void axis(struct dev *v, int code, int value)
{
  struct input_absinfo *a = &v->abs[code];
  if (code == ABS_HAT0X) { button("D_LEFT", value < 0); button("D_RIGHT", value > 0); return; }
  if (code == ABS_HAT0Y) { button("D_UP", value < 0); button("D_DOWN", value > 0); return; }
  if (a->maximum <= a->minimum) return;
  double t = (double)(value - a->minimum) / (a->maximum - a->minimum);
  // Pads that rest at 0 on Z/RZ use them as triggers; the rest use them as the right stick.
  switch (code)
  {
  case ABS_X: stick[0][0] = t; break;
  case ABS_Y: stick[0][1] = 1 - t; break;
  case ABS_RX: stick[1][0] = t; break;
  case ABS_RY: stick[1][1] = 1 - t; break;
  // The pipe's one-value SET maps 0..1 onto the upper half of the axis.
  case ABS_Z: case ABS_BRAKE: say("SET L %.3f\n", t); button("L", t > .9); return;
  case ABS_RZ: case ABS_GAS: say("SET R %.3f\n", t); button("R", t > .9); return;
  default: return;
  }
  int s = code == ABS_RX || code == ABS_RY;
  say("SET %s %.3f %.3f\n", s ? "C" : "MAIN", stick[s][0], stick[s][1]);
}

int main(int argc, char **argv)
{
  if (argc > 2 && !strcmp(argv[1], "--run"))
  {
    // MiSTer pins itself to one core and its scripts inherit that.
    cpu_set_t all;
    CPU_ZERO(&all);
    for (int i = 0; i < 8; i++) CPU_SET(i, &all);
    if (sched_setaffinity(0, sizeof all, &all)) perror("sched_setaffinity");
    execv(argv[2], argv + 2);
    perror(argv[2]);
    return 127;
  }
  if (argc != 3) { fprintf(stderr, "usage: padfeed <fifo> <pid>\n"); return 2; }
  signal(SIGPIPE, SIG_IGN);
  out = open(argv[1], O_RDWR | O_NONBLOCK | O_CLOEXEC);
  if (out < 0) { perror(argv[1]); return 1; }
  pid_t pid = atoi(argv[2]);
  int held = 0;
  for (int tick = 0; kill(pid, 0) == 0; tick++)
  {
    if (tick % 30 == 0) scan();  // pads plugged in later
    struct pollfd p[MAX_DEVS];
    for (int i = 0; i < ndevs; i++) p[i] = (struct pollfd){devs[i].fd, POLLIN, 0};
    poll(p, ndevs, 100);
    for (int i = ndevs - 1; i >= 0; i--)
    {
      struct input_event e;
      ssize_t n = 0;
      while (p[i].revents && (n = read(devs[i].fd, &e, sizeof e)) == sizeof e)
      {
        if (e.type == EV_KEY && e.value != 2) key(&devs[i], e.code, e.value);
        if (e.type == EV_ABS && devs[i].is_pad) axis(&devs[i], e.code, e.value);
      }
      if (p[i].revents & (POLLERR | POLLHUP)) { close(devs[i].fd); devs[i] = devs[--ndevs]; }
    }
    static struct timespec t0;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    int q = -1;
    for (int i = 0; i < ndevs; i++)
      if ((devs[i].start && devs[i].select) || devs[i].esc) q = i;
    if (q < 0) held = 0;
    else if (!held) { held = 1; t0 = now; }
    else if ((now.tv_sec - t0.tv_sec) * 1000 + (now.tv_nsec - t0.tv_nsec) / 1000000 >= 2000)
    {
      fprintf(stderr, "INPUT quit requested by %s (%s held)\n", devs[q].name, devs[q].esc ? "Esc" : "Start + Select");
      kill(pid, SIGTERM);
      return 0;
    }
  }
  return 0;
}
