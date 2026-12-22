// gctri: sends random shaded, depth-tested triangles to GCDraw and checks every pixel
// against the same maths done here on the ARM. Usage: gctri [triangles] [seed] [show]
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef SIMDUMP
#include <sys/mman.h>
#endif
#include <time.h>
#include <unistd.h>

#define BASE 0x30000000u
#define SIZE 0x800000u
#define ZB 0x400000u
#define PIC 0x100000u
#define LIST 0x300000u
#define W 640
#define H 480

typedef struct { int64_t w[32]; } Tri;
#define TEX 0x330000u
#define TW 128
#define TH 128
static uint32_t* texmem;
static volatile uint64_t* ctrl;
static uint32_t ref[W * H], refz[W * H];
static int16_t tev[W * H][4][4];  // shading registers of each pixel: PREV, C0, C1, C2; R G B A

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
static uint32_t rnd_state;
static uint32_t rnd(void) { rnd_state = rnd_state * 1103515245u + 12345u; return rnd_state >> 8; }
static uint64_t pk(int64_t lo, int64_t hi) { return (uint32_t)lo | ((uint64_t)(uint32_t)hi << 32); }
static int clamp(int64_t v, int64_t hi) { return v < 0 ? 0 : v > hi ? (int)hi : (int)v; }

