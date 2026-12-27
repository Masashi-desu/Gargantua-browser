import { createServer } from 'node:http'
import { readFileSync } from 'node:fs'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { catalog } from './catalog.mjs'
import { renderPage } from './page.mjs'

const docs = fileURLToPath(new URL('../../docs/', import.meta.url))
const assets = new Map([
  ['/style.css', 'text/css; charset=utf-8'],
  ['/ui.js', 'text/javascript; charset=utf-8'],
  ['/logo.svg', 'image/svg+xml'],
])

export function docsServer(root = docs) {
  return createServer((req, res) => {
    res.setHeader('Cache-Control', 'no-store')
    res.setHeader('X-Content-Type-Options', 'nosniff')
    res.setHeader('Referrer-Policy', 'no-referrer')
    res.setHeader('Content-Security-Policy', "default-src 'none'; img-src 'self'; style-src 'self'; script-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
    const send = (status, body, type = 'text/plain; charset=utf-8') => {
      res.writeHead(status, { 'Content-Type': type })
      res.end(req.method === 'HEAD' ? undefined : body)
    }
    if (!['GET', 'HEAD'].includes(req.method)) {
      res.setHeader('Allow', 'GET, HEAD')
      return send(405, 'Method not allowed')
    }
    const { port } = res.socket.address()
    if (![`127.0.0.1:${port}`, `localhost:${port}`].includes(req.headers.host)) return send(403, 'Forbidden')
    const route = req.url.split('?')[0]
    try {
      if (assets.has(route)) {
        const data = readFileSync(new URL('.' + route, import.meta.url))
        return send(200, data, assets.get(route))
      }
      // Reindex on navigation so a documentation edit never needs a restart.
      const { pages, images } = catalog(root)
      if (images.has(route)) {
        res.setHeader('Content-Security-Policy', "default-src 'none'; style-src 'unsafe-inline'; sandbox")
        return send(200, readFileSync(images.get(route)), 'image/svg+xml')
      }
      const canonical = route.endsWith('/README.md') ? route.slice(0, -9)
        : route.endsWith('/') ? route : route + '/'
      const page = pages.get(canonical)
      if (!page) return send(404, '設計ページが見つかりません。')
      if (canonical !== route) {
        res.setHeader('Location', canonical)
        return send(308, '')
      }
      return send(200, renderPage(page, pages), 'text/html; charset=utf-8')
    } catch (error) {
      console.error(error)
      send(500, '設計資料を読み込めません。ターミナルの出力を確認してください。')
    }
  })
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  catalog(docs)
  const server = docsServer()
  server.listen(0, '127.0.0.1', () => {
    console.log(`Gargantua 設計ドキュメント  http://127.0.0.1:${server.address().port}/`)
  })
}
