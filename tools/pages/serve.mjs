import { createServer } from 'node:http'
import { readFile, realpath } from 'node:fs/promises'
import { extname, join, sep } from 'node:path'
import { pathToFileURL } from 'node:url'

const root = await realpath(new URL('../../pages/', import.meta.url))
const base = '/Gargantua-browser/'
const types = new Map([
  ['.html', 'text/html; charset=utf-8'],
  ['.css', 'text/css; charset=utf-8'],
  ['.js', 'text/javascript; charset=utf-8'],
  ['.svg', 'image/svg+xml'],
  ['.webp', 'image/webp'],
])

export function pagesServer() {
  return createServer(async (req, res) => {
    res.setHeader('Cache-Control', 'no-store')
    res.setHeader('X-Content-Type-Options', 'nosniff')
    const send = (status, data, type = 'text/plain; charset=utf-8') => {
      res.writeHead(status, { 'Content-Type': type })
      res.end(req.method === 'HEAD' ? undefined : data)
    }
    const { port } = res.socket.address()
    if (![`127.0.0.1:${port}`, `localhost:${port}`].includes(req.headers.host)) return send(403, 'Forbidden')
    if (!['GET', 'HEAD'].includes(req.method)) {
      res.setHeader('Allow', 'GET, HEAD')
      return send(405, 'Method not allowed')
    }
    try {
      const pathOnly = req.url.split('?')[0]
      const mount = pathOnly.startsWith(base) ? base + 'docs' : '/docs'
      if (pathOnly === mount || pathOnly.startsWith(mount + '/')) {
        const { serveDocs } = await import('../docs/serve.mjs')
        return serveDocs(req, res, mount)
      }
      const route = decodeURIComponent(pathOnly)
      if (route === base.slice(0, -1)) {
        res.setHeader('Location', base)
        return send(308, '')
      }
      const file = route.startsWith(base) ? route.slice(base.length) : route.slice(1)
      const name = file || 'index.html'
      const type = types.get(extname(name))
      if (!type || !route.startsWith('/') || /[\\\0]/.test(name) || name.split('/').some(part => part.startsWith('.'))) {
        return send(404, 'Not found')
      }
      const path = await realpath(join(root, name))
      if (!path.startsWith(root + sep)) return send(404, 'Not found')
      return send(200, await readFile(path), type)
    } catch (error) {
      if (error instanceof URIError) return send(400, 'Bad request')
      if (['ENOENT', 'ENOTDIR', 'EISDIR'].includes(error.code)) return send(404, 'Not found')
      console.error(error)
      send(500, 'ページを読み込めません。')
    }
  })
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const server = pagesServer()
  server.listen(0, '127.0.0.1', () => {
    console.log(`Gargantua Browser  http://127.0.0.1:${server.address().port}${base}`)
  })
}