// vertices in 1/16 pixel; z 0..1; colours 0..255
static int setup(Tri* T, const int vx[3], const int vy[3], const double vz[3], const double vc[3][4], int zfunc,
                 const double vu[3], const double vv[3], const double vw[3], int mode, int wrs, int wrt)
{
  memset(T, 0, sizeof *T);
  double U[3] = {vu[0], vu[1], vu[2]}, V[3] = {vv[0], vv[1], vv[2]}, Wv[3] = {vw[0], vw[1], vw[2]};
  int x[3] = {vx[0], vx[1], vx[2]}, y[3] = {vy[0], vy[1], vy[2]};
  double z[3] = {vz[0], vz[1], vz[2]}, c[3][4];
  memcpy(c, vc, sizeof c);
  int64_t area = (int64_t)(x[1] - x[0]) * (y[2] - y[0]) - (int64_t)(y[1] - y[0]) * (x[2] - x[0]);
  if (area == 0) return 0;
  if (area < 0) {  // make the winding positive
    int t; double d;
    t = x[1]; x[1] = x[2]; x[2] = t; t = y[1]; y[1] = y[2]; y[2] = t;
    d = z[1]; z[1] = z[2]; z[2] = d;
    d = U[1]; U[1] = U[2]; U[2] = d; d = V[1]; V[1] = V[2]; V[2] = d; d = Wv[1]; Wv[1] = Wv[2]; Wv[2] = d;
    for (int k = 0; k < 4; ++k) { d = c[1][k]; c[1][k] = c[2][k]; c[2][k] = d; }
    area = -area;
  }
  for (int e = 0; e < 3; ++e) {
    int a = (e + 1) % 3, b = (e + 2) % 3;  // edge a->b, opposite vertex e
    int64_t dx = x[b] - x[a], dy = y[b] - y[a];
    // E(p) = dx*(py - ya) - dy*(px - xa), p = 16*pixel + 8, positive inside
    int64_t A = -16 * dy, B = 16 * dx, C = dx * (8 - y[a]) - dy * (8 - x[a]);
    int topleft = dy < 0 || (dy == 0 && dx > 0);
    if (!topleft) C -= 1;
    T->w[2 * e] = (int64_t)pk(A, B);
    T->w[2 * e + 1] = C;
  }
  int minx = x[0], maxx = x[0], miny = y[0], maxy = y[0];
  for (int i = 1; i < 3; ++i) {
    if (x[i] < minx) minx = x[i]; if (x[i] > maxx) maxx = x[i];
    if (y[i] < miny) miny = y[i]; if (y[i] > maxy) maxy = y[i];
  }
  int bx0 = clamp(minx >> 4, W - 1), bx1 = clamp(maxx >> 4, W - 1);
  int by0 = clamp(miny >> 4, H - 1), by1 = clamp(maxy >> 4, H - 1);
  T->w[6] = (int64_t)((uint64_t)bx0 | (uint64_t)by0 << 12 | (uint64_t)bx1 << 24 | (uint64_t)by1 << 36 |
                      1ull << 48 | (uint64_t)zfunc << 49 | 1ull << 52 | 1ull << 53);
  // plane gradients in pixels
  double X[3], Y[3], ar = area / 256.0;
  for (int i = 0; i < 3; ++i) { X[i] = x[i] / 16.0; Y[i] = y[i] / 16.0; }
  double cx = bx0 + 0.5, cy = by0 + 0.5;
#define PLANE(u, scale, base, ddx, ddy) do { \
    double gx = ((u[1] - u[0]) * (Y[2] - Y[0]) - (u[2] - u[0]) * (Y[1] - Y[0])) / ar; \
    double gy = ((u[2] - u[0]) * (X[1] - X[0]) - (u[1] - u[0]) * (X[2] - X[0])) / ar; \
    double v = u[0] + gx * (cx - X[0]) + gy * (cy - Y[0]); \
    base = (int64_t)(v * scale); ddx = (int64_t)(gx * scale); ddy = (int64_t)(gy * scale); } while (0)
  double zz[3] = {z[0] * 16777215.0, z[1] * 16777215.0, z[2] * 16777215.0};
  PLANE(zz, 16777216.0, T->w[7], T->w[8], T->w[9]);
  int64_t cb[4], cdx[4], cdy[4];
  for (int k = 0; k < 4; ++k) { double u[3] = {c[0][k], c[1][k], c[2][k]}; PLANE(u, 65536.0, cb[k], cdx[k], cdy[k]); }
  for (int k = 0; k < 4; ++k) T->w[10 + k] = (int64_t)pk(cb[k], cdx[k]);
  T->w[14] = (int64_t)pk(cdy[0], cdy[1]);
  T->w[15] = (int64_t)pk(cdy[2], cdy[3]);
  // perspective: q = 1/w scaled so the largest is 2^24; s = u * q, t = v * q with u, v in 1/256 texel
  double mq = 0, qq[3], ss[3], tt[3];
  for (int i = 0; i < 3; ++i) if (1 / Wv[i] > mq) mq = 1 / Wv[i];
  for (int i = 0; i < 3; ++i) { qq[i] = 16777216.0 * (1 / Wv[i]) / mq; ss[i] = U[i] * 256 * qq[i]; tt[i] = V[i] * 256 * qq[i]; }
  PLANE(qq, 65536.0, T->w[17], T->w[18], T->w[19]);
  PLANE(ss, 65536.0, T->w[20], T->w[21], T->w[22]);
  PLANE(tt, 65536.0, T->w[23], T->w[24], T->w[25]);
  T->w[16] = (int64_t)((uint64_t)(BASE + TEX) | (uint64_t)(TW - 1) << 32 | (uint64_t)(TH - 1) << 43 |
                       (uint64_t)wrs << 54 | (uint64_t)wrt << 56 | (uint64_t)(mode != 0) << 58);
  return 1;
}

static int cmp(int f, uint32_t a, uint32_t b)
{
  return f == 0 ? 0 : f == 1 ? a < b : f == 2 ? a == b : f == 3 ? a <= b : f == 4 ? a > b : f == 5 ? a != b : f == 6 ? a >= b : 1;
}
static uint32_t m8(uint32_t a, uint32_t b) { return (a * (b + (b >> 7))) >> 8 & 255; }
static uint32_t fac(int f, uint32_t other, uint32_t sa, uint32_t da)
{
  switch (f) { case 0: return 0; case 1: return 255; case 2: return other; case 3: return 255 - other;
    case 4: return sa; case 5: return 255 - sa; case 6: return da; default: return 255 - da; }
}
static int64_t wrapc(int64_t i, int m, int mode)
{
  if (mode == 1) return i & m;
  if (mode == 2) return (i & (m + 1)) ? m - (i & m) : (i & m);
  return i < 0 ? 0 : i > m ? m : i;
}

