#!/bin/bash
# mk.sh <core folder>: compile that core's cmdproc into vsim_<core>.exe
cd "$(dirname "$0")"; N=$(basename $1); T=${TOOLS:?folder with oss-cad-suite and llvm-mingw}; export VERILATOR_ROOT=${TOOLS:?folder with oss-cad-suite and llvm-mingw}/oss-cad-suite/share/verilator
PATH="$T/oss-cad-suite/bin:$T/oss-cad-suite/lib:$PATH" verilator_bin.exe --cc --top-module cmdproc -O3 --x-assign fast --x-initial unique -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH --Mdir o_$N ../$1/rtl/cmdproc.sv ../sim/lpm_divide_sim.v 2>&1 | grep -E "%Error" | head
CXX=$(ls -d $T/llvm-mingw*/bin)/x86_64-w64-mingw32-clang++.exe
"$CXX" -std=c++20 -O2 -w -static -Io_$N -I$VERILATOR_ROOT/include -I$VERILATOR_ROOT/include/vltstd o_$N/*.cpp $VERILATOR_ROOT/include/verilated.cpp $VERILATOR_ROOT/include/verilated_threads.cpp $VERILATOR_ROOT/include/verilated_random.cpp main.cpp -o vsim_$N.exe 2>&1 | grep -E "error|undefined" | head
ls -la vsim_$N.exe
