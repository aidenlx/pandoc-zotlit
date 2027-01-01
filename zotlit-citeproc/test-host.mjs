import { readFileSync } from "node:fs";

export const read = path => readFileSync(new URL(path, import.meta.url));
const decoder = new TextDecoder();
const text = (memory, p, n) => decoder.decode(new Uint8Array(memory.buffer, p, n));
const collators = new Map();
export const tags = new Set();
export const sortKeys = new Set();

export function makeHost(getMemory, seen, keys) {
  function collate(a, n, b, m, lang, len) {
    const memory = getMemory();
    const tag = text(memory, lang, len);
    seen.add(tag);
    if (!collators.has(tag)) {
      collators.set(tag, new Intl.Collator(tag, {
        sensitivity: "base", ignorePunctuation: true, numeric: true,
      }));
    }
    const left = text(memory, a, n);
    const right = text(memory, b, m);
    keys?.add(left).add(right);
    return collators.get(tag).compare(left, right);
  }
  return { collate };
}

const { instance } = await WebAssembly.instantiate(read("./out/module.wasm"), {
  host: makeHost(() => wasm.memory, tags, sortKeys),
});
const wasm = instance.exports;

export function call(name, ...args) {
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
    const body = text(wasm.memory, p + 8, header.getUint32(4, true));
    if (header.getUint32(0, true)) throw Error(body);
    return JSON.parse(body);
  } finally {
    for (const p of allocations) wasm.free(p);
  }
}

export function book(id, family) {
  return {
    id, type: "book", title: "Book " + id, author: [{ family, given: "Alex" }],
    issued: { "date-parts": [[2020]] },
  };
}

export function cite(id, page = 1, label = "p.") {
  return {
    citationId: id, citationPrefix: [], citationHash: 0, citationNoteNum: 1,
    citationMode: { t: "NormalCitation" },
    citationSuffix: [{ t: "Str", c: "," }, { t: "Space" },
                     { t: "Str", c: label + "\u00a0" + page }],
  };
}

export const para = (...items) => ({ t: "Para", c: [{ t: "Cite", c: [items, []] }] });
export const style = name => read("../test/command/" + name + ".csl").toString();
