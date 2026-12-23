# Dolphin running on the MiSTer itself

The Dolphin GameCube emulator, built for the ARM chip inside the MiSTer (DE10-Nano). The game runs
on the MiSTer's own processor; no PC is involved. A full GameCube FPGA core does not fit this
board, so this takes the hybrid route DreamSTer takes for the Dreamcast: the ARM emulates the
console, and the FPGA helps where it can. An FPGA core in this repository, GCDraw, draws the
GameCube's 3D pictures (see [`fpga/DESIGN.md`](fpga/DESIGN.md)).

**This is a proof of concept, not a way to play GameCube games.** Games boot and run on a real
MiSTer, but well below full speed, and sound is choppy because of it.

> **Do not use release v0.2-poc: it can freeze the MiSTer**, which then needs a power cycle. Its
> launchers switch the CPU from 800 MHz to 1 GHz, and on our board that switch froze the MiSTer, once
> with only the FPGA core loaded and no Dolphin running. Its FPGA core can also write over memory it
> should not touch when it starts. Both are fixed from v0.3-poc on. Replace all files of v0.2-poc
> together: its core and Dolphin do not work with the new ones.

## Where it ends up, and why it stops here

The build of 22 December 2026, through its own launchers with sound on: the average of the game
speeds logged in the first 95 seconds, one run each, CPU at 800 MHz, `LOWRES=1`:

| Game | ARM only | ARM + GCDraw core |
| --- | --- | --- |
| Animal Crossing | 16% (6 to 7% once the game itself runs) | 26% (16 to 20% once the game itself runs) |
| Luigi's Mansion | 16% | 50% (66 to 70% in the intro, 26 to 42% at the mansion) |

Release v0.3-poc is newer (23 December): a faster core and less work for the ARM took the heavy part of
Luigi's Mansion's intro from about 19% to 28% and Animal Crossing from about 19% to 30%, sound on, one run each: see
[`BOTTLENECKS.md`](BOTTLENECKS.md). Other scenes can be much slower: past the title screen of Luigi's Mansion, one
scene logged on 23 December ran at about 12%.

Drawing on the FPGA makes games two to three times as fast. It does not make games playable, and on this board
nothing will: what is left is the ARM translating the GameCube's PowerPC code, and a
Cortex-A9 at 800 MHz is about 5 times too slow for that. Even with drawing that took no time at all,
Animal Crossing would reach about 30%. A PowerPC built in this FPGA would run at about 100 MHz,
slower than emulating it. Realistically this board tops out around 40 to 50% in light games.

The way to full speed is a faster ARM next to the FPGA, such as the DE25-Nano's Cortex-A76 cores
(the same kind as a Raspberry Pi 5, which runs many GameCube games near full speed). The GCDraw
core and the MiSTer plumbing here carry over to such a board; the translator would be replaced by
Dolphin's own 64-bit ARM one. That is untested.

### Would a faster ARM be enough? A Raspberry Pi 5 test

To check the CPU side before buying anything, regular Dolphin (the same version, with its own 64-bit
ARM translator) ran on a Raspberry Pi 5 on 21 December 2026, in a container limited to 3 of its 4
cores, with drawing turned off and no speed limit. That measures only the part the DE10-Nano cannot
speed up: running the game's own code.

| Game, first 60 seconds | DE10-Nano, best case | Pi 5 (Cortex-A76, 2.4 GHz) | DE25-Nano estimate (A76 at 1.4 GHz) |
| --- | --- | --- | --- |
| Animal Crossing | about 30% | about 330% (286 to 467%) | about 190% |
| Melee, title and intro | | about 1200% | |
| F-Zero GX (Dolphin runs it on one core) | | about 610% | about 350% |
| Rogue Leader, lightest stretch | | about 330% | about 190% |
| Rogue Leader, heaviest stretches | | **60 to 70%** | **about 35 to 40%** |

