import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { WASI } from "node:wasi";
import { book, call, cite, makeHost, para, read, sortKeys, style, tags } from "./test-host.mjs";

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
  sortKeys.clear();
  const doc = call("renderCitations", blocks, books, xml, lang, 1);
  const seen = new Set();
  const keys = new Set();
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
      host: makeHost(() => instance.exports.memory, seen, keys),
    });
    assert.equal(wasi.start(instance), 0);
    assert.deepEqual(seen, tags);
    assert.deepEqual(keys, sortKeys);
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
const group = items => [para(...items.map(({ id }) => ({ ...cite(id), citationSuffix: [] })))];
const turkishOrder = ["Ilgaz", "ışık", "İleri", "izmir"];
const controlOrder = ["İleri", "Ilgaz", "izmir", "ışık"];

function checkNames(items, csl, lang, order) {
  for (const [citation, refs] of renderBoth(items, group(items), csl, lang)) {
    assert.deepEqual(refs.c[1].map(entry => entry.c[0][0]), order.map(name => "ref-" + name));
    const rendered = JSON.stringify(citation.c[0].c[1]);
    assert.deepEqual(rendered.match(/\p{L}+/gu).filter(word => order.includes(word)), order);
  }
  assert.deepEqual([...tags], [lang ?? "tr-TR"]);
  console.log("apa", lang ?? "tr-TR default", "matched bibliography and grouped citation", order);
}

checkNames(names, apa, "tr-TR", turkishOrder);
checkNames(names, turkish, undefined, turkishOrder);
checkNames(names, turkish, "en-US", controlOrder);
checkNames(names, apa, "de-DE", controlOrder);
checkNames(names, apa, "az-AZ", turkishOrder);
checkNames(names.map(b => ({ ...b, language: "en" })), apa, "tr-TR", ["ışık", "İleri", "Ilgaz", "izmir"]);
checkNames(names.map(b => ({ ...b, language: "tr" })), apa, "tr-TR", turkishOrder);

function author(family, given, year) {
  return { ...book(family, family), author: [{ family, given }], issued: { "date-parts": [[year]] } };
}

const welsh = [author("McHale", "Brian", 1987), author("McIntyre", "Dan", 2006)];
const pair = [author("Işık", "Ali", 2023), author("İnce", "Ayşe", 2022)];
for (const items of [welsh, welsh.toReversed()]) {
  checkNames(items, apa, "cy-GB", ["McIntyre", "McHale"]);
}
for (const items of [pair, pair.toReversed()]) {
  checkNames(items.map(b => ({ ...b, language: "en" })), apa, "tr-TR", ["İnce", "Işık"]);
  checkNames(items.map(b => ({ ...b, language: "tr" })), apa, "tr-TR", ["Işık", "İnce"]);
}

for (const [first, second] of [pair, pair.toReversed()]) {
  const mixed = [{ ...first, language: "tr" }, { ...second, language: "en" }];
  for (const items of [mixed, mixed.toReversed()]) {
    checkNames(items, apa, "tr-TR", ["Işık", "İnce"]);
    assert.ok(sortKeys.has("ince"));
  }
}

const inci = ["İnci", "Inci"].map(name => book(name, name));
for (const items of [inci, inci.toReversed()]) {
  checkNames(items, apa, "tr-TR", ["Inci", "İnci"]);
}

for (const lang of ["en-US", "de-DE"]) {
  for (const [titles, order, years] of [
    [["izmir", "ışık"], ["izmir", "ışık"], ["2020a", "2020b"]],
    [["Izmir", "Işık"], ["Işık", "Izmir"], ["2020b", "2020a"]],
  ]) {
    const items = titles.map(title => ({ ...book(title, "Smith"), title }));
    for (const [citation, refs] of renderBoth(items, group(items), apa, lang)) {
      assert.deepEqual(refs.c[1].map(entry => entry.c[0][0]), order.map(title => "ref-" + title));
      assert.deepEqual(JSON.stringify(citation.c[0].c[1]).match(/2020[ab]/g), years);
    }
    console.log("apa", lang, "matched titles and year letters", order, years);
  }
}

function permutations([a, b, c]) {
  return [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]];
}

const byTitle = apa.replace(/<sort>[\s\S]*?<\/sort>/g, '<sort><key variable="title"/></sort>');
const titles = ["İnce", "Ítalo", "Ivy"];
const works = titles.map((title, i) => ({ ...book(title, title), title, language: i ? "it" : "de" }));
for (const items of permutations(works)) {
  checkNames(items, byTitle, "tr-TR", titles);
}

