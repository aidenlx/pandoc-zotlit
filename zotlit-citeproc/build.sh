#!/usr/bin/env bash
# build.sh [out dir]: builds module.wasm of ZotLit from this checkout, in one command.
# Needs GNU patch, alex 3.5, happy 2 and the ghc-wasm-meta that flake.lock of this Pandoc release locks. Nix gives all of them:
#   nix shell --inputs-from . ghc-wasm-meta nixpkgs#gnupatch
# Without Nix, setup.sh of that ghc-wasm-meta with FLAVOUR=9.14 puts the toolchain in $GHC_WASM (default ~/.ghc-wasm).
# STORE = package store of cabal (an empty one gives a cold build). DIST = name of the dist folder.
# SNAPSHOT=warm stores the started and warmed runtime in the module. WOPT = flags of wasm-opt.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; out="${1:-$here/out}"; mkdir -p "$out"; out="$(cd "$out" && pwd)"; cd "$here/.."
if ! command -v wasm32-wasi-cabal > /dev/null; then set +u; . "${GHC_WASM:-$HOME/.ghc-wasm}/env"; set -u; fi
features="--mvp-features --enable-mutable-globals --enable-nontrapping-float-to-int --enable-simd --enable-bulk-memory --enable-bulk-memory-opt --enable-sign-ext --enable-reference-types --enable-multivalue --enable-extended-const --enable-call-indirect-overlong"
dist="${DIST:-dist-zotlit}"; calls="memory malloc free renderBibliography renderCitations"
step() { printf '%6ds  %s\n' $SECONDS "$1"; }

project=cabal.project.zotlit
if [ "${VARIANT:-mono}" != mono ]; then
  src="$dist/citeproc-0.14.3"
  tarball="$GHC_WASM/.cabal/packages/hackage.haskell.org/citeproc/0.14.3/citeproc-0.14.3.tar.gz"
  if [ ! -f "$src/.patched" ] || [ "$here/external.patch" -nt "$src/.patched" ]; then
    mkdir -p "$dist"
    echo "4002f5afe06901b7c6fd52c5d6779e12939aa94a3a9044ad6ac8139c42b72e9b  $tarball" | shasum -a 256 -c -
    tar xzf "$tarball" -C "$dist"
    patch -d "$src" -p1 < "$here/external.patch"
    touch "$src/.patched"
  fi
  flags=+external
  case "$VARIANT" in
    sync-full) flags="$flags +sync +full";;
    two-full) flags="$flags +full"; calls="$calls giveFile";;
    sync|jsffi) flags="$flags +$VARIANT";;
    two*) calls="$calls giveFile"; if [ "$VARIANT" = two-baked ]; then flags="$flags +baked"; fi;;
  esac
  project=zotlit-citeproc/external.project
  printf 'import: ../cabal.project.zotlit\npackages: %s\nconstraints: base-compat == 0.13.1, cookie == 0.4.6, hashable == 1.4.7.0, http-api-data == 0.5.1, text-iso8601 == 0.2.0.0\npackage zotlit-citeproc\n  flags: %s\n' "$src" "$flags" > "$project"
fi
wasm32-wasi-cabal ${STORE:+--store-dir="$STORE"} build exe:zotlit-citeproc --project-dir=. --project-file="$project" --builddir="$dist" < /dev/null > "$out/cabal.log" 2>&1 || { tail -40 "$out/cabal.log"; exit 1; }
cp "$(find "$dist/build" -path '*/x/zotlit-citeproc/build/zotlit-citeproc/zotlit-citeproc.wasm')" "$out/1-linked.wasm"; step "GHC and wasm-ld"

if [ "${VARIANT:-}" = jsffi ]; then
  node "$GHC_WASM/wasm32-wasi-ghc/lib/post-link.mjs" -i "$out/1-linked.wasm" -o "$out/glue.mjs"
  calls="$calls rts_schedulerLoop rts_promiseResolvePtr rts_promiseResolveUnit rts_promiseReject rts_promiseThrowTo rts_freeStablePtr"
fi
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
