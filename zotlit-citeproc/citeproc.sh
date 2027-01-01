#!/usr/bin/env bash
# The source is the Hackage release, because its git tag lacks four of the locales.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; cd "$here/.."
pkg=citeproc-0.14.3
rm -rf dist-citeproc
mkdir dist-citeproc; cd dist-citeproc
curl -fsSL "https://hackage.haskell.org/package/$pkg/$pkg.tar.gz" -o upstream.tar.gz
echo "4002f5afe06901b7c6fd52c5d6779e12939aa94a3a9044ad6ac8139c42b72e9b  upstream.tar.gz" | shasum -a 256 -c -
tar -xzf upstream.tar.gz
cd "$pkg"
for file in "$here"/citeproc-patches/*.patch "$@"; do patch -p1 < "$file"; done

# Cabal keys its store on the tarball bytes, so fix the archive time to the release.
git init -q .
git add -A -f
git archive --format=tar.gz --prefix="$pkg/" --mtime=2026-12-16T17:35:56Z -o "../$pkg.tar.gz" "$(git write-tree)"
