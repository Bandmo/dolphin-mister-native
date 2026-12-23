#!/bin/sh
# Runs a game with the drawing done on the FPGA (the GCDraw core), then goes back to the MiSTer menu.
DIR=${DIR:-/media/fat/dolphin}
GAME="$1"
MENU_CORE=/media/fat/menu.rbf
[ -f /media/fat/zaparoo/menu_zaparoo.rbf ] && MENU_CORE=/media/fat/zaparoo/menu_zaparoo.rbf
echo "load_core $DIR/GCDraw.rbf" > /dev/MiSTer_cmd
sleep 6
# The normal runner, with the FPGA build of Dolphin.
sed "s#\"\$DIR/dolphin-mister\"#\"\$DIR/dolphin-fpga\"#" "$DIR/dolphin_native.sh" > /tmp/dolphin_fpga_run.sh
# DOLPHIN_FPGA_COPY=2: the core copies depth and pictures into textures itself. Only the core that came with this file can do that.
# With the core of release v0.3 use 1 (depth only), with an older one leave it out: a wrong number gives wrong pictures.
DOLPHIN_FPGA=1 DOLPHIN_FPGA_COPY=2 DUALCORE=1 SCALER=0 sh /tmp/dolphin_fpga_run.sh "$GAME"
echo "load_core $MENU_CORE" > /dev/MiSTer_cmd