The DE25-Nano figure only scales the Pi's by clock speed (1.4 GHz, as measured on that board by
[wolfSSL](https://www.wolfssl.com/wolfcrypt-performance-on-the-altera-agilex-5/); Intel lists the
A76 at up to 1.8 GHz in some Agilex 5 parts). Its memory and its two fast cores, against the Pi's
four, could pull it lower. Melee's number covers only its title and intro, not fights. So on a
DE25-Nano the CPU should keep up in most games, about twice over in Animal Crossing, but not in the
heaviest: Star Wars Rogue Squadron II: Rogue Leader fell to 60 to 70% for about a third of the minute
even on the Pi, so it would not reach full speed there. The other open question is drawing, which the
FPGA would then have to do completely, since that board has no graphics chip.

![Animal Crossing drawn by the FPGA](docs/fpga-animal-crossing.png)

### Drawing on the FPGA (`Dolphin_GameCube_FPGA`), experimental

The GCDraw core draws textured, depth-tested triangles with every TEV (shading) stage, fog,
alpha test and blending, in 32x32 tiles, at 100 MHz, and shows the finished picture through MiSTer's own scaler. Each change
is checked against the same maths on the ARM, pixel for pixel, on the board and in a simulator.

The intros of Luigi's Mansion and Animal Crossing now look like the ARM's own pictures, apart from
blockier textures. Release v0.2-poc drew the mansion washed out and striped, and mixed up the colours
of lit surfaces in both games. Only these two games have been looked at.

![Luigi's Mansion, forest](docs/fpga-luigi-forest.png) ![Luigi's Mansion, outside](docs/fpga-luigi-mansion.png)

What it does not do yet, so other scenes may draw wrong: smooth (bilinear) texture filtering, indirect
textures, depth textures, logic operations, and fog range adjustment. Effects that copy the picture into
a texture still go through the ARM, except depth copies, which the newest core makes itself.

### ARM only (`Dolphin_GameCube`)

Earlier measurements, 17 and 18 December 2026, `LOWRES=1`:

![First pictures on the MiSTer](docs/first-frames.png)

| Scene | Pictures per second | Game speed |
| --- | --- | --- |
| Melee memory card screen, `FRAMESKIP=1` | 13 | 44% |
| Melee character select, `FRAMESKIP=0` | 5.5 to 6.5 | 9 to 11% |
| Melee character select, `FRAMESKIP=auto` | 4.8 | 30 to 34% |
| Melee fight (Brinstar Depths), `FRAMESKIP=auto`, 18 Dec launcher (`FAST=1`) | 1.6 to 1.8 | 14.3% (was 9.1%, and 5.5% when started from the menu) |
| Same fight, `FRAMESKIP=0`, `FAST=1` | 3.5 to 3.8 | 6.0% (was 3.2%) |
| Melee fight, `FRAMESKIP=0` | 2.6 to 4.6 | 4 to 8% |
| Melee fight (Brinstar Depths), `FRAMESKIP=0`, single core | 1.4 to 1.6 | 2.3 to 2.7% |
| Same fight and moment, `DUALCORE=1` | 2.0 | 3.4% |
| 240p Test Suite, `FRAMESKIP=0`, started from the Scripts menu, 18 Dec launcher | 25 to 40 | 45 to 67% on most screens (was about 20%) |
| 240p Test Suite menu, `FRAMESKIP=0`, older launcher | 9.7 | 16% |
| Animal Crossing, after the intro, `FRAMESKIP=1` | 4.7 to 6 | about 16% |
| Luigi's Mansion, mansion hall, `FRAMESKIP=1` | 1.1 | about 7.5% |

In most games the ARM spends its time drawing, which is why drawing moved to the FPGA. Melee
fights are limited by the game's own code instead: about 17.5% even with almost no drawing.

![Melee fights on the MiSTer](docs/melee-fights.png)


## Put it on the MiSTer

