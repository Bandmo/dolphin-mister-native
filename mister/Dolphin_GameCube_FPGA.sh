#!/bin/sh
# MiSTer Scripts menu entry: like Dolphin_GameCube, but the FPGA (GCDraw core) does the drawing. Experimental.
DIR=${DIR:-/media/fat/dolphin}
GAMES=${GAMES:-/media/fat/games/GameCube}
LIMIT=${LIMIT:-1800}
export DIR LIMIT
set --
for f in "$GAMES"/*; do
  case "$f" in
    *.[iI][sS][oO] | *.[gG][cC][mM] | *.[rR][vV][zZ] | *.[cC][iI][sS][oO] | *.[gG][cC][zZ])
      set -- "$@" "$f" ;;
  esac
done
if [ $# -eq 0 ]; then
  echo "Put GameCube disc images (.iso, .gcm, .rvz, .ciso or .gcz) in $GAMES"
  exit 1
fi
choice=1
if [ $# -gt 1 ] && command -v dialog >/dev/null 2>&1; then
  n=0
  total=$#
  # Turn the list into "number name" pairs for dialog, keeping the paths at the front.
  while [ $n -lt $total ]; do
    n=$((n + 1))
    eval "f=\${$n}"
    name=${f##*/}
    set -- "$@" "$n" "$name"
  done
  answer=$(mktemp)
  ( shift $total; dialog --title "GameCube" --menu "Choose a game" 20 74 13 "$@" ) 2> "$answer"
  status=$?
  choice=$(cat "$answer")
  rm -f "$answer"
  clear
  [ $status -eq 0 ] && [ -n "$choice" ] || exit 0
fi
eval "game=\${$choice}"
if [ -z "$FRAMESKIP" ] && command -v dialog >/dev/null 2>&1; then
  answer=$(mktemp)
  dialog --title "GameCube" --menu "Neither is full speed. What matters more?" 12 74 3 \
    1 "Balanced: draw every second picture" \
    0 "More pictures, slower game" \
    auto "Faster game, fewer pictures" 2> "$answer"
  status=$?
  FRAMESKIP=$(cat "$answer")
  rm -f "$answer"
  clear
  [ $status -eq 0 ] && [ -n "$FRAMESKIP" ] || exit 0
  export FRAMESKIP
fi
echo "Loading the FPGA drawing core. The game starts in a few seconds."
setsid nohup sh "$DIR/dolphin_fpga.sh" "$game" > /tmp/dolphin_fpga.log 2>&1 < /dev/null &
sleep 2
