import { describe, expect, test } from "bun:test"
import { mkdtemp, mkdir, readdir, rm, symlink } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import {
  compareSemverDesc,
  loadReleases,
  parseRelease,
  renderChangelogPage,
  renderInline,
  renderMarkdown,
  safeHref,
} from "./changelog"
import worker from "./worker"

const RELEASES_DIR = resolve(import.meta.dir, "../releases")
const DIST_ASSETS = resolve(import.meta.dir, "./dist/assets")

describe("semver sorting", () => {
  test("orders releases descending with stable ahead of prerelease", () => {
    const input = [
      "v0.0.9",
      "v0.0.20",
      "v0.0.19",
      "v0.0.21-rc.2",
      "v0.0.21",
      "v0.0.21-rc.10",
      "v0.0.21-alpha.1",
      "v0.1.0",
      "v1.0.0",
      "v0.0.100",
    ]
    expect([...input].sort(compareSemverDesc)).toEqual([
      "v1.0.0",
      "v0.1.0",
      "v0.0.100",
      "v0.0.21",
      "v0.0.21-rc.10",
      "v0.0.21-rc.2",
      "v0.0.21-alpha.1",
      "v0.0.20",
      "v0.0.19",
      "v0.0.9",
    ])
  })
})

describe("loadReleases", () => {
  test("excludes pending/, private/, non-release files, and symlinks", async () => {
    const dir = await mkdtemp(join(tmpdir(), "blood-changelog-"))
    try {
      await mkdir(join(dir, "pending"))
      await mkdir(join(dir, "private"))
      await Bun.write(join(dir, "v0.0.2.md"), "# Blood 0.0.2\n\nSecond.\n")
      await Bun.write(join(dir, "v0.0.10.md"), "# Blood 0.0.10\n\nTenth.\n")
      await Bun.write(join(dir, "README.md"), "# Ignore me\n")
      await Bun.write(join(dir, "pending", "v0.0.11.md"), "# Blood 0.0.11\n\nUNRELEASED_SECRET\n")
      await Bun.write(join(dir, "private", "v0.0.12.md"), "# Blood 0.0.12\n\nPRIVATE_SECRET\n")
      await symlink(join(dir, "pending", "v0.0.11.md"), join(dir, "v0.0.99.md"))

      const releases = await loadReleases(dir)
      expect(releases.map(r => r.tag)).toEqual(["v0.0.10", "v0.0.2"])
      const html = renderChangelogPage(releases, { cssHref: "./changelog.css", jsHref: "./changelog.js" })
      expect(html).not.toContain("UNRELEASED_SECRET")
      expect(html).not.toContain("PRIVATE_SECRET")
    } finally {
      await rm(dir, { recursive: true, force: true })
    }
  })

  test("loads every published release in repo releases/ including v0.0.19, v0.0.20, v0.0.21", async () => {
    const files = (await readdir(RELEASES_DIR, { withFileTypes: true }))
      .filter(e => e.isFile() && /^v\d+\.\d+\.\d+.*\.md$/.test(e.name))
      .map(e => e.name.slice(0, -3))
      .sort(compareSemverDesc)

    const releases = await loadReleases(RELEASES_DIR)
    expect(releases.map(r => r.tag)).toEqual(files)
    expect(files).toContain("v0.0.19")
    expect(files).toContain("v0.0.20")
    expect(files).toContain("v0.0.21")

    const v21 = releases.find(r => r.tag === "v0.0.21")!
    expect(v21.hasBreaking).toBe(true)
    expect(v21.hasChecksums).toBe(true)
    expect(v21.platforms).toEqual(["macOS arm64", "Linux x86-64", "Linux arm64", "Windows x86-64"])
    expect(v21.assets.length).toBe(8)
    expect(v21.commitSha).toBe("37743b769c9addf5c6ed0357caede6d6e8979992")
  })
})

