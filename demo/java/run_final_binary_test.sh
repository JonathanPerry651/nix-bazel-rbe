#!/bin/sh
set -eu
: "${EXPECTED_NIX_OUT:?EXPECTED_NIX_OUT must be set}"
: "${EXPECTED_NIX_JDK:?EXPECTED_NIX_JDK must be set}"
OUT="$(./demo/java/print_packaged_result)"
echo "$OUT"
echo "$OUT" | grep -q "processor.jdk.feature=27"
echo "$OUT" | grep -q "codegen.runtime.feature=27"
echo "$OUT" | grep -q "codegen.greeting=hello-from-nix-derivation"
echo "$OUT" | grep -q "final.runtime.feature=27"
echo "$OUT" | grep -Fq "nix.derivation.out=$EXPECTED_NIX_OUT"
echo "$OUT" | grep -Fq "nix.jdk.store_path=$EXPECTED_NIX_JDK"
echo "PASS: final java_binary stdout verified on Buildbarn RBE!"
