// cz_test: the depth-to-texture copy (word 1 bit 36) against C written from the Dolphin source.
// Memory model from main.cpp. Runs cmdproc (Verilator) on a recording, or on gctri's memory image, with a memory that answers like the MiSTer's.
// vsim <recording> [keep] [lat=N] [lists=N] [out=file] ; vsim tri [lat=N] (sim_mem.bin, sim_cmds.txt, sim_ref.bin)
#include "Vcmdproc.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <vector>
#include <string>
typedef unsigned long long u64; typedef unsigned u32;
double sc_time_stamp() { return 0; }
static std::vector<u64> mem(1u << 26);          // 0x20000000..0x3fffffff
static u64& W(u32 a) { return mem[(a - 0x20000000u) >> 3]; }
static unsigned char* B(u32 a) { return (unsigned char*)mem.data() + (a - 0x20000000u); }
static Vcmdproc* d; static u64 cyc = 0; static int lat = 40; static u32 rs = 1;
static u32 rnd() { rs = rs * 1103515245u + 12345u; return rs >> 8; }
struct Rd { u32 a; int n; u64 t; }; static std::deque<Rd> q; static u32 wa, wn = 0; static u64 stray = 0;
static void tick() {
  // sample outputs before the edge, then clock
  bool busy = d->ddr_busy; bool rd = d->ddr_rd && !busy, we = d->ddr_we && !busy;
  u32 a = d->ddr_addr; int bl = d->ddr_burst; u64 din = d->ddr_din;
  bool dr = false; u64 dout = 0;
  if (!q.empty() && q.front().t <= cyc && rnd() % 16) { Rd& r = q.front(); dout = mem[r.a & 0x3ffffff]; dr = true; ++r.a; if (--r.n == 0) q.pop_front(); }
  if (rd) { if (a >> 26 != 1) ++stray; q.push_back({a, bl, cyc + lat + rnd() % 8}); if (q.size() > 200) { printf("too many reads\n"); exit(1);} }
  if (we) { if (!wn) { wa = a; wn = bl; } if (wa >> 26 != 1) ++stray; mem[wa & 0x3ffffff] = din; ++wa; --wn; }
  d->clk = 1; d->eval();
  d->ddr_dout = dout; d->ddr_dout_ready = dr; d->ddr_busy = rnd() % 8 == 0;
  d->clk = 0; d->eval(); ++cyc;
}
static u32 seq = 0;
static const u32 C = 0x30000000u;
static bool run(u64 w5, u64 w6, u64 w7, u64 w9, u64 w1) {
  W(C + 40) = w5; W(C + 48) = w6; W(C + 56) = w7; W(C + 72) = w9; W(C + 8) = w1; W(C) = ++seq | 0x47434457ull << 32;
  u64 s = cyc; while ((u32)W(C + 32) != seq) { tick(); if (cyc - s > 200000000ull) { printf("TIMEOUT\n"); return false; } }
  return true;
}

typedef unsigned char u8; typedef unsigned short u16; typedef int s32;
extern "C" { void cz_seed(unsigned); u32* cz_col(); u32* cz_z(); void cz_tri(long long*, u32, int, int, int); void cz_draw(const long long*, u32*); }

