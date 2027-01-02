import assert from "node:assert/strict";
import { book, call, cite, para, style, tags } from "./test-host.mjs";

const items = b => b.c[0].c[0];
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

const english = ["Işık", "İnce"].map(name => ({ ...book(name, name), language: "en" }));
const turkish = { ...book("z", "Zorlu"), language: "tr" };
const group = refs => para(...refs.map(({ id }) => ({ ...cite(id), citationSuffix: [] })));
const pair = group(english);
const mixed = group([...english, turkish]);
call("openSession", [pair, pair], english, apa, "tr-TR");
const displayed = [];
function checkEdit(edits, block, order) {
  for (const [index, value] of edits) displayed[index] = value;
  const full = call("renderCitations", [pair, block], [...english, turkish], apa, "tr-TR", 0);
  assert.deepEqual(displayed, full.blocks.map(b => b.c[0].c[1]));
  assert.deepEqual(JSON.stringify(displayed[0]).match(/İnce|Işık/g), ["İnce", "Işık"]);
  assert.deepEqual(JSON.stringify(displayed[1]).match(/İnce|Işık|Zorlu/g), order);
}
checkEdit(call("editSession", 0, 0, undefined, undefined, 0), pair, ["İnce", "Işık"]);
checkEdit(call("editSession", 1, 1, [mixed], [turkish], 0), mixed, ["Işık", "İnce", "Zorlu"]);
checkEdit(call("editSession", 1, 1, [pair], undefined, 0), pair, ["İnce", "Işık"]);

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
