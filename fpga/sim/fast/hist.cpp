// Runs cmdproc (Verilator) on a recording, or on gctri's memory image, with a memory that answers like the MiSTer's.
// vsim <recording> [keep] [lat=N] [lists=N] [out=file] ; vsim tri [lat=N] (sim_mem.bin, sim_cmds.txt, sim_ref.bin)
#include "Vcmdproc.h"
#include "verilated.h"
#include "Vcmdproc___024root.h"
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
static u64 hst[64], h2[16];
static void tick() {
  // sample outputs before the edge, then clock
  bool busy = d->ddr_busy; bool rd = d->ddr_rd && !busy, we = d->ddr_we && !busy;
  u32 a = d->ddr_addr; int bl = d->ddr_burst; u64 din = d->ddr_din;
  bool dr = false; u64 dout = 0;
  if (!q.empty() && q.front().t <= cyc && rnd() % 16) { Rd& r = q.front(); dout = mem[r.a & 0x3ffffff]; dr = true; ++r.a; if (--r.n == 0) q.pop_front(); }
  if (rd) { if (a >> 26 != 1) ++stray; q.push_back({a, bl, cyc + lat + rnd() % 8}); if (q.size() > 200) { printf("too many reads\n"); exit(1);} }
  if (we) { if (!wn) { wa = a; wn = bl; } if (wa >> 26 != 1) ++stray; mem[wa & 0x3ffffff] = din; ++wa; --wn; }
  { int st = d->rootp->cmdproc__DOT__st; ++hst[st]; if (st == 17 || st == 18) { auto r=d->rootp; if (st==17) { if (r->cmdproc__DOT__sc_done) ++h2[0]; else if (!r->cmdproc__DOT__sc_go) ++h2[1]; else if (r->cmdproc__DOT__fq_push) ++h2[2]; else ++h2[3]; if (r->cmdproc__DOT__v4) { ++h2[4]; h2[5] += r->cmdproc__DOT__in4; } } else { ++h2[r->cmdproc__DOT__ld_rdy ? 6 : 7]; if (r->cmdproc__DOT__bpend) ++h2[8]; if (r->cmdproc__DOT__tpend) ++h2[9]; if(!r->cmdproc__DOT__kmore) ++h2[10]; } } }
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
int main(int c, char** v) {
  bool keep = false; int maxl = 1 << 30; std::string out;
  for (int i = 2; i < c; ++i) { if (!strcmp(v[i], "keep")) keep = true; sscanf(v[i], "lat=%d", &lat); sscanf(v[i], "lists=%d", &maxl); if (!strncmp(v[i], "out=", 4)) out = v[i] + 4; sscanf(v[i], "seed=%u", &rs); }
  Verilated::randReset(2); Verilated::randSeed(rs); d = new Vcmdproc; d->reset = 1; for (int i = 0; i < 20; ++i) tick();
  W(C) = 0; W(C + 32) = 0; d->reset = 0; while (W(C + 32) >> 32 == 0) tick();
  u64 busy = 0, k[4] = {}, look = 0, miss = 0, occ = 0, recs = 0, tt = 0, fl = 0, lists = 0, tris = 0;
  auto add = [&] { u64 w = W(C + 64); busy += (u32)w; w = W(C + 88); for (int i = 0; i < 4; ++i) k[i] += (w >> 16 * i & 0xffff) * 256;
    w = W(C + 96); look += (u32)w; miss += w >> 32; w = W(C + 104); occ += (u32)w; recs += w >> 32; w = W(C + 112); tt += (u32)w; fl += w >> 32; ++lists; };
  if (!strcmp(v[1], "tri")) {
    FILE* f = fopen("sim_mem.bin", "rb"); fread(B(C), 1, 0x800000, f); fclose(f); W(C) = seq | 0x47434457ull << 32; W(C + 32) = 0;
    f = fopen("sim_cmds.txt", "r"); u64 r[5]; int part = 0;
    while (fscanf(f, "%llx %llx %llx %llx %llx", r, r + 1, r + 2, r + 3, r + 4) == 5) { if (keep && part++) r[0] |= 1ull << 48; if (!run(r[0], r[1], r[2], r[3], r[4])) return 1; add(); }
    std::vector<u32> ref(640 * 480 * 2); f = fopen("sim_ref.bin", "rb"); fread(ref.data(), 4, ref.size(), f); fclose(f);
    int bad = 0, zb = 0; for (int i = 0; i < 640 * 480; ++i) { bad += ((u32*)B(C + 0x100000))[i] != ref[i]; zb += (((u32*)B(C + 0x400000))[i] & 0xffffff) != ref[640 * 480 + i]; }
    printf("pixels that differ %d, depth %d; ", bad, zb);
  } else {
    FILE* f = fopen(v[1], "rb"); u32 h[3], fb = 0; u64 r[4]; bool same = false, first = true; std::vector<unsigned char> b;
    while (fread(h, 4, 3, f) == 3 && (int)lists < maxl) {
      b.resize(h[2]); if (h[2] && fread(b.data(), 1, h[2], f) != h[2]) break; char x = h[0] & 255, y = h[0] >> 8 & 255;
      if (x == 'F') fb = h[1]; else if (x == 'M') memcpy(B((y == 'F' ? fb : C) + h[1]), b.data(), h[2]);
      else if (x == 'R') { memcpy(r, b.data(), 32); same = h[1]; }
      else if (x == 'L') { memcpy(B((u32)r[0]), b.data(), h[2]); u64 w5 = (r[0] & 0xffffffffffffull) | (u64)(keep && same && !first) << 48; first = false;
        if (!run(w5, r[1], r[2], r[3], fb | 1ull << 32 | 1ull << 34)) return 1; add(); tris += r[0] >> 32 & 0xffff; }
    }
    if (!out.empty()) { FILE* o = fopen(out.c_str(), "wb"); fwrite(B(fb + 0x1c0000), 1, 2560 * 528, o); std::vector<u32> z(640 * 528); memcpy(z.data(), B(C + 0x100000), z.size() * 4); for (auto& q : z) q &= 0xffffff; fwrite(z.data(), 4, z.size(), o); fclose(o); }
  }
  printf("lists %llu tris %llu busy_ms %.2f draw %.2f texwait %.2f tload %.2f tstore %.2f | lookups %llu misses %llu inflight %llu records_ms %.2f tiletris %llu flush_ms %.2f stray %llu\n",
    lists, tris, busy / 1e5, k[0] / 1e5, k[1] / 1e5, k[2] / 1e5, k[3] / 1e5, look, miss, occ, recs / 1e5, tt, fl / 1e5, stray);
  static const char* n[] = {"WAIT","RD","RDATA","CHECK","FILLSET","FILL","REPORT","RPT2","RPT3","RPT4","LOADRD","LOADDATA","CLEAR","SCANA","SCANW","SCANB","TRILOAD","RASTER","DRAIN","OUTPRE","OUTSTART","OUTRUN","NEXTTILE","TAGCLR","ROWSCAN","TILESCAN","TLOAD","CPRD","CPW0","CPW1","CPW2","RPTA","RPTB"};
  for (int i = 0; i < 33; ++i) if (hst[i] > 2000) printf("%-9s %7.2f ms %5.1f%%\n", n[i], hst[i] / 1e5, 100. * hst[i] / cyc);
  const char* m[]={"R done","R full queue","R pixel","R empty group","v4","inside","D ready","D loading","D bpend","D tpend","D last"}; for (int i=0;i<11;++i) printf("%-14s %7.2f\n",m[i],h2[i]/1e5);
  return 0;
}
