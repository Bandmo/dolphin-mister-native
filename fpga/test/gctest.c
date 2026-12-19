// gctest: checks the GCDraw core from the ARM side. Run with the core loaded.
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define BASE 0x30000000u
#define SIZE 0x400000u
#define PIC 0x100000u  // picture offset in the region
#define W 640
#define H 480

static volatile uint64_t* ctrl;
static uint32_t* pic;

static void ms(int n) { struct timespec t = {n / 1000, (n % 1000) * 1000000L}; nanosleep(&t, 0); }
static uint32_t beat(void) { return (uint32_t)(ctrl[4] >> 32); }
static uint32_t done(void) { return (uint32_t)ctrl[4]; }

int main(int argc, char** argv)
{
  int fd = open("/dev/mem", O_RDWR | O_SYNC);
  if (fd < 0) { perror("open /dev/mem"); return 1; }
  void* m = mmap(0, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, BASE);
  if (m == MAP_FAILED) { perror("mmap"); return 1; }
  ctrl = (volatile uint64_t*)m;
  pic = (uint32_t*)((char*)m + PIC);

  uint32_t b0 = beat(); ms(200); uint32_t b1 = beat();
  printf("heartbeat %u -> %u in 200 ms: %s\n", b0, b1, b1 != b0 ? "core is alive" : "NO CHANGE");

  // colour bars on top, a grey ramp below, white border
  static const uint32_t bars[8] = {0xffffffff, 0xff00ffff, 0xffffff00, 0xff00ff00,
                                   0xffff00ff, 0xff0000ff, 0xffff0000, 0xff000000};
  for (int y = 0; y < H; ++y)
    for (int x = 0; x < W; ++x) {
      uint32_t c = y < H / 2 ? bars[x * 8 / W] : 0xff000000u | (x * 255 / W) * 0x010101u;
      if (x < 4 || y < 4 || x >= W - 4 || y >= H - 4) c = 0xffffffff;
      pic[y * W + x] = c;
    }
  __sync_synchronize();
  uint64_t show = (uint64_t)(BASE + PIC) | (1ull << 32);
  ctrl[1] = show;
  ms(100);
  printf("asked the core to show the colour bars\n");
  if (argc > 1 && argv[1][0] == 's') return 0;

  // fill a rectangle: x 160..480, y 160..320, red (bytes R G B A in memory -> 0xff0000ff little endian)
  uint32_t seq = done() + 1;
  ctrl[2] = 160ull | (160ull << 16) | (480ull << 32) | (320ull << 48);
  ctrl[3] = 0xff0000ffu;
  ctrl[1] = show | (1ull << 33);
  __sync_synchronize();
  ctrl[0] = seq;
  struct timespec a, z; clock_gettime(CLOCK_MONOTONIC, &a);
  int i = 0;
  while (done() != seq && i++ < 200) ms(5);
  clock_gettime(CLOCK_MONOTONIC, &z);
  printf("fill command %u: %s after %.1f ms\n", seq, done() == seq ? "done" : "NOT DONE",
         (z.tv_sec - a.tv_sec) * 1e3 + (z.tv_nsec - a.tv_nsec) / 1e6);
  int bad = 0;
  for (int y = 0; y < H; ++y)
    for (int x = 0; x < W; ++x) {
      int in = x >= 160 && x < 480 && y >= 160 && y < 320;
      if (in && pic[y * W + x] != 0xff0000ffu) ++bad;
    }
  printf("pixels inside the rectangle that are not the fill colour: %d of %d\n", bad, 320 * 160);
  ctrl[1] = show;
  return bad != 0;
}
