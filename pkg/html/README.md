# html

WHATWG HTML character reference decoding, a sealed `Html` markup type, a `Buffer` document
builder, attribute-name validation, and context-aware escapers for HTML text, attributes,
JavaScript, CSS, and URLs. Pure Blood (`caps: []`), no FFI, no C, and no I/O.

```blood
let title = html.decode_entities("Tom &amp; Jerry &notit; &#x20AC; &#128; &#00000065")
let href = html.decode_entities_in("/p?a=1&copy=2&copy1=3&notin;4", .Attribute)
let text = html.escape_text("<script>alert('x')</script>")
let url = html.escape_url("javascript:alert(1)")
let color = html.escape_css_value("1px solid #ccc")?
let raw = html.Html.raw_trusted("<p>trusted</p>")
let _ = (title, href, text, url, color, raw.as_str())
```

## Character references

- `decode_entities(s)` decodes HTML character references in `DecodeContext.Data`.
- `decode_entities_in(s, context)` decodes in `DecodeContext.Data` or
  `DecodeContext.Attribute` per WHATWG HTML §13.2.5.72-§13.2.5.80.
- `decode_entities_into(src, context, mut out)` appends decoded bytes into `out`,
  preserving surrounding raw bytes (including ill-formed UTF-8) verbatim.
- `named_entity_into(name, mut out)` looks up an exact semicolon-terminated WHATWG name
  (without `&` or `;`), writes `1..=6` UTF-8 bytes into `out`, and returns the byte count
  (`0`, leaving `out` untouched, if unknown or if `out` is too small) with zero heap
  allocations.
- Covers all 2,231 WHATWG `entities.json` entries (2,125 semicolon-terminated names,
  including 93 dual-codepoint entries, plus all 106 semicolon-less names), longest-match
  consumption, decimal and `&#x`/`&#X` hex numeric references (unlimited digits saturating
  at `0x11_0000`, optional `;`), Windows-1252 C1 remapping for `0x80..=0x9F`, and
  `U+FFFD` replacement for `0`, surrogates, and values above `0x10_FFFF`.
- Two entries (`&nGt;` and `&nLt;`) expand from 5 encoded bytes to 6 UTF-8 bytes
  (worst-case output ratio `6/5`); every other entry is `<=` its encoded length.

## Types and errors

`Html` stores a `priv text: str` field and exposes `raw_trusted(move s)`,
`as_str(v) -> view str`, `into_str(move v) -> str`, and `is_empty(v) -> bool`. It derives
`Eq` and `Show`. Build escaped markup with `Buffer` and `Buffer.finish`; `Html.raw_trusted`
and `Buffer.raw_trusted` are the unchecked escape hatches, so pass only program-controlled
or already-escaped markup.

`Error` (`@derive(Eq, Show)`) is a flat enum with `InvalidCss { value: str }` for rejected
unquoted CSS values.

## Buffer and attribute names

`Buffer` builds an HTML document in one doubling buffer and seals it into `Html` via
`Buffer.finish` without copying valid UTF-8 again.

- `Buffer.new` / `Buffer.with_capacity(cap)` construct an empty buffer; `raw_trusted`
  appends unescaped static markup; `safe` appends a nested `Html` fragment without
  double-escaping; `u64` and `i64` write decimal values directly.
- `text`, `js_string`, `js_value`, and `css_string` delegate to `escape_text_into`,
  `escape_js_string_into`, `escape_js_value_into`, and `escape_css_string_into` (keeping
  the same contracts, including `"__proto__"` preservation in `js_value`).
- `open`, `close`, `void_element`, and `element` accept ASCII-letter-initial tag names of ASCII
  letters, digits, or `-`, excluding `script` and `style` (ASCII case-insensitive), and
  write nothing for refused tags.
- `attr` and `attr_url` append ` name="value"` (escaped via `escape_attr_into`) and return
  whether they wrote. Both reject names failing `is_valid_attr_name`, `on*` handlers,
  `srcdoc`, `srcset`, and `imagesrcset` (ASCII case-insensitive). `attr` also checks
  `is_safe_url` on `href`, `src`, `action`, `formaction`, `poster`, `cite`, `data`, and
  `xlink:href`; `attr_url` checks `is_safe_url` regardless of `name`.
