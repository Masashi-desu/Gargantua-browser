import { readFileSync, writeFileSync } from 'node:fs'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { catalog } from './catalog.mjs'

// An SVG loaded as an image cannot import the site's stylesheet. Embed the
// shared colors so that the same file also works in Markdown and offline.
const css = readFileSync(new URL('./style.css', import.meta.url), 'utf8')
function colors(selector) {
  const rules = css.split(selector + ' {')[1].split('}')[0]
  return Object.fromEntries([...rules.matchAll(/--([\w-]+):\s*(#[a-f0-9]+);/g)]
    .map(([, name, value]) => [name, value]))
}
export const light = colors(':root[data-theme="light"]')
export const dark = colors(':root')

const night = Object.entries(dark).map(([name, color]) => '--' + name + ':' + color).join(';')
// The SVG root is #light. #dark is the first <defs> and covers markers,
// patterns and every sibling drawing. With no fragment the OS chooses.
const palette = [
  '<style id="palette">',
  '      @media screen and (prefers-color-scheme: dark) { :root:not(:target) { ' + night + ' } }',
  '      #dark:target, #dark:target ~ * { ' + night + ' }',
  '    </style>',
].join('\n')

function identify(tag, name, id) {
  const current = tag.match(/\sid\s*=\s*["']([^"']*)["']/)
  if (!current) return tag.replace('<' + name, '<' + name + ' id="' + id + '"')
  if (current[1] !== id) throw Error('The diagram ' + name + ' must use id="' + id + '"')
  return tag
}

export function withPalette(svg) {
  const newline = svg.includes('\r\n') ? '\r\n' : '\n'
  const style = palette.replaceAll('\n', newline)
  const defs = /<defs\b[^>]*>/
  if (!defs.test(svg)) throw Error('Expected a defs block for the diagram palette')
  const source = svg.replace(/<svg\b[^>]*>/, tag => identify(tag, 'svg', 'light'))
    .replace(defs, tag => identify(tag, 'defs', 'dark'))
  const block = /<style id="palette">[\s\S]*?<\/style>/
  const themed = block.test(source) ? source.replace(block, style) : source.replace(defs, '$&' + newline + '    ' + style)
  // Some thumbnail renderers use only the fallback in var(). The same value
  // supplies the light theme when no night-mode override applies.
  return themed.replace(/var\(--([\w-]+)(?:,\s*#[a-f\d]+)?\)/gi, (_, name) => {
    if (!light[name] || !dark[name]) throw Error('Unknown diagram color --' + name)
    return 'var(--' + name + ',' + light[name] + ')'
  })
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const { images } = catalog(fileURLToPath(new URL('../../docs/', import.meta.url)))
  for (const file of images.values()) {
    const source = readFileSync(file, 'utf8')
    const updated = withPalette(source)
    if (updated !== source) writeFileSync(file, updated)
  }
}
