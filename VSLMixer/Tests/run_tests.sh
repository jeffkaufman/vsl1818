#!/bin/sh
# Builds and runs the engine tests.  Pass --hardware to also run the loopback
# test, which needs an AudioBox 1818VSL with each output N cabled to input N, or
# --output to also run the mixer, silently, on the Mac's own speakers.
set -e
cd "$(dirname "$0")"
out="${TMPDIR:-/tmp}/vslmixer-tests"
mkdir -p "$out"
flags="-std=c11 -O2 -Wall -Wextra -Wno-unused-parameter"
libs="-framework CoreAudio -framework AudioToolbox -framework CoreFoundation"

clang $flags dsp_test.c ../Engine/engine.c $libs -o "$out/dsp_test"
"$out/dsp_test"

clang -std=c11 -O2 -c ../Engine/engine.c -o "$out/engine.o"
swiftc -parse-as-library -import-objc-header ../Engine/engine.h model_test.swift \
    ../App/Model.swift ../App/RigMode.swift "$out/engine.o" $libs -o "$out/model_test"
"$out/model_test"

if [ "$1" = "--output" ]; then
    clang $flags -DMX_HEADPHONES_DEVICE='"BuiltInSpeakerDevice"' output_test.c ../Engine/engine.c $libs \
        -o "$out/output_test"
    "$out/output_test"
fi

if [ "$1" = "--hardware" ]; then
    clang $flags loopback_test.c ../Engine/engine.c $libs -o "$out/loopback_test"
    "$out/loopback_test"
fi
