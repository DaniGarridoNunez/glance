#!/usr/bin/env bash
# Runs native/camera_mac_tests.m. It never opens a camera.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -g -fsanitize=address,undefined -I native \
    native/camera_mac_tests.m -o build/camera_mac_tests \
    -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework CoreGraphics \
    -framework Accelerate -framework ImageIO -framework UniformTypeIdentifiers -framework AppKit \
    -framework Foundation
build/camera_mac_tests
