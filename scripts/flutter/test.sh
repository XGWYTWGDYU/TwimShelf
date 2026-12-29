#!/bin/sh
# The Flutter app's tests, with the core they call built for this computer (the search field asks
# it what a search means). Arguments go to `flutter test`.
set -e
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
target=${CARGO_TARGET_DIR:-$root/build/cache/cargo-target}
export CARGO_TARGET_DIR="$target"
cargo rustc -p tl-core --locked --features heif --lib --crate-type cdylib
case "$(uname)" in Darwin) library=libtl_core.dylib ;; *) library=libtl_core.so ;; esac
export TL_CORE_LIBRARY="$target/debug/$library"
cd flutter/app
exec "${FLUTTER_ROOT:+$FLUTTER_ROOT/bin/}flutter" test "$@"
