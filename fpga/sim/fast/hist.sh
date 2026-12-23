cd "$(dirname "$0")"; N=$1; T=${TOOLS:?folder with oss-cad-suite and llvm-mingw}; export VERILATOR_ROOT=${TOOLS:?folder with oss-cad-suite and llvm-mingw}/oss-cad-suite/share/verilator
PATH="$T/oss-cad-suite/bin:$T/oss-cad-suite/lib:$PATH" verilator_bin.exe --cc --top-module cmdproc -O3 --public-flat-rw --x-assign fast --x-initial unique -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH --Mdir oh_$N ../$1/rtl/cmdproc.sv ../sim/lpm_divide_sim.v 2>&1 | grep "%Error"
CXX=$(ls -d $T/llvm-mingw*/bin)/x86_64-w64-mingw32-clang++.exe
"$CXX" -std=c++20 -O2 -w -static -Ioh_$N -I$VERILATOR_ROOT/include -I$VERILATOR_ROOT/include/vltstd oh_$N/*.cpp $VERILATOR_ROOT/include/verilated.cpp $VERILATOR_ROOT/include/verilated_threads.cpp $VERILATOR_ROOT/include/verilated_random.cpp hist.cpp -o hist_$N.exe 2>&1 | grep error
for k in L A; do ./hist_$N.exe ../../hw/cap$k.cap keep lat=20 lists=$([ $k = L ] && echo 12 || echo 4) > hist_${N}_$k.txt & done; wait; cat hist_${N}_L.txt hist_${N}_A.txt
