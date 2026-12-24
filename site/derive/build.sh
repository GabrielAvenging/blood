#!/bin/sh
# Run from site/concepts/home. The examples use the nested Star.SoA API.
set -eu
if [ "${1:-}" = compile ]; then
    blood="${BLOOD:-blood}"
    export BLOOD_STD_STORE=0
    if [ ! -d .blood ]; then "$blood" load --stage-only .; fi
    "$blood" check derive
    "$blood" test derive
    "$blood" build derived --cdylib --target wasm32-unknown-unknown -o derived.wasm
    exit
fi

dir=../dist/derive-build
rev=1633db3e7a40442731e696a3ec4d63ade4f27e5f
mkdir -p "$dir/derive"
git -C ../../.. archive "$rev" std pkg/verify pkg/schedule pkg/tls pkg/http > "$dir/source.tar"
tar -xf "$dir/source.tar" -C "$dir"
rm "$dir/source.tar"
cp derive/*.blood Refinements.blood "$dir/derive/"
cp derive/build.sh "$dir/"
cp derive/workspace.template "$dir/workspace.blood"
cp derive/package.template "$dir/derive/package.blood"
if [ "${1:-}" = stage ]; then exit; fi
(cd "$dir" && sh build.sh compile)
cp "$dir/derived.wasm" ../dist/derived.wasm