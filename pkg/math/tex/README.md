# math.tex

Pure-Blood, zero-`unsafe` LaTeX/TeX math parser, OpenType `MATH` v1.0 metric reader, and TeXbook
Appendix G box-and-glue layout engine. Carries `caps: []`, zero package dependencies, zero FFI, and
zero bundled font bytes.

| Module | Entry | Does |
|---|---|---|
| `math_tex.blood` | `typeset`, `typeset_with`, `typeset_font`, `layout_default` | parse-and-layout convenience entry points |
| `types.blood` | `MathDoc`, `Node`, `NodeId`, `MathBox`, `PlacedItem`, `LayoutOptions`, `StyleState` | flat-arena AST, display primitives, style transitions, typed errors, hard caps |
| `metrics.blood` | `MathMetrics`, `MathConstants`, `MathFont`, `FallbackMetrics`, `GlyphMetrics` | OpenType `MATH` metric trait, font storage, deterministic normalized fallback |
| `sfnt.blood` | `parse_font` | bounds-checked SFNT reader (`head`, `hhea`, `maxp`, `hmtx`, `cmap` 4/12, `MATH` v1.0) |
| `symbols.blood` | `lookup_symbol`, `lookup_operator`, `lookup_delimiter_*`, `map_math_alnum`, `tex_space_mu` | Greek, operators, delimiters, Unicode Math Alphanumerics, 8x8 TeX spacing |
| `lexer.blood` | `lex_next`, `lex_text_group`, `decode_utf8_at` | bounded streaming LaTeX tokenizer, `%` comments, strict UTF-8 decoder |
| `parser.blood` | `parse`, `parse_bytes` | bounded recursive-descent parser into flat `MathDoc` |
| `layout.blood` | `layout` | Appendix G / OpenType `MATH` layouter emitting `MathBox` |

```blood
let box = math.tex.typeset("x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", math.tex.LayoutOptions.display(16.0))?
```

## Contract

- **Coordinates (baseline-relative, y-up, points).** `y = 0.0` is the main baseline, `height >= 0.0`
  is ascent upward (`+y`), and `depth >= 0.0` is descent downward (`-y`). For `PlacedItem.Glyph` and
  `PlacedItem.Text`, `(x, y)` is the pen baseline origin. For `PlacedItem.Rule`, `(x, y)` is the
  bottom-left corner spanning `[x, x + width] x [y, y + height]`.
- **Zero bundled font bytes.** `pkg/math/tex` embeds no `.otf` or `.ttf` data. Callers pass an
  external OpenType `MATH` font file (for example macOS's preinstalled `STIXTwoMath.otf` or a
  packaged sidecar) to `parse_font`, or implement `MathMetrics` directly to supply host-queried
  tight glyph bounding boxes for CFF fonts (which omit `glyf` `yMin`/`yMax` headers).
  `FallbackMetrics` provides deterministic normalized proportions matching STIX Two Math when no
  font file is loaded.
- **Unicode mapping.** ASCII math identifiers map to Unicode Mathematical Alphanumeric Symbols
  (for example `x` -> `U+1D465`, `h` -> `U+210E` Planck constant). `\mathbb` honors its seven BMP
  holes (`C`, `H`, `N`, `P`, `Q`, `R`, `Z`), `\mathcal` honors its uppercase and lowercase BMP
  holes (`B`, `E`, `F`, `H`, `I`, `L`, `M`, `R`, `e`, `g`, `o`), and `\mathfrak` honors its five
  BMP holes (`C`, `H`, `I`, `R`, `Z`). `\boldsymbol` maps Latin letters, digits, and Greek letters
  (including variants, `\nabla`, and `\partial`) to Mathematical Bold Italic (bold for digits).
  ASCII `-` maps to `U+2212` (minus sign) and `'` maps to `U+2032` (prime, parsed as a standalone
  `Ord` atom rather than `^{\prime}`). Greek commands emit standard Unicode Greek code points
  (`\alpha` -> `U+03B1`, `\pi` -> `U+03C0`).
