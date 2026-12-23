#!/bin/bash
# cz_mk.sh <name>: link cz_test.cpp with the core mk.sh already turned into o_<name>
cd "$(dirname "$0")"; N=$1; T=${TOOLS:?folder with oss-cad-suite and llvm-mingw}; R=${TOOLS:?folder with oss-cad-suite and llvm-mingw}/oss-cad-suite/share/verilator
D=$(ls -d $T/llvm-mingw*/bin)
$D/x86_64-w64-mingw32-clang.exe -O2 -w -c cz_ref.c -o cz_ref.o
$D/x86_64-w64-mingw32-clang++.exe -std=c++20 -O2 -w -static -Io_$N -I$R/include -I$R/include/vltstd o_$N/*.cpp $R/include/verilated.cpp $R/include/verilated_threads.cpp $R/include/verilated_random.cpp cz_test.cpp cz_ref.o -o cz_$N.exe 2>&1 | grep -E "error|undefined" | head
ls -la cz_$N.exe
