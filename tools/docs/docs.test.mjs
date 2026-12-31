import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync, mkdtempSync, mkdirSync, writeFileSync, symlinkSync, renameSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { once } from 'node:events'
import { catalog, renderMarkdown } from './catalog.mjs'
import { renderPage } from './page.mjs'
import { docsServer } from './serve.mjs'
import { dark, light, withPalette } from './diagrams.mjs'

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'gargantua-docs-'))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  function add(dir, title) {
    mkdirSync(join(root, dir), { recursive: true })
    writeFileSync(join(root, dir, 'README.md'), '# ' + title + '\n')
  }
  add('', '設計')
  return { root, add }
}

async function listen(t, root) {
  const server = docsServer(root)
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  t.after(() => server.close())
  assert.equal(server.address().address, '127.0.0.1')
  return `http://127.0.0.1:${server.address().port}`
}

test('directory order, hierarchy and paths are independent of titles and creation order', t => {
  const a = fixture(t)
  const b = fixture(t)
  const entries = ['02-core', '01-bridge/03-z', '01-bridge/01-a', '01-bridge', '03-other/仕様 #1']
  for (const dir of entries) a.add(dir, 'Same')
  for (const dir of entries.reverse()) b.add(dir, 'Another')
  const left = catalog(a.root).pages
  assert.deepEqual([...left.keys()], [...catalog(b.root).pages.keys()])
  assert.deepEqual([...left.keys()], [
    '/', '/01-bridge/', '/01-bridge/01-a/', '/01-bridge/03-z/', '/02-core/',
    '/03-other/' + encodeURIComponent('仕様 #1') + '/',
  ])
  assert.equal(left.get('/01-bridge/01-a/').parent.href, '/01-bridge/')
  assert.equal([...left.values()].at(-1).parent.href, '/')
})

test('new, renamed and removed folders are reflected without restarting', async t => {
  const { root, add } = fixture(t)
  const url = await listen(t, root)
  const index = () => fetch(url).then(r => r.text())
  assert.ok(!(await index()).includes('/05-new/'))
  add('05-new', 'A & B')
  assert.ok((await index()).includes('href="/05-new/"><small>05</small><span>A &amp; B</span>'))
  renameSync(join(root, '05-new'), join(root, '06-renamed'))
  assert.equal((await fetch(url + '/05-new/')).status, 404)
  for (const path of ['/06-renamed', '/06-renamed/README.md']) {
    const response = await fetch(url + path, { redirect: 'manual' })
    assert.equal(response.status, 308)
    assert.equal(response.headers.get('location'), '/06-renamed/')
  }
  rmSync(join(root, '06-renamed'), { recursive: true })
  assert.ok(!(await index()).includes('/06-renamed/'))
})

test('only documentation and UI assets are served, with raw HTML disabled', async t => {
  const { root, add } = fixture(t)
  add('.hidden', 'hidden')
  add('01-visible', '<script>alert(1)</script>')
  writeFileSync(join(root, 'secret.txt'), 'not a page')
  symlinkSync(root, join(root, 'loop'), 'dir')
  symlinkSync(join(root, 'secret.txt'), join(root, 'image.svg'))
  const url = await listen(t, root)
  for (const path of ['/.hidden/', '/.env', '/secret.txt', '/loop/', '/image.svg', '/..%2F.env', '/%ZZ/']) {
    assert.equal((await fetch(url + path)).status, 404, path)
  }
  const page = await fetch(url + '/01-visible/')
  assert.ok(!(await page.text()).includes('<script>alert'))
  assert.ok(page.headers.get('content-security-policy').includes("default-src 'none'"))
  assert.equal((await fetch(url, { method: 'POST' })).status, 405)
  assert.equal(await (await fetch(url, { method: 'HEAD' })).text(), '')
})

test('every article, navigation link, fragment and local asset resolves', async t => {
  const root = fileURLToPath(new URL('../../docs/', import.meta.url))
  const url = await listen(t, root)
  const { pages } = catalog(root)
  const paths = new Set()
  assert.ok(pages.size > 1)
  for (const page of pages.values()) {
    const response = await fetch(url + page.href)
    const html = await response.text()
    assert.equal(response.status, 200)
    assert.equal(html, renderPage(page, pages))
    assert.ok(html.includes(`href="${page.href}" aria-current="page"`))
    const nav = html.match(/<ul id="tree">([\s\S]+?)<p id="empty"/)[1]
    assert.deepEqual([...nav.matchAll(/href="([^"]+)"/g)].map(m => m[1]), [...pages.keys()])
    for (const [, ref] of html.matchAll(/(?:src|href)="([^"]+)"/g)) {
      const target = new URL(ref, url + page.href)
      if (target.origin !== url) continue
      if (target.hash) {
        const content = renderPage(pages.get(target.pathname), pages)
        assert.ok(content.includes(`id="${decodeURIComponent(target.hash.slice(1))}"`), ref)
      }
      if (!pages.has(target.pathname)) paths.add(target.pathname)
    }
  }
  for (const path of paths) {
    const response = await fetch(url + path, { redirect: 'manual' })
    assert.equal(response.status, 200, path)
    assert.ok((await response.text()).length > 0)
  }
})

