import { readdir } from "node:fs/promises"
import { join } from "node:path"
import { highlightBlood, highlightShell } from "./vendor/landing-base/src/highlight"

const REPO_URL = "https://github.com/anomalyco/blood"
const DISCORD_URL = "https://discord.gg/blood-lang"
const SITE_URL = "https://blood-lang.org"

const RELEASE_FILE_RE = /^(v(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?)\.md$/
const SEMVER_RE = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/
const ASSET_NAME_RE = /^[A-Za-z0-9._-]+$/
const ISSUE_REF_RE = /^#([1-9]\d{0,6})$/

// Exact Blood drop and Anton wordmark geometry shared with sheet.tsx.
const DROP_BOX = "354 297.48 316 450.54"
const DROP_PATH = "M 494.75 307.36 A 20 20 0 0 1 529.25 307.36 L 648.24 510 A 158 158 0 1 1 375.76 510 Z"
const ANTON_BLOOD = [946.09, 15.39, 933.07] as const
const ANTON_STRETCH = 1000 / ANTON_BLOOD[0]
const ANTON_CAP = 347.19
const ANTON_LEFT = ANTON_BLOOD[1] * ANTON_STRETCH
const ANTON_WIDTH = (ANTON_BLOOD[2] - ANTON_BLOOD[1]) * ANTON_STRETCH
const ANTON_ADV = ANTON_BLOOD[0] * ANTON_STRETCH

const OUT_ARROW =
  '<svg class="cl-out" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="square" stroke-linejoin="miter" aria-hidden="true"><path d="M2.25 9.75 9.5 2.5" vector-effect="non-scaling-stroke"/><path d="M4.25 2.25H9.75V7.75" vector-effect="non-scaling-stroke"/></svg>'

export interface ReleaseAsset {
  name: string
  sha256: string
  note?: string
  downloadUrl: string | null
}

export interface Release {
  tag: string
  version: string
  title: string
  leadHtml: string
  bodyHtml: string
  commitSha: string | null
  workflowUrl: string | null
  assets: ReleaseAsset[]
  assetsNoteHtml: string
  platforms: string[]
  hasChecksums: boolean
  hasBreaking: boolean
}

interface ParsedSemver {
  major: number
  minor: number
  patch: number
  pre: string[]
}

export function parseSemver(tag: string): ParsedSemver | null {
  const m = SEMVER_RE.exec(tag)
  if (!m) return null
  return {
    major: Number(m[1]),
    minor: Number(m[2]),
    patch: Number(m[3]),
    pre: m[4] ? m[4].split(".") : [],
  }
}

function comparePre(a: string[], b: string[]): number {
  if (a.length === 0 && b.length === 0) return 0
  if (a.length === 0) return 1
  if (b.length === 0) return -1
  const len = Math.min(a.length, b.length)
  for (let i = 0; i < len; i++) {
    const ai = a[i]!
    const bi = b[i]!
    if (ai === bi) continue
    const aNum = /^\d+$/.test(ai)
    const bNum = /^\d+$/.test(bi)
    if (aNum && bNum) return Number(ai) - Number(bi)
    if (aNum) return -1
    if (bNum) return 1
    return ai < bi ? -1 : 1
  }
  return a.length - b.length
}

/** Sort semver tags descending (newest release first; stable beats prerelease). */
export function compareSemverDesc(a: string, b: string): number {
  const pa = parseSemver(a)
  const pb = parseSemver(b)
  if (!pa || !pb) return b.localeCompare(a)
  if (pa.major !== pb.major) return pb.major - pa.major
  if (pa.minor !== pb.minor) return pb.minor - pa.minor
  if (pa.patch !== pb.patch) return pb.patch - pa.patch
  return comparePre(pb.pre, pa.pre)
}

export function escapeHtml(text: string): string {
  return text
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;")
}

/** Allow only https:// URLs, single-slash root-relative paths, and #fragments. */
export function safeHref(raw: string): string | null {
  const trimmed = raw.trim()
  if (!trimmed || /[\u0000-\u001f\u007f]/.test(trimmed)) return null
  if (trimmed.startsWith("#")) return trimmed
  if (trimmed.startsWith("/")) {
    if (trimmed.startsWith("//") || trimmed.startsWith("/\\")) return null
    return trimmed
  }
  if (!/^https:\/\//i.test(trimmed)) return null
  try {
    const parsed = new URL(trimmed)
    return parsed.protocol === "https:" ? parsed.toString() : null
  } catch {
    return null
  }
}

function issueLink(num: string): string {
  return `<a class="cl-ref" href="${REPO_URL}/issues/${num}" target="_blank" rel="noopener">#${num}</a>`
}

function findCodeEnd(src: string, from: number, ticks: number): number {
  let i = from
  while (i < src.length) {
    if (src[i] === "`") {
      let run = 0
      while (src[i + run] === "`") run++
      if (run === ticks) return i
      i += run
    } else {
      i++
    }
  }
  return -1
}

function findDelimiter(src: string, from: number, delim: string): number {
  let i = from
  while (i < src.length) {
    if (src[i] === "`") {
      let run = 0
      while (src[i + run] === "`") run++
      const end = findCodeEnd(src, i + run, run)
      if (end !== -1) {
        i = end + run
        continue
      }
      i += run
      continue
    }
    if (src.startsWith(delim, i)) {
      if (delim === "*" && src[i + 1] === "*") {
        i += 2
        continue
      }
      if (i > from && !/\s/.test(src[i - 1]!)) return i
    }
    i++
  }
  return -1
}

function findLinkEnd(src: string, openBracket: number): { label: string; url: string; next: number } | null {
  let i = openBracket + 1
  let depth = 1
  while (i < src.length) {
    if (src[i] === "`") {
      let run = 0
      while (src[i + run] === "`") run++
      const end = findCodeEnd(src, i + run, run)
      i = end === -1 ? i + run : end + run
      continue
    }
    if (src[i] === "[") depth++
    else if (src[i] === "]") {
      depth--
      if (depth === 0) break
    }
    i++
  }
  if (depth !== 0 || src[i + 1] !== "(") return null
  const label = src.slice(openBracket + 1, i)
  let j = i + 2
  let parens = 1
  while (j < src.length) {
    const ch = src[j]!
    if (ch === "\n") return null
    if (ch === "(") parens++
    else if (ch === ")") {
      parens--
      if (parens === 0) {
        return { label, url: src.slice(i + 2, j), next: j + 1 }
      }
    }
    j++
  }
  return null
}

/** Render inline Markdown to escaped HTML with safe links and #NNN issue/PR auto-linking. */
export function renderInline(src: string, opts: { inLink?: boolean } = {}): string {
  let out = ""
  let plain = ""
  const flush = () => {
    if (plain) {
      out += escapeHtml(plain)
      plain = ""
    }
  }

  let i = 0
  while (i < src.length) {
    const ch = src[i]!

    // Inline code span (supports multi-backtick fences).
    if (ch === "`") {
      let run = 0
      while (src[i + run] === "`") run++
      const end = findCodeEnd(src, i + run, run)
      if (end !== -1) {
        flush()
        let code = src.slice(i + run, end)
        if (code.length >= 2 && code.startsWith(" ") && code.endsWith(" ") && /[^ ]/.test(code)) {
          code = code.slice(1, -1)
        }
        const ref = !opts.inLink ? ISSUE_REF_RE.exec(code.trim()) : null
        out += ref ? issueLink(ref[1]!) : `<code>${escapeHtml(code)}</code>`
        i = end + run
        continue
      }
      plain += "`".repeat(run)
      i += run
      continue
    }

    // Markdown link [label](url).
    if (ch === "[" && !opts.inLink) {
      const link = findLinkEnd(src, i)
      if (link) {
        flush()
        const labelHtml = renderInline(link.label, { inLink: true })
        const href = safeHref(link.url)
        if (href) {
          const ext = href.startsWith("https://") ? ' target="_blank" rel="noopener"' : ""
          out += `<a href="${escapeHtml(href)}"${ext}>${labelHtml}</a>`
        } else {
          out += labelHtml
        }
        i = link.next
        continue
      }
    }

    // Strong **...**.
    if (ch === "*" && src[i + 1] === "*" && i + 2 < src.length && !/\s/.test(src[i + 2]!)) {
      const end = findDelimiter(src, i + 2, "**")
      if (end !== -1) {
        flush()
        out += `<strong>${renderInline(src.slice(i + 2, end), opts)}</strong>`
        i = end + 2
        continue
      }
    }

    // Emphasis *...*.
    if (ch === "*" && src[i + 1] !== "*" && i + 1 < src.length && !/\s/.test(src[i + 1]!)) {
      const end = findDelimiter(src, i + 1, "*")
      if (end !== -1) {
        flush()
        out += `<em>${renderInline(src.slice(i + 1, end), opts)}</em>`
        i = end + 1
        continue
      }
    }

    // Bare #NNN issue or PR reference (GitHub redirects /issues/NNN to /pull/NNN for PRs).
    if (ch === "#" && !opts.inLink) {
      const prev = i === 0 ? "" : src[i - 1]!
      if (i === 0 || /[\s(\[]/.test(prev)) {
        const m = /^#([1-9]\d{0,6})(?![A-Za-z0-9_])/.exec(src.slice(i))
        if (m) {
          flush()
          out += issueLink(m[1]!)
          i += m[0].length
          continue
        }
      }
    }

    plain += ch
    i++
  }

  flush()
  return out
}

function renderCodeBlock(code: string, langRaw: string): string {
  const lang = langRaw.trim().toLowerCase().split(/\s+/)[0] ?? ""
  let inner: string
  if (lang === "blood") inner = highlightBlood(code)
  else if (lang === "sh" || lang === "bash" || lang === "zsh" || lang === "shell") inner = highlightShell(code)
  else inner = escapeHtml(code)
  const attr = lang && /^[a-z0-9_+-]+$/.test(lang) ? ` data-lang="${escapeHtml(lang)}"` : ""
  return `<pre class="cl-code"><code${attr}>${inner}</code></pre>`
}

function isBlockStart(line: string): boolean {
  return (
    /^(?:```|~~~)/.test(line) ||
    /^#{1,6}\s+/.test(line) ||
    /^>\s?/.test(line) ||
    /^(?:---+|\*\*\*+|___+)\s*$/.test(line) ||
    /^[-*]\s+/.test(line) ||
    /^\d+\.\s+/.test(line)
  )
}

/** Render a subset of GitHub-flavored Markdown safely (raw HTML is always escaped). */
export function renderMarkdown(markdown: string): string {
  const lines = markdown.replace(/\r\n/g, "\n").split("\n")
  const blocks: string[] = []
  let i = 0

  while (i < lines.length) {
    const line = lines[i]!
    if (!line.trim()) {
      i++
      continue
    }

    // Fenced code block.
    const fence = /^(```+|~~~+)(.*)$/.exec(line)
    if (fence) {
      const marker = fence[1]!
      const lang = fence[2] ?? ""
      const char = marker[0]!
      const closeRe = new RegExp(`^${char === "`" ? "`" : "~"}{${marker.length},}\\s*$`)
      const body: string[] = []
      i++
      while (i < lines.length && !closeRe.test(lines[i]!)) {
        body.push(lines[i]!)
        i++
      }
      if (i < lines.length) i++
      blocks.push(renderCodeBlock(body.join("\n"), lang))
      continue
    }

    // Horizontal rule.
    if (/^(?:---+|\*\*\*+|___+)\s*$/.test(line)) {
      blocks.push("<hr>")
      i++
      continue
    }

    // ATX heading (h1 is page title, h2 is release version, so release sections start at h3).
    const heading = /^(#{1,6})\s+(.+?)\s*#*$/.exec(line)
    if (heading) {
      const level = heading[1]!.length
      const text = heading[2]!
      const tag = level <= 2 ? "h3" : "h4"
      let kind = ""
      if (/\bbreaking\b/i.test(text)) kind = ' data-kind="breaking"'
      else if (/\bknown issues?\b/i.test(text)) kind = ' data-kind="known"'
      blocks.push(`<${tag}${kind}>${renderInline(text)}</${tag}>`)
      i++
      continue
    }

    // Blockquote / GitHub alert.
    if (/^>\s?/.test(line)) {
      const quoted: string[] = []
      while (i < lines.length && /^>\s?/.test(lines[i]!)) {
        quoted.push(lines[i]!.replace(/^>\s?/, ""))
        i++
      }
      const alert = /^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*$/i.exec(quoted[0] ?? "")
      if (alert) {
        const kind = alert[1]!.toLowerCase()
        const inner = renderMarkdown(quoted.slice(1).join("\n"))
        blocks.push(`<aside class="cl-callout cl-callout-${kind}"><p class="cl-callout-label">${kind}</p>${inner}</aside>`)
      } else {
        blocks.push(`<blockquote>${renderMarkdown(quoted.join("\n"))}</blockquote>`)
      }
      continue
    }

    // Unordered or ordered list.
    const ul = /^[-*]\s+(.*)$/.exec(line)
    const ol = !ul ? /^\d+\.\s+(.*)$/.exec(line) : null
    if (ul || ol) {
      const ordered = Boolean(ol)
      const itemRe = ordered ? /^\d+\.\s+(.*)$/ : /^[-*]\s+(.*)$/
      const items: string[] = []
      while (i < lines.length) {
        const cur = lines[i]!
        const m = itemRe.exec(cur)
        if (m) {
          items.push(m[1]!)
          i++
          while (i < lines.length) {
            const next = lines[i]!
            if (!next.trim() || isBlockStart(next)) break
            items[items.length - 1] += " " + next.trim()
            i++
          }
          continue
        }
        break
      }
      const tag = ordered ? "ol" : "ul"
      blocks.push(`<${tag}>${items.map(item => `<li>${renderInline(item)}</li>`).join("")}</${tag}>`)
      continue
    }

    // Paragraph.
    const para: string[] = [line.trim()]
    i++
    while (i < lines.length && lines[i]!.trim() && !isBlockStart(lines[i]!)) {
      para.push(lines[i]!.trim())
      i++
    }
    blocks.push(`<p>${renderInline(para.join(" "))}</p>`)
  }

  return blocks.join("\n")
}

function detectPlatforms(assets: ReleaseAsset[]): string[] {
  const names = assets.map(a => a.name)
  const found: string[] = []
  if (names.some(n => n.includes("macos-arm64"))) found.push("macOS arm64")
  if (names.some(n => n.includes("linux-x86_64"))) found.push("Linux x86-64")
  if (names.some(n => n.includes("linux-arm64"))) found.push("Linux arm64")
  if (names.some(n => n.includes("windows-x86_64"))) found.push("Windows x86-64")
  return found
}

function parseArchiveFooter(tag: string, footer: string): {
  commitSha: string | null
  workflowUrl: string | null
  assets: ReleaseAsset[]
  assetsNoteHtml: string
} | null {
  const trimmed = footer.trim()
  const head = /^Blood `[^`]+` compiler release archives built from `([0-9a-f]{40})`(?: \(\[workflow run\]\(([^)\s]+)\)\))?\./.exec(trimmed)
  if (!head) return null

  const commitSha = head[1]!
  const workflowUrl = head[2] ? safeHref(head[2]) : null
  const restLines = trimmed.slice(head[0].length).trim().split("\n")
  const assets: ReleaseAsset[] = []
  const notes: string[] = []
  let inAssets = false

  for (const raw of restLines) {
    const line = raw.trim()
    if (!line) continue
    if (/^###\s+Assets\s*$/i.test(line)) {
      inAssets = true
      continue
    }
    if (inAssets) {
      const m = /^-\s+`([^`]+)`\s+\((?:([^)]*?);\s*)?SHA-256\s+`([0-9a-f]{64})`\)\s*$/.exec(line)
      if (m) {
        const name = m[1]!
        const note = m[2]?.trim() || undefined
        const sha256 = m[3]!
        const downloadUrl = ASSET_NAME_RE.test(name)
          ? `${REPO_URL}/releases/download/${encodeURIComponent(tag)}/${encodeURIComponent(name)}`
          : null
        assets.push({ name, sha256, note, downloadUrl })
        continue
      }
      inAssets = false
    }
    notes.push(line)
  }

  return {
    commitSha,
    workflowUrl: workflowUrl && workflowUrl.startsWith("https://") ? workflowUrl : null,
    assets,
    assetsNoteHtml: notes.length ? renderMarkdown(notes.join("\n\n")) : "",
  }
}

/** Parse one archived releases/vX.Y.Z.md document into structured, escaped HTML. */
export function parseRelease(tag: string, rawMarkdown: string): Release {
  const version = tag.startsWith("v") ? tag.slice(1) : tag
  let text = rawMarkdown.replace(/\r\n/g, "\n").trim()

  let title = `Blood ${version}`
  const h1 = /^#\s+(.+?)\s*(?:\n+|$)/.exec(text)
  if (h1) {
    title = h1[1]!.trim()
    text = text.slice(h1[0].length).trim()
  }

  // Split off the trailing archive/checksum footer generated by compiler-publish.sh.
  let commitSha: string | null = null
  let workflowUrl: string | null = null
  let assets: ReleaseAsset[] = []
  let assetsNoteHtml = ""
  const sep = text.lastIndexOf("\n---\n")
  if (sep !== -1) {
    const parsed = parseArchiveFooter(tag, text.slice(sep + 5))
    if (parsed) {
      commitSha = parsed.commitSha
      workflowUrl = parsed.workflowUrl
      assets = parsed.assets
      assetsNoteHtml = parsed.assetsNoteHtml
      text = text.slice(0, sep).trim()
    }
  }

  // Pull the opening summary paragraph out so it sets cleanly as the release lead.
  let leadHtml = ""
  const lines = text.split("\n")
  if (lines.length > 0 && lines[0]!.trim() && !isBlockStart(lines[0]!)) {
    const leadLines: string[] = []
    let i = 0
    while (i < lines.length && lines[i]!.trim() && !isBlockStart(lines[i]!)) {
      leadLines.push(lines[i]!.trim())
      i++
    }
    leadHtml = renderInline(leadLines.join(" "))
    text = lines.slice(i).join("\n").trim()
  }

  const hasBreaking = /^#{1,3}\s+.*\bbreaking\b/im.test(text)
  const bodyHtml = renderMarkdown(text)

  return {
    tag,
    version,
    title,
    leadHtml,
    bodyHtml,
    commitSha,
    workflowUrl,
    assets,
    assetsNoteHtml,
    platforms: detectPlatforms(assets),
    hasChecksums: assets.some(a => a.name === "SHA256SUMS.txt"),
    hasBreaking,
  }
}

/**
 * Load all published release notes from releases/v*.md, sorted newest-first by semver.
 * Strictly reads top-level regular files only, so releases/pending/, releases/private/,
 * and symlinks are never included.
 */
export async function loadReleases(releasesDir: string): Promise<Release[]> {
  const entries = await readdir(releasesDir, { withFileTypes: true })
  const tags: string[] = []
  for (const entry of entries) {
    if (!entry.isFile()) continue
    const m = RELEASE_FILE_RE.exec(entry.name)
    if (m) tags.push(m[1]!)
  }
  tags.sort(compareSemverDesc)
  if (tags.length === 0) {
    throw new Error(`No published release notes found in ${releasesDir}`)
  }
  const releases: Release[] = []
  for (const tag of tags) {
    const md = await Bun.file(join(releasesDir, `${tag}.md`)).text()
    releases.push(parseRelease(tag, md))
  }
  return releases
}

function renderAssets(release: Release): string {
  if (release.assets.length === 0) return ""
  const rows = release.assets.map(asset => {
    const nameHtml = asset.downloadUrl
      ? `<a class="cl-asset-name" href="${escapeHtml(asset.downloadUrl)}" target="_blank" rel="noopener">${escapeHtml(asset.name)}</a>`
      : `<span class="cl-asset-name">${escapeHtml(asset.name)}</span>`
    const noteHtml = asset.note ? `<span class="cl-asset-note">${escapeHtml(asset.note)}</span>` : ""
    return `<li class="cl-asset-row"><div class="cl-asset-file">${nameHtml}${noteHtml}</div><code class="cl-asset-sha" title="SHA-256">${escapeHtml(asset.sha256)}</code></li>`
  }).join("\n")

  const provenance = release.commitSha
    ? `<p class="cl-assets-prov">built from <a href="${REPO_URL}/commit/${release.commitSha}" target="_blank" rel="noopener"><code>${release.commitSha.slice(0, 12)}</code></a>${
        release.workflowUrl ? ` · <a href="${escapeHtml(release.workflowUrl)}" target="_blank" rel="noopener">workflow run${OUT_ARROW}</a>` : ""
      }</p>`
    : ""

  return `<details class="cl-assets">
  <summary><span>assets &amp; sha-256 checksums</span><span class="cl-count">${release.assets.length}</span></summary>
  <div class="cl-assets-body">
    ${provenance}
    <ul class="cl-asset-list">
      ${rows}
    </ul>
    ${release.assetsNoteHtml ? `<div class="cl-assets-note">${release.assetsNoteHtml}</div>` : ""}
  </div>
</details>`
}

function renderRelease(release: Release, isLatest: boolean, prevTag: string | null): string {
  const tagEsc = escapeHtml(release.tag)
  const releaseUrl = `${REPO_URL}/releases/tag/${encodeURIComponent(release.tag)}`
  const links: string[] = [
    `<a href="${releaseUrl}" target="_blank" rel="noopener">release${OUT_ARROW}</a>`,
  ]
  if (prevTag) {
    links.push(
      `<a href="${REPO_URL}/compare/${encodeURIComponent(prevTag)}...${encodeURIComponent(release.tag)}" target="_blank" rel="noopener">compare${OUT_ARROW}</a>`,
    )
  }
  if (release.hasChecksums) {
    links.push(
      `<a href="${REPO_URL}/releases/download/${encodeURIComponent(release.tag)}/SHA256SUMS.txt" target="_blank" rel="noopener">checksums${OUT_ARROW}</a>`,
    )
  }

  const commitHtml = release.commitSha
    ? `<p class="cl-commit">commit <a href="${REPO_URL}/commit/${release.commitSha}" target="_blank" rel="noopener">${release.commitSha.slice(0, 7)}</a></p>`
    : ""
  const platformsHtml = release.platforms.length
    ? `<p class="cl-platforms">${release.platforms.map(escapeHtml).join(" · ")}</p>`
    : ""
  const badges: string[] = []
  if (isLatest) badges.push('<span class="cl-stamp">latest</span>')
  if (release.hasBreaking) badges.push('<span class="cl-flag">breaking</span>')

  return `<article id="${tagEsc}" class="cl-release" aria-labelledby="h-${tagEsc}">
  <header class="cl-rail">
    <div class="cl-rail-inner">
      <div class="cl-ver-row">
        <h2 id="h-${tagEsc}" class="cl-ver"><a href="#${tagEsc}">${tagEsc}</a></h2>
        ${badges.join("")}
      </div>
      ${commitHtml}
      ${platformsHtml}
      <nav class="cl-links" aria-label="${tagEsc} links">
        ${links.join("\n        ")}
      </nav>
    </div>
  </header>
  <div class="cl-body">
    ${release.leadHtml ? `<p class="cl-lead">${release.leadHtml}</p>` : ""}
    ${release.bodyHtml}
    ${renderAssets(release)}
  </div>
</article>`
}

/** Render the standalone static /changelog HTML page (zero inline scripts or event handlers). */
export function renderChangelogPage(
  releases: Release[],
  opts: { cssHref: string; jsHref: string },
): string {
  if (releases.length === 0) throw new Error("Cannot render changelog with zero releases")
  const latest = releases[0]!
  const countLabel = `${releases.length} ${releases.length === 1 ? "release" : "releases"}`
  const description = `Release notes, breaking changes, and SHA-256 checksums for the Blood compiler. Latest release: ${latest.tag}.`
  const jumpLinks = releases
    .map((r, i) => `<a href="#${escapeHtml(r.tag)}"${i === 0 ? ' data-latest=""' : ""}>${escapeHtml(r.tag)}</a>`)
    .join("")
  const articles = releases
    .map((r, i) => renderRelease(r, i === 0, releases[i + 1]?.tag ?? null))
    .join("\n")

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Changelog - Blood</title>
<meta name="description" content="${escapeHtml(description)}">
<meta name="theme-color" content="#090909">
<link rel="canonical" href="${SITE_URL}/changelog">
<link rel="alternate" type="text/plain" href="./llms.txt">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Blood">
<meta property="og:url" content="${SITE_URL}/changelog">
<meta property="og:title" content="Changelog - Blood">
<meta property="og:description" content="${escapeHtml(description)}">
<meta property="og:image" content="${SITE_URL}/card.png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="Blood compiler changelog">
<meta name="twitter:card" content="summary_large_image">
<link rel="icon" href="./favicon.svg">
<link rel="preload" href="./fonts/openmono-kinky-400.woff2" as="font" type="font/woff2" crossorigin>
<link rel="preload" href="./fonts/openmono-kinky-400i.woff2" as="font" type="font/woff2" crossorigin>
<link rel="preload" href="./fonts/openmono-brand-700.woff2" as="font" type="font/woff2" crossorigin>
<link rel="preload" href="./fonts/openmono-cond-500.woff2" as="font" type="font/woff2" crossorigin>
<link rel="preload" href="./fonts/anton.woff2" as="font" type="font/woff2" crossorigin>
<link rel="stylesheet" href="${escapeHtml(opts.cssHref)}">
</head>
<body>
<div class="cl-root">
  <svg width="0" height="0" class="cl-ink-defs" aria-hidden="true">
    <filter id="bs-ink" x="-6%" y="-6%" width="112%" height="112%" color-interpolation-filters="sRGB">
      <feTurbulence type="fractalNoise" baseFrequency="0.025 0.0325" numOctaves="2" seed="3" result="n"/>
      <feDisplacementMap in="SourceGraphic" in2="n" scale="1.9" xChannelSelector="R" yChannelSelector="G"/>
    </filter>
    <filter id="bs-stamp-ink" x="-12%" y="-25%" width="124%" height="150%" color-interpolation-filters="sRGB">
      <feTurbulence type="fractalNoise" baseFrequency="0.055 0.085" numOctaves="2" seed="7" result="n"/>
      <feDisplacementMap in="SourceGraphic" in2="n" scale="3.4" xChannelSelector="R" yChannelSelector="G"/>
    </filter>
  </svg>
  <div class="cl-ink-grain" aria-hidden="true"></div>
  <div class="cl-ink-grain cl-ink-paper" aria-hidden="true"></div>

  <div class="cl-sheet">
    <main class="cl-main">
      <header class="cl-hero">
        <div class="cl-lockup-bar">
          <a class="cl-lockup" href="./" aria-label="Back to Blood" title="blood-lang.org">
            <svg class="cl-lockup-drop" viewBox="${DROP_BOX}" fill="currentColor" aria-hidden="true">
              <path d="${DROP_PATH}"/>
            </svg>
            <svg class="cl-lockup-word" viewBox="${ANTON_LEFT} 0 ${ANTON_WIDTH} ${ANTON_CAP}" preserveAspectRatio="none" aria-hidden="true">
              <text x="0" y="${ANTON_CAP}" textLength="${ANTON_ADV}" lengthAdjust="spacingAndGlyphs" font-size="404" fill="currentColor">BLOOD</text>
            </svg>
          </a>
          <nav class="cl-folio" aria-label="Site">
            <a href="./">home</a>
            <a href="${REPO_URL}" target="_blank" rel="noopener">github${OUT_ARROW}</a>
            <a href="${DISCORD_URL}" target="_blank" rel="noopener">discord${OUT_ARROW}</a>
            <a href="./llms.txt">llms.txt</a>
          </nav>
        </div>

        <div class="cl-masthead">
          <div class="cl-title-row">
            <h1>changelog</h1>
            <p class="cl-meta-line"><span>${escapeHtml(countLabel)}</span><span>latest <a href="#${escapeHtml(latest.tag)}">${escapeHtml(latest.tag)}</a></span></p>
          </div>
          <p class="cl-intro">
            Compiler releases, breaking changes, and SHA-256 checksums.
            <span class="cl-intro-sub">Every entry is generated directly from the archived release notes in <a href="${REPO_URL}/tree/HEAD/releases" target="_blank" rel="noopener">releases/</a>.</span>
          </p>
          <p class="cl-warning">
            <strong>early pre-alpha.</strong> no backward compatibility before 1.0. cryptography and TLS are unaudited; do not use them in production.
          </p>

          <div class="cl-update">
            <div class="cl-cmd-box">
              <span class="cl-prompt" aria-hidden="true">$</span>
              <code class="cl-cmd">blood update</code>
              <button type="button" class="cl-copy" data-copy="blood update" aria-label="Copy blood update command">copy</button>
            </div>
            <div class="cl-update-links">
              <a href="${REPO_URL}#readme" target="_blank" rel="noopener">install guide${OUT_ARROW}</a>
              <a href="${REPO_URL}/releases" target="_blank" rel="noopener">all GitHub releases${OUT_ARROW}</a>
            </div>
          </div>

          <nav class="cl-jump" aria-label="Jump to version">
            <span class="cl-jump-label">versions</span>
            <div class="cl-jump-list">${jumpLinks}</div>
          </nav>
        </div>
      </header>

      <section class="cl-releases" aria-label="Releases">
        ${articles}
      </section>
    </main>

    <footer class="cl-footer">
      <div class="cl-copyright">
        <a class="cl-sig-link" href="https://anoma.ly" aria-label="Anomaly">
          <span class="cl-sig-mark" aria-hidden="true"></span>
        </a>
        <p class="cl-colophon">
          ©2026 <a href="https://anoma.ly">anomaly</a> · <a href="./">home</a> · <a href="${REPO_URL}" target="_blank" rel="noopener">github</a> · <a href="${DISCORD_URL}" target="_blank" rel="noopener">discord</a> · <a href="./llms.txt">llms.txt</a>
        </p>
      </div>
    </footer>
  </div>
</div>
<script type="module" src="${escapeHtml(opts.jsHref)}"></script>
</body>
</html>
`
}