const marmara = [
  ["Almeida", "es"], ["Pizzati"], ["Heider", "es"], ["Soares", "pt"], ["Temponi", "pt"],
  ["Wolff", "de"], ["Temponi", "pt"], ["Araujo", "pt"], ["Araujo", "pt"], ["Zech", "en"],
  ["Madruga", "pt"], ["Rached", "pt"], ["Higuera", "ja"], ["Jaldin", "pt"], ["Oluwole"],
  ["Maldonado", "pt"], ["Chang", "en"], ["Brands", "en"], ["Abdala"], ["Moore", "fr"],
  ["Inail", "it"], ["Oolbekkink-Marchand", "nl"], ["Souza"], ["Bilbao", "es"], ["Dijk", "nl"],
  ["COELHO", "en"], ["Dekker", "nl"], ["Melo", "pt"], ["Hanna", "pt"], ["REHBINDER", "fr"],
  ["Santos", "en"], ["Gómez", "es"], ["Rafael-González", "es"], ["Sousa", "pt"], ["Saraiva", "pt"],
  ["Aps", "en"], ["Brandão", "pt"], ["Schäfer", "de"], ["IFLA", "zh"], ["Rumi", "it"],
  ["Pan"], ["Koffeman", "nl"], ["Araújo", "pt"], ["Santos", "pt"], ["Café", "en"],
  ["Filho"], ["Leersum", "nl"], ["Iotti"], ["Lozada-Requena", "en"], ["Mota", "en"],
].map(([name, language], i) => ({ ...book(String(i), name), language }));
const slots = [20, 38, 47];
const trio = slots.map(i => marmara[i]);
const trioIds = ["ref-38", "ref-20", "ref-47"];
function checkTrio(refs) {
  for (const [citation, bibliography] of renderBoth(refs, group(refs), turkish)) {
    const ids = bibliography.c[1].map(entry => entry.c[0][0]);
    assert.deepEqual(ids.filter(id => trioIds.includes(id)), trioIds);
    assert.deepEqual(JSON.stringify(citation.c[0].c[1]).match(/IFLA|Inail|Iotti/g),
                     ["IFLA", "Inail", "Iotti"]);
  }
}

for (const items of permutations(trio)) {
  checkTrio(items);
  const list = marmara.slice();
  slots.forEach((slot, i) => { list[slot] = items[i]; });
  checkTrio(list);
}

for (const language of ["TR", "tur", "az", "aze", "azj"]) {
  const items = [{ ...book("a", "Smith"), language, title: "I" }, book("b", "Jones")];
  renderBoth(items, group(items), byTitle, "en-US");
  assert.ok(sortKeys.has("i"), language + " with an English work");
}

for (const [language, title] of [
  ["tr-TR", "IİI\u0307I\u0323\u0307"],
  ["az", "IİI\u0301\u0307"],
  ["lt", "ÌÍĨI\u0301J\u0300Į\u0303"],
  ["el", "ΟΣ-ΣΟΣ"],
]) {
  const items = [{ ...book("a", "Smith"), language, title }, { ...book("b", "Jones"), language }];
  renderBoth(items, group(items), byTitle, "en-US");
  const key = title.toLocaleLowerCase(language);
  assert.ok(sortKeys.has(key), language + " expected " + key);
  console.log("title key", language, title, key);
}

function shortNames(demote, direction = "ascending") {
  return `<style xmlns="http://purl.org/net/xbiblio/csl" version="1.0" class="in-text"
                 demote-non-dropping-particle="${demote}">
    <macro name="author-short">
      <names variable="author"><name form="short" and="text" delimiter=", "/></names>
    </macro>
    <citation><layout delimiter="; "><text macro="author-short"/></layout></citation>
    <bibliography>
      <sort><key macro="author-short" sort="${direction}"/><key variable="title"/></sort>
      <layout><text variable="title"/></layout>
    </bibliography>
  </style>`;
}

function checkOrder(items, xml, order) {
  for (const [, refs] of renderBoth(items, group(items), xml, "en-US")) {
    assert.deepEqual(refs.c[1].map(entry => entry.c[0][0]), order.map(id => "ref-" + id));
  }
}

const errata = ["b", "a"].map(id => ({ id, type: "article-journal", title: "Erratum " + id }));
for (const direction of ["ascending", "descending"]) {
  checkOrder([...errata, book("article", "ABOUYANNIS")], shortNames("never", direction),
             ["article", "a", "b"]);
}

