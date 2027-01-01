#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v wasm32-wasi-cabal > /dev/null; then set +u; . "${GHC_WASM:-$HOME/.ghc-wasm}/env"; set -u; fi
dist="$PWD/dist-citeproc-test"
bash zotlit-citeproc/citeproc.sh
wasm32-wasi-cabal build citeproc:test:spec --project-file=cabal.project.citeproc-test --builddir="$dist"
cd dist-citeproc/citeproc-0.14.3
wasmtime run --dir=. "$(find "$dist/build" -path '*/t/spec/build/spec/spec.wasm')"
