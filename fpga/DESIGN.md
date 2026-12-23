# Drawing GameCube pictures on the MiSTer's FPGA

Status, 22 Dec 2026: steps 1 to 4 work on a real MiSTer, as a proof of concept (see the README for
why it cannot reach full speed). The GCDraw core in `fpga/gcdraw` (Quartus 17.0.2 Lite,
Template_MiSTer) uses 35% of the FPGA's logic, 36% of its block memory bits and 98 of its 112 DSPs
(88%), MiSTer's own framework included; the drawing part alone uses 65 DSPs. It meets timing at
100 MHz with 0.33 ns to spare.

## What the core does

- Takes lists of up to 512 set-up triangles (256-byte records) from shared DDR. Each list is
  drawn in 32x32 tiles: the tile's colour and depth are loaded (or filled with the clear colour),
  every triangle touching it is drawn, and the tile is stored again.
- Per pixel: edge test, depth (24 bit, all 8 GX compares), Gouraud colour, perspective-correct
  texture coordinates (two pipelined dividers), wrap/clamp/mirror, a 1024-line texture cache,
  every TEV stage, alpha test (both compares, all 4 ways of joining them) and
  blending (GX factors, subtract), and separate colour, alpha and fixed-alpha writes. One pixel a clock.
- TEV stages are passes: each stage is a record of its own that goes over the triangle again. The
  shading registers of each pixel wait in a 1024 x 176 bit memory in between, and only the last pass
  does the alpha test, depth and blending. A triangle's passes must be in one list.
- Fog is one more pass. Its strength is a 1024-texel texture, looked up at A / (B - z) - C, which the
  texture coordinate divider works out exactly for each pixel.
- Ignores the control block until word 0 carries a signature. After power-on the memory holds
  rubbish, which v0.2-poc could take for a command.
- Takes the first signed command it sees after loading as already done. When the core is loaded a second
  time, memory still holds the last run's command, but its triangle list has been overwritten since.
- Every address it makes is forced into the FPGA's half of the 1 GB of memory, so a bad list cannot
  reach Linux.
- A scanner tests 4 pixels at a time against the three edges, skips groups outside the triangle,
  and leaves a row once it has passed the triangle; a small queue keeps texture stalls away from it.
- Copies the finished picture to the framebuffer that MiSTer's scaler shows, so the ARM never
  touches the picture.
- Reports where its time went (drawing, texture waits, tile loads and stores).

Dolphin's side is `FastFpga.inl` in the patch: it turns the software renderer's triangles into
records, uploads each texture once, and turns EFB-to-picture copies into the core's copy command.

## Results

| | ARM only | GCDraw |
| --- | --- | --- |
| 512 random triangles (gctri) | 1345 ms | 62 ms |
| Animal Crossing, first 90 s | 11% | 26% |
| Luigi's Mansion, first 90 s | 25% | 52 to 55% |

## Since 23 Dec 2026

37% of the logic, 391 of 553 memory blocks, 98 DSPs; 0.55 ns to spare at 100 MHz. The heaviest recorded scene takes 137 ms in the
simulator, where it took 219 ms.

- The next triangle is read and set up while the last one is still being drawn, and starts without the pipeline running empty.
- Tiles load only the rows and the parts (colour, depth) that are needed, and store only the rows that changed.
- The texture cache has 4096 lines (128 KB).
- The core turns its depth picture into a texture itself (bit 36 of command word 1). Dolphin uses that with `DOLPHIN_FPGA_COPY=1`.
- It does the same with the picture (bit 37): RGB565 or RGBA8, full or half size, any box that starts at an even column and has an even
  width. `DOLPHIN_FPGA_COPY=2` turns both on. This core uses 15,562 ALMs (37%), 391 memory blocks and 98 DSPs, 0.298 ns to spare.

`fpga/sim/fast` has a faster simulator (Verilator) that replays recorded scenes and compares the result with an earlier core's.

## Not done

Bilinear filtering, indirect and depth textures, logic operations, fog range adjustment, EFB colour copies in other formats than RGB565 and RGBA8 (they
come back to the ARM), and 2 pixels a clock. None of these would lift the ceiling: the ARM translating the
PowerPC code is the limit on this board.

## Checking

`fpga/test/gctri.c` draws random triangles with every feature on the board and compares colour and
depth with the same maths on the ARM. `fpga/sim` runs the RTL in Icarus Verilog on the same
memory image; `boot_tb.sv` there starts the core with random memory and counts accesses outside the
control block. Quartus 17 builds a wire that is used before its register is declared without
complaint, but builds the wrong logic; compile with Icarus first.

## Why (the original plan)

Measured with the 18 Dec build (FAST launcher, 1 GHz, menu paused):

| Game, scene | Game speed | Where the time goes |
| --- | --- | --- |
| Luigi's Mansion, mansion hall | about 7.5% | drawing: about 85% of both cores; game code 14% of the main core |
| Animal Crossing, after the intro | about 16% | drawing: game code is 15% of the main core |
| 240p Test Suite | 45 to 67% (menu launch) | drawing, then showing the picture |
| Melee fight | 14.5% | game code; 17.5% even with almost no drawing |

For most games the ARM spends its time drawing. The FPGA sits unused while Dolphin runs.

## Shape

- A MiSTer core built from Template_MiSTer, loaded with `load_core` through `/dev/MiSTer_cmd`
  like any other core, so MiSTer's own HDMI, scaler, audio (ALSA through `alsa.sv`) and menu
  keep working.
- Shared memory: the core reaches DDR through `DDRAM_*` (64 bit). Its addresses map to physical
  0x30000000 upward, which Dolphin maps through `/dev/mem` (write-combining, as DreamSTer's
  `mem_wc` module does).
- Picture out: the core sets `FB_EN`, `FB_BASE`, `FB_WIDTH`... so MiSTer's scaler shows the
  finished picture straight from DDR. The ARM never copies a picture again.

Region layout (first draft):

| Offset | Size | What |
| --- | --- | --- |
| 0x000000 | 64 KB | control block: ring heads and tails, frame counter, status |
| 0x010000 | 4 MB | command ring: triangles and state changes, written by Dolphin |
| 0x400000 | 8 MB | textures, decoded or raw, uploaded by Dolphin on first use |
| 0xC00000 | 2 x 1.2 MB | pictures (XFB) shown by the scaler, double buffered |
| 0xF00000 | 2 MB | EFB colour and depth, for copies the CPU needs back |

## Order of work

1. Bring-up: core shows a picture Dolphin writes into DDR; core fills rectangles on command.
   Proves loading, memory mapping and the handshake.
2. Triangles: Dolphin's painter ring already holds set-up triangles in order; send them to the
   FPGA instead of drawing them. Edge functions, depth test, Gouraud colour, into an EFB kept in
   block RAM (320x240 in LOWRES first).
3. Textures: Dolphin uploads each texture once (hash checked), FPGA samples it.
4. TEV: one stage unit that runs each pixel through up to 16 stages, the way the GameCube does;
   blending, alpha test, fog.
5. EFB copies to textures and to the picture, done in the FPGA.

Each step is checked by drawing the same frames on the CPU and comparing.