const araujo = book("a", "Araujo");
araujo.author[0]["non-dropping-particle"] = "de";
const bach = book("b", "Bạch");
for (const demote of ["sort-only", "display-and-sort"]) {
  checkOrder([bach, araujo, book("plain", "Araujo")], shortNames(demote), ["plain", "a", "b"]);
}
checkOrder([araujo, bach], shortNames("never"), ["b", "a"]);

const coauthors = [
  ["Lee", "Lim"], ["Lê", "Nguyễn", "Dương"],
  ["Lima", "Moraes", "Andrade", "Farias", "Silva"], ["Li", "Rodriguez-Fajardo", "Chen", "Forbes"],
].map(names => ({ id: names[0], type: "book", title: names[0], author: names.map(family => ({ family })) }));
checkOrder(coauthors, shortNames("sort-only"), ["Lê", "Lee", "Li", "Lima"]);

for (const family of ["O'Neil", "O’Neil"]) {
  const items = [book("oneil", family), book("ol", "Ol")];
  for (const [citation, refs] of renderBoth(items, group(items), apa, "en-US")) {
    assert.deepEqual(refs.c[1].map(entry => entry.c[0][0]), ["ref-ol", "ref-oneil"]);
    assert.deepEqual(JSON.stringify(citation.c[0].c[1]).match(/Ol|O’Neil/g), ["Ol", "O’Neil"]);
    assert.match(JSON.stringify(refs.c[1][1]), /O’Neil/);
  }
}

const creators = `<style xmlns="http://purl.org/net/xbiblio/csl" version="1.0" class="in-text">
  <macro name="creator">
    <names variable="author">
      <name form="short"/>
      <substitute>
        <names variable="guest"/>
        <names variable="host"/>
        <names variable="script-writer"/>
        <text variable="title"/>
      </substitute>
    </names>
  </macro>
  <citation collapse="year" et-al-min="2" et-al-use-first="1">
    <sort><key variable="issued"/></sort>
    <layout delimiter="; ">
      <text macro="creator"/>
      <date variable="issued" prefix=" "><date-part name="year"/></date>
    </layout>
  </citation>
  <bibliography>
    <sort><key macro="creator"/></sort>
    <layout><text macro="creator"/></layout>
  </bibliography>
</style>`;

const broadcasts = [
  { id: "tv", type: "broadcast", title: "A", "script-writer": [{ family: "Scriptwriter" }] },
  { id: "podcast", type: "broadcast", title: "B", host: [{ family: "Podcaster" }] },
  { id: "radio", type: "broadcast", title: "C", guest: [{ family: "Guest" }] },
];
const standalone = call("renderBibliography", broadcasts, creators).blocks.at(-1);
assert.deepEqual(standalone.c[1].map(entry => entry.c[0][0]), ["ref-radio", "ref-podcast", "ref-tv"]);
for (const result of renderBoth(broadcasts, group(broadcasts), creators)) {
  assert.deepEqual(standalone, result.at(-1));
}

const located = [book("k", "Kuhn"), book("h", "He")];
const page = { ...cite("k"), citationSuffix: [{ t: "Str", c: "," }, { t: "Space" }, { t: "Str", c: "3" }] };
const figure = cite("h", 2, "fig.");
const prefixFigure = { ...figure, citationPrefix: [{ t: "Str", c: "fig.\u00a02" }], citationSuffix: [] };
const prose = para({ ...page, citationPrefix: [{ t: "Str", c: "see" }] },
                   { ...figure, citationPrefix: [{ t: "Str", c: "cf." }] });
for (const lang of ["de-DE", "zh-CN"]) {
  const emphasis = { ...page, citationSuffix: [...page.citationSuffix, { t: "Str", c: ", emphasis added" }] };
  const input = [para(page, figure), para(page, prefixFigure), prose, para(emphasis, figure)];
  for (const [suffix, prefix, prefixed, suffixed] of renderBoth(located, input, apa, lang)) {
    assert.match(JSON.stringify(suffix.c[0].c[1]), /He.*2020.*fig\.\s2.*Kuhn.*2020.*3/);
    assert.match(JSON.stringify(prefix.c[0].c[1]), /fig\.\s2.*He.*Kuhn.*3/);
    assert.match(JSON.stringify(prefixed.c[0].c[1]), /see.*Kuhn.*cf\..*He/);
    assert.match(JSON.stringify(suffixed.c[0].c[1]), /Kuhn.*emphasis.*He/);
  }
}

function work(year, authors, role = "author") {
  return { id: String(year), type: "book", [role]: authors, issued: { "date-parts": [[year]] } };
}

