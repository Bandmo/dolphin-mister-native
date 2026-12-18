# Dolphin running on the MiSTer itself

The Dolphin GameCube emulator, built for the ARM chip inside the MiSTer (DE10-Nano). The game runs
on the MiSTer's own processor; no PC is involved. A full GameCube FPGA core does not fit this
board, so this takes the hybrid route DreamSTer takes for the Dreamcast: the ARM emulates the
console, and the FPGA helps where it can. Today the FPGA scales the picture; drawing on the FPGA
is the next step (see [`fpga/DESIGN.md`](fpga/DESIGN.md)).

**Experimental. It runs on a real MiSTer, but far below full speed.** Sound plays through the
MiSTer's outputs but is choppy, since the game runs slowly. Measured on 17 and 18 December 2026
with `LOWRES=1`:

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

In most games the ARM spends its time drawing, which is why drawing is moving to the FPGA. Melee
fights are limited by the game's own code instead: about 17.5% even with almost no drawing.

![Melee fights on the MiSTer](docs/melee-fights.png)


## Put it on the MiSTer

1. Download the latest release zip from this repository's Releases page and copy everything inside
   its `sdcard/` folder to the top of the MiSTer's SD card (`/media/fat`). It adds
   `dolphin/`, `Scripts/Dolphin_GameCube.sh` and `games/GameCube/`, and replaces nothing that comes
   with MiSTer. (The repository itself holds the source and scripts; the built program, `padfeed` and
   Dolphin's `Sys` folder are in the release.)
2. Put a disc image (.iso, .gcm, .rvz, .ciso or .gcz) in `games/GameCube/`.
3. On the MiSTer, open the Scripts menu and run `Dolphin_GameCube`.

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
| `FAST` | 1 | While the game runs, pauses MiSTer's own menu program (it uses about half a CPU core) and runs the CPU at 1 GHz instead of 800 MHz (a mild overclock, as in DreamSTer). Both go back to normal when Dolphin stops. 0 leaves them alone |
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
and new code and counts differences.

## Credits

- [Dolphin](https://github.com/dolphin-emu/dolphin), GPL-2.0-or-later.
- The hybrid ARM plus FPGA approach, the 1 GHz boost and the menu pause follow
  [DreamSTer](https://github.com/skmp/DreamSTer).
- [MiSTer](https://github.com/MiSTer-devel) and its core template.

No games or console firmware are included. Use disc images of games you own.
