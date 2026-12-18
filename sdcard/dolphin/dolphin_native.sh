#!/bin/sh
# Runs Dolphin on the MiSTer itself. Stops by itself after LIMIT seconds.
# The Scripts menu runs scripts on one CPU core only; let Dolphin use both.
taskset -p 3 $$ >/dev/null 2>&1
DIR=${DIR:-/media/fat/dolphin}
LIMIT=${LIMIT:-900}
GAME=${1:-$DIR/game.iso}
# LOWRES=1 draws a quarter of the pixels (320x240), which is much faster. LOWRES=0 for full detail.
[ "${LOWRES:-1}" = 1 ] && export DOLPHIN_LOWRES=1
# FRAMESKIP=n leaves out n pictures after each one drawn, so that the game itself runs faster.
# "auto" skips for as long as drawing takes.
export DOLPHIN_FRAMESKIP=${FRAMESKIP:-1}
# DUALCORE=1 runs the game and the graphics commands on separate cores: about 10 to 30% faster in fights, but menus get slower.
[ "${DUALCORE:-0}" = 1 ] && EXTRA="$EXTRA -C Dolphin.Core.CPUThread=True"
# SOUND=0 turns sound off (a little faster). Sound plays through the MiSTer's HDMI and analog outputs;
# it is choppy because the game runs slower than a real GameCube.
AUDIO="No Audio Output"; [ "${SOUND:-1}" = 1 ] && [ -w /dev/MrAudio ] && AUDIO=MiSTer
[ -f "$GAME" ] || { echo "No game at $GAME"; exit 1; }
[ -d /dev/shm ] || { mkdir -p /dev/shm && mount -t tmpfs shm /dev/shm; }
echo "Starting Dolphin. The first picture can take several minutes."
echo "Hold Start + Select (or press Esc) to quit. It also stops after $((LIMIT / 60)) minutes."
{ date; uname -a; free -m; } > "$DIR/log.txt" 2>&1

mkdir -p "$DIR/user/Config"
if [ ! -f "$DIR/user/Config/GCPadNew.ini" ]; then
cat > "$DIR/user/Config/GCPadNew.ini" <<'INI'
[GCPad1]
Device = Pipe/0/mister
Buttons/A = `Button A`
Buttons/B = `Button B`
Buttons/X = `Button X`
Buttons/Y = `Button Y`
Buttons/Z = `Button Z`
Buttons/Start = `Button START`
D-Pad/Up = `Button D_UP`
D-Pad/Down = `Button D_DOWN`
D-Pad/Left = `Button D_LEFT`
D-Pad/Right = `Button D_RIGHT`
Main Stick/Up = `Axis MAIN Y +`
Main Stick/Down = `Axis MAIN Y -`
Main Stick/Left = `Axis MAIN X -`
Main Stick/Right = `Axis MAIN X +`
C-Stick/Up = `Axis C Y +`
C-Stick/Down = `Axis C Y -`
C-Stick/Left = `Axis C X -`
C-Stick/Right = `Axis C X +`
Triggers/L = `Button L`
Triggers/R = `Button R`
Triggers/L-Analog = `Axis L +`
Triggers/R-Analog = `Axis R +`
INI
fi
# The SD card (exFAT) cannot hold a FIFO, so the pipes folder lives in memory.
mkdir -p "$DIR/user/Pipes"
while grep -q " $DIR/user/Pipes " /proc/mounts; do umount -l "$DIR/user/Pipes" || break; done
mount -t tmpfs -o size=64k pipes "$DIR/user/Pipes"
mkfifo "$DIR/user/Pipes/mister"

# SCALER=1 (default): a 640x480 screen buffer, which MiSTer's FPGA scaler enlarges for the TV.
# Copying the picture is then about 9 times less work for the ARM than filling a full HD buffer.
FBP=/sys/module/MiSTer_fb/parameters; OLDW=""
if [ "${SCALER:-1}" = 1 ] && [ -r $FBP/width ] && command -v vmode > /dev/null; then
  OLDW=$(cat $FBP/width); OLDH=$(cat $FBP/height)
  vmode -r 640 480 rgb32 > /dev/null 2>&1
  echo "SCALER: buffer $(cat $FBP/width)x$(cat $FBP/height) (was ${OLDW}x$OLDH)" >> "$DIR/log.txt"
