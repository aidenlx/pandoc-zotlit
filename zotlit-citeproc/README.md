# ZotLit citation module

Run `mise install` at the repository root. Then build and test the warm module.

```sh
mise exec -- env SNAPSHOT=warm bash zotlit-citeproc/build.sh
node zotlit-citeproc/test-session.mjs
```

To compare the packaged CLI and citation module, put `pandoc.wasm` beside
`module.wasm` in `zotlit-citeproc/out`. Run `node zotlit-citeproc/test-pandoc.mjs`.
The [package workflow](../.github/workflows/zotlit-package.yml) builds both files.

## Host interface

Both ZotLit modules require the synchronous import
`host.collate(a, aLen, b, bLen, lang, langLen) -> i32`. Decode each pointer
and byte length as UTF-8 from the calling instance's current `memory.buffer`.
Return a negative integer, zero or a positive integer for the order of the two strings.
Use one collator per language tag.

```js
new Intl.Collator(tag, {
  sensitivity: "base", ignorePunctuation: true, numeric: true,
})
```

Use the same [host adapter](test-host.mjs) for both modules. For comparison,
each module selects the request language, then the style's default locale,
then `en-US`. For each bibliography and each sortable group of citations,
the module takes the leading ASCII letters of each item's language in
lowercase. If there are none, it uses the comparison language. If the group
contains both Turkic (`tr`, `tur`, `az`, `aze`, `azj`) and other languages,
it lowercases all sort keys with the comparison language. Otherwise, it
lowercases each key with its item's language.
Keep the comparison consistent for the life of the instance.

- For [the CLI](test-pandoc.mjs) (`pandoc.wasm`), supply `host.collate` in
  addition to `wasi_snapshot_preview1`. Set the request language with the
  document's `lang` or `locale` metadata. Native Pandoc keeps its own collation.
- For the citation module (`module.wasm`), supply only `host.collate`.
  The module includes all CSL locale files. Only the two discarded calls
  during snapshot creation compare bytes.

## Citation module calls

Each string argument below takes two i32 values, a pointer and a byte length.
Use `(0, -1)` for an omitted argument. Allocate inputs with `malloc` and
release them with `free` after the call. The return pointer addresses two
little-endian u32 values (status and byte count), followed by UTF-8 bytes.
Status zero gives JSON. Other values give an error message. Free the return
buffer after reading it.

- `renderBibliography(items, style, lang)` returns a Pandoc document with
  the reference list. Supply CSL JSON items, optional CSL XML and an optional
  language tag.
- `renderCitations(blocks, items, style, lang, bibliography)` returns a
  Pandoc document. Supply a JSON array of paragraphs with one Cite each.
  Set the last i32 to 0 for citations only, 1 to include the reference list
  or 2 to include the entry IDs in list order.

## Edit one note

1. Call `openSession(blocks, items, style, lang)` to replace the current
   note. It returns `{}`. Open again to change notes, styles or languages.
2. Call `editSession(0, 0, 0, -1, 0, -1, 0)` to render all positions.
3. For each edit call `editSession(at, remove, blocks, items, shift)`.
   Remove `remove` paragraphs at zero-based index `at` and insert the
   supplied paragraphs there. The optional items add or replace references
   by ID. The signed integer `shift` changes the note numbers of the
   following paragraphs. Supply the new note numbers in the inserted blocks.
4. Apply the same splice to the array of displayed citations, with one empty
   slot for each inserted paragraph. For each returned `[index, inlines]`
   pair, set that slot to the formatted Pandoc inlines. The response
   includes all inserted slots and any other slot whose text changed.

An identical replacement reuses its inlines. A change to just the locator
or label of a single item reuses its layout state if the next group does
not cite that work. Other edits run the full citation pass. Use the
standalone calls for bibliography output. They leave the session intact.
