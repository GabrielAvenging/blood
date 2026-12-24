#!/bin/sh
# A standalone package. Sync this directory to a worker with wasm-ld.
set -eu
if [ "${1:-}" = stage ]; then
    mkdir -p ../dist/universe-build
    cp universe/*.blood universe/build.sh ../dist/universe-build/
    exit
fi
blood="${BLOOD:-blood}"
if [ ! -d .blood ]; then "$blood" load --stage-only .; fi
"$blood" check .
"$blood" test light_tests.blood
"$blood" build universe --cdylib --target wasm32-unknown-unknown -o universe.wasm