// ---- Dolphin's way: EFB depth array (3 bytes a pixel), EncodeZ24 case RG8 (TextureEncoder.cpp), then IA8 decoding (TextureDecoder_Generic.cpp)
static void dolphin(const u32* depth, int left, int top, int w, int h, std::vector<u32>& out) {
  static std::vector<u8> efb(640 * 528 * 3 + 8);
  for (int i = 0; i < 640 * 528; ++i) { u32 z = depth[i] & 0xffffff; memcpy(&efb[i * 3], &z, 3); }     // SetPixelDepth
  const int WH_x = w - 1, WH_y = h - 1;                       // copyTexSrcWH
  const int sBlkCount = (WH_x >> 2) + 1, tBlkCount = (WH_y >> 2) + 1, sBlkSize = 4, tBlkSize = 4;      // SetBlockDimensions(2, 2)
  const int aw = (w + 3) & ~3, ah = (h + 3) & ~3, readStride = 3;
  const s32 tSpan = (640 - sBlkSize) * readStride, sBlkSpan = ((-640 * tBlkSize) + sBlkSize) * readStride,
            tBlkSpan = ((640 * tBlkSize) - aw) * readStride, writeStride = sBlkCount * 32;             // SetSpans
  std::vector<u8> enc(size_t(writeStride) * tBlkCount);
  const u8* src = &efb[(left + top * 640) * 3]; u8* dstBlockStart = enc.data();
  for (int tBlk = 0; tBlk < tBlkCount; tBlk++) {
    u8* dst = dstBlockStart;
    for (int sBlk = 0; sBlk < sBlkCount; sBlk++) {
      for (int t = 0; t < tBlkSize; t++) {
        for (int s = 0; s < sBlkSize; s++) { *dst++ = src[1]; *dst++ = src[2]; src += readStride; }
        src += tSpan; }
      src += sBlkSpan; }
    src += tBlkSpan; dstBlockStart += writeStride; }
  std::vector<u32> dec(size_t(aw) * ah); const u8* p = enc.data();
  for (int y = 0; y < ah; y += 4) for (int x = 0; x < aw; x += 4) for (int iy = 0; iy < 4; iy++, p += 8)
    for (int k = 0; k < 4; ++k) { u16 val; memcpy(&val, p + 2 * k, 2); int a = val & 0xFF, i = val >> 8; dec[(y + iy) * aw + x + k] = i | i << 8 | i << 16 | u32(a) << 24; }
  out.resize(size_t(w) * h);
  for (int y = 0; y < h; ++y) memcpy(&out[size_t(y) * w], &dec[size_t(y) * aw], w * 4);
}

