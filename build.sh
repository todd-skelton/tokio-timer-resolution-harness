#!/usr/bin/env bash
# build.sh <tag> <server|benches> <tokio checkout|-> <mio checkout|-> [docker build options...]
# Builds server/ or benches/ as $IMG:<tag> (IMG defaults to "timer") with the tracked files of each
# checkout, as they are on disk (so with any applied patch), in tokio/ and mio/ of the build
# context; "-" leaves that directory empty.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tag=$1 kind=$2 tokio=$3 mio=$4
shift 4
ctx=$(mktemp -d)
trap 'rm -rf "$ctx"' EXIT
cp -r "$here/$kind/." "$ctx/"
mkdir -p "$ctx/tokio" "$ctx/mio"
copy() { (cd "$1" && git ls-files -z | tar --null -T - -cf -) | tar -x -C "$2"; }
if [[ $tokio != - ]]; then copy "$tokio" "$ctx/tokio"; fi
if [[ $mio != - ]]; then copy "$mio" "$ctx/mio"; fi
docker build -t "${IMG:-timer}:$tag" "$@" "$ctx"
