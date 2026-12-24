# mermaid

Pure-Blood, zero-FFI Mermaid diagram parser, Sugiyama layered layout engine, engine-neutral `Scene` IR, and static SVG 1.1 exporter in `namespace mermaid`. The package uses `caps: []` and contains zero `unsafe` and zero FFI.

## Dependencies and capabilities

- Depends on `pkg/color` and `pkg/xml`, both of which also use `caps: []`.
- Does not depend on `pkg/ui`; a `pkg/ui` adapter is planned as a separate package. `pkg/ui` declares native OS FFI, so importing it requires `allow_ffi: true`, as `pkg/ui/web` does. Keeping `pkg/mermaid` at `caps: []` lets CLI tools, TUI renderers, and `pkg/verify` use it without linking AppKit, Metal, wgpu, or D3D12.

## Supported scope (flowcharts)

- Directions: `TD`, `TB`, `BT`, `LR`, and `RL`.
- All 14 classic bracket shapes.
- Solid, dotted, thick, and invisible edges with normal, circle, and cross arrowheads.
- Pipe edge labels and inline edge labels, chained edges, and `&` groups.
- Nested `subgraph ... end` containers, subgraph-to-subgraph/node edges and styling, and `direction` statements (inner `direction` applies to isolated subgraphs; subgraphs with crossing edges inherit the enclosing direction).
- `classDef` (including comma-separated names and `default`), `class`, `:::`, and `style` statements (for both nodes and subgraphs).
- `%%` comments, `%%{...}%%` directives, and YAML front matter `title:`.
- Safe ignoring of `click`, `linkStyle`, `accTitle:`, `accDescr:`, and multi-line `accDescr { ... }` blocks.
- Sugiyama layered layout: iterative DFS cycle breaking, Kahn longest-path ranking, dummy splitting, barycenter crossing minimization, isotonic coordinate assignment, and auto-turn.
- Port spreading, self-loops, and stroke cutting around edge labels and unrelated node boxes.
- Ear-clip triangulation with `TRI_SHARP_*` interior-edge bits.
- Static SVG 1.1 export.

## Supported scope (sequence diagrams)

- `sequenceDiagram` header (case-insensitive), YAML front matter `title:`, `title` / `title:`, `autonumber` (and `autonumber off`), `%%` comments, and `%%{...}%%` directives.
- `participant` and `actor` declarations (with optional `as` alias and `create` prefix), plus implicit participants in order of first use; `destroy` is accepted without drawing a marker.
- Solid and dotted messages with all standard arrows (`->`, `-->`, `->>`, `-->>`, `-x`, `--x`, `-)`, `--)`, `<<->>`, `<<-->>`), self-messages, and `+`/`-` activation shorthand.
- Explicit `activate` / `deactivate` with nested activation bars (capped at depth 8).
- `Note left of`, `Note right of`, and `Note over` (single participant or `A,B` span).
- Nested `loop`, `alt`/`else`, `opt`, `par`/`and`, `critical`/`option`, `break`, and `rect <color>` blocks.
- Safe ignoring of `accTitle:`, `accDescr:`, `link`, `links`, and `properties`.
- Top and bottom participant headers, dashed lifelines, and the same `Limits` bounds (`max_nodes` for participants, `max_edges` for messages and notes, `max_subgraphs` and `max_depth` for blocks).

## Supported scope (state diagrams)

- `stateDiagram` and `stateDiagram-v2` headers (case-insensitive), YAML front matter `title:`, `title` / `title:`, `direction` (`TB`, `TD`, `BT`, `LR`, `RL`), `%%` comments, and `%%{...}%%` directives.
- Transitions (`-->` and `->`) with optional `: label`, self-transitions, and `[*]` start (filled dot) and end (bullseye) pseudo-states scoped per composite state and concurrent region.
- State descriptions (`s1 : text`, including multiple lines) and `state "Description" as s1` aliases.
- Nested composite states (`state Active { ... }`, including inline blocks and transitions to/from composite states) and `--` concurrency dividers.
- `<<choice>>`, `<<fork>>`, and `<<join>>` stereotypes (and `[[...]]` equivalents).
- Single-line and multi-line `note left of` / `note right of` ... `end note`.
- `classDef`, `class`, `:::`, and `style`, plus safe ignoring of `accTitle:`, `accDescr:`, `accDescr { ... }`, `hide`, and `scale`.
- Reuses the Sugiyama layered layout, edge router, and `Limits` bounds.

## Public API

