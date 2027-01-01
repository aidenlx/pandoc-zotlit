import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const read = path => readFileSync(new URL(path, import.meta.url));
const decoder = new TextDecoder();
const text = (p, n) => decoder.decode(new Uint8Array(wasm.memory.buffer, p, n));
const collators = new Map();
const tags = new Set();

function collate(a, n, b, m, lang, len) {
  const tag = text(lang, len);
  tags.add(tag);
  if (!collators.has(tag)) {
    collators.set(tag, new Intl.Collator(tag, {
      sensitivity: "base", ignorePunctuation: true, numeric: true,
    }));
  }
  return collators.get(tag).compare(text(a, n), text(b, m));
}

const { instance } = await WebAssembly.instantiate(read("./out/module.wasm"), {
  host: { collate },
});
const wasm = instance.exports;

function call(name, ...args) {
  const allocations = [];
  try {
    const params = args.flatMap(value => {
      if (typeof value === "number") return [value];
      if (value === undefined) return [0, -1];
      const bytes = Buffer.from(typeof value === "string" ? value : JSON.stringify(value));
      const p = wasm.malloc(bytes.length);
      allocations.push(p);
      new Uint8Array(wasm.memory.buffer, p, bytes.length).set(bytes);
      return [p, bytes.length];
    });
    const p = wasm[name](...params);
    allocations.push(p);
    const header = new DataView(wasm.memory.buffer, p, 8);
    const body = text(p + 8, header.getUint32(4, true));
    if (header.getUint32(0, true)) throw Error(body);
    return JSON.parse(body);
  } finally {
    for (const p of allocations) wasm.free(p);
  }
}

function book(id, family) {
  return {
    id, type: "book", title: "Book " + id, author: [{ family, given: "Alex" }],
    issued: { "date-parts": [[2020]] },
  };
}

function cite(id, page = 1, label = "p.") {
  return {
    citationId: id, citationPrefix: [], citationHash: 0, citationNoteNum: 1,
    citationMode: { t: "NormalCitation" },
    citationSuffix: [{ t: "Str", c: "," }, { t: "Space" },
                     { t: "Str", c: label + "\u00a0" + page }],
  };
}

const para = (...items) => ({ t: "Para", c: [{ t: "Cite", c: [items, []] }] });
const items = b => b.c[0].c[0];
const style = name => read("../test/command/" + name + ".csl").toString();
const books = [book("a", "Smith"), book("b", "Lee"), book("c", "Smith"),
               book("d", "张"), book("e", "阿"), book("f", "Jones")];

const apa = style("apa");
const chinese = apa.replace("<style ", '<style default-locale="zh-CN" ');
for (const [xml, lang, expected] of [
  [apa, undefined, "en-US"], [chinese, undefined, "zh-CN"], [chinese, "sv-SE", "sv-SE"],
]) {
  tags.clear();
  const list = call("renderBibliography", books, xml, lang).blocks[0].c[1];
  assert.equal(list.length, books.length);
  if (expected === "zh-CN") {
    const ids = list.map(entry => entry.c[0][0]);
    assert.deepEqual(ids.filter(id => ["ref-d", "ref-e"].includes(id)), ["ref-e", "ref-d"]);
  }
  assert.deepEqual([...tags], [expected]);
  tags.clear();
  call("openSession", books.map(r => para(cite(r.id))), books, xml, lang);
  call("editSession", 0, 0, undefined, undefined, 0);
  assert.deepEqual([...tags], [expected]);
}
for (const mode of [1, 2]) {
  const { blocks } = call("renderCitations", [para(cite("a"))], books, apa, undefined, mode);
  assert.equal(blocks[1].c[0][0], "refs");
  assert.equal(blocks[1].c[1][0].c[0][0], "ref-a");
}

let seed = 914203;
function random(limit) {
  seed = (Math.imul(1664525, seed) + 1013904223) >>> 0;
  return Math.floor(seed / 2 ** 32 * limit);
}

let checks = 0;
function sequence(name, round) {
  const xml = style(name);
  const refs = books.slice();
  const pick = () => refs[random(refs.length)].id;
  const blocks = ["a", "a", "b", "c", "d", "e", pick(), pick()].map(id => para(cite(id)));
  const held = Array(blocks.length).fill(null);
  const renumber = () => blocks.forEach((b, i) => {
    for (const item of items(b)) item.citationNoteNum = i + 1;
  });
  renumber();
  assert.deepEqual(call("openSession", blocks, refs, xml, undefined), {});

  function splice(op, at, remove, insert = [], added = []) {
    blocks.splice(at, remove, ...insert);
    renumber();
    for (const ref of added) {
      const i = refs.findIndex(r => r.id === ref.id);
      if (i < 0) refs.push(ref);
      else refs[i] = ref;
    }
    tags.clear();
    const changes = call("editSession", at, remove, insert.length ? insert : undefined,
                         added.length ? added : undefined, insert.length - remove);
    if (name === "apa" && op.startsWith("isolated")) {
      assert.equal(tags.size, 0, op + " sorted the note");
    }
    held.splice(at, remove, ...insert.map(() => null));
    for (const [index, value] of changes) {
      assert.ok(index >= 0 && index < held.length);
      held[index] = value;
    }
    const full = call("renderCitations", blocks, refs, xml, undefined, 0).blocks;
    const expected = full.map(b => b.c.length === 1 && b.c[0].t === "Cite" ? b.c[0].c[1] : b.c);
    assert.deepEqual(held, expected, name + " round " + round + " " + op + " at " + at);
    checks++;
  }

  splice("open", 0, 0);
  splice("isolated page", 2, 1, [para(cite("b", 42))]);
  splice("isolated label", 2, 1, [para(cite("b", 42, "chap."))]);
  splice("isolated no-op", 2, 1, [structuredClone(blocks[2])]);
  splice("ibid", 0, 1, [para(cite("a", 2))]);
  splice("new work", 4, 0, [para(cite("g"))], [book("g", "Smith")]);
  splice("record update", 0, 0, [], [book("g", "Clark")]);
  splice("group", 3, 1, [para(cite("a"), cite("b"))]);
  splice("group page", 3, 1, [para(cite("a", 7), cite("b"))]);

  for (let step = 0; step < 32; step++) {
    const at = random(blocks.length);
    const current = structuredClone(blocks[at]);
    const item = items(current)[0];
    switch (random(7)) {
      case 0:
        item.citationSuffix = cite(item.citationId, random(500) + 2).citationSuffix;
        splice("page", at, 1, [current]);
        break;
      case 1: {
        const part = item.citationSuffix.at(-1);
        part.c = part.c.replace(/^(p\.|chap\.)/, part.c.startsWith("p.") ? "chap." : "p.");
        splice("label", at, 1, [current]);
        break;
      }
      case 2: splice("no-op", at, 1, [current]); break;
      case 3: splice("replace", at, 1, [para(cite(pick()))]); break;
      case 4: splice("insert", at, 0, [para(cite(pick()))]); break;
      case 5:
        if (blocks.length > 1) splice("delete", at, 1);
        break;
      case 6:
        splice("move out", at, 1);
        splice("move in", random(blocks.length + 1), 0, [current]);
        break;
    }
  }
}

for (const name of ["apa", "chicago-note-bibliography", "ieee"]) {
  for (let round = 0; round < 10; round++) sequence(name, round);
  console.log(name, "passed 10 edit sequences");
}
console.log(checks, "session answers matched full renders");