// one shading stage, as Dolphin's software renderer does it; returns the final colour
static uint32_t shade(const Tri* T, int16_t R[4][4], uint32_t tex, uint32_t ras)
{
  uint64_t w27 = T->w[27], w28 = T->w[28];
  uint32_t cc = w27 & 0xffffff, ac = w27 >> 24 & 0xffffff;
  int rs = w27 >> 48 & 255, ts = w27 >> 56 & 255;
  int t[4], r[4], k[4];
  for (int i = 0; i < 4; ++i) {
    t[i] = tex >> (8 * (ts >> (2 * i) & 3)) & 255;
    r[i] = ras >> (8 * (rs >> (2 * i) & 3)) & 255;
    k[i] = (uint32_t)w28 >> (8 * i) & 255;
  }
  if (w28 >> 32 & 1)
    for (int g = 0; g < 4; ++g) for (int c = 0; c < 4; ++c) {
      int bit = 44 * g + 11 * c, v = 0;
      for (int b = 0; b < 11; ++b) v |= (int)((uint64_t)T->w[29 + (bit + b) / 64] >> ((bit + b) % 64) & 1) << b;
      R[g][c] = (int16_t)(v >= 1024 ? v - 2048 : v);
    }
  int in[4][4];  // channel, then a b c d
  for (int c = 0; c < 3; ++c) for (int q = 0; q < 4; ++q) {
    int sel = cc >> (12 - 4 * q) & 15;
    int v = sel < 8 ? R[sel >> 1][sel & 1 ? 3 : c] : sel == 8 ? t[c] : sel == 9 ? t[3] : sel == 10 ? r[c] :
            sel == 11 ? r[3] : sel == 12 ? 255 : sel == 13 ? 128 : sel == 14 ? k[c] : 0;
    in[c][q] = q < 3 ? v & 255 : v;
  }
  for (int q = 0; q < 4; ++q) {
    int sel = ac >> (13 - 3 * q) & 7;
    int v = sel < 4 ? R[sel][3] : sel == 4 ? t[3] : sel == 5 ? r[3] : sel == 6 ? k[3] : 0;
    in[3][q] = q < 3 ? v & 255 : v;
  }
  int res[4];
  static const int biasv[4] = {0, 128, -128, 0}, ls[4] = {0, 1, 2, 0};
  for (int c = 0; c < 4; ++c) {
    uint32_t m = c < 3 ? cc : ac;
    int bias = m >> 16 & 3, op = m >> 18 & 1, cl = m >> 19 & 1, sc = m >> 20 & 3, v;
    int a = in[c][0], b = in[c][1], cv = in[c][2], d = in[c][3];
    if (bias != 3) {
      int c2 = cv + (cv >> 7);
      int tmp = (a * (256 - c2) + b * c2) << ls[sc];
      tmp += sc == 3 ? 0 : op ? 127 : 128;
      if (c < 3) { tmp >>= 8; if (op) tmp = -tmp; } else tmp = op ? -tmp >> 8 : tmp >> 8;
      v = (d + biasv[bias]) * (1 << ls[sc]) + tmp;
      if (sc == 3) v >>= 1;
    } else {
      uint32_t x, y;
      if (sc == 3) x = a, y = b;
      else {
        x = in[0][0]; y = in[0][1];
        if (sc >= 1) x |= in[1][0] << 8, y |= in[1][1] << 8;
        if (sc == 2) x |= in[2][0] << 16, y |= in[2][1] << 16;
      }
      v = d + ((op ? x == y : x > y) ? cv : 0);
    }
    res[c] = cl ? (v < 0 ? 0 : v > 255 ? 255 : v) : (v < -1024 ? -1024 : v > 1023 ? 1023 : v);
  }
  for (int c = 0; c < 3; ++c) R[cc >> 22 & 3][c] = (int16_t)res[c];
  R[ac >> 22 & 3][3] = (int16_t)res[3];
  return (res[0] & 255) | (res[1] & 255) << 8 | (res[2] & 255) << 16 | (uint32_t)(res[3] & 255) << 24;
}

