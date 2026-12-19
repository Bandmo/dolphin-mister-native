// Drawing on the MiSTer's FPGA (the GCDraw core). Set DOLPHIN_FPGA=1 with the core loaded.
// Every triangle and EFB clear goes to the FPGA as a record in a draw list; the EFB lives in
// shared memory and comes back to the ARM only when Dolphin needs to read it.
// Included at the end of FastRaster.inl, inside namespace Fast.

#include <fcntl.h>
#include <linux/fb.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

namespace Fpga
{
// Shared memory. The framebuffer device maps its memory write-combined, which is several times
// faster for the ARM than /dev/mem; the FPGA reaches both.
constexpr u32 CTRL_PHYS = 0x30000000;
constexpr u32 DEPTH_OFF = 0x100000;  // in the /dev/mem area
constexpr u32 MEM_SIZE = 0x400000;
constexpr u32 LIST_OFF = 0x140000;   // in the framebuffer area: picture 0..0x12c000 first
constexpr u32 LIST_TRIS = 512;
constexpr u32 NUM_LISTS = 4;
constexpr u32 EFB_OFF = 0x1c0000;
constexpr u32 TEX_OFF = 0x320000;
constexpr u32 STRIDE = EFB_WIDTH * 4;
constexpr u32 TILES_X = EFB_WIDTH / 32, TILES_Y = (EFB_HEIGHT + 31) / 32;

struct Record
{
  s64 w[32];
};

static bool s_on = false;
static bool s_tried = false;
static volatile u64* s_ctrl;
static u8* s_mem;    // /dev/mem area
static u8* s_fb;     // framebuffer area
static u32 s_fb_phys, s_fb_size;
static u32 s_list = 0, s_count = 0;
static u32 s_seq = 0;
static bool s_busy = false;
static s32 s_dirty_top = EFB_HEIGHT, s_dirty_bottom = -1;  // rows the FPGA changed since the ARM looked
static u64 s_lists = 0, s_tris = 0, s_wait_us = 0, s_down_us = 0;

static bool Init()
{
  s_tried = true;
  if (!std::getenv("DOLPHIN_FPGA"))
    return false;
  const int mfd = open("/dev/mem", O_RDWR | O_SYNC | O_CLOEXEC);
  const int ffd = open("/dev/fb0", O_RDWR | O_CLOEXEC);
  fb_fix_screeninfo fix{};
  if (mfd < 0 || ffd < 0 || ioctl(ffd, FBIOGET_FSCREENINFO, &fix) < 0 || fix.smem_len < 0x7e0000)
  {
    std::fprintf(stderr, "FPGA: cannot open the shared memory\n");
    return false;
  }
  void* m = mmap(nullptr, MEM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, CTRL_PHYS);
  void* f = mmap(nullptr, fix.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, ffd, 0);
  if (m == MAP_FAILED || f == MAP_FAILED)
  {
    std::fprintf(stderr, "FPGA: cannot map the shared memory\n");
    return false;
  }
  s_mem = static_cast<u8*>(m);
  s_ctrl = reinterpret_cast<volatile u64*>(s_mem);
  s_fb = static_cast<u8*>(f);
  s_fb_phys = u32(fix.smem_start);
  s_fb_size = fix.smem_len;
  // Is the core there? Its heartbeat moves.
  const u32 beat = u32(s_ctrl[4] >> 32);
  usleep(20000);
  if (u32(s_ctrl[4] >> 32) == beat)
  {
    std::fprintf(stderr, "FPGA: the GCDraw core is not running\n");
    return false;
  }
  s_seq = u32(s_ctrl[4]);
  // Clear the EFB and depth buffer, and show the picture Dolphin draws into the framebuffer area.
  std::memset(s_fb + EFB_OFF, 0, STRIDE * TILES_Y * 32);
  for (u32 i = 0; i < EFB_WIDTH * TILES_Y * 32; ++i)
    reinterpret_cast<volatile u32*>(s_mem + DEPTH_OFF)[i] = 0xffffff;
  s_ctrl[10] = 640 | 480u << 16 | u64(2560) << 32;
  s_ctrl[1] = s_fb_phys | 1ull << 32;
  std::fprintf(stderr, "FPGA: drawing on the GCDraw core (shared memory at 0x%08x)\n", s_fb_phys);
  return true;
}

static bool On()
{
  if (!s_tried)
    s_on = Init();
  return s_on;
}

static u32 Done()
{
  return u32(s_ctrl[4]);
}

static void WaitIdle()
{
  if (!s_busy)
    return;
  const auto start = std::chrono::steady_clock::now();
  while (Done() != s_seq)
  {
    if (std::chrono::steady_clock::now() - start > std::chrono::seconds(2))
    {
      std::fprintf(stderr, "FPGA: no answer from the core, drawing stopped\n");
      s_on = false;
      break;
    }
  }
  s_wait_us += std::chrono::duration_cast<std::chrono::microseconds>(
                   std::chrono::steady_clock::now() - start)
                   .count();
  s_busy = false;
}

static Record* ListBase(u32 list)
{
  return reinterpret_cast<Record*>(s_fb + LIST_OFF + list * LIST_TRIS * sizeof(Record));
}

static void Submit()
{
  if (s_count == 0)
    return;
  WaitIdle();
  const u32 list_phys = s_fb_phys + LIST_OFF + s_list * LIST_TRIS * sizeof(Record);
  s_ctrl[5] = list_phys | u64(s_count) << 32;
  s_ctrl[6] = (s_fb_phys + EFB_OFF) | u64(STRIDE) << 32 | u64(TILES_X) << 48 | u64(TILES_Y) << 56;
  s_ctrl[9] = (CTRL_PHYS + DEPTH_OFF) | 1ull << 32 | 1ull << 33;
  s_ctrl[1] = s_fb_phys | 1ull << 32 | 1ull << 34;
  __sync_synchronize();
  s_ctrl[0] = ++s_seq;
  s_busy = true;
  ++s_lists;
  s_list = (s_list + 1) % NUM_LISTS;
  s_count = 0;
}

static Record& NewRecord(s32 top, s32 bottom)
{
  if (s_count == LIST_TRIS)
    Submit();
  s_dirty_top = std::min(s_dirty_top, top);
  s_dirty_bottom = std::max(s_dirty_bottom, bottom);
  ++s_tris;
  return ListBase(s_list)[s_count++];
}

static u64 Pack(s64 lo, s64 hi)
{
  return u32(lo) | u64(u32(hi)) << 32;
}

static s64 Fix(double v, double scale)
{
  const double r = v * scale;
  return r > 9.0e18 ? s64(9.0e18) : r < -9.0e18 ? s64(-9.0e18) : s64(r);
}

static u64 BoxWord(s32 x0, s32 y0, s32 x1, s32 y1, bool zen, u32 zfunc, bool zwrite, bool cwrite)
{
  return u64(x0) | u64(y0) << 12 | u64(x1) << 24 | u64(y1) << 36 | u64(zen) << 48 |
         u64(zfunc & 7) << 49 | u64(zwrite) << 52 | u64(cwrite) << 53;
}

// ---------------------------------------------------------------- textures

struct Uploaded
{
  u64 hash;
  u32 addr[11];
};
static std::map<const Texture*, Uploaded> s_uploaded;
static u32 s_tex_top = TEX_OFF;

static u32 Upload(const Texture* tex, u32 level)
{
  auto it = s_uploaded.find(tex);
  if (it == s_uploaded.end() || it->second.hash != tex->hash)
  {
    Uploaded u{};
    u.hash = tex->hash;
    it = s_uploaded.insert_or_assign(tex, u).first;
  }
  if (it->second.addr[level])
    return it->second.addr[level];
  const Texture::Level& l = tex->levels[level];
  const u32 bytes = (u32(l.width) * u32(l.height) * 4 + 63) & ~63u;
  if (s_tex_top + bytes > s_fb_size)
  {
    // Full: start again once nothing in flight uses the old textures.
    Submit();
    WaitIdle();
    s_uploaded.clear();
    s_tex_top = TEX_OFF;
    it = s_uploaded.insert_or_assign(tex, Uploaded{tex->hash, {}}).first;
    if (bytes > s_fb_size - TEX_OFF)
      return 0;
  }
  const u32 off = s_tex_top;
  s_tex_top += bytes;
  const u32* src = tex->pixels.data() + l.offset;
  for (s32 y = 0; y < l.height; ++y)
    std::memcpy(s_fb + off + size_t(y) * l.width * 4, src + size_t(y) * l.stride, size_t(l.width) * 4);
  it->second.addr[level] = s_fb_phys + off;
  return s_fb_phys + off;
}

// ---------------------------------------------------------------- triangles

static double PlaneAt(const Slope& s, s32 x, s32 y)
{
  return double(s.f0) + double(s.dfdx) * (double(s.xOff) + double(x - s.x0)) +
         double(s.dfdy) * (double(s.yOff) + double(y - s.y0));
}

static void PlaneFix(const Slope& s, s32 bx, s32 by, double scale, s64* base, s64* dx, s64* dy)
{
  *base = Fix(PlaneAt(s, bx, by), scale);
  *dx = Fix(s.dfdx, scale);
  *dy = Fix(s.dfdy, scale);
}

static bool UsesRas(const TevStageCombiner::ColorCombiner& cc)
{
  for (const TevColorArg a : {TevColorArg(cc.a), TevColorArg(cc.b), TevColorArg(cc.c), TevColorArg(cc.d)})
    if (a == TevColorArg::RasColor || a == TevColorArg::RasAlpha)
      return true;
  return false;
}

static void Triangle(s32 minx, s32 maxx, s32 miny, s32 maxy, const s32 (&c)[3], const s32 (&dx)[3],
                     const s32 (&dy)[3], const OutputVertexData* v0, const OutputVertexData* v1,
                     const OutputVertexData* v2, const Slope& zs, const Slope& ws,
                     const Slope (&cs)[2][4], const Slope (&ts)[8][3])
{
  const s32 x0 = minx, y0 = miny, x1 = maxx - 1, y1 = maxy - 1;
  Record& R = NewRecord(y0, y1);
  for (int e = 0; e < 3; ++e)
  {
    // Dolphin draws a pixel when c + dx * 16y - dy * 16x > 0.
    R.w[2 * e] = s64(Pack(-16 * s64(dy[e]), 16 * s64(dx[e])));
    R.w[2 * e + 1] = s64(c[e]) - 1;
  }
  const bool zen = bpmem.zmode.test_enable;
  R.w[6] = s64(BoxWord(x0, y0, x1, y1, zen, u32(CompareMode(bpmem.zmode.func)), bpmem.zmode.update_enable,
                       bpmem.blendmode.color_update));
  PlaneFix(zs, x0, y0, 16777216.0, &R.w[7], &R.w[8], &R.w[9]);
  // Colour channel 0 (Dolphin keeps A, B, G, R)
  s64 cb[4], cdx[4], cdy[4];
  for (int k = 0; k < 4; ++k)
  {
    if (bpmem.genMode.numcolchans > 0)
      PlaneFix(cs[0][3 - k], x0, y0, 65536.0, &cb[k], &cdx[k], &cdy[k]);
    else
      cb[k] = 255 << 16, cdx[k] = cdy[k] = 0;
  }
  for (int k = 0; k < 4; ++k)
    R.w[10 + k] = s64(Pack(cb[k], cdx[k]));
  R.w[14] = s64(Pack(cdy[0], cdy[1]));
  R.w[15] = s64(Pack(cdy[2], cdy[3]));

  // Texture of the first stage
  u32 mode = 0;
  const auto& order = bpmem.tevorders[0];
  const Texture* tex = nullptr;
  if (order.getEnable(0))
    tex = GetTexture(order.getTexMap(0));
  if (tex)
  {
    const u32 texmap = order.getTexMap(0);
    const u32 coord = std::min<u32>(order.getTexCoord(0), 7);
    const bool proj = !(v0->texCoords[coord].z == 1.0f && v1->texCoords[coord].z == 1.0f &&
                        v2->texCoords[coord].z == 1.0f);
    const Slope& qs = proj ? ts[coord][2] : ws;
    const Slope& ss = ts[coord][0];
    const Slope& tts = ts[coord][1];
    double qmax = 0, qmin = 1e30;
    for (const s32 x : {x0, x1})
      for (const s32 y : {y0, y1})
      {
        const double q = PlaneAt(qs, x, y);
        qmax = std::max(qmax, std::abs(q));
        qmin = std::min(qmin, q);
      }
    if (qmin > 0 && qmax > 0)
    {
      // Mipmap level from texels per pixel
      const auto unit = bpmem.tex.GetUnit(texmap);
      u32 level = 0;
      u32 levels = 0;
      while (levels < 11 && tex->levels[levels].width > 0)
        ++levels;
      if (unit.texMode0.mipmap_filter != MipMode::None && levels > 1)
      {
        const auto& p0 = v0->screenPosition;
        const auto& p1 = v1->screenPosition;
        const auto& p2 = v2->screenPosition;
        const double pixels =
            std::abs((p1.x - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (p1.y - p0.y));
        const auto& a = v0->texCoords[coord];
        const auto& b = v1->texCoords[coord];
        const auto& cc = v2->texCoords[coord];
        double texels;
        if (!proj)
          texels = (b.x - a.x) * (cc.y - a.y) - (cc.x - a.x) * (b.y - a.y);
        else
          texels = (a.x * (b.y * cc.z - cc.y * b.z) - b.x * (a.y * cc.z - cc.y * a.z) +
                    cc.x * (a.y * b.z - b.y * a.z)) /
                   (double(a.z) * b.z * cc.z);
        texels = std::abs(texels);
        if (pixels > 0 && texels > pixels)
        {
          const double lod = 0.5 * std::log2(texels / pixels) + (unit.texMode0.lod_bias / 32.0);
          const u32 max_level = std::min<u32>(levels - 1, unit.texMode1.max_lod >> 4);
          level = std::min<u32>(u32(std::max(0.0, lod + 0.5)), max_level);
        }
      }
      const Texture::Level& l = tex->levels[level];
      const u32 addr = Upload(tex, level);
      if (addr && l.width > 0 && l.width <= 2048 && l.height > 0 && l.height <= 2048)
      {
        // q scaled so its largest value is 2^24; s and t in 1/256 texel of this level.
        const double k = 16777216.0 / qmax;
        const double st_scale = k * 256.0 / double(1 << level);
        // Move the texture by whole periods so the numbers stay small.
        const double cx = (x0 + x1) * 0.5, cy = (y0 + y1) * 0.5;
        const double qc = PlaneAt(qs, s32(cx), s32(cy));
        auto shift = [&](const Slope& p, double size) {
          const double u = PlaneAt(p, s32(cx), s32(cy)) / qc / double(1 << level);
          return std::floor(u / (2 * size)) * 2 * size;
        };
        const double su = shift(ss, l.width), sv = shift(tts, l.height);
        auto plane = [&](const Slope& p, double off, s64* out) {
          // (p - off * q * 2^level) scaled
          const double lv = double(1 << level);
          out[0] = Fix(PlaneAt(p, x0, y0) - off * lv * PlaneAt(qs, x0, y0), st_scale * 65536.0);
          out[1] = Fix(p.dfdx - off * lv * qs.dfdx, st_scale * 65536.0);
          out[2] = Fix(p.dfdy - off * lv * qs.dfdy, st_scale * 65536.0);
        };
        R.w[17] = Fix(PlaneAt(qs, x0, y0), k * 65536.0);
        R.w[18] = Fix(qs.dfdx, k * 65536.0);
        R.w[19] = Fix(qs.dfdy, k * 65536.0);
        plane(ss, su, &R.w[20]);
        plane(tts, sv, &R.w[23]);
        mode = UsesRas(bpmem.combiners[0].colorC) ? 1 : 2;
        R.w[16] = s64(u64(addr) | u64(l.width - 1) << 32 | u64(l.height - 1) << 43 |
                      u64(u32(WrapMode(unit.texMode0.wrap_s)) & 3) << 54 |
                      u64(u32(WrapMode(unit.texMode0.wrap_t)) & 3) << 56 | u64(mode) << 58);
      }
    }
  }
  if (mode == 0)
    R.w[16] = 0;
  // Alpha test and blending
  const u64 at = bpmem.alpha_test.hex, bm = bpmem.blendmode.hex;
  R.w[26] = s64((at >> 16 & 7) | (at & 255) << 3 | (at >> 19 & 7) << 11 | (at >> 8 & 255) << 14 |
                (at >> 22 & 3) << 22 | 1ull << 24 | (bm >> 8 & 7) << 25 | (bm >> 5 & 7) << 28 |
                (bm & 1) << 31 | (bm >> 11 & 1) << 32);
}

static void Clear(s32 left, s32 right, s32 top, s32 bottom, u32 color, u32 depth, bool color_on,
                  bool depth_on)
{
  if (left >= right || top >= bottom || (!color_on && !depth_on))
    return;
  Record& R = NewRecord(top, bottom - 1);
  std::memset(&R, 0, sizeof R);  // edges all zero: every pixel of the box is inside
  R.w[6] = s64(BoxWord(left, top, right - 1, bottom - 1, depth_on, 7, depth_on, color_on) | 1ull << 54);
  R.w[7] = s64(depth & 0xffffff) << 24;
  // color is A<<24 | G<<16 | B<<8 | R
  const u32 rgba[4] = {color & 0xff, color >> 16 & 0xff, color >> 8 & 0xff, color >> 24};
  for (int k = 0; k < 4; ++k)
    R.w[10 + k] = s64(rgba[k]) << 16;
}

// Copy the EFB rectangle into the picture at the start of the framebuffer memory, on the FPGA.
static void Picture(s32 left, s32 top, s32 right, s32 bottom)
{
  Submit();
  WaitIdle();
  left = std::clamp<s32>(left, 0, EFB_WIDTH - 2) & ~1;
  top = std::clamp<s32>(top, 0, EFB_HEIGHT - 1);
  const u32 rows = u32(std::clamp<s32>(bottom - top, 1, 480));
  const u32 words = std::min<u32>((u32((right - left + 1) / 2) + 63) & ~63u, 320);
  s_ctrl[2] = s_fb_phys + EFB_OFF + u32(top) * STRIDE + u32(left) * 4;
  s_ctrl[3] = s_fb_phys;
  s_ctrl[5] = words | u64(rows) << 16;
  s_ctrl[6] = u64(STRIDE) << 32 | u64(2560) << 48;
  s_ctrl[10] = (words * 2) | u64(rows) << 16 | u64(2560) << 32;
  s_ctrl[1] = s_fb_phys | 1ull << 32 | 1ull << 35;
  __sync_synchronize();
  s_ctrl[0] = ++s_seq;
  s_busy = true;
}

// Bring the rows the FPGA changed back into Dolphin's EFB.
static void Download()
{
  if (s_dirty_bottom < s_dirty_top)
    return;
  const auto start = std::chrono::steady_clock::now();
  const s32 top = std::max(s_dirty_top, 0), bottom = std::min<s32>(s_dirty_bottom, EFB_HEIGHT - 1);
  const bool rgba6 = bpmem.zcontrol.pixel_format == PixelFormat::RGBA6_Z24;
  static u32 row[EFB_WIDTH];
  for (s32 y = top; y <= bottom; ++y)
  {
    std::memcpy(row, s_fb + EFB_OFF + size_t(y) * STRIDE, sizeof row);
    u8* dst = EfbInterface::GetPixelPointer(0, u16(y), false);
    for (u32 x = 0; x < EFB_WIDTH; ++x)
    {
      const u32 p = row[x];
      const u32 r = p & 0xff, g = p >> 8 & 0xff, b = p >> 16 & 0xff, a = p >> 24;
      const u32 v = rgba6 ? (r >> 2) << 18 | (g >> 2) << 12 | (b >> 2) << 6 | a >> 2 :
                            r << 16 | g << 8 | b;
      dst[3 * x] = u8(v);
      dst[3 * x + 1] = u8(v >> 8);
      dst[3 * x + 2] = u8(v >> 16);
    }
  }
  s_dirty_top = EFB_HEIGHT;
  s_dirty_bottom = -1;
  s_down_us += std::chrono::duration_cast<std::chrono::microseconds>(
                   std::chrono::steady_clock::now() - start)
                   .count();
}

static void Sync()
{
  Submit();
  WaitIdle();
  Download();
  static auto last = std::chrono::steady_clock::now();
  const auto now = std::chrono::steady_clock::now();
  if (now - last > std::chrono::seconds(5))
  {
    std::fprintf(stderr, "FPGA: %llu lists, %llu triangles, waited %llu ms, copied back %llu ms\n",
                 (unsigned long long)s_lists, (unsigned long long)s_tris,
                 (unsigned long long)(s_wait_us / 1000), (unsigned long long)(s_down_us / 1000));
    last = now;
  }
}
}  // namespace Fpga
