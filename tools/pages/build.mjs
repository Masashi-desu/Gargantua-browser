import { copyFileSync, mkdirSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { assets } from '../docs/assets.mjs'
import { catalog } from '../docs/catalog.mjs'
import { renderPage } from '../docs/page.mjs'
import { docs } from '../docs/serve.mjs'

const product = fileURLToPath(new URL('../../pages/', import.meta.url))

export function buildPages(out) {
  const { pages, images } = catalog(docs)
  mkdirSync(out, { recursive: true })
  for (const entry of readdirSync(product, { withFileTypes: true })) {
    if (!entry.isFile() || entry.name.startsWith('.')) continue
    copyFileSync(join(product, entry.name), join(out, entry.name))
  }
  // Only publish indexed documents, diagrams and explicitly declared UI assets.
  function target(route) {
    const file = join(out, 'docs', decodeURIComponent(route))
    mkdirSync(dirname(file), { recursive: true })
    return file
  }
  for (const [href, page] of pages) {
    writeFileSync(target(href + 'index.html'), renderPage(page, pages, true))
  }
  for (const [href, file] of images) copyFileSync(file, target(href))
  for (const [href, { file }] of assets) copyFileSync(file, target(href))
  return { pages: pages.size, diagrams: images.size }
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const out = fileURLToPath(new URL('../../target/pages', import.meta.url))
  rmSync(out, { recursive: true, force: true })
  const result = buildPages(out)
  console.log(`Built ${out} with ${result.pages} documents and ${result.diagrams} diagrams.`)
}
