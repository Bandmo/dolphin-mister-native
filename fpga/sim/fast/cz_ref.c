/* gctri.c's own triangle setup and reference drawing, for cz_test.cpp */
#include <time.h>
#define clock_gettime(a, b) ((void)(b), 0)
#define SIMDUMP
#define main gctri_main
#include "../gctri.c"
#undef main
void cz_seed(unsigned s) { rnd_state = s; }
uint32_t* cz_col(void) { return ref; }
uint32_t* cz_z(void) { return refz; }
/* one triangle with a w x h texture at addr; full: 0 random, 1 or 2 half of a box over the whole screen, a texel a pixel,
   3 or 4 the same with the texture turned half round, so that the last tile leaves the texture's start in the cache */
void cz_tri(int64_t* out, uint32_t addr, int w, int h, int full)
{
  int vx[3], vy[3]; double vz[3], vc[3][4], vu[3], vv[3], vw[3];
  for (;;) {
    static const int bx[2][3] = {{0, 1, 0}, {1, 1, 0}}, by[2][3] = {{0, 0, 1}, {0, 1, 1}};
    for (int i = 0; i < 3; ++i) {
      if (full) { int X = bx[(full - 1) & 1][i], Y = by[(full - 1) & 1][i], F = full > 2;
        vx[i] = X * 10240; vy[i] = Y * 7680; vu[i] = (F ? 1 - X : X) * w; vv[i] = (F ? 1 - Y : Y) * h; vw[i] = 1; }
      else { vx[i] = rnd() % 10240; vy[i] = rnd() % 7680; vu[i] = rnd() % w; vv[i] = rnd() % h; vw[i] = 1 + (rnd() % 300) / 100.0; }
      vz[i] = (rnd() % 100000) / 100000.0;
      for (int k = 0; k < 4; ++k) vc[i][k] = rnd() % 256;
    }
    if (setup((Tri*)out, vx, vy, vz, vc, full ? 7 : 3, vu, vv, vw, 1, 0, 0)) break;
  }
  out[16] = (out[16] & ~0x3fffffffffffffll) | addr | (int64_t)(w - 1) << 32 | (int64_t)(h - 1) << 43;
  /* one shading stage: the texel as it is, or (random ones, half the time) any combination */
  uint32_t cc = 8 | 15 << 4 | 15 << 8 | 15 << 12 | 1 << 19, ac = 4 << 4 | 7 << 7 | 7 << 10 | 7 << 13 | 1 << 19;
  if (!full && rnd() % 2) { cc = (rnd() & 0xffff) | 8 << 16; ac = (rnd() & 0xffff) | 8 << 16; }
  out[27] = (int64_t)(cc | (uint64_t)ac << 24 | 0xe4e4ull << 48);
  out[28] = (int64_t)(rnd() & 0xffffff) | 3ll << 32;
}
void cz_draw(const int64_t* t, uint32_t* tex) { texmem = tex; draw_ref((const Tri*)t); }
