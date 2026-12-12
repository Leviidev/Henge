#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
INPUT_OUT=build/input-check
mkdir -p "$INPUT_OUT"
case $(uname -s) in
    Darwin)
        INPUT_DEAD_STRIP=-Wl,-dead_strip
        # Finding clang alone does not select its SDK when invoked by pathname.
        set -- "${CC:-$(xcrun --sdk macosx --find clang)}" \
            -isysroot "$(xcrun --sdk macosx --show-sdk-path)"
        ;;
    Linux)
        INPUT_DEAD_STRIP=-Wl,--gc-sections
        set -- "${CC:-cc}"
        ;;
    *) printf '%s\n' 'This source test supports macOS and Linux.' >&2; exit 1 ;;
esac
"$@" -std=c11 -D_POSIX_C_SOURCE=200809L -Wall -Wextra -Werror \
    -ffunction-sections -fdata-sections -Icore -Ihost -Idevices \
    tests/test_xhci_mouse.c devices/xhci.c "$INPUT_DEAD_STRIP" -pthread \
    -o "$INPUT_OUT/test_xhci_mouse"
"$INPUT_OUT/test_xhci_mouse"
