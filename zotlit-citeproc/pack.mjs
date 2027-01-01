import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, cpSync, globSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join, resolve } from "node:path";
import { GMP, LLVM, WASI_LIBC } from "./licenses.mjs";

const root = join(import.meta.dirname, "..");
const pandoc = process.argv[2] === "--pandoc";
const name = pandoc ? "pandoc" : "citeproc";
const wasm = pandoc ? "pandoc.wasm" : "module.wasm";
const dist = process.env.DIST || (pandoc ? "dist-newstyle" : "dist-zotlit");
const out = resolve(process.argv[pandoc ? 3 : 2] ?? join(import.meta.dirname, "out"));
const FORK = "https://github.com/aidenlx/pandoc-zotlit";
const UPSTREAM = "https://github.com/jgm/pandoc";

const run = (command, ...args) => execFileSync(command, args, { cwd: root, encoding: "utf8" }).trim();
const git = (...args) => run("git", ...args);
const read = path => readFileSync(join(root, path), "utf8");

if (git("status", "--porcelain")) throw new Error("Commit your changes first: the package names its commit.");

const commit = git("rev-parse", "HEAD");
const tag = git("describe", "--tags", "--match", "*-zotlit.*");
const upstreamTag = tag.slice(0, tag.indexOf("-zotlit."));
if (!git("tag", "--list", upstreamTag)) git("fetch", "--no-tags", UPSTREAM, `refs/tags/${upstreamTag}:refs/tags/${upstreamTag}`);
const semver = [...upstreamTag.split("."), "0", "0"].slice(0, Math.max(3, upstreamTag.split(".").length)).join(".");

// The packages that the module links, from the plan of cabal. Build tools are not among them.
const units = new Map(JSON.parse(read(`${dist}/cache/plan.json`))["install-plan"].map(unit => [unit.id, unit]));
const linked = new Map();
const visit = id => {
  const unit = units.get(id);
  if (linked.has(id)) return;
  linked.set(id, unit);
  for (const next of unit.depends ?? Object.values(unit.components).flatMap(component => component.depends)) visit(next);
};
const executable = pandoc ? "pandoc" : "zotlit-citeproc";
visit([...units.keys()].find(id => id.endsWith(`-inplace-${executable}`)));

const cabalDir = process.env.CABAL_DIR || join(process.env.GHC_WASM || join(homedir(), ".ghc-wasm"), ".cabal");
const store = process.env.STORE || join(cabalDir, "store");
const libdir = run("wasm32-wasi-ghc", "--print-libdir");
const licenceFiles = ({ id, type, "pkg-name": name, "pkg-version": version }) =>
  globSync(type === "pre-existing" ? join(libdir, "doc/*", `${name}-${version}`, "*") : join(store, "*", id, "share/doc/**"))
    .filter(path => /^(licen[cs]e|copying|copyright)/i.test(basename(path)))
    .sort();
const packages = Map.groupBy([...linked.values()].filter(unit => unit.style !== "local"), unit => `${unit["pkg-name"]}-${unit["pkg-version"]}`);
const licences = new Map();
for (const [name, group] of [...packages].sort(([a], [b]) => (a < b ? -1 : 1))) {
  const files = group.map(licenceFiles).find(found => found.length);
  const declared = () => {
    const { id, type } = group[0];
    const entry = type === "pre-existing" ? run("wasm32-wasi-ghc-pkg", "describe", "--unit-id", id) : readFileSync(globSync(join(store, "*/package.db", `${id}.conf`))[0], "utf8");
    return `The package holds no licence file. It declares:\n\n${entry.split("\n").filter(line => /^(license|copyright|author|maintainer):\s+\S/.test(line)).join("\n")}`;
  };
  const text = files ? files.map(file => readFileSync(file, "utf8").trim()).join("\n\n") : declared();
  licences.set(text, [...(licences.get(text) ?? []), name]);
}

