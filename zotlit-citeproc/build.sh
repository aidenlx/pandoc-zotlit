#!/usr/bin/env bash
# build.sh [out dir]: builds module.wasm of ZotLit from this checkout, in one command.
# Needs curl, shasum, tar and git. Nix supplies GNU patch, alex 3.5, happy 2 and the ghc-wasm-meta pinned by flake.lock:
#   nix shell --inputs-from . ghc-wasm-meta nixpkgs#gnupatch
# Without Nix, setup.sh of that ghc-wasm-meta with FLAVOUR=9.14 puts the toolchain in $GHC_WASM (default ~/.ghc-wasm).
# STORE = package store of cabal (an empty one gives a cold build). DIST = name of the dist folder.
# SNAPSHOT=warm stores the started and warmed runtime in the module. WOPT = flags of wasm-opt.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; out="${1:-$here/out}"; mkdir -p "$out"; out="$(cd "$out" && pwd)"; cd "$here/.."
if ! command -v wasm32-wasi-cabal > /dev/null; then set +u; . "${GHC_WASM:-$HOME/.ghc-wasm}/env"; set -u; fi
features="--mvp-features --enable-mutable-globals --enable-nontrapping-float-to-int --enable-simd --enable-bulk-memory --enable-bulk-memory-opt --enable-sign-ext --enable-reference-types --enable-multivalue --enable-extended-const --enable-call-indirect-overlong"
dist="${DIST:-dist-zotlit}"; calls="memory malloc free renderBibliography renderCitations openSession editSession"
step() { printf '%6ds  %s\n' $SECONDS "$1"; }

# Only this reactor links host_compare. The Pandoc CLI uses built-in collation.
bash "$here/citeproc.sh" "$here/citeproc-patches/reactor/session.patch"
wasm32-wasi-cabal ${STORE:+--store-dir="$STORE"} build exe:zotlit-citeproc --project-file=cabal.project.zotlit --builddir="$dist" < /dev/null > "$out/cabal.log" 2>&1 || { tail -40 "$out/cabal.log"; exit 1; }
cp "$(find "$dist/build" -path '*/x/zotlit-citeproc/build/zotlit-citeproc/zotlit-citeproc.wasm')" "$out/1-linked.wasm"; step "GHC and wasm-ld"

# The module does no input or output: the stubs answer its WASI imports, and only the calls of ZotLit stay exported.
keep() { # <in> <out> <exports...>
  local from="$1" to="$2" graph='{"name":"host","root":true,"reaches":[' nodes="" n; shift 2
  for n in "$@"; do graph+="\"$n\","; nodes+=",{\"name\":\"$n\",\"export\":\"$n\"}"; done
  echo "[${graph%,}]}$nodes]" > "$out/graph.json"; wasm-metadce "$from" $features --graph-file "$out/graph.json" -o "$to" > /dev/null
}
wasm-as "$here/wasi-stub.wat" -o "$out/stub.wasm"
wasm-merge "$out/1-linked.wasm" main "$out/stub.wasm" wasi_snapshot_preview1 $features -o "$out/merged.wasm"
if [ -n "${SNAPSHOT:-}" ]; then
  keep "$out/merged.wasm" "$out/full.wasm" $calls _initialize "snapshot.$SNAPSHOT"
  wizer --init-func "snapshot.$SNAPSHOT" --wasm-bulk-memory true --wasm-simd true --wasm-reference-types true "$out/full.wasm" -o "$out/started.wasm"
  keep "$out/started.wasm" "$out/2-sealed.wasm" $calls
else keep "$out/merged.wasm" "$out/2-sealed.wasm" $calls _initialize hs_init_with_rtsopts; fi
step "stubs, exports${SNAPSHOT:+, snapshot}"
wasm-opt $features ${WOPT:--Oz --converge} --strip-debug --strip-producers "$out/2-sealed.wasm" -o "$out/module.wasm"; step "wasm-opt"
rm -f "$out"/{graph.json,stub.wasm,merged.wasm,full.wasm,started.wasm}
(cd "$out" && shasum -a 256 1-linked.wasm 2-sealed.wasm module.wasm && wc -c module.wasm)