- `is_valid_attr_name(name)` checks WHATWG HTML §13.1.2.3 syntax: non-empty, valid UTF-8
  with no controls (C0 `U+0000..=U+001F`, DEL `U+007F`, C1 `U+0080..=U+009F`), `U+0020`
  SPACE, `"`, `'`, `>`, `/`, `=`, or Unicode noncharacters (`U+FDD0..=U+FDEF` and
  `U+xxFFFE`/`U+xxFFFF`).

## Context escapers

Every non-`_into` `escape_*` helper returns a `str` (`escape_css_value` also declares
`fails { Error }`); every `*_into` helper appends into a trailing `mut out: std.bytes.Bytes`
(`escape_attr_unquoted_into` has only the `_into` form).

- `escape_text` / `escape_text_into` and `escape_attr` / `escape_attr_into`: escape
  `&`, `<`, `>`, `"`, `'` to `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&#39;`.
- `escape_attr_unquoted_into`: produces a complete unquoted HTML attribute value (not a
  fragment), escaping HTML specials plus `` ` ``, `=`, `+`, ASCII C0 controls/space, and
  DEL (`NUL` becomes `&#65533;`). An empty string emits `""` so `name=` cannot consume a
  following attribute name or leave a missing attribute value before `>`.
- `escape_js_string` / `escape_js_string_into`: escapes the interior of an existing JS
  `'...'`, `"..."`, or `` `...` `` literal (`\`, `\t`, `\n`, `\r`, quotes, `` ` ``, `$`,
  `{`, `}`, `<`, `>`, `&`, `/`, `=`, `+`, remaining C0/DEL, and `U+2028`/`U+2029`), so
  neither `${...}` nor `{...}` after a literal `$` can start template interpolation.
- `escape_js_value` / `escape_js_value_into`: encodes via `std.json.encode` and escapes
  `<`, `>`, `&`, `U+2028`, and `U+2029` as `\uXXXX` to produce script-safe JSON text.
  It does not rewrite keys such as `"__proto__"`, so valid JSON is not guaranteed to
  match an executable JS object literal (where `"__proto__"` sets the prototype and
  duplicate `"__proto__"` keys are a syntax error). For arbitrary or untrusted keys, embed
  in `<script type="application/json">` and read with `JSON.parse`, or pass through
  `escape_js_string` inside `JSON.parse('...')`. Wrap with `escape_attr` when placing the
  JSON text inside a quoted HTML attribute (such as `data-*`).
- `escape_css_string` / `escape_css_string_into`: escapes the interior of a quoted CSS
  string using 6-hex-digit CSS escapes followed by a single space terminator (`\00003c `)
  per CSS Syntax Level 3 §4.3.7 so neither following hex digits nor whitespace are altered
  (`NUL` becomes `\00fffd `). Filter with `escape_url` first for `url('...')`.
- `is_safe_css_value`: returns true for one or more space- or single-comma-separated
  ASCII identifiers (at most one leading `-`), numbers/percentages/dimensions (optional
  leading `-`, unsigned or negative exponent, ASCII-letter-initial unit), and 3/4/6/8-digit
  hex colors, with no leading/trailing separators.
- `escape_css_value` / `escape_css_value_into`: strict (`fails { Error }`) validators for
  unquoted CSS declaration values inside `<style>` or a quoted `style` attribute. They
  fail with `Error.InvalidCss { value }` when `!is_safe_css_value(s)`, and
  `escape_css_value_into` writes zero bytes to `out` on failure.
- `is_safe_url`: allows relative references (no `:` before `/`, `?`, `#`, including `//`)
  and `http`, `https`, or `mailto` after skipping leading ASCII bytes `<= 0x20` without
  stripping embedded controls. Trailing whitespace does not affect
  the scheme check. Scheme filtering does not establish resource trust or same-origin
  policy.
- `escape_url` / `escape_url_into`: emits `about:invalid` when
  `!is_safe_url(s)`, else strips leading ASCII bytes `<= 0x20`, preserves valid `%XX`
  escapes and safe RFC 3986 URL bytes, and percent-encodes all other bytes (including `'`,
  `(`, `)`, `\`, quotes, angle brackets, embedded or trailing spaces and controls, bare
  `%`, and non-ASCII bytes). Because `escape_url` preserves `&`, `#`, and `;`, wrap it
  with `escape_attr(escape_url(u))` (or `escape_attr_unquoted_into`) before interpolating
  into HTML markup so entities like `&colon;` or `&#58;` cannot decode into a scheme
  delimiter.