for (const role of ["author", "guest"]) {
  const items = [
    work(2025, [{ family: "Nguyễn", given: "Thị Ngọc Giang" }, { family: "Lê" }], role),
    work(2024, [{ family: "Nguyen", given: "Tran-Phu" }]),
    work(2021, [{ family: "Nguyễn", given: "Văn Tùng" }, { family: "Trần" }]),
  ];
  for (const [citation] of renderBoth(items, group(items), creators, "ar")) {
    assert.deepEqual(JSON.stringify(citation.c[0].c[1]).match(/Nguyễn|Nguyen|20\d\d/g),
                     ["Nguyễn", "2021", "2025", "Nguyen", "2024"]);
  }
}

function citationText(block) {
  return block.c[0].c[1].map(inline => inline.t === "Space" ? " " : inline.c).join("");
}

const plainKuhn = { ...cite("k"), citationSuffix: [] };
for (const [label, short] of [["table", "tbl."], ["equation", "eq."]]) {
  const input = [para(plainKuhn, cite("h", 2, label))];
  for (const [citation] of renderBoth(located, input, apa, "de-DE")) {
    assert.equal(citationText(citation), "(He, 2020, " + short + " 2; Kuhn, 2020)");
  }
  for (const [citation] of renderBoth(located, input, apa, "zh-CN")) {
    assert.equal(citationText(citation), "(He, 2020, " + label + "\u00a02; Kuhn, 2020)");
  }
}

const italic = [{ t: "RawInline", c: ["html", "<i>"] }, { t: "Str", c: "i" },
                { t: "RawInline", c: ["html", "</i>"] }];
const raw = para({ ...plainKuhn, citationSuffix: [{ t: "Str", c: "," }, { t: "Space" }, ...italic] });
for (const [citation] of renderBoth(located, [raw], apa, "en-US")) {
  assert.deepEqual(citation.c[0].c[1].slice(-4, -1), italic);
}

const byAuthorYear = apa.replace('<key macro="title"/>', "");
const rivera = [book("X4KK3456", "Rivera"), book("X3SR2345", "Rivera")];
for (const refs of [rivera, rivera.toReversed()]) {
  const [second, first] = refs.map(({ id }) => para({ ...cite(id), citationSuffix: [] }));
  for (const [a, b, list] of renderBoth(refs, [first, second], byAuthorYear, "en-US")) {
    assert.equal(citationText(a), "(Rivera, 2020a)");
    assert.equal(citationText(b), "(Rivera, 2020b)");
    assert.deepEqual(list.c[1].map(entry => entry.c[0][0]),
                     ["ref-" + refs[1].id, "ref-" + refs[0].id]);
    assert.match(JSON.stringify(list.c[1][0]), /2020a/);
    assert.match(JSON.stringify(list.c[1][1]), /2020b/);
  }
  call("openSession", [first, second, first], refs, byAuthorYear, "en-US");
  const held = [];
  for (const [i, value] of call("editSession", 0, 0, undefined, undefined, 0)) held[i] = value;
  for (const [i, value] of call("editSession", 0, 1, [second], undefined, 0)) held[i] = value;
  const full = call("renderCitations", [second, second, first], refs, byAuthorYear, "en-US", 0);
  assert.deepEqual(held, full.blocks.map(block => block.c[0].c[1]));
}

const narrative = { ...cite("k"), citationMode: { t: "AuthorInText" }, citationSuffix: [] };
const plainHe = { ...figure, citationSuffix: [] };
const zimmer = { ...cite("z"), citationSuffix: [] };
for (const lang of ["de-DE", "zh-CN"]) {
  const input = [para(narrative, figure), para(narrative, plainHe), para(narrative, zimmer, figure)];
  for (const [withFigure, plain, triple] of renderBoth([...located, book("z", "Zimmer")], input, apa, lang)) {
    assert.equal(citationText(withFigure), "Kuhn (2020; He, 2020, fig.\u00a02)");
    assert.equal(citationText(plain), "Kuhn (2020; He, 2020)");
    assert.equal(citationText(triple), "Kuhn (2020; He, 2020, fig.\u00a02; Zimmer, 2020)");
  }
}

const film = { ...work(2019, [{ family: "Martin" }], "director"), type: "motion_picture" };
const show = { ...work(2021, [{ family: "Martin" }]), type: "broadcast", director: [{ family: "Durand" }] };
const bothRoles = creators.replace('variable="author"', 'variable="author director"');
for (const [citation] of renderBoth([film, show], group([film, show]), bothRoles, "fr-FR")) {
  assert.equal(citationText(citation), "Martin 2019; MartinDurand 2021");
}
