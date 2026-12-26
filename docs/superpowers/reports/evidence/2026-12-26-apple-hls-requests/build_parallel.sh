#!/bin/sh
# From the repository root, supply the Debug products from the macOS
# RunnerTests build and a temporary output directory.
set -eu
D=$(cd "$1" && pwd)
mkdir -p "$2"
P=$(cd "$2" && pwd)
X=$(cd "$(dirname "$0")" && pwd)
F=packages/yl_player_apple/darwin/yl_player_apple/Sources/yl_player_apple/Shared/HLS/YlHlsMediaProxy.swift
for variant in l o; do
  {
    echo '@testable import yl_player_apple'
    if test "$variant" = l; then git show "8c4be6cd:$F"; else cat "$F"; fi
  } > "$P/proxy-$variant.swift"
  swiftc -swift-version 5 -parse-as-library -module-cache-path "$P/pcache" \
    -I "$D" -F "$D" -Xlinker -rpath -Xlinker "$D" "$P/proxy-$variant.swift" "$X/Parallel.swift" \
    "$D/yl_player_apple.o" "$D/yl_player_media_core.o" "$D/yl_player_media_delivery.o" -o "$P/par-$variant"
done