// the same maths the FPGA does
static void draw_ref(const Tri* T)
{
  int64_t A[3], B[3], C[3];
  for (int e = 0; e < 3; ++e) { A[e] = (int32_t)T->w[2 * e]; B[e] = (int32_t)(T->w[2 * e] >> 32); C[e] = T->w[2 * e + 1]; }
  uint64_t bb = T->w[6];
  int bx0 = bb & 4095, by0 = bb >> 12 & 4095, bx1 = bb >> 24 & 4095, by1 = bb >> 36 & 4095;
  int zfn = bb >> 49 & 7;
  int64_t cb[4], cdx[4], cdy[4];
  for (int k = 0; k < 4; ++k) { cb[k] = (int32_t)T->w[10 + k]; cdx[k] = (int32_t)(T->w[10 + k] >> 32); }
  cdy[0] = (int32_t)T->w[14]; cdy[1] = (int32_t)(T->w[14] >> 32);
  cdy[2] = (int32_t)T->w[15]; cdy[3] = (int32_t)(T->w[15] >> 32);
  for (int y = by0; y <= by1; ++y)
    for (int x = bx0; x <= bx1; ++x) {
      int in = 1;
      for (int e = 0; e < 3; ++e) if (A[e] * x + B[e] * y + C[e] < 0) in = 0;
      if (!in) continue;
      int64_t rx = x - bx0, ry = y - by0;
      uint32_t z = clamp((T->w[7] + T->w[8] * rx + T->w[9] * ry) >> 24, 0xFFFFFF);
      uint32_t old = refz[y * W + x];
      int pass = cmp(zfn, z, old);
      uint32_t col = 0;
      for (int k = 0; k < 4; ++k) col |= (uint32_t)clamp((cb[k] + cdx[k] * rx + cdy[k] * ry) >> 16, 255) << (8 * k);
      uint64_t tw = T->w[16];
      uint32_t tex = 0xffffffffu;
      if (tw >> 58 & 1) {
        int64_t q = (T->w[17] + T->w[18] * rx + T->w[19] * ry) >> 16;
        if (q < 1) q = 1;
        q = (int32_t)q;
        int64_t s = (T->w[20] + T->w[21] * rx + T->w[22] * ry) >> 16;
        int64_t t = (T->w[23] + T->w[24] * rx + T->w[25] * ry) >> 16;
        int64_t ui = (s / q) >> 8, vi = (t / q) >> 8;
        int wm = tw >> 32 & 2047, hm = tw >> 43 & 2047;
        ui = wrapc(ui, wm, tw >> 54 & 3); vi = wrapc(vi, hm, tw >> 56 & 3);
        tex = texmem[vi * (wm + 1) + ui];
      }
      col = shade(T, tev[y * W + x], tex, col);
      if (!(T->w[28] >> 33 & 1)) continue;   // not the last stage
      int early = T->w[28] >> 34 & 1;
      if (early && pass) refz[y * W + x] = z;
      uint64_t ab = T->w[26];
      if (ab >> 24 & 1) {
        uint32_t a = col >> 24;
        int p0 = cmp(ab & 7, a, ab >> 3 & 255), p1 = cmp(ab >> 11 & 7, a, ab >> 14 & 255), lg = ab >> 22 & 3;
        int ap = lg == 0 ? p0 & p1 : lg == 1 ? p0 | p1 : lg == 2 ? p0 ^ p1 : !(p0 ^ p1);
        if (!ap) continue;
      }
      if (!pass) continue;
      refz[y * W + x] = z;
      if (ab >> 31 & 1) {
        uint32_t d = ref[y * W + x], o = 0, sa = col >> 24, da = d >> 24;
        for (int k = 0; k < 4; ++k) {
          uint32_t sc = col >> (8 * k) & 255, dc = d >> (8 * k) & 255, v;
          if (ab >> 32 & 1) v = dc > sc ? dc - sc : 0;
          else {
            uint32_t sf = fac(ab >> 25 & 7, dc, sa, da), df = fac(ab >> 28 & 7, sc, sa, da);
            v = m8(sc, sf) + m8(dc, df); if (v > 255) v = 255;
          }
          o |= v << (8 * k);
        }
        col = o;
      }
      uint64_t wm8 = T->w[28] >> 35;
      uint32_t oa = ref[y * W + x], na = wm8 & 1 ? oa >> 24 : wm8 >> 2 & 1 ? wm8 >> 3 & 255 : col >> 24;
      ref[y * W + x] = na << 24 | ((wm8 >> 1 & 1 ? oa : col) & 0xffffff);
    }
}

