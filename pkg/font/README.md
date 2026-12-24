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

- `head`: magic, units per em, bounds and `loca` format.
- `maxp`: glyph count.
- `hhea`, `hmtx`: horizontal metrics, advance widths and left side bearings.
- `loca`, `glyf`: TrueType simple and compound glyph bounds and unscaled outlines.
- `cmap`: formats 0, 4, 6, 12 and 14 (Unicode variation sequences).
- `kern`: version 0 format 0 kerning pairs.
- `OS/2`, `post`: typographic metrics, underline and strikeout values.
- `name`: family, subfamily, full and PostScript names.
- Collections (`ttcf`) and single sfnt faces; table checksum verification is available through
  `verify_checksums`.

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
- `MAX_COMPOUND_DEPTH = 32`
- `MAX_COMPOUND_COMPONENTS = 1024`
- `MAX_OUTLINE_POINTS = 65_536`
- `MAX_OUTLINE_COORDINATE = 67_108_864.0`

## Current gaps

- No outline decoding for CFF, CFF2, Apple `hvgl` or bitmap tables; only TrueType `glyf`
  outlines are emitted.
- No variable font support (no `fvar`/`gvar` instancing).
- No `GSUB` or `GPOS` shaping.
- No rasterization, antialiasing or atlas packing.
- No vertical metrics (`vhea`/`vmtx`), `MATH` table or `ROUND_XY_TO_GRID` pixel-grid
  rounding (`outline_into` emits unscaled design-unit coordinates).
