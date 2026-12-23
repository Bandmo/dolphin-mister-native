# allsim.sh <core> [lat]: every simulator check of a core at once, against vC3's pictures
cd "$(dirname "$0")"; V=$1; L=${2:-9}
bash mk.sh $V > /dev/null; bash cz_mk.sh $V > /dev/null
for s in 1 2 3; do ./cz_$V.exe lat=$((s*9)) seed=$s | tail -n 1 | sed "s/^/copy test $s: /" & done
bash tri.sh $V $L > tri_$V.txt & 
for k in H L A; do n=$([ $k = H ] && echo 14 || { [ $k = L ] && echo 12 || echo 4; }); ( ./vsim_$V.exe ../../hw/cap$k.cap keep lat=$L lists=$n out=g_${V}_$k.bin > g_${V}_$k.txt 2>&1; [ -f g_vC3_$k.bin ] || ./vsim_vC3.exe ../../hw/cap$k.cap keep lat=$L lists=$n out=g_vC3_$k.bin > g_vC3_$k.txt 2>&1 ) & done; wait
echo "random triangles: $(grep -c "differ 0, depth 0" tri_$V.txt) of 12 clean"
for k in H L A; do cmp -s g_${V}_$k.bin g_vC3_$k.bin && echo "$k identical" || echo "$k DIFFERS"; grep -h busy_ms g_${V}_$k.txt; done
