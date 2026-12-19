# Drawing GameCube pictures on the MiSTer's FPGA

Status: step 1 works on a real MiSTer (18 Dec 2026). The GCDraw core in `fpga/gcdraw` (built from
Template_MiSTer with Quartus 17.0.2 Lite) shows a 640x480 picture straight from shared DDR and fills
rectangles on command; `fpga/test/gctest.c` checks it from the ARM. 18% of the FPGA used.

## Why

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
