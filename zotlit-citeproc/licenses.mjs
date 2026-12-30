// licenses.mjs: writes the folder licenses, the licences of the C libraries that the toolchain links into the module.
// The pins are the sources of the toolchain that flake.lock pins: update both together. CI runs this and compares.
import { execFileSync } from "node:child_process";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

export const GMP = { version: "6.3.0", commit: "01149ce3471128e9fe0feca607579981f4b64395" };
export const WASI_LIBC = "951e93b336cb0ffac3ab2874640b70ed854fdf27";
export const LLVM = "abacb164cdfb155c778c9fd197682353415bce5b";

async function download(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${url} HTTP ${response.status}`);
  return Buffer.from(await response.arrayBuffer());
}

if (process.argv[1] === import.meta.filename) {
  const dir = join(import.meta.dirname, "licenses");
  rmSync(dir, { recursive: true, force: true });
  const write = (file, content) => {
    mkdirSync(dirname(join(dir, file)), { recursive: true });
    writeFileSync(join(dir, file), content);
  };

  const gmp = `gmp-${GMP.version}`;
  const tarball = await download(`https://gitlab.haskell.org/ghc/gmp-tarballs/-/raw/${GMP.commit}/${gmp}-nodoc.tar.xz`);
  for (const file of ["COPYING.LESSERv3", "COPYINGv2", "COPYINGv3"])
    write(`gmp/${file}`, execFileSync("tar", ["-xJOf", "-", `${gmp}/${file}`], { input: tarball }));

  const github = async (repo, commit, folder, files) => {
    for (const file of files) write(`${folder}/${file}`, await download(`https://raw.githubusercontent.com/haskell-wasm/${repo}/${commit}/${file}`));
  };
  await github("wasi-libc", WASI_LIBC, "wasi-libc", [
    "LICENSE", "LICENSE-APACHE", "LICENSE-APACHE-LLVM", "LICENSE-MIT",
    "libc-bottom-half/cloudlibc/LICENSE", "libc-top-half/musl/COPYRIGHT", "fts/musl-fts/COPYING",
  ]);
  await github("llvm-project", LLVM, "llvm", ["compiler-rt", "libcxx", "libcxxabi"].map(library => `${library}/LICENSE.TXT`));
}
