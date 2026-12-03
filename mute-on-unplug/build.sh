#!/bin/zsh
set -euo pipefail

project_dir="${0:A:h}"
build_dir="$project_dir/build"
mkdir -p "$build_dir"

/usr/bin/xcrun clang \
  "$project_dir/Sources/MuteOnUnplug/main.c" \
  -std=c11 \
  -O2 \
  -fblocks \
  -arch arm64 \
  -arch x86_64 \
  -mmacosx-version-min=12.0 \
  -Wall \
  -Wextra \
  -framework CoreAudio \
  -framework AudioToolbox \
  -framework CoreFoundation \
  -o "$build_dir/MuteOnUnplug"

"$build_dir/MuteOnUnplug" --self-test
echo "Built: $build_dir/MuteOnUnplug"
