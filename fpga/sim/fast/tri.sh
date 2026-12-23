# tri.sh <core> [lat]: random triangles on the simulator, several cases at once, compared with the C maths
cd "$(dirname "$0")"
t(){ d=t_$1_$2$3; mkdir -p $d; cp ../sim/gctri_sim.exe $d/; (cd $d; [ -f sim_mem.bin ] || { [ -n "$3" ] && export $3=1; ./gctri_sim.exe $1 $2 >/dev/null; }; for k in "" keep; do timeout 90 ../vsim_$V.exe tri seed=$2 lat=$L $k | sed "s/^/$1 $2 $3 $V lat=$L $k: /"; done; ); }
V=$1; L=${2:-40}
t 60 1 & t 60 2 & t 100 3 CLEARMODE & t 512 4 & t 512 5 & t 300 6 CLEARMODE & wait