fi
printf '\033[?25l'  # no text cursor on top of the picture
"$DIR/padfeed" --run "$DIR/dolphin-mister" -p fbdev -u "$DIR/user" -v "Software Renderer" \
  -C Dolphin.DSP.Backend="$AUDIO" -C Dolphin.Core.SIDevice0=6 \
  -C Logger.Options.WriteToConsole=True -C Logger.Options.Verbosity=3 \
  -C Logger.Logs.BOOT=True -C Logger.Logs.OSREPORT=True \
  $EXTRA -e "$GAME" >> "$DIR/log.txt" 2>&1 &
PID=$!
"$DIR/padfeed" "$DIR/user/Pipes/mister" $PID >> "$DIR/log.txt" 2>&1 &
PAD=$!
# FAST=1 (default): while the game runs, pause MiSTer's own menu program (it uses about half a CPU core even
# when idle) and run the CPU at 1 GHz instead of 800 MHz. Both go back to normal when Dolphin stops. FAST=0 leaves them alone.
CF=/sys/devices/system/cpu/cpu0/cpufreq; BOOST=/sys/devices/system/cpu/cpufreq/boost; MENU=""; OLDMAX=""; RESTORE=""
if [ "${FAST:-1}" = 1 ]; then
  MENU=$(pidof MiSTer MiSTer_Zaparoo 2>/dev/null)
  modprobe socfpga-cpufreq 2>/dev/null
  if [ -w "$CF/scaling_max_freq" ] && [ -w "$BOOST" ] && grep -q 1000000 "$CF/scaling_boost_frequencies" "$CF/scaling_available_frequencies" 2>/dev/null; then
    OLDMAX=$(cat "$CF/scaling_max_freq"); OLDBOOST=$(cat "$BOOST")
    echo 1 > "$BOOST"; echo 1000000 > "$CF/scaling_max_freq"
  fi
  # A separate watcher puts everything back once Dolphin has stopped, even if this script is stopped first.
  ( trap '' INT TERM HUP
    while kill -0 $PID 2>/dev/null; do sleep 1; done
    [ -n "$MENU" ] && kill -CONT $MENU
    [ -n "$OLDMAX" ] && { echo "$OLDMAX" > "$CF/scaling_max_freq"; echo "${OLDBOOST:-0}" > "$BOOST"; } ) > /dev/null 2>&1 &
  RESTORE=$!
  [ -n "$MENU" ] && kill -STOP $MENU
  echo "FAST: paused MiSTer menu ($MENU), CPU $(cat "$CF/scaling_max_freq" 2>/dev/null) kHz" >> "$DIR/log.txt"
fi
trap 'kill $PID 2>/dev/null' INT TERM HUP
( sleep "$LIMIT"; kill $PID 2>/dev/null; sleep 10; kill -9 $PID 2>/dev/null ) &
TIMER=$!
wait $PID
code=$?
[ -n "$RESTORE" ] && wait $RESTORE 2>/dev/null
[ -n "$OLDW" ] && [ "$(cat $FBP/width)" != "$OLDW" ] && vmode -r "$OLDW" "$OLDH" rgb32 > /dev/null 2>&1
pkill -P $TIMER 2>/dev/null
kill $TIMER $PAD 2>/dev/null
wait $PAD 2>/dev/null
umount "$DIR/user/Pipes" 2>/dev/null || umount -l "$DIR/user/Pipes"
printf '\033[?25h\033[2J\033[H'
{ echo "exit code $code"; free -m; dmesg | tail -n 5; } >> "$DIR/log.txt" 2>&1
echo; echo "Finished (code $code)."
grep SPEED "$DIR/log.txt" | tail -n 5