describe("markdown safety and rendering", () => {
  test("allows only https, single-slash root-relative, and fragment hrefs", () => {
    expect(safeHref("https://github.com/anomalyco/blood")).toBe("https://github.com/anomalyco/blood")
    expect(safeHref("/changelog")).toBe("/changelog")
    expect(safeHref("#v0.0.21")).toBe("#v0.0.21")
    expect(safeHref("javascript:alert(1)")).toBeNull()
    expect(safeHref("JAVASCRIPT:alert(1)")).toBeNull()
    expect(safeHref("data:text/html,<script>alert(1)</script>")).toBeNull()
    expect(safeHref("http://example.com")).toBeNull()
    expect(safeHref("//evil.example/x")).toBeNull()
    expect(safeHref("/\\evil.example/x")).toBeNull()
    expect(safeHref("https://example.com/\nfoo")).toBeNull()
  })

  test("escapes raw HTML and strips unsafe link schemes", () => {
    const md = [
      "<script>alert('xss')</script> and <img src=x onerror=alert(1)>",
      "",
      "[click](javascript:alert(1)) and [ok](https://example.com/a?b=1&c=2)",
      "",
      "```blood",
      "fn main() { let s = \"<script>\" }",
      "```",
    ].join("\n")
    const html = renderMarkdown(md)
    expect(html).not.toContain("<script>")
    expect(html).not.toContain("<img ")
    expect(html).not.toContain("javascript:")
    expect(html).toContain("&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;")
    expect(html).toContain('href="https://example.com/a?b=1&amp;c=2"')
    expect(html).toContain('class="tk-k"')
    expect(html).toContain("&lt;script&gt;")
  })

  test("auto-links #NNN refs in prose and standalone code spans without corrupting code or links", () => {
    const html = renderInline("Fixed (`#2678`), #42, `r#test`, `foo #99`, and [see #7](https://example.com).")
    expect(html).toContain('href="https://github.com/anomalyco/blood/issues/2678"')
    expect(html).toContain('href="https://github.com/anomalyco/blood/issues/42"')
    expect(html).toContain("<code>r#test</code>")
    expect(html).toContain("<code>foo #99</code>")
    expect(html).not.toContain("/issues/99")
    expect(html).not.toContain("/issues/7")
  })

  test("parses GitHub warning alerts and preserves bold with nested code and refs", () => {
    const rel = parseRelease(
      "v0.0.99",
      [
        "# Blood 0.0.99",
        "",
        "Short lead.",
        "",
        "> [!WARNING]",
        "> Early pre-alpha.",
        "",
        "## Breaking changes",
        "",
        "- **`std.sync.Mutex.with_try` removed (`#2038`):** use `with`.",
      ].join("\n"),
    )
    expect(rel.leadHtml).toBe("Short lead.")
    expect(rel.hasBreaking).toBe(true)
    expect(rel.bodyHtml).toContain('class="cl-callout cl-callout-warning"')
    expect(rel.bodyHtml).toContain('data-kind="breaking"')
    expect(rel.bodyHtml).toContain("<strong><code>std.sync.Mutex.with_try</code> removed (")
    expect(rel.bodyHtml).toContain('href="https://github.com/anomalyco/blood/issues/2038"')
  })
})

