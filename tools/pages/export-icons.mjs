import { readFile } from 'node:fs/promises'
import { box, file, mark, save, strokeWidth, tile, weight } from '../icon-art.mjs'

const logo = `<svg xmlns="http://www.w3.org/2000/svg" ${box} role="img" aria-label="Gargantua">
  ${mark('#fff', strokeWidth)}
</svg>\n`
await save('pages/mark.svg', logo)
await save('tools/docs/logo.svg', logo)
await save('pages/favicon.svg', tile(16))

// Inline the tiny tab logo so the WebGL texture can be built from a local file.
const html = await readFile(file('pages/index.html'), 'utf8')
const tab = /<svg id="tab-mark"[^>]*>[\s\S]*?<\/svg>/
if (!tab.test(html)) throw new Error('Missing tab-mark in pages/index.html')
await save('pages/index.html', html.replace(tab, `<svg id="tab-mark" aria-hidden="true" ${box}>${mark('#fff', weight(18))}</svg>`))
