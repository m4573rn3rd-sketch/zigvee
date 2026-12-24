#!/bin/bash
# Builds the music engine (acestep.cpp, MIT) into ~/zigvee/music-engine.
set -e
C=dea01b490beb0a58dfd6d4b8d37bfb8392236176
mkdir -p ~/zigvee/src && cd ~/zigvee/src
[ -d .git ] || git clone -q --no-checkout https://github.com/ServeurpersoCom/acestep.cpp.git .
git fetch -q --depth 1 origin $C && git checkout -q --force $C && git submodule update -q --init --recursive --depth 1
nice -n 15 cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DGGML_VULKAN=ON -DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=ON -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DCMAKE_BUILD_RPATH_USE_ORIGIN=ON -DCMAKE_BUILD_RPATH='$ORIGIN' > cmake.log 2>&1
nice -n 15 cmake --build build -j 12 --target ace-lm ace-synth > build.log 2>&1
mkdir -p ~/zigvee/music-engine
find build \( -name ace-lm -o -name ace-synth -o -name 'libggml*.so*' \) -not -path '*CMakeFiles*' -exec cp -a {} ~/zigvee/music-engine/ \;
cp LICENSE ~/zigvee/music-engine/LICENSE.txt
echo BUILD-OK