- `parse`, `parse_with_limits`, `parse_flowchart`, `parse_sequence`, `parse_state`: parse source text into a `Diagram`, `Flowchart`, `Sequence`, or `StateDiagram` with structured `Error` values and bounded `Limits`.
- `may_draw`: cheap source check for whether a streaming preview is ready to draw.
- `layout`, `layout_with`, `layout_flowchart`, `layout_sequence`, `layout_state`: lay out a diagram into a `Scene` using a `Style` (and a caller-supplied `TextMeasure` via `layout_with` / `layout_flowchart` / `layout_sequence` / `layout_state`).
- `to_svg`, `to_svg_bare`, `render_svg`, `render_svg_bare`, `render_svg_with`: export a `Scene` as a standalone SVG document or a bare SVG fragment.
- `TextMeasure`, `HeadlessMeasure`: zero-FFI text measurement trait and deterministic headless implementation.
- `Style.dark`, `Style.light`: built-in dark and light palettes.
- `Scene`, `Error`, `Limits`: engine-neutral geometry IR, structured parse and layout errors, and resource bounds.

## pkg/ui adapter mapping

The planned adapter maps the `Scene` IR onto `pkg/ui` as follows:

- `TextMeasure` maps to `ui.engine.HostText.line` and `wrap`. `HeadlessMeasure` matches `HostText.headless()` at `7.8` pt per scalar for 13 pt text.
- `color.Rgba` maps to `ui.Color`, with identical linear sRGB `{ r, g, b, a }` `f32` fields.
- `Fill.Rect` maps to `ui.View.zstack_box` plus `ui.Style` with `corners: ui.CornerShape.{Rounded, Capsule, Circle, Sharp}`.
- `Fill.Tris` and `Scene.tris` map to `ui.View.tris` with `ui.engine.tri_solid`, `ui.engine.NO_CLIP`, and `sharp_bits` matching `ui.engine.TRI_SHARP_AB` (8), `TRI_SHARP_BC` (16), and `TRI_SHARP_CA` (32).
- `Stroke` maps to chunked `ui.View.canvas` (`<= ui.canvas.CTX_STROKES = 256` strokes per box) calling `ui.canvas.Ctx.{line, quad_bezier, arc}` with `ui.canvas.StrokeStyle`, `ui.CAP_ROUND`, and `ui.CAP_DASH`.
- `Label` maps to `ui.View.text_box` with `ui.Font` (`size_pt`, `align: ui.TextAlign.{Left, Center, Right}`).

`pkg/ui` uses the fixed pass order `quads -> tris -> images -> strokes -> glyphs`. When building a `Scene`, `pkg/mermaid` cuts edge strokes around label rectangles and unrelated node boxes.

## Resource limits

`Limits.clamped` clamps each configured bound into `1..=ceiling`.

| Resource | Default | Ceiling |
| --- | --- | --- |
| Input bytes | 262,144 (256 KiB) | 1,048,576 (1 MiB) |
| Nodes | 400 | 1,500 |
| Edges | 1,500 | 4,000 |
| Subgraphs | 200 | 400 |
| Subgraph depth | 8 | 32 |
| Virtual dummy nodes | 3,000 | 3,000 (fixed layout cap) |
| Edge `minlen` | 1 | 8 (clamped per edge) |
| Label size / lines | 4,096 B / 64 lines | Fixed per-label cap |
| Total label budget | 262,144 B / 8,000 lines | Fixed cumulative cap |
| `classDef` / classes per node | 256 / 32 | Fixed cap |
| Class name / total class bytes | 256 B / 262,144 B | Fixed per-name and cumulative cap |
| Canvas dimension | 1,000,000 pt | Fixed width and height cap |

## Non-goals

- `%%{init: ...}%%` cannot raise resource limits.
- No `click` URL execution. `click` and `linkStyle` are ignored safely.
- No active content: the exporter never emits `<script>`, `<foreignObject>`, inline CSS `style`, event handler attributes, or URL-bearing SVG attributes such as `href`, `xlink:href`, or `url(...)` references (user text inside `<text>` is XML-escaped).
- No native UI or FFI dependency in this package. UI rendering belongs in the planned `pkg/ui` adapter.

## Limitations

- Only flowcharts (`flowchart`, `flowchart-v2`, `graph`), sequence diagrams (`sequenceDiagram`), and state diagrams (`stateDiagram`, `stateDiagram-v2`) parse. Other diagram kinds, such as `classDiagram`, `erDiagram`, and `pie`, fail with `Error.UnsupportedDiagram`, and `may_draw` returns `false` for them.
- No streaming scene caches; each `layout` call lays out the whole diagram.
- No Unicode or ANSI terminal cell output; `Scene` and SVG are the only outputs.