- **Supported scope.** Grouping `{...}`, inline and display styles (`\displaystyle`,
  `\textstyle`, `\scriptstyle`, `\scriptscriptstyle`), superscripts and subscripts (`x_i^2`,
  `x^2_i`), fractions and binomials (`\frac`, `\dfrac`, `\tfrac`, `\cfrac` with optional
  `[l]`/`[c]`/`[r]`, `\binom`, `\dbinom`, `\tbinom`), `\sqrt`, `\sqrt[n]`, big operators (`\sum`,
  `\prod`, `\int`, `\oint`, `\bigcup`, `\bigcap`, ...) and named operators (including
  `\operatorname{...}` and `\operatorname*{...}`) with `\limits`/`\nolimits`, stacking (`\overset`,
  `\underset`, `\stackrel`), modulo (`\bmod`, `\mod{...}`, `\pmod{...}`; unbraced `\mod` remains
  a named operator), negation (`\not` mapping
  standard relations to precomposed Unicode code points and overlaying `U+0338` as a `Rel` atom
  otherwise), stretchy delimiters (`\left...\right` with zero or more `\middle` delimiters, and
  explicit sizing `\big`/`\Big`/`\bigg`/`\Bigg` plus `l`/`r`/`m` variants, supporting `()`, `[]`,
  `\{`, `\}`, `\lbrace`, `\rbrace`, `|`, `\|`, `\vert`, `\Vert`, `\lvert`, `\rvert`, `\lVert`,
  `\rVert`, `\langle`, `\rangle`, `\lfloor`, `\rfloor`, `\lceil`, `\rceil`, `/`, `\backslash`,
  `.`), spacing (`~`, `\,`, `\:`, `\>`, `\;`, `\!`, `\ `, `\thinspace`, `\medspace`,
  `\thickspace`, `\negthinspace`, `\negmedspace`, `\negthickspace`, `\enspace`, `\quad`, `\qquad`),
  `\text{...}` and `\textrm{...}` (with `~` preserved as a space), alphabets (`\mathrm`, `\mathbf`,
  `\mathit`, `\mathbb`, `\mathcal`, `\mathfrak`, `\mathsf`, `\mathtt`, `\boldsymbol`,
  `\mathnormal`), accents and bars (`\hat`, `\bar`, `\vec`, `\tilde`, `\dot`, `\ddot`, `\acute`,
  `\grave`, `\breve`, `\check`, `\mathring`, `\overline`, `\underline`; glyph accents emit spacing
  modifier code points matching `\hat`/`\tilde` except `\vec` which emits the arrow `U+2192`,
  `\underline` reuses `overbar_*` constants, barless fractions (`\binom`/`\dbinom`/`\tbinom`) reuse
  `fraction_*` shift constants because `MathConstants` has no `stack_*` shift fields yet, and wide
  `\widehat`/`\widetilde`/`\overbrace`/`\underbrace` are deferred pending horizontal
  `MathVariants`), common Greek/relation/arrow/harpoon/binary/miscellaneous symbols,
  `\substack{...}`, and environments (`matrix`, `pmatrix`, `bmatrix`, `Bmatrix`, `vmatrix`,
  `Vmatrix`, their starred `matrix*`..`Vmatrix*` variants with optional `[l]`/`[c]`/`[r]` alignment,
  `smallmatrix`, `cases`, `aligned`, `align`, `align*`, `split`, `gather`, `gather*`, `gathered`,
  and `array{colspec}` with `l`/`c`/`r`, `|` vertical rules, and `\hline`), all supporting optional
  `\\[dim]` row-spacing brackets.
- **Delimiter and environment conventions.**
  - `\middle` is accepted only directly inside `\left...\right` (not inside nested `{...}`),
    stretches to the same symmetric target height as the enclosing `\left` and `\right`, and is
    spaced as `Ord` (write `\,\middle|\,` for extra space).
  - `\big`, `\Big`, `\bigg`, and `\Bigg` target total heights of `1.2`, `1.8`, `2.4`, and `3.0`
    times the current font size, centered on the math axis, with atom classes `Ord` (bare), `Open`
    (`l`), `Close` (`r`), and `Rel` (`m`).
  - `\begin{env}` and `\end{env}` must match strictly, including trailing `*`. `Vmatrix` emits
    `U+2225` to match `\|`, `\Vert`, `\lVert`, `\rVert`, and `FallbackMetrics` delimiter extents.
    `align`/`align*`/`split` share `aligned` alternating right/left display-style layout (without
    equation numbering); `gather`/`gather*`/`gathered` center single-column display-style rows and
    reject `&`. `\substack{...}` is single-column (rejects `&`) and keeps `Script`/`ScriptScript`
    when already in a script style, otherwise using `Script`.
  - `array` column formats cap both columns and `|` rules at `MAX_MATRIX_CELLS`, require at least
    one column, reject extra `&` cells past the declared count, and allow `\hline` (including
    repeated and trailing `\hline` after `\\`) up to `MAX_ITEMS`.
  - `\\[dim]` parses signed finite decimal TeX dimensions with units `pt` (`1`), `bp`
    (`72.27 / 72`), `pc` (`12`), `in` (`72.27`), `cm` (`72.27 / 2.54`), `mm` (`72.27 / 25.4`),
    `px` (`0.75`), `em` (`sz`), `ex` (`accent_base_height * sz`, or `0.43 * sz` if non-positive),
    and `mu` (`sz / 18`). Gaps whose magnitude exceeds `MAX_LOGICAL_DIM` fail layout with
    `LayoutErrorKind.LimitExceeded`; negative gaps clamp the effective inter-row gap at `0.0`.
