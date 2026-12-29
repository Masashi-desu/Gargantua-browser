import { readFile, writeFile } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'

const file = path => fileURLToPath(new URL('../' + path, import.meta.url))
async function save(path, data) {
  if (!process.argv.includes('--check')) return writeFile(file(path), data)
  if (!(await readFile(file(path))).equals(Buffer.from(data))) {
    throw new Error(`Run npm run ${process.env.npm_lifecycle_event || 'icons'} to update ${path}`)
  }
}
const project = JSON.parse(await readFile(file('design/Gargantua.iconyard.json'), 'utf8'))
const icon = project.icons.find(item => item.id === 'gargantua')
const { gridSize: grid, strokeWidth } = project.settings
// IconYard exports the filled region as a polygon and its outline as true
// arcs. Fill the arc path directly to preserve the circular inner edges.
const path = icon?.svg?.match(/<path d="([MLA0-9. -]+Z)"\/>/)?.[1]
if (!path || icon.paths.length !== 1 || !icon.paths[0].closed || !icon.fills?.length ||
    !icon.svg.includes('fill-rule="evenodd"') ||
    !icon.svg.includes(`viewBox="0 0 ${grid} ${grid}"`)) {
  throw new Error('Expected one closed, filled Gargantua path within the IconYard grid')
}

const box = `viewBox="0 0 ${grid} ${grid}"`
const mark = (ink, width) => `<path fill="${ink}" stroke="${ink}" stroke-width="${width}" stroke-linejoin="round" d="${path}"/>`
const svg = (size, body) => `<svg xmlns="http://www.w3.org/2000/svg" width="${size}" height="${size}" viewBox="0 0 1000 1000">
  ${body}
</svg>\n`
// Allow a small optical correction for the tapered ends in tiny icons.
const weight = pixels => Number(Math.max(strokeWidth, 0.2 * grid / pixels).toFixed(2))
function tile(size, inset = 0, round = true) {
  const side = 1000 - 2 * inset
  const markSize = side * 0.88
  const line = weight(size * markSize / 1000)
  return svg(size, `<rect x="${inset}" y="${inset}" width="${side}" height="${side}" rx="${round ? side * .22 : 0}"/>
  <g transform="translate(500 500) scale(${markSize / grid}) translate(${-grid / 2} ${-grid / 2})">${mark('#fff', line)}</g>`)
}

export { box, file, grid, mark, path, save, strokeWidth, tile, weight }
