# font

Early pre-alpha TrueType and OpenType parsing in pure Blood: zero FFI, zero `unsafe`, `caps: []`,
no dependencies beyond `std`. `Face.from_bytes` is zero-copy over the caller's `[u8]`, and
`Scratch` holds reusable buffers for steady-state outline extraction. Verification of
zero-allocation paths uses `@budget(max_heap_allocs: 0)` in `font_tests.blood`.

## Usage

```blood
let face = font.Face.from_bytes(bytes)?
let scratch = font.Scratch.new()
let metrics = face.metrics()
let scaled = face.line_metrics(16.0)?
if face.glyph_id(0x41) is .Some(gid) {
    face.outline_into(gid, mut scratch, mut sink)?
}
```

`sink` implements `font.OutlineSink`; coordinates are unscaled font design units (Y-up).

`font.Store` owns validated font byte buffers and parsed face metadata keyed by `FaceId`, sharing
one buffer across faces loaded from a collection and lending zero-copy `Face` views in O(1) without
re-parsing. `Face.with_coordinates` and `Face.coordinates` are reserved for variable fonts;
currently non-empty variation coordinates are rejected with `Error.Kind.UnsupportedVariation`.

## Supported tables

- `head`: version 1.0, magic, units per em, bounds and `loca` format.
- `maxp`: glyph count (version 1.0 for TrueType, 0.5 for CFF/CFF2, either for `hvgl` or
  bitmap-only faces).
- `hhea`, `hmtx`: version 1.0 horizontal metrics, advance widths and left side bearings (following
  `USE_MY_METRICS` on compound glyphs and returning the queried glyph's own entry on a cycle).
- `loca`, `glyf`: TrueType simple and compound glyph bounds and unscaled outlines. Compound records
  reject conflicting transform flags, point matching on the first component, and truncated
  `WE_HAVE_INSTRUCTIONS` blocks.
- `cmap`: version 0, formats 0, 4, 6, 12 and 14 (Unicode variation sequences), including MacRoman
  `(1, 0)` and Windows Symbol `(3, 0)`. Subtable offsets must start at or after the encoding-record
  array, and format 14 UVS is retained only when a supported Unicode base subtable is selected
  (format-14-only, Symbol-only and MacRoman-only tables return `.None` for variation selectors). A
  valid `cmap` containing only unsupported encodings or formats loads with `glyph_id` returning
  `.None`.
- `kern`: version 0 (subtable version 0, format 0) kerning pairs; applies up to 64 horizontal,
  non-minimum, non-cross-stream subtables in order, honoring additive and override subtables,
  genuine 16-bit `length` wrap for subtables with more than 10,920 pairs
  (`(14 + n_pairs * 6) & 0xFFFF == length`), and saturating to `i16`.
- `OS/2`, `post`: typographic metrics (`OS/2` versions 0 through 5; `USE_TYPO_METRICS` applies on
  version 4 and newer), underline (`post` versions 1.0, 2.0, 2.5, 3.0 and 4.0) and strikeout
  values.
- `name`: versions 0 and 1; family, subfamily, full and PostScript names, including Windows Symbol
  `(3, 0)` UTF-16BE and MacRoman `(1, 0)`. Validates string storage placement after the header
  (plus version 1 `langTagCount` and language-tag record spans) and skips individual records with
  language IDs `>= 0x8000` lacking a version 1 language-tag entry.
- Collections (`ttcf`) and single sfnt faces; table checksum verification is available through
  `verify_checksums` (`head.checkSumAdjustment` is verified only for standalone SFNT files, not
  `ttcf` collections).

## Outline formats

`Face.outline_format` reports `OutlineFormat`:

- `TrueType` for faces with `glyf` and `loca` outlines.
- `Cff` or `Cff2` for `OTTO` faces with `CFF ` or `CFF2` tables; `OTTO` faces carrying
  `glyf` or `loca` are rejected.
- `AppleHvgl` for faces carrying an `hvgl` table.
- `BitmapOnly` for faces with bitmap tables (`sbix`, `CBDT`, `EBDT`, `bdat`) and no outlines.

## Resource limits

- `MAX_FONT_BYTES = 268_435_456` (256 MiB input; accommodates large color-emoji and CJK collections)
- `MAX_TABLES = 256`
- `MAX_COLLECTION_FACES = 256`
- `Store.insert_collection_into` enforces an internal 256 MiB (`268_435_456` byte) aggregate
  parse-work budget across all faces in a collection (directory scans, `loca`, scanned `cmap` and
  `kern` bytes).
- `cmap` enforces separate `4 * cmap_len` scan budgets for base and format 14 UVS candidates, plus
  a per-format-14 `4 * subtable_len` scan ceiling across its header, selector records and
  referenced (including shared) default and non-default maps. A base candidate exceeding the
  remaining base budget is treated as malformed and skipped, keeping or falling back to another
  valid supported base subtable or failing with `Error.Kind.InvalidTable` if none is selected. A
  format 14 candidate exceeding either UVS limit is ignored so base mapping continues (and UVS is
  retained only with a supported Unicode base).
- `kern` scans at most 64 subtables per face.
- `MAX_COMPOUND_DEPTH = 32`
- `MAX_COMPOUND_COMPONENTS = 1024`
- `MAX_OUTLINE_POINTS = 65_536`
- `MAX_OUTLINE_COORDINATE = 67_108_864.0`

## Current gaps

- No outline decoding for CFF, CFF2, Apple `hvgl` or bitmap tables; only TrueType `glyf`
  outlines are emitted.
- Compound point matching supports physical contour points only; phantom-point indices `n..n+4`
  fail with `Error.Kind.UnsupportedOutline`.
- No variable font support (no `fvar`/`gvar` instancing).
- No `GSUB` or `GPOS` shaping.
- No rasterization, antialiasing or atlas packing.
- No vertical metrics (`vhea`/`vmtx`), `MATH` table or `ROUND_XY_TO_GRID` pixel-grid
  rounding (`outline_into` emits unscaled design-unit coordinates).

## Related readers (planned consolidation)

Three existing in-tree font readers are intentionally left untouched in this initial package PR
and will be migrated onto `pkg/font` and retired in follow-up PRs:

- `pkg/math/tex/sfnt.blood`: SFNT and table reader.
- `pkg/vt/protocol/glyph.blood`: standalone simple-`glyf` protocol decoder; keeps its own
  no-instructions, no-composites and protocol-limit policy at its boundary once a standalone
  simple-`glyf` hook is exposed.
- `pkg/ui/terminal/glyph_raster.blood`: simple-`glyf` rasterizer.
