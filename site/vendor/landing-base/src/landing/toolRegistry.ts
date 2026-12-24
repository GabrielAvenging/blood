/**
 * Single source of truth for publicly shipped Blood CLI tools shown in the top-right header
 * switcher (`SheetCorner`) and the closing family index (`ToolCta`).
 *
 * Strictly contains ONLY shipped live tools (enforced by the Zero-Leak Gate in
 * `scripts/build-public-bgrep.ts`). When new tools ship, add one row here: once `LIVE_TOOLS.length`
 * exceeds 6, both the header drawer and `ToolCta` automatically switch to a grouped 2-column grid.
 */

export type ToolGroup = "search" | "files" | "data" | "text" | "compression" | "integrity" | "servers"

export interface LiveToolEntry {
  readonly href: string
  readonly slug: string
  readonly role: string
  readonly stat: string
  readonly group: ToolGroup
  /** The rival the headline stat is measured against, as the drawer's mini chart names it. */
  readonly vs: string
  /** Hemo-chan's line for the tool in Kawaii Mode's equip menu. */
  readonly quip: string
}

export const TOOL_GROUP_LABEL: Record<ToolGroup, string> = {
  search: "search & find",
  files: "files & disk",
  data: "data & text",
  text: "text & diff",
  compression: "compression",
  integrity: "hashing",
  servers: "servers & db",
}

export const LIVE_TOOLS: readonly LiveToolEntry[] = [
  { href: "/bgrep", slug: "bgrep", role: "text search", stat: "1.99× faster", group: "search", vs: "rg", quip: "1.99× faster than ripgrep!! ♪" },
  { href: "/bfd", slug: "bfd", role: "file search", stat: "2.40× faster", group: "search", vs: "fd", quip: "finds every file in a blink! ♡" },
  { href: "/bdu", slug: "bdu", role: "disk usage", stat: "7.16× faster", group: "files", vs: "du", quip: "scans giant disks at 7.16×! ★" },
  { href: "/bjq", slug: "bjq", role: "streaming JSON queries", stat: "13–30× faster", group: "data", vs: "jq", quip: "eats giant JSON for breakfast! ♡" },
  { href: "/bawk", slug: "bawk", role: "POSIX awk", stat: "5.9× faster", group: "data", vs: "mawk", quip: "5.9× faster streaming awk! ♪" },
] as const

/**
 * A tool's speedup read off its `stat` (one fact, stated once): `hi` is the headline ratio and
 * `lo` the bottom of a range (`a–b×`), equal to `hi` for a single figure. `label` is the
 * ratio as the drawer sets it, without the word "faster".
 */
export function toolSpeedup(t: LiveToolEntry): { lo: number; hi: number; label: string } {
  const m = /^([\d.]+)(?:–([\d.]+))?×/.exec(t.stat)
  const a = m ? Number(m[1]) : 1
  const b = m?.[2] ? Number(m[2]) : a
  return { lo: Math.min(a, b), hi: Math.max(a, b), label: m ? m[0] : t.stat }
}

export function groupedLiveTools(): readonly { group: ToolGroup; label: string; tools: readonly LiveToolEntry[] }[] {
  const order: ToolGroup[] = []
  const map = new Map<ToolGroup, LiveToolEntry[]>()
  for (const t of LIVE_TOOLS) {
    let list = map.get(t.group)
    if (!list) {
      list = []
      map.set(t.group, list)
      order.push(t.group)
    }
    list.push(t)
  }
  return order.map(g => ({ group: g, label: TOOL_GROUP_LABEL[g], tools: map.get(g)! }))
}