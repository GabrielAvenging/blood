#!/bin/sh
# Run from site/concepts/home. Only the compile step needs Blood and wasm-ld.
set -eu
if [ "${1:-}" = compile ]; then
    blood="${BLOOD:-blood}"
    if [ ! -d .blood ]; then "$blood" load --stage-only .; fi
    "$blood" check airlock
    "$blood" test airlock
    "$blood" build airlock --cdylib --target wasm32-unknown-unknown -o airlock.wasm
    exit
fi
dir=../dist/airlock-build
mkdir -p "$dir/airlock" "$dir/pkg/verify"
cp airlock/*.blood "$dir/airlock/"
{
    printf 'namespace airlock\n\n'
    sed -n '/^fn has_byte/,/^}/p' examples.blood
    cat airlock/scan.template
} > "$dir/airlock/scan.blood"
cp airlock/workspace.template "$dir/workspace.blood"
cp airlock/build.sh "$dir/"
rsync -a --delete --exclude='*_tests.blood' --exclude=verify_walks.blood ../../../pkg/verify/ "$dir/pkg/verify/"
if [ "${1:-}" = stage ]; then exit; fi
(cd "$dir" && sh build.sh compile)
cp "$dir/airlock.wasm" ../dist/airlock.wasm