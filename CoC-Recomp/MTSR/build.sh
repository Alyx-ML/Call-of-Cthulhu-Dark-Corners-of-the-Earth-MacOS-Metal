#!/bin/sh
# Rebuilds lib/libMTSR.a (Apple Silicon, arm64 only) and lib/MTSR.metallib from src/.
# Usage: ./build.sh
set -eu
cd "$(dirname "$0")"
mkdir -p lib obj

CXXFLAGS="-std=c++23 -fobjc-arc -O2 -Wall -Wextra -mmacosx-version-min=26.0 -Iinclude"

clang++ $CXXFLAGS -arch arm64 -c src/MTSR.mm -o obj/MTSR.o
rm -f lib/libMTSR.a
libtool -static -o lib/libMTSR.a obj/MTSR.o 2>/dev/null || ar rcs lib/libMTSR.a obj/MTSR.o

# Optional precompiled shaders (Config::metallibPath). Without it the module compiles its
# embedded MSL through your MTL4Compiler at create().
xcrun metal -std=metal4.0 -O2 -Wall src/MTSR.metal -o lib/MTSR.metallib

rm -rf obj
echo "Built lib/libMTSR.a and lib/MTSR.metallib"
