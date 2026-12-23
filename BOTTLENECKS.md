# Where the time goes (23 December 2026)

Measured on a MiSTer at its normal 800 MHz, low resolution mode, frame skip 1, sound off. Speeds are percent of a real
GameCube. "Heavy part" is the last 20 seconds of a 125 second run of Luigi's Mansion from a cold start (about 28 % now); the
Animal Crossing figures leave out the first report (the loading screen). One run differs from the next by up to about 4 %, so smaller
differences than that mean nothing unless several runs agree.

## Result

| | before | now | change |
|---|---|---|---|
| Luigi's Mansion, heavy part | 21.5 | 28.8 (3 runs: 29.7, 27.2, 29.4) | +34 % |
| Animal Crossing | 24.7 | 30.3 to 31.4 | about +25 % |

"Before" for Luigi's Mansion already has the depth correction below in it.

## A correction to older figures

Earlier builds gave Luigi's Mansion old depth copies: only 3 of 537 copies differed from each other, where 203 of 514 should have.
Its older pictures were therefore not fully right, and "identical to the last build" did not show it. New reference pictures were
made after the fix (137 for Luigi's Mansion, 43 for Animal Crossing).

## Luigi's Mansion

The game copies the depth picture about 4 times a second in the heavy part, and uses it as a texture at once.

| share of the time, heavy part | ARM makes the copy | FPGA makes it |
|---|---|---|
| waiting for the FPGA to finish drawing first | 12.9 % (worst 5 seconds: 15.9 %), about 39 ms a copy | 0 |
| reading the depth back over the slow bus | 7.9 % (worst 8.3 %) | 0 |
| putting the finished copy into the game's memory | in the above | 4.2 % |

Of 20.8 %, 16.6 % was avoidable and is gone. The 4.2 % stays as long as the game's memory has to hold the copy.

| heavy part: running / waiting for a processor / asleep | before | now |
|---|---|---|
| game's processor | 21 / 14 / 66 % | 34 / 14 / 52 % |
| graphics commands | 78 / 16 / 6 % | 70 / 21 / 9 % |
| drawing thread | 65 / 6 / 28 % | 58 to 80 / 9 to 12 / 7 to 9 % |
| FPGA busy | 66 % | 57 % |

**Next limit: the two processors.** The game's thread waits for the graphics threads for about half of the time, and those are ready
to run for about 90 % of it. No single stall is left; the work is spread over positions, lighting, triangle setup, reading vertices
and textures. More speed needs less ARM work for each triangle, or vertex work moved into the FPGA.

## Animal Crossing

There is no reading back at all, and the FPGA is busy only a third of the time. The game's thread runs 87 % of the time and waits for
the graphics thread 8 to 11 %.

**Next limit: the translated game code**, 76 % of the game's thread.

## What each change gave

| change | game | whole speed |
|---|---|---|
| FPGA makes the depth copies | Luigi's Mansion | +23 % |
| Faster FPGA core (next triangle ready early, changed rows only, larger texture cache) | Luigi's Mansion | about +8 % |
| Graphics thread helps or gives way when it has nothing to do | Luigi's Mansion | about +2 to +6 % (+6 % in 3 pairs of runs, but the runs overlap) |
| Direct writes to the graphics pipe | Animal Crossing | +7 % |
| Pairs of whole numbers translated | Animal Crossing | +7 % |
| Larger table for finding translated code, near exits | Animal Crossing | about +5 %, not measured apart |

Tried, correct, and no measurable gain: larger command bursts, cheaper triangle arithmetic, leaving out lights that add nothing,
waiting actively instead of sleeping. Slower by 2 % and switched off: a shorter exit from translated code. Not kept: loading triangles
into the FPGA two words a clock (1.3 % in the simulator).

## Final check of everything together

Translator self-test: 60,000 random programs, 0 differ. Pictures: 180, 0 differ. Depth copies made by the new core: 394 (139 different
ones), 0 differ from the same FPGA drawing read back and copied by the ARM. The FPGA's depth
itself, at full resolution with core C, against Dolphin's software renderer: 17 copies with real depth, 5.2 million points, 668 differ, each by the smallest
possible step. In the low resolution mode the two take different shortcuts, so they cannot be compared that way. Both games then ran for 15 minutes each without an error: Animal Crossing averaged 34 %, Luigi's
Mansion's intro kept repeating its heavy part at 27 to 34 %. This build also has the drawing thread stop waiting actively while the graphics
thread draws; the effect of that on speed was not measured apart.

## Through the launcher, with sound

The way it is really played, one run of about two minutes each: files as installed on 22 December (v0.3 with core C) against the new ones.

| | installed | new |
|---|---|---|
| Luigi's Mansion, last four reports | 18.7 % | 24.4 % |
| Animal Crossing, without the first report | 19.0 % | 25.9 % |

Both are a few points lower than the silent figures above: sound cost Luigi's Mansion 13 % of its speed and Animal Crossing 18 %.

**Fixed after that run.** Dolphin mixed 12 sound sources for every sample (Wii Remotes, Game Boy Advances, a Skylanders portal), used
or not. Sources that never made a sound are now left out, which cannot change what is heard. With sound on, 3 pairs of runs, no overlap:

| | mixing everything | leaving out silence | |
|---|---|---|---|
| Luigi's Mansion, heavy part | 25.2 % | 28.1 % | +12 % |
| Animal Crossing | 26.1 % | 30.6 % | +17 % |
| time of the sound thread, Animal Crossing | 29 % of a core | 5 % | |

The final build through the launcher again, one run each with sound: Luigi's Mansion 18.7 -> 27.9 % (last four reports), Animal Crossing
18.6 -> 29.5 %. It passed the same self-test, pictures and depth copies as above, and 15 minutes of each game with sound on.

## The FPGA core

| | installed (C) | new |
|---|---|---|
| logic | 14,863 ALMs (35 %) | 15,335 (37 %) |
| memory blocks | 288 of 553 | 391 |
| multipliers | 98 of 112 | 98 |
| worst setup / hold slack | 0.417 / 0.254 ns | 0.548 / 0.242 ns |
| heaviest recorded scene, simulator | 219 ms | 137 ms |

## Drawing mistakes found after this report

In the intro of Luigi's Mansion two crows, their branch and the front door were solid white, and Luigi's own flashlight shadows were
missing. The pictures above did not show it: they stop before the crows, and were compared with our own earlier pictures, which had the
mistake too. Fixed, all on the ARM side, the core is the same:

- A texture whose divisor (q) is below zero over the whole triangle was left out, and the core then takes white. The game's shadows
  use such a texture.
- A corner without a position (the game divides by zero for its light when a scene has none) became a triangle at depth 0. It is now
  left out.
- A vertex colour the game has switched off counted as white instead of black.

After it: self-test 60,000 programs, 0 differ; Animal Crossing 43 pictures, 0 differ; 394 depth copies, 0 differ; Luigi's Mansion 137
pictures, 7 differ, because the shadows are there now. Four pictures were also drawn by Dolphin's software renderer (low resolution mode); three
were looked at side by side. The crows and the shadow on the glove are the same there. The two are not equal pixel for pixel: they scale
and smooth textures in different ways. The 7 old reference pictures are therefore wrong and must not be used again.

## Picture copies made by the FPGA

In the foyer of Luigi's Mansion the ARM spent a third of its graphics thread on copying the picture back and turning it into textures.
The core does that now, and Dolphin no longer loads textures for its texture cache, which this renderer never reads.

| Foyer, average speed, one run each | |
|---|---|
| before | 11.2% |
| copies by the core | 15.5% |
| and without the unused texture loading | 16.1% (too close to call) |

Checked: 41 copies of all kinds in the simulator against C code, with 3 memory timings; on the MiSTer 690 copies made by both the core and the
ARM. All 545 colour copies were equal. One of 145 depth copies was not, at a change of scene; the likely reason is that the game had used
that memory again before the comparison, but that was not proven. Luigi's Mansion 162 pictures, Animal Crossing 43 pictures and 396 copies
against the references: 0 differ.
