import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { WASI } from "node:wasi";
import { book, call, cite, makeHost, para, read, style, tags } from "./test-host.mjs";

const pandoc = await WebAssembly.compile(read("./out/pandoc.wasm"));
const wasi = new WASI({ version: "preview1" });
assert.throws(() => new WebAssembly.Instance(pandoc, {
  wasi_snapshot_preview1: wasi.wasiImport, host: {},
}), { name: "LinkError", message: /host.*collate/ });

const books = [
  book("10", "Smith"), book("2", "Smith"), book("z", "Zimmer"), book("a", "Åberg"),
  book("zhang", "张"), book("ah", "阿"), book("yama", "山田"), book("kim", "김"),
];
const blocks = books.map(({ id }, i) => para({ ...cite(id), citationNoteNum: i + 1 }));

function runPandoc(xml, lang, version, seen) {
  const dir = mkdtempSync(join(tmpdir(), "pandoc-"));
  try {
    writeFileSync(join(dir, "style.csl"), xml);
    writeFileSync(join(dir, "books.json"), JSON.stringify(books));
    const meta = lang ? { lang: { t: "MetaString", c: lang } } : {};
    writeFileSync(join(dir, "note.json"), JSON.stringify({ "pandoc-api-version": version, meta, blocks }));
    const wasi = new WASI({
      version: "preview1", preopens: { ".": dir }, returnOnExit: true,
      args: ["pandoc", "-f", "json", "-t", "json", "--citeproc", "--csl=style.csl",
             "--bibliography=books.json", "note.json", "-o", "export.json"],
    });
    const instance = new WebAssembly.Instance(pandoc, {
      wasi_snapshot_preview1: wasi.wasiImport,
      host: makeHost(() => instance.exports.memory, seen),
    });
    assert.equal(wasi.start(instance), 0);
    return JSON.parse(readFileSync(join(dir, "export.json"), "utf8")).blocks.at(-1);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

for (const name of ["apa", "chicago-note-bibliography", "ieee"]) {
  const xml = style(name);
  const chinese = xml.replace("<style ", '<style default-locale="zh-CN" ');
  for (const [csl, lang, expected] of [
    [xml, undefined, "en-US"], [chinese, undefined, "zh-CN"], [chinese, "sv-SE", "sv-SE"],
    [xml, "zh-CN", "zh-CN"], [xml, "ja-JP", "ja-JP"], [xml, "ko-KR", "ko-KR"],
  ]) {
    tags.clear();
    const doc = call("renderCitations", blocks, books, csl, lang, 1);
    const refs = doc.blocks.at(-1);
    assert.equal(refs.c[0][0], "refs");
    assert.equal(refs.c[1].length, books.length);
    const seen = new Set();
    const exported = runPandoc(csl, lang, doc["pandoc-api-version"], seen);
    assert.deepEqual(exported, refs, name + " " + expected);
    assert.deepEqual(seen, tags);
    if (name !== "ieee") assert.deepEqual([...seen], [expected]);
    if (name === "apa" && expected === "en-US") {
      const smith = refs.c[1].filter(entry => ["ref-2", "ref-10"].includes(entry.c[0][0]));
      assert.deepEqual(smith.map(entry => entry.c[0][0]), ["ref-2", "ref-10"]);
      assert.match(JSON.stringify(smith[0]), /2020a/);
      assert.match(JSON.stringify(smith[1]), /2020b/);
    }
    console.log(name, expected, lang ? "request" : "default", "matched", books.length, "entries");
  }
}