const provenance = {
  fork: FORK,
  tag,
  commit,
  upstream: UPSTREAM,
  upstreamTag,
  upstreamCommit: git("rev-parse", `${upstreamTag}^{commit}`),
  patches: git("log", "--reverse", "--format=%H %s", `${upstreamTag}..HEAD`)
    .split("\n")
    .map(line => ({ sha: line.slice(0, 40), subject: line.slice(41) })),
  modifiedFiles: git("diff", "--name-only", upstreamTag, "HEAD").split("\n"),
  sha256: createHash("sha256").update(readFileSync(join(out, wasm))).digest("hex"),
  snapshot: process.env.SNAPSHOT || null,
  toolchain: {
    ghcWasmMeta: JSON.parse(read("flake.lock")).nodes["ghc-wasm-meta"].locked.rev,
    ghc: run("wasm32-wasi-ghc", "--numeric-version"),
    cabal: run("wasm32-wasi-cabal", "--numeric-version"),
    wasmOpt: run("wasm-opt", "--version"),
    wizer: run("wizer", "--version"),
  },
  hackageIndexState: read("cabal.project.zotlit").match(/^index-state: (.+)$/m)[1],
  packages: [...packages.keys()].sort(),
};

const notice = `# Notice

${wasm} is ${pandoc ? `Pandoc ${upstreamTag} with ZotLit's citation changes` : `a part of Pandoc ${upstreamTag}, changed by ZotLit to format citations only`}. It is not an official build of Pandoc.

Copyright (C) 2006-2026 John MacFarlane and the contributors of Pandoc. The changes are copyright (C) 2026 AidenLx.

You can redistribute it and change it under the GNU General Public License, version 2 or (at your option) any later version. It comes without any warranty. COPYING.md holds the licence. COPYRIGHT holds the notices of Pandoc for the code in it with other copyrights. THIRD-PARTY-LICENSES.txt holds the licences of the Haskell packages that the module links.

## Source code

The complete source code of this build, with its build scripts:

- ${FORK}/tree/${commit}
- ${FORK}/archive/${commit}.tar.gz

${pandoc ? "The pandoc job in .github/workflows/zotlit-package.yml builds pandoc.wasm." : "zotlit-citeproc/build.sh there builds the module."} The changed files and the commits that changed them are in provenance.json, and each commit gives its date. provenance.json also names each Haskell package with its version. Each package comes from https://hackage.haskell.org/package/<name>-<version> or an address in cabal.project, except for citeproc, which ${pandoc ? "cabal.project.local" : "cabal.project.zotlit"} takes from the Hackage release modified by the patch files in zotlit-citeproc/citeproc-patches.

The toolchain links these libraries into the module. The folder licenses holds their licences:

- the GMP library ${GMP.version}, under the LGPL 3 or later, or the GPL 2 or later: https://gmplib.org, with the patches of https://gitlab.haskell.org/ghc/gmp-tarballs/-/tree/${GMP.commit}
- wasi-libc, under the MIT licence and others: https://github.com/haskell-wasm/wasi-libc/tree/${WASI_LIBC}
- compiler-rt, libc++ and libc++abi of LLVM, under the Apache License 2.0 with LLVM exceptions: https://github.com/haskell-wasm/llvm-project/tree/${LLVM}
`;

const manifest = {
  name: `@zotlit/${name}`,
  version: `${semver}${tag.slice(upstreamTag.length)}`,
  description: pandoc ? "Pandoc for ZotLit export as a WebAssembly module" : "The citation formatter of Pandoc as a WebAssembly module, built for the ZotLit plugins",
  repository: "github:aidenlx/pandoc-zotlit",
  license: "GPL-2.0-or-later",
  exports: Object.fromEntries([wasm, "provenance.json", "package.json"].map(file => [`./${file}`, `./${file}`])),
};

const dir = join(out, "package");
rmSync(dir, { recursive: true, force: true });
mkdirSync(dir);
copyFileSync(join(out, wasm), join(dir, wasm));
for (const file of ["COPYING.md", "COPYRIGHT"]) copyFileSync(join(root, file), join(dir, file));
cpSync(join(import.meta.dirname, "licenses"), join(dir, "licenses"), { recursive: true });
const rule = "-".repeat(80);
for (const [file, content] of Object.entries({
  "package.json": `${JSON.stringify(manifest, null, 2)}\n`,
  "provenance.json": `${JSON.stringify(provenance, null, 2)}\n`,
  "NOTICE.md": notice,
  "THIRD-PARTY-LICENSES.txt": [...licences].map(([text, names]) => `${rule}\n${names.join("\n")}\n${rule}\n\n${text}\n`).join("\n"),
})) writeFileSync(join(dir, file), content);
run("npm", "pack", dir, "--pack-destination", out);
renameSync(join(out, `zotlit-${name}-${manifest.version}.tgz`), join(out, `${name}.tgz`));
console.log(`${join(out, `${name}.tgz`)}: ${tag} (${commit}), ${packages.size} packages`);
