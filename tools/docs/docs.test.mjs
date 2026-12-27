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
  const { headings } = renderMarkdown({ source: '## 結果\n\n## 結果\n' })
  assert.deepEqual(headings.map(h => h.id), ['結果', '結果-2'])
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