static const u32 PIC = C + 0x800000, ZB = C + 0x100000, LIST = C + 0x2000000, TEXA = 0x31000040u;
static const int TW = 640, TH = 480;
static u64 clocks, wall;
static bool copy(u32 from, u32 to, int words, int rows, int ss, int ds, bool conv) {
  W(C + 16) = from; W(C + 24) = to; W(C + 80) = 640 | 480u << 16 | 2560ull << 32;
  u64 s = cyc; bool ok = run(u64(words) | u64(rows) << 16, u64(ss) << 32 | u64(ds) << 48, W(C + 56), W(C + 72), PIC | 1ull << 32 | 1ull << 35 | u64(conv) << 36);
  clocks = u32(W(C + 64)); wall = cyc - s; return ok;
}
// a copy into rubbish: every texel, and everything around the texture, is checked
static long plain(const char* name, int left, int top, int w, int h, bool conv) {
  std::vector<u32> z(640 * 528), want; for (auto& v : z) v = rnd() ^ rnd() << 12;     // the top byte must not matter
  memcpy(B(ZB), z.data(), z.size() * 4);
  const u32 n = (u32(w) * h + 1024) * 4; std::vector<u32> old(n / 4); for (auto& v : old) v = rnd() ^ rnd() << 12;
  memcpy(B(TEXA - 1024), old.data(), n);
  const int words = (w / 2 + 63) & ~63;
  if (!copy(ZB + (top * 640 + left) * 4, TEXA, words, h, 2560, w * 4, conv)) return 1;
  if (conv) dolphin(z.data(), left, top, w, h, want);
  else { want.resize(w * h); for (int y = 0; y < h; ++y) memcpy(&want[y * w], &z[(top + y) * 640 + left], w * 4); }
  const u32* got = (u32*)B(TEXA); long bad = 0; int shown = 0;
  for (int i = 0; i < w * h; ++i) if (got[i] != want[i]) { ++bad; if (shown++ < 2) printf("  %d,%d: got %08x want %08x depth %06x\n", i % w, i / w, got[i], want[i], z[(top + i / w) * 640 + left + i % w] & 0xffffff); }
  long around = 0; const u32 end = u32(w) * (h - 1) + words * 2;   // the last row is written in whole bursts
  for (u32 i = 0; i < n / 4; ++i) if ((i < 256 || i >= 256 + end) && ((u32*)B(TEXA - 1024))[i] != old[i]) ++around;
  bool src = memcmp(B(ZB), z.data(), z.size() * 4) == 0;
  printf("%s %dx%d from %d,%d: texels that differ %ld of %d, bytes around it %s, source %s, %llu clocks (with polling %llu)\n", name, w, h, left, top, bad, w * h, around ? "CHANGED" : "kept", src ? "kept" : "CHANGED", clocks, wall);
  return bad + around + !src;
}
// a list draws depth and fills the cache from the texture's address, the copy makes a new texture there, a list draws with it
static long chain(int seed, bool keep, bool clear, int n) {
  cz_seed(seed); std::vector<u32> tex(TW * TH), next; for (auto& v : tex) v = rnd() ^ rnd() << 12;
  memcpy(B(TEXA), tex.data(), tex.size() * 4);
  u32* rc = cz_col(); u32* rz = cz_z(); const u32 col = 0xff402010u;
  for (int i = 0; i < 640 * 480; ++i) { rc[i] = col; rz[i] = 0xffffff; }
  const u64 w6 = PIC | 2560ull << 32 | 20ull << 48 | 15ull << 56, w7 = col | 0xffffffull << 32;
  long bad[3] = {};
  for (int part = 0; part < 2; ++part) {
    std::vector<long long> l(32 * (n + 2));
    for (int i = 0; i < n + 2; ++i) cz_tri(&l[32 * i], TEXA, TW, TH, part ? (i < 2 ? i + 1 : 0) : i < n ? 0 : i - n + 3);  // random ones, then a box over everything; the second list the other way round
    memcpy(B(LIST), l.data(), l.size() * 8);
    if (part && clear) for (int i = 0; i < 640 * 480; ++i) { rc[i] = col; rz[i] = 0xffffff; }
    if (!run(LIST | u64(n + 2) << 32 | u64(part && keep) << 48, w6, w7, ZB | u64(part && !clear) << 32 | 1ull << 33, PIC | 1ull << 32 | 1ull << 34)) return 1;
    for (int i = 0; i < n + 2; ++i) cz_draw(&l[32 * i], part ? next.data() : tex.data());
    if (!part) {
      if (!copy(ZB, TEXA, 320, 480, 2560, 2560, true)) return 1;       // at once, as soon as the list says it is done
      std::vector<u32> z(640 * 528); memcpy(z.data(), rz, 640 * 480 * 4); dolphin(z.data(), 0, 0, 640, 480, next);
      for (int i = 0; i < TW * TH; ++i) bad[2] += ((u32*)B(TEXA))[i] != next[i];
    }
  }
  for (int i = 0; i < 640 * 480; ++i) { bad[0] += ((u32*)B(PIC))[i] != rc[i]; bad[1] += (((u32*)B(ZB))[i] & 0xffffff) != rz[i]; }
  printf("list, copy, list: seed %d %s%s: texels that differ %ld, final pixels %ld, depth %ld\n", seed, keep ? "CACHE KEPT " : "cache emptied ", clear ? "clear" : "load", bad[2], bad[0], bad[1]);
  return bad[0] + bad[1] + bad[2];
}
int main(int c, char** v) {
  int seed = 1; for (int i = 1; i < c; ++i) { sscanf(v[i], "lat=%d", &lat); sscanf(v[i], "seed=%d", &seed); }
  rs = seed; Verilated::randReset(2); Verilated::randSeed(rs); d = new Vcmdproc; d->reset = 1; for (int i = 0; i < 20; ++i) tick();
  printf("accesses outside the memory before reset is over %llu\n", stray); stray = 0; W(C) = 0; W(C + 32) = 0; d->reset = 0; while (W(C + 32) >> 32 == 0) tick();
  long bad = plain("convert", 0, 0, 640, 480, true);
  bad += plain("convert", 22, 5, 100, 37, true); bad += plain("convert", 0, 3, 128, 1, true); bad += plain("convert", 2, 1, 258, 131, true);
  bad += plain("convert", 0, 0, 640, 448, true); bad += plain("convert", 0, 0, 640, 528, true); bad += plain("convert", 0, 0, 640, 451, true);
  bad += plain("ordinary copy after it", 0, 0, 640, 480, false);
  bad += chain(seed, false, true, 40); bad += chain(seed + 100, false, false, 40);
  long kept = chain(seed, true, true, 40);   // without emptying the cache it must go wrong, or this proves nothing
  printf("stray %llu; %s; keeping the cache %s\n", stray, bad || stray ? "FAILED" : "PASSED", kept ? "is caught" : "IS NOT CAUGHT");
  return bad || stray || !kept;
}