test('duplicate section titles produce distinct anchors', () => {
  const { headings, sections, html } = renderMarkdown({ source: '## 結果\n\n## 結果\n\n### 結果\n' })
  assert.deepEqual(headings.map(h => h.id), ['結果', '結果-2'])
  assert.deepEqual(sections.map(h => h.id), ['結果', '結果-2', '結果-3'])
  assert.match(html, /<h3 id="結果-3">結果<\/h3>/)
})

test('the project guides link to real documentation sections after a page moves', () => {
  const { pages, images } = catalog(fileURLToPath(new URL('../../docs/', import.meta.url)))
  for (const file of ['README.md', 'CONTRIBUTING.md', 'core/README.md', 'desktop/README.md',
    'android/README.md', 'macOS/README.md', 'iOS/README.md']) {
    const source = readFileSync(new URL('../../' + file, import.meta.url), 'utf8')
    const links = [...source.matchAll(/\]\(((?:\.\.?\/)*docs\/[^)]*)\)/g)]
    for (const [, ref] of links) {
      const target = new URL(ref, 'https://example.org/' + file)
      const path = target.pathname.replace(/^\/docs\//, '/')
      if (images.has(path) && !target.hash) continue
      const page = pages.get(path.replace(/README\.md$/, ''))
      const id = decodeURIComponent(target.hash.slice(1))
      assert.ok(page && (!id || page.article.sections.some(s => s.id === id)), file + ' → ' + ref)
    }
    assert.ok(links.some(([, ref]) => ref.includes('/04-agents/')), file)
  }
})

test('the docs use the product palette, current brand art and bundled provider icons', async t => {
  const url = await listen(t)
  const read = name => readFileSync(new URL('../../pages/' + name, import.meta.url), 'utf8')
  const product = read('style.css')
  const docs = await (await fetch(url + '/style.css')).text()
  for (const [src, dest] of [['ink', 'heading'], ['muted', 'muted'], ['tint', 'brand'], ['background', 'paper']]) {
    const token = src === 'background' ? src : '--' + src
    const value = product.match(new RegExp(token + ':\\s*(#[a-f0-9]+)'))[1]
    assert.match(docs, new RegExp('--' + dest + ':\\s*' + value))
  }
  for (const [src, dest] of [['mark.svg', 'logo.svg'], ['favicon.svg', 'favicon.svg']]) {
    assert.equal(await (await fetch(url + '/' + dest)).text(), read(src))
  }
  for (const [, path] of docs.matchAll(/url\("(providers\/[^"]+)"\)/g)) {
    const response = await fetch(url + '/' + path)
    assert.equal(response.headers.get('content-type'), 'image/svg+xml')
    assert.equal(await response.text(), readFileSync(new URL('../../design/' + path, import.meta.url), 'utf8'))
  }
})

