#!/bin/sh
set -eu
: "${NIXGREETING_ENV:?NIXGREETING_ENV must be set}"
: "${ZLIB_OUT:?ZLIB_OUT must be set}"
UNAME_OUT="$(./demo/nix_uname -s)"
echo "nix_uname -s => $UNAME_OUT"
test "$UNAME_OUT" = "Linux"
# Confirm cross-derivation symlinkJoin target is live inside /nix/store on the runner.
LINK_TARGET="$(readlink "$NIXGREETING_ENV/lib/libz.so")"
echo "libz.so -> $LINK_TARGET"
test "$LINK_TARGET" = "$ZLIB_OUT/lib/libz.so"
test -r "$NIXGREETING_ENV/include/nixgreeting.h"
test -r "$NIXGREETING_ENV/zlib-include/zlib.h"
echo "PASS: generic nix_binary and symlinkJoin cross-derivation symlinks verified!"
