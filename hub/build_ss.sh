#!/bin/bash
# Build SideStore.ipa (unsigned, fakesigned like upstream CI) for embedding in Hub.
# Usage: build_ss.sh <checkout> <outdir>
set -uo pipefail
SRC="$(cd "$1" && pwd)"; mkdir -p "$2"; OUT="$(cd "$2" && pwd)"
cd "$SRC"
git log -1 --format='%H %s' > "$OUT/ss-commit.txt"
xcodebuild -version | tee "$OUT/ss-xcode.txt"
command -v ldid >/dev/null || brew install -q ldid
A="$HOME/Library/Caches/org.swift.swiftpm/artifacts"; mkdir -p "$A"
f="$A/https___github_com_krzyzanowskim_OpenSSL_releases_download_3_6_2000_OpenSSL_xcframework_zip"
[ -f "$f" ] || curl -fsSL "https://github.com/krzyzanowskim/OpenSSL/releases/download/3.6.2000/OpenSSL.xcframework.zip" -o "$f"
f="$A/https___github_com_mahee96_unicorn_releases_download_2_1_4_multiarch_Unicorn_xcframework_zip"
[ -f "$f" ] || curl -fsSL "https://github.com/mahee96/unicorn/releases/download/2.1.4-multiarch/Unicorn.xcframework.zip" -o "$f"
# hub patches to pinned submodules (e.g. SideSign: Base64 v3 identifier for standard anisette servers)
for p in hub/patches/sidesign-*.patch; do
  [ -f "$p" ] || continue
  git -C Dependencies/SideSign apply --check "$SRC/$p" 2>/dev/null && git -C Dependencies/SideSign apply "$SRC/$p" && echo "applied $p" || { echo "PATCH FAILED: $p"; exit 1; }
done
grep -n "cleanIdentifier = " Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift | tee "$OUT/ss-patch-check.txt"
rm -rf AltStore/Resources/Icons.xcassets/Modern/*
NSUnbufferedIO=YES make -B build > "$OUT/ss-build.log" 2>&1
rc=$?
grep -E "error:|\*\* (ARCHIVE|BUILD)" "$OUT/ss-build.log" | sort -u | head -40
[ $rc = 0 ] || { tail -40 "$OUT/ss-build.log"; exit 1; }
make fakesign >> "$OUT/ss-build.log" 2>&1 && make ipa >> "$OUT/ss-build.log" 2>&1 || { tail -30 "$OUT/ss-build.log"; exit 1; }
cp SideStore.ipa "$OUT/" && ls -la "$OUT/SideStore.ipa"
