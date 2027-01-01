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

function renderBoth(books, blocks, xml, lang) {
  tags.clear();
  const doc = call("renderCitations", blocks, books, xml, lang, 1);
  const seen = new Set();
  const dir = mkdtempSync(join(tmpdir(), "pandoc-"));
  try {
    writeFileSync(join(dir, "style.csl"), xml);
    writeFileSync(join(dir, "books.json"), JSON.stringify(books));
    const meta = lang ? { lang: { t: "MetaString", c: lang } } : {};
    const version = doc["pandoc-api-version"];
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
    assert.deepEqual(seen, tags);
    const exported = JSON.parse(readFileSync(join(dir, "export.json"), "utf8"));
    return [doc.blocks, exported.blocks];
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
    const [rendered, exported] = renderBoth(books, blocks, csl, lang);
    const refs = rendered.at(-1);
    assert.equal(refs.c[0][0], "refs");
    assert.equal(refs.c[1].length, books.length);
    assert.deepEqual(exported.at(-1), refs, name + " " + expected);
    if (name !== "ieee") assert.deepEqual([...tags], [expected]);
    if (name === "apa" && expected === "en-US") {
      const smith = refs.c[1].filter(entry => ["ref-2", "ref-10"].includes(entry.c[0][0]));
      assert.deepEqual(smith.map(entry => entry.c[0][0]), ["ref-2", "ref-10"]);
      assert.match(JSON.stringify(smith[0]), /2020a/);
      assert.match(JSON.stringify(smith[1]), /2020b/);
    }
    console.log(name, expected, lang ? "request" : "default", "matched", books.length, "entries");
  }
}

const apa = style("apa");
const turkish = apa.replace("<style ", '<style default-locale="tr-TR" ');
const names = ["izmir", "ışık", "İleri", "Ilgaz"].map(name => book(name, name));
const group = [para(...names.map(({ id }) => ({ ...cite(id), citationSuffix: [] })))];
const turkishOrder = ["Ilgaz", "ışık", "İleri", "izmir"];
const controlOrder = ["İleri", "Ilgaz", "izmir", "ışık"];
for (const [csl, lang, order] of [
  [apa, "tr-TR", turkishOrder], [turkish, undefined, turkishOrder],
  [turkish, "en-US", controlOrder], [apa, "de-DE", controlOrder],
]) {
  for (const [citation, refs] of renderBoth(names, group, csl, lang)) {
    assert.deepEqual(refs.c[1].map(entry => entry.c[0][0]), order.map(name => "ref-" + name));
    const rendered = JSON.stringify(citation.c[0].c[1]);
    assert.deepEqual(rendered.match(/izmir|ışık|İleri|Ilgaz/gu), order);
  }
  assert.deepEqual([...tags], [lang ?? "tr-TR"]);
  console.log("apa", lang ?? "tr-TR default", "matched bibliography and grouped citation", order);
}