1. Download the latest release zip from this repository's Releases page and copy everything inside
   its `sdcard/` folder to the top of the MiSTer's SD card (`/media/fat`). It adds
   `dolphin/`, `Scripts/Dolphin_GameCube.sh`, `Scripts/Dolphin_GameCube_FPGA.sh` and `games/GameCube/`, and replaces nothing that comes
   with MiSTer. (The repository itself holds the source and scripts; the built program, `padfeed` and
   Dolphin's `Sys` folder are in the release.)
2. Put a disc image (.iso, .gcm, .rvz, .ciso or .gcz) in `games/GameCube/`.
3. On the MiSTer, open the Scripts menu and run `Dolphin_GameCube`, or `Dolphin_GameCube_FPGA` to
   have the FPGA draw. The FPGA one loads the GCDraw core, runs the game with both cores, and loads
   the MiSTer menu again when the game stops.

The first picture can take minutes. Hold Start + Select on one pad, or Esc on a keyboard, for two seconds to quit (`log.txt` says which one asked). It also stops by
itself after 30 minutes.

If it fails, `dolphin/log.txt` on the SD card says why. Lines starting with `SPEED` give the real
frame rate.

Start with the 240p Test Suite: it is small and the lightest of the discs tested.

## Settings

Run it from a terminal to change these:

    LOWRES=0 LIMIT=3600 sh /media/fat/Scripts/Dolphin_GameCube.sh

| Setting | Default | Meaning |
| --- | --- | --- |
| `LOWRES` | 1 | 1 draws 3D and large backgrounds at 320x240, text in full. 0 draws everything in full |
| `FRAMESKIP` | 1 | Pictures left out after each one drawn. `auto` favours game speed, 0 draws all |
| `DUALCORE` | 0 | 1 runs the game's processor and the graphics commands on separate cores: 10 to 30% faster in fights, about 40% slower in menus |
| `FAST` | 1 | While the game runs, pauses MiSTer's own menu program (it uses about half a CPU core). It carries on when Dolphin stops. 0 leaves it alone. Up to v0.2-poc this also ran the CPU at 1 GHz, which can freeze the MiSTer |
| `SCALER` | 1 | Sets MiSTer's screen buffer to 640x480 while the game runs, so the FPGA scaler enlarges the picture for the TV instead of the ARM (showing a picture takes 4 to 5 ms instead of 16). Only works when started from the Scripts menu. 0 leaves the buffer alone |
| `SOUND` | 1 | 0 turns sound off, which is a little faster |
| `LIMIT` | 1800 | Seconds before it stops by itself |

## What was changed in Dolphin

- Draws straight to the MiSTer's screen (`/dev/fb0`); reads gamepads through `padfeed`.
- The software renderer's pixel code was rewritten for this chip and uses both cores.
- A new translator turns the GameCube's PowerPC code into ARM code. Dolphin has none for 32-bit ARM.
- Memory use is about 210 MB, down from about 300 MB.

To rebuild, apply `source/mister.patch` to Dolphin commit
`a33da0457293a4eafff6f7f2aabd86c739f4b58c`, then see `source/configure.sh`. It needs zig, cmake
and ninja. Dolphin is GPL-2.0-or-later, so anyone given the program must be able to get this source.

Built-in checks, set as environment variables: `DOLPHIN_JIT_TEST=1` compares the translator with
Dolphin's interpreter at startup, and `DOLPHIN_SW_VERIFY=1` draws every triangle with both the old
and new code and counts differences. `DOLPHIN_FPGA=1` (with the GCDraw core loaded) sends the
drawing to the FPGA and prints, every 5 seconds, where the FPGA's time went.

The GCDraw core is in `fpga/gcdraw` (Quartus 17.0.2 Lite, from Template_MiSTer). `fpga/test/gctri.c`
draws random triangles on the board and compares every pixel with the ARM's maths.
`fpga/sim/run.py` does the same in a simulator (Icarus Verilog, from OSS CAD Suite) using a
memory image `gctri` writes when built with `-DSIMDUMP`.

## Credits

Built by Bandmo with Claude (Anthropic's AI model), working in Claude Code. Claude wrote most of
the code: the ARM PowerPC translator, the Dolphin changes for MiSTer, the GCDraw FPGA core, and the
test programs and simulator. Claude also ran the tests and measurements on a real MiSTer. Bandmo
directed the project, supplied and set up the hardware, and tested the results on the TV.

- [Dolphin](https://github.com/dolphin-emu/dolphin), GPL-2.0-or-later.
- The hybrid ARM plus FPGA approach, the menu pause and the 1 GHz boost (since removed) follow
  [DreamSTer](https://github.com/skmp/DreamSTer).
- [MiSTer](https://github.com/MiSTer-devel) and its core template.

No games or console firmware are included. Use disc images of games you own.