- **Hard bounds and zero traps.** All inputs are rejected with typed `ParseError`, `FontError`,
  `LayoutError`, or `Error` values carrying byte offsets where applicable:
  `MAX_INPUT_BYTES = 16_384`, `MAX_TOKENS = 8_192`, `MAX_NODES = 8_192`, `MAX_DEPTH = 64`, `LAYOUT_MAX_DEPTH = 264`,
  `MAX_ITEMS = 4_096`, `MAX_MATRIX_CELLS = 1_024`, `MAX_SFNT_TABLES = 256`, `MAX_LOGICAL_DIM = 4096.0`,
  `MAX_FONT_SIZE = 256.0`. All SFNT reads and offsets are checked against overflow and table bounds.
  All emitted `f32` coordinates are verified finite; layout output is deterministic.

## Rendering in `pkg/ui`

`pkg/ui` currently declares native `ffi` bindings (alongside `caps: []`) and `ui.engine.TextRun` accepts
UTF-8 byte runs without a raw `u16` glyph-ID mode yet, while `ui.engine.GlyphInst` is indexed in
physical atlas pixels. To preserve `pkg/math/tex`'s strict `caps: []` and zero-dependency boundary,
this package does not depend on `pkg/ui`.

Callers embedding a `MathBox` at top-left `(origin_x, origin_y)` in `pkg/ui`'s y-down point space
convert coordinates by placing the baseline at `baseline_y = origin_y + math_box.height` and emitting
each item.

**Important font-mode contract:** when a `MathBox` is laid out with `parse_font` / `MathFont`,
discrete size variants and `GlyphAssembly` parts share the base `codepoint` and differ only by
`glyph_id`. Drawing them by UTF-8 `codepoint` would draw the base glyph (or repeated base
parentheses). Therefore:
- A **codepoint-only** renderer (such as current UTF-8 `ui.engine.TextRun`) MUST lay out with
  `FallbackMetrics` (or a `MathMetrics` implementation that reports zero variants and assemblies).
- A **`MathFont`** renderer MUST draw `glyph_id` directly from the exact loaded font face once
  `pkg/ui` exposes a glyph-ID `TextRun` mode.

```blood
// Codepoint-only callers lay out with FallbackMetrics (glyph_id == 0, scaled sizes).
// Glyph-ID callers lay out with MathFont and render glyph_id from that exact face.
let baseline_y = origin_y + math_box.height
for i in 0..math_box.items.len() {
    match math_box.items[i] {
        .Rule { x, y, width, height } => {
            // Convert bottom-left y-up corner to top-left y-down rect.
            let top_y = baseline_y - (y + height)
            emit_quad_rect(origin_x + x, top_y, width, height, ink)
        }
        .Glyph { x, y, size, codepoint, glyph_id } => {
            let pen_y = baseline_y - y
            if glyph_id != 0 {
                emit_glyph_id(origin_x + x, pen_y, size, glyph_id, ink)
            } else {
                emit_utf8_scalar(origin_x + x, pen_y, size, codepoint, ink)
            }
        }
        .Text { x, y, size, byte_off, byte_len } => {
            if math_box.text_at(byte_off, byte_len) is .Some(run) {
                emit_utf8_text(origin_x + x, baseline_y - y, size, run, ink)
            }
        }
    }
}
```