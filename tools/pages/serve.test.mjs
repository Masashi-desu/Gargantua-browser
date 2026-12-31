import { test } from 'node:test'
import assert from 'node:assert/strict'
import { once } from 'node:events'
import { readFile } from 'node:fs/promises'
import { pagesServer } from './serve.mjs'

async function listen(t) {
  const server = pagesServer()
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  t.after(() => server.close())
  return `http://127.0.0.1:${server.address().port}`
}

test('the local server previews the published files at the GitHub Pages project path', async t => {
  const origin = await listen(t)
  const root = new URL('../../pages/', import.meta.url)
  const base = origin + '/Gargantua-browser/'
  assert.equal((await fetch(base.slice(0, -1))).url, base)
  for (const [file, mime] of [
    ['', 'text/html'], ['style.css', 'text/css'], ['page.js', 'text/javascript'],
    ['lensing.js', 'text/javascript'], ['mark.svg', 'image/svg+xml'], ['horizon.webp', 'image/webp'],
    ['disc.webp', 'image/webp'], ['i18n.js', 'text/javascript'], ['favicon.svg', 'image/svg+xml'],
  ]) {
    const response = await fetch(base + file + '?v=test')
    assert.equal(response.status, 200, file)
    assert.equal(response.headers.get('content-type').split(';')[0], mime)
    assert.equal(response.headers.get('cache-control'), 'no-store')
    assert.deepEqual(Buffer.from(await response.arrayBuffer()), await readFile(new URL(file || 'index.html', root)))
  }
})

test('preview requests are read-only and confined to the public directory', async t => {
  const origin = await listen(t)
  const head = await fetch(origin, { method: 'HEAD' })
  assert.equal(head.status, 200)
  assert.equal(await head.text(), '')
  assert.equal((await fetch(origin, { method: 'POST' })).status, 405)
  for (const path of ['/README.md', '/.git/config', '/Gargantua-browser/missing.js', '/..%2ftools/docs/ui.js',
    '/docs/.env', '/docs/..%2FREADME.md', '/Gargantua-browser/docs/providers/README.md']) {
    assert.equal((await fetch(origin + path)).status, 404, path)
  }
  assert.equal((await fetch(origin + '/%ff')).status, 400)
})

test('the product opens the same nested documentation under either preview prefix', async t => {
  const origin = await listen(t)
  for (const mount of ['/', '/Gargantua-browser/']) {
    const docs = origin + mount + 'docs/'
    assert.equal((await fetch(docs.slice(0, -1))).url, docs)
    const page = await fetch(docs + '05-integrations/04-agents/01-models/README.md')
    assert.equal(page.url, docs + '05-integrations/04-agents/01-models/')
    const html = await page.text()
    assert.match(html, /<h1>ハーネスとモデル<\/h1>/)
    assert.equal(new URL(html.match(/class="product" href="([^"]+)"/)[1], page.url).href, origin + mount)
    assert.equal(new URL(html.match(/rel="stylesheet" href="([^"]+)"/)[1], page.url).href, docs + 'style.css')
    const path = '05-integrations/04-agents/architecture.svg'
    const source = await readFile(new URL('../../docs/' + path, import.meta.url), 'utf8')
    for (const theme of ['light', 'dark']) {
      const diagram = await fetch(docs + path + '?theme=' + theme + '#' + theme)
      assert.equal(diagram.headers.get('content-type'), 'image/svg+xml')
      assert.equal(await diagram.text(), source)
    }
  }
})
