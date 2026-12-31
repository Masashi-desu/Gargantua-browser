import { readFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import MarkdownIt from 'markdown-it'

const markdown = new MarkdownIt({ html: false })

// Only URLs in this index are readable. Incoming paths never become filesystem paths.
export function catalog(root) {
  const pages = new Map()
  const images = new Map()

  function walk(directory, href, parent) {
    const entries = readdirSync(directory, { withFileTypes: true })
      .filter(entry => !entry.name.startsWith('.') && !entry.isSymbolicLink())
      .map(entry => ({ entry, name: entry.name.normalize('NFC') }))
      .sort((a, b) => Buffer.compare(Buffer.from(a.name), Buffer.from(b.name)))
    const names = new Set(entries.map(({ name }) => name))
    if (names.size !== entries.length) throw Error(`Ambiguous Unicode names in ${directory}`)

    if (entries.some(({ entry }) => entry.name === 'README.md' && entry.isFile())) {
      const source = readFileSync(join(directory, 'README.md'), 'utf8')
      const title = source.match(/^#\s+(.+?)\s*$/m)?.[1] || decodeURIComponent(href.split('/').at(-2)) || 'Gargantua'
      // Navigation and article rendering share the same heading IDs. An image
      // request only needs the catalog and never parses the Markdown.
      let article
      const page = {
        href, title, source, parent, children: [],
        get article() { return article ??= renderMarkdown(this) },
      }
      pages.set(href, page)
      parent?.children.push(page)
      parent = page
    } else if (!parent) {
      throw Error('docs/README.md is required')
    }

    for (const { entry, name } of entries) {
      const file = join(directory, entry.name)
      const route = href + encodeURIComponent(name)
      if (entry.isDirectory()) walk(file, route + '/', parent)
      if (entry.isFile() && name.endsWith('.svg')) images.set(route, file)
    }
  }

  walk(root, '/', null)
  return { pages, images }
}

export function renderMarkdown(page) {
  const tokens = markdown.parse(page.source, {})
  const sections = []
  const ids = new Set()
  for (const [index, token] of tokens.entries()) {
    if (token.type === 'heading_open' && ['h2', 'h3'].includes(token.tag)) {
      const title = tokens[index + 1].content.replaceAll('`', '')
      const slug = title.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, '-').replace(/^-|-$/g, '') || 'section'
      let id = slug
      for (let count = 2; ids.has(id); count++) id = slug + '-' + count
      ids.add(id)
      token.attrSet('id', id)
      sections.push({ title, id, level: token.tag })
    }
    for (const child of token.children ?? []) {
      if (child.type !== 'link_open') continue
      const link = child.attrGet('href')
      if (/^(?:\.{1,2}\/|[\w-]+\/|README\.md)/.test(link)) {
        child.attrSet('href', link.replace(/(^|\/)README\.md(?=#|$)/, '$1') || './')
      }
    }
  }
  const html = markdown.renderer.render(tokens, markdown.options, {})
    .replaceAll('<table>', '<div class="table-scroll" tabindex="0"><table>')
    .replaceAll('</table>', '</table></div>')
  const headings = sections.filter(h => h.level === 'h2').map(({ title, id }) => ({ title, id }))
  return { html, headings, sections }
}

export const escape = markdown.utils.escapeHtml
