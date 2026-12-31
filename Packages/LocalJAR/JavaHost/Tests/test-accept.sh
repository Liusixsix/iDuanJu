#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
work=$(mktemp -d)
trap 'if [[ -f "$work/accept" ]]; then unlink "$work/accept"; fi; rmdir "$work"' EXIT
xcrun --sdk macosx clang -isysroot "$(xcrun --sdk macosx --show-sdk-path)" -O2 -std=c11 \
    -Wall -Wextra -Werror "$(dirname "$0")/TestNioAccept.c" -o "$work/accept"
"$work/accept"