int main(int argc, char** argv)
{
  int n = argc > 1 ? atoi(argv[1]) : 100;
  rnd_state = argc > 2 ? atoi(argv[2]) : 1;
  if (n < 1 || n > 512) n = 100;
#ifdef SIMDUMP
  // For the simulator: build everything in a plain buffer and write it to files instead of running the FPGA.
  char* m = calloc(1, SIZE);
#else
  int fd = open("/dev/mem", O_RDWR | O_SYNC);
  if (fd < 0) { perror("open /dev/mem"); return 1; }
  char* m = mmap(0, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, BASE);
  if (m == MAP_FAILED) { perror("mmap"); return 1; }
#endif
  ctrl = (volatile uint64_t*)m;
  uint32_t* pic = (uint32_t*)(m + PIC);
  volatile uint64_t* list = (volatile uint64_t*)(m + LIST);
  texmem = (uint32_t*)(m + TEX);
  static uint32_t texbuf[TW * TH];
  for (int y = 0; y < TH; ++y)
    for (int x = 0; x < TW; ++x) {
      int ck = ((x >> 4) ^ (y >> 4)) & 1;
      uint32_t r = ck ? 255 : x * 2, g = ck ? 255 : y * 2, b = ck ? 64 : 255 - x;
      if (x == 0 || y == 0) r = g = b = 0;
      texbuf[y * TW + x] = (ck ? 0xff000000u : (uint32_t)(y * 2) << 24) | b << 16 | g << 8 | r;
    }
  for (int i = 0; i < TW * TH; ++i) texmem[i] = texbuf[i];
  texmem = texbuf;  // reference reads the cached copy

  static Tri tris[512];
  int count = 0, half = 0;
  while (count < n) {
    int vx[3], vy[3]; double vz[3], vc[3][4];
    int cx = rnd() % (W * 16), cy = rnd() % (H * 16), sz = 16 * (8 + rnd() % 160);
    for (int i = 0; i < 3; ++i) {
      vx[i] = cx + (int)(rnd() % (2 * sz)) - sz; vy[i] = cy + (int)(rnd() % (2 * sz)) - sz;
      if (vx[i] < 0) vx[i] = 0; if (vx[i] > W * 16 - 1) vx[i] = W * 16 - 1;
      if (vy[i] < 0) vy[i] = 0; if (vy[i] > H * 16 - 1) vy[i] = H * 16 - 1;
      vz[i] = (rnd() % 1000) / 1000.0;
      for (int k = 0; k < 3; ++k) vc[i][k] = rnd() % 256;
      vc[i][3] = 255;
    }
    int stages = 1 + rnd() % 4;
    if (count + stages > n) stages = n - count;
    for (int sg = 0; sg < stages; ++sg) {
    double vu[3], vv[3], vw[3];
    for (int i = 0; i < 3; ++i) for (int k = 0; k < 3; ++k) vc[i][k] = rnd() % 256;
    for (int i = 0; i < 3; ++i) { vu[i] = (rnd() % 4096) / 16.0 - 64; vv[i] = (rnd() % 4096) / 16.0 - 64; vw[i] = 1 + (rnd() % 300) / 100.0; }
    int mode = rnd() % 4; if (mode == 3) mode = 1;
    for (int i = 0; i < 3; ++i) vc[i][3] = rnd() % 256;
    if (setup(&tris[count], vx, vy, vz, vc, 3, vu, vv, vw, mode, rnd() % 3, rnd() % 3)) {
      uint64_t ab = 0;
      if (rnd() % 2) ab |= (uint64_t)(rnd() % 8) | (uint64_t)(rnd() % 256) << 3 | (uint64_t)(rnd() % 8) << 11 |
                           (uint64_t)(rnd() % 256) << 14 | (uint64_t)(rnd() % 4) << 22 | 1ull << 24;
      if (rnd() % 2) ab |= (uint64_t)(rnd() % 8) << 25 | (uint64_t)(rnd() % 8) << 28 | 1ull << 31 | (uint64_t)(rnd() % 4 == 0) << 32;
      tris[count].w[26] = (int64_t)ab;
      uint32_t cc = rnd() & 0xffff, ac = rnd() & 0xffff;
      cc |= (rnd() & 0xff) << 16; ac |= (rnd() & 0xff) << 16;
      if (rnd() % 3) cc |= 8 << 16, ac |= 8 << 16;
      tris[count].w[27] = (int64_t)(cc | (uint64_t)ac << 24 | (uint64_t)(rnd() % 2 ? 0xe4 : rnd() & 255) << 48 |
                                    (uint64_t)(rnd() % 2 ? 0xe4 : rnd() & 255) << 56);
      tris[count].w[28] = (int64_t)((uint64_t)(rnd() & 0xffff) | (uint64_t)(rnd() & 0xffff) << 16 |
                                    (uint64_t)(sg == 0) << 32 | (uint64_t)(sg == stages - 1) << 33 |
                                    (uint64_t)(rnd() % 4 == 0) << 34 | (uint64_t)(rnd() % 6 == 0) << 35 |
                                    (uint64_t)(rnd() % 8 == 0) << 36 | (uint64_t)(rnd() % 6 == 0) << 37 |
                                    (uint64_t)(rnd() & 255) << 38);
      for (int i = 0; i < 3; ++i)
        tris[count].w[29 + i] = (int64_t)((uint64_t)(rnd() & 0xffff) | (uint64_t)(rnd() & 0xffff) << 16 |
                                          (uint64_t)(rnd() & 0xffff) << 32 | (uint64_t)(rnd() & 0xffff) << 48);
      if (sg == stages - 1 && count < n / 2) half = count + 1;
      ++count;
    } else break;
    }
  }
  for (int i = 0; i < count; ++i) for (int k = 0; k < 32; ++k) list[i * 32 + k] = tris[i].w[k];

  const uint32_t clear = 0xff402010u;
  double t0 = now();
  for (int i = 0; i < W * H; ++i) { ref[i] = clear; refz[i] = 0xFFFFFF; }
  for (int i = 0; i < count; ++i) draw_ref(&tris[i]);
  double tref = now() - t0;

  // the picture and depth start in memory; the triangles go in two lists, each drawn over the last
  uint32_t* zb = (uint32_t*)(m + ZB);
  // CLEARMODE=1: memory starts as rubbish, and the first list clears every tile itself
  int clearmode = getenv("CLEARMODE") != NULL;
  for (int i = 0; i < W * H; ++i) { pic[i] = clearmode ? 0x5a5a5a5a : clear; zb[i] = clearmode ? 0x123456 : 0xFFFFFF; }
  if (half == 0 || count == 1) half = count;
  uint64_t st = 0;
  double tw = 0;
#ifdef SIMDUMP
  {
    FILE* f = fopen("sim_cmds.txt", "w");
    for (int part = 0; part < 2; ++part) {
      int first = part ? half : 0, num = part ? count - half : half;
      if (num <= 0) continue;
      fprintf(f, "%016llx %016llx %016llx %016llx %016llx\n",
              (unsigned long long)((uint64_t)(BASE + LIST + first * 256) | (uint64_t)num << 32),
              (unsigned long long)((uint64_t)(BASE + PIC) | (uint64_t)(W * 4) << 32 | (uint64_t)(W / 32) << 48 | (uint64_t)(H / 32) << 56),
              (unsigned long long)(clear | (uint64_t)0xFFFFFF << 32),
              (unsigned long long)((uint64_t)(BASE + ZB) | (uint64_t)!(clearmode && part == 0) << 32 | 1ull << 33),
              (unsigned long long)((uint64_t)(BASE + PIC) | 1ull << 32 | 1ull << 34));
    }
    fclose(f);
    f = fopen("sim_mem.bin", "wb"); fwrite(m, 1, SIZE, f); fclose(f);
    f = fopen("sim_ref.bin", "wb"); fwrite(ref, 4, W * H, f); fwrite(refz, 4, W * H, f); fclose(f);
    printf("%d triangles written for the simulator\n", count);
    return 0;
  }
#endif
  for (int part = 0; part < 2; ++part) {
    int first = part ? half : 0, num = part ? count - half : half;
    if (num <= 0) continue;
    uint32_t seq = (uint32_t)ctrl[4] + 1;
    ctrl[5] = (uint64_t)(BASE + LIST + first * 256) | (uint64_t)num << 32;
    ctrl[6] = (uint64_t)(BASE + PIC) | (uint64_t)(W * 4) << 32 | (uint64_t)(W / 32) << 48 | (uint64_t)(H / 32) << 56;
    ctrl[7] = clear | (uint64_t)0xFFFFFF << 32;
    ctrl[9] = (uint64_t)(BASE + ZB) | (uint64_t)!(clearmode && part == 0) << 32 | 1ull << 33;
    ctrl[1] = (uint64_t)(BASE + PIC) | 1ull << 32 | 1ull << 34;
    __sync_synchronize();
    ctrl[0] = seq | (uint64_t)0x47434457 << 32;
    t0 = now();
    while ((uint32_t)ctrl[4] != seq && now() - t0 < 3) usleep(200);
    tw += now() - t0;
    if ((uint32_t)ctrl[4] != seq) { printf("FPGA did not finish (done %u, want %u)\n", (uint32_t)ctrl[4], seq); return 1; }
    st += (uint32_t)ctrl[8] + ((ctrl[8] >> 32) << 32);
  }
  int zbad = 0;
  for (int i = 0; i < W * H; ++i) zbad += (zb[i] & 0xFFFFFF) != refz[i];
  printf("depth values that differ: %d\n", zbad);
  int bad = 0, shown = 0;
  for (int i = 0; i < W * H; ++i)
    if (pic[i] != ref[i]) {
      if (shown++ < 8) printf("  pixel %d,%d: FPGA %08x, ARM %08x\n", i % W, i / W, pic[i], ref[i]);
      ++bad;
    }
  printf("%d triangles: FPGA %.2f ms (%u clocks, %u pixels written), waited %.1f ms; ARM same maths %.1f ms\n",
         count, (uint32_t)st / 1e5, (uint32_t)st, (uint32_t)(st >> 32), tw * 1e3, tref * 1e3);
  printf("pixels that differ: %d of %d\n", bad, W * H);
  if (!(argc > 3)) ctrl[1] = (uint64_t)(BASE + PIC) | 1ull << 32;
  return bad != 0;
}