test('every design has a named dependency diagram and sequence with a text equivalent', () => {
  const { pages, images } = catalog(fileURLToPath(new URL('../../docs/', import.meta.url)))
  const used = new Set()
  for (const { href, source } of pages.values()) {
    const figures = [...source.matchAll(/^!\[「(.+?)」の(.+?図)\]\(([^/()]+\.svg)\)$/gm)]
    assert.deepEqual(figures.map(m => m[2]), ['アーキテクチャ図', 'シーケンス図'], href)
    for (const [, title, , name] of figures) {
      const path = href + encodeURIComponent(name)
      assert.ok(images.has(path), path)
      assert.ok(!used.has(path), path)
      used.add(path)
      const svg = readFileSync(images.get(path), 'utf8')
      assert.match(svg, /<svg [^>]*viewBox="0 0 [1-9]\d* [1-9]\d*"[^>]*role="img" aria-labelledby="title desc"/, path)
      assert.equal(svg.match(/<title id="title">(.+?)<\/title>/)?.[1], title, path)
      assert.match(svg, /<desc id="desc">[^<]+<\/desc>/, path)
      const ids = [...svg.matchAll(/\bid="([^"]+)"/g)].map(m => m[1])
      assert.equal(new Set(ids).size, ids.length, path)
      for (const [, ref] of svg.matchAll(/url\(#([^)]+)\)/g)) assert.ok(ids.includes(ref), path)
    }
  }
  assert.deepEqual(used, new Set(images.keys()))
})

test('a new diagram can be themed repeatedly without rewriting other definitions', () => {
  const source = '<svg>\r\n  <defs></defs>\r\n  <defs id="icons"></defs>\r\n  <path fill="var(--brand)"/>\r\n</svg>'
  const svg = withPalette(source)
  assert.equal(withPalette(svg), svg)
  assert.ok(svg.startsWith('<svg id="light">\r\n  <defs id="dark">'))
  assert.ok(svg.includes('<defs id="icons"></defs>'))
  assert.ok(svg.includes('var(--brand,' + light.brand + ')'))
  assert.doesNotMatch(svg, /(?<!\r)\n/)
  assert.throws(() => withPalette(source.replace('--brand', '--typo')), /Unknown diagram color/)
})

test('every diagram includes the page colors and works outside the preview server', () => {
  const { images } = catalog(fileURLToPath(new URL('../../docs/', import.meta.url)))
  for (const [path, file] of images) {
    const svg = readFileSync(file, 'utf8')
    assert.ok(svg === withPalette(svg), 'Run npm run docs:diagrams to update ' + path)
    assert.match(svg, /@media screen and \(prefers-color-scheme: dark\)/, path)
    assert.match(svg, /#dark:target/, path)
    const drawing = svg.replace(/<style id="palette">[\s\S]*?<\/style>/, '')
      .replace(/var\(--([\w-]+),(#[a-f\d]+)\)/g, (_, name, fallback) => {
        assert.equal(fallback, light[name], path + ' fallback for --' + name)
        return '--' + name
      })
    assert.doesNotMatch(drawing, /#[a-f\d]{6,8}\b|var\(/i, 'Use a theme variable with a fallback in ' + path)
    assert.ok(drawing.includes('--paper') && drawing.includes('--brand'), path)
  }
})

test('diagram labels, highlighted cards and connectors have contrast in both modes', () => {
  function luminance(hex) {
    const [r, g, b] = hex.slice(1).match(/../g).map(pair => {
      const channel = parseInt(pair, 16) / 255
      return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4
    })
    return 0.2126 * r + 0.7152 * g + 0.0722 * b
  }
  for (const palette of [light, dark]) {
    for (const ink of ['heading', 'text', 'muted', 'brand', 'rail']) {
      for (const surface of ['paper', 'panel']) {
        const a = luminance(palette[ink]), b = luminance(palette[surface])
        const ratio = (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05)
        assert.ok(ratio >= (ink === 'rail' ? 3 : 4.5), ink + ' on ' + surface + ': ' + ratio)
      }
    }
  }
})

test('bridge example carries one engine change from request to session and notification', () => {
  const { pages } = catalog(fileURLToPath(new URL('../../docs/', import.meta.url)))
  const examples = [...pages.get('/02-bridges/').source.matchAll(/^```json\n([\s\S]+?)\n```$/gm)]
    .map(match => JSON.parse(match[1]))
  assert.equal(examples.length, 4)
  for (const example of examples) assert.equal(example.jsonrpc, '2.0')
  const [prepare, commit, reply, changes] = examples
  assert.equal(prepare.method, 'switch.prepare')
  assert.equal(commit.method, 'switch.commitLive')
  assert.equal(prepare.meta.traceId, commit.meta.traceId)
  assert.notEqual(prepare.id, commit.id)
  for (const request of [prepare, commit]) assert.equal(request.id, request.meta.requestId)
  assert.equal(commit.params.plan.expectedRevision, prepare.params.expectedRevision)
  assert.equal(commit.params.plan.tabID, prepare.params.tabId)
  assert.equal(commit.params.plan.targetEngineID, prepare.params.targetEngineId)
  assert.equal(reply.id, commit.id)
  assert.equal(reply.result.engineId, prepare.params.targetEngineId)
  assert.equal(reply.result.tabId, prepare.params.tabId)
  assert.equal(reply.result.navigationId, commit.params.navigationId)
  assert.equal(reply.result.profileId, commit.params.plan.profileID)
  assert.equal(reply.meta.connectionId, changes.meta.connectionId)
  assert.equal(changes.result.revision, reply.meta.revision)
  assert.deepEqual(changes.result.changes, [{
    method: commit.method, requestId: commit.id, revision: reply.meta.revision,
  }])
})