describe("built output and CSP compliance", () => {
  test("changelog.html renders every release with no inline scripts or event handlers", async () => {
    const releases = await loadReleases(RELEASES_DIR)
    const builtFile = Bun.file(join(DIST_ASSETS, "changelog.html"))
    const html = (await builtFile.exists())
      ? await builtFile.text()
      : renderChangelogPage(releases, { cssHref: "./changelog.css", jsHref: "./changelog.js" })

    for (const r of releases) {
      expect(html).toContain(`id="${r.tag}"`)
      expect(html).toContain(`href="https://github.com/anomalyco/blood/releases/tag/${r.tag}"`)
    }
    expect(html).toContain('<span class="cl-stamp">latest</span>')
    expect(html).toContain("blood update")

    // Every <script> tag must be an external src with an empty body (matches worker.ts CSP).
    const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)]
    expect(scripts.length).toBe(1)
    for (const [, attrs, body] of scripts) {
      expect(attrs).toMatch(/\bsrc="\.\/changelog\.js(\?v=[a-z0-9]+)?"/)
      expect(body!.trim()).toBe("")
    }
    // No inline event handler attributes.
    expect(html).not.toMatch(/<[a-z][^>]*\son[a-z]+\s*=/i)
  })

  test("built index.html and changelog.html contain zero dead per-tool links", async () => {
    const indexFile = Bun.file(join(DIST_ASSETS, "index.html"))
    if (!(await indexFile.exists())) return
    const indexHtml = await indexFile.text()
    const changelogHtml = await Bun.file(join(DIST_ASSETS, "changelog.html")).text()
    const homeJs = await Bun.file(join(DIST_ASSETS, "Home.js")).text()

    const deadHref = /href="(?:https:\/\/blood-lang\.org)?\/(?:bgrep|bfd|bdu|bjq|bawk)\/?"/
    expect(indexHtml).not.toMatch(deadHref)
    expect(changelogHtml).not.toMatch(deadHref)
    expect(homeJs).not.toMatch(/href:"(?:https:\/\/blood-lang\.org)?\/(?:bgrep|bfd|bdu|bjq|bawk)\/?"/)
    expect(indexHtml).toContain('href="./changelog"')
  })
})

describe("worker routing and redirects", () => {
  const makeEnv = (seen: string[]) => ({
    CANONICAL_HOST: "blood-lang.org",
    ASSETS: {
      async fetch(req: Request) {
        const path = new URL(req.url).pathname
        seen.push(path)
        if (path === "/changelog") {
          return new Response("<!doctype html><title>Changelog - Blood</title>", {
            status: 200,
            headers: { "Content-Type": "text/html; charset=utf-8" },
          })
        }
        return new Response("Not found", { status: 404 })
      },
    },
  })

  test("serves /changelog with security headers and redirects /changelog/ to /changelog", async () => {
    const seen: string[] = []
    const env = makeEnv(seen)

    const ok = await worker.fetch(new Request("https://blood-lang.org/changelog"), env)
    expect(ok.status).toBe(200)
    expect(ok.headers.get("Cache-Control")).toBe("public, max-age=0, must-revalidate")
    expect(ok.headers.get("Content-Security-Policy")).toContain("script-src 'self'")
    expect(seen).toEqual(["/changelog"])

    const slash = await worker.fetch(new Request("https://blood-lang.org/changelog/?from=nav"), env)
    expect(slash.status).toBe(301)
    expect(slash.headers.get("Location")).toBe("https://blood-lang.org/changelog?from=nav")
  })

  test("redirects removed per-tool routes (with and without trailing slash) to GitHub", async () => {
    const expected: [string, string][] = [
      ["/bgrep", "https://github.com/anomalyco/blood/tree/dev/apps/bgrep"],
      ["/bfd", "https://github.com/anomalyco/blood/tree/dev/apps/bfd"],
      ["/bdu", "https://github.com/anomalyco/blood/tree/dev/apps/bdu"],
      ["/bjq", "https://github.com/anomalyco/blood/tree/dev/apps/bjq"],
      ["/bawk", "https://github.com/anomalyco/blood/tree/dev/apps/bawk2"],
    ]
    const seen: string[] = []
    const env = makeEnv(seen)
    for (const [route, target] of expected) {
      for (const path of [route, `${route}/`]) {
        const res = await worker.fetch(new Request(`https://blood-lang.org${path}`), env)
        expect(res.status).toBe(301)
        expect(res.headers.get("Location")).toBe(target)
      }
    }
    expect(seen).toEqual([])
  })
})
