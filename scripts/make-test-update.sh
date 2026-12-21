#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# make-test-update.sh <archgx-V.tar.gz> <out-dir> [suffix]
#
# A copy of a release that differs only in its version name (V-test by default),
# for testing online updates: sign it, put the .gxu on a test release, point the
# console at it with ArchGX/update-url.txt, and the version label changes.
set -e
src=$1; out=$2; suf=${3:-test}
[ -f "$src" ] && [ -n "$out" ] || { echo "usage: $0 <archgx-V.tar.gz> <out-dir> [suffix]" >&2; exit 2; }
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
tar xzf "$src" -C "$w"
old=$(ls "$w"); v=${old#archgx-}; nv="$v-$suf"
mv "$w/$old" "$w/archgx-$nv"
d="$w/archgx-$nv"
echo "ArchGX $nv" > "$d/payload/etc/archgx-release"
( cd "$d/payload" && sum=$(sha256sum ./etc/archgx-release | cut -d' ' -f1) &&
  sed -i "s|^[0-9a-f]*  \./etc/archgx-release\$|$sum  ./etc/archgx-release|" ../payload.sha256 )
mkdir -p "$out"
tar czf "$out/archgx-$nv.tar.gz" -C "$w" --owner=0 --group=0 "archgx-$nv"
echo "$out/archgx-$nv.tar.gz"
