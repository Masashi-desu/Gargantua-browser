import { escape } from './catalog.mjs'

const paths = {
  menu: 'M3 5h18M3 12h18M3 19h18',
  overview: 'M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z',
  down: 'm6 9 6 6 6-6',
  search: 'M18 10.5a7.5 7.5 0 1 1-15 0 7.5 7.5 0 1 1 15 0ZM16 16l5 5',
  copy: 'M9 15l6-6M7 11l-2 2a4.25 4.25 0 0 0 6 6l2-2M11 7l2-2a4.25 4.25 0 0 1 6 6l-2 2',
  sun: 'M17 12a5 5 0 1 1-10 0 5 5 0 0 1 10 0ZM12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.4 1.4M17.6 17.6 19 19M5 19l1.4-1.4M17.6 6.4 19 5',
  moon: 'M21 13.4A9 9 0 0 1 10.6 3 9.2 9.2 0 1 0 21 13.4Z',
  close: 'm6 6 12 12M18 6 6 18',
  arrow: 'M3 12h18m-8-8 8 8-8 8',
  external: 'M5 19 19 5M6 5h13v13',
  zoom: 'M3 9V3h6M15 3h6v6M21 15v6h-6M9 21H3v-6',
}
function icon(name) {
  return `<svg class="icon ${name}" viewBox="0 0 24 24" aria-hidden="true"><path d="${paths[name]}"/></svg>`
}

function navigation(root, current, url) {
  function link(node, prefix = '') {
    const selected = node === current ? ' aria-current="page"' : ''
    return `<a href="${url(node.href)}"${selected}>${prefix}<span>${escape(node.title)}</span></a>`
  }
  function sections(node) {
    return escape(JSON.stringify(node.article.sections.map(({ title, id }) => [title, id])))
  }
  function branch(node, depth) {
    const number = decodeURIComponent(node.href.split('/').at(-2)).match(/^([0-9]+)-/)?.[1]
    const prefix = !depth && number ? `<small>${number}</small>` : ''
    const toggle = node.children.length
      ? `<button aria-expanded="true" aria-label="${escape(node.title)}の下位ページを開閉">${icon('down')}</button>` : ''
    const children = toggle ? `<ul>${node.children.map(child => branch(child, depth + 1)).join('')}</ul>` : ''
    return `<li><div class="row" data-sections="${sections(node)}">${link(node, prefix)}${toggle}</div>${children}</li>`
  }
  return `<ul id="tree"><li><div class="row root" data-sections="${sections(root)}">${link(root, icon('overview'))}</div></li>
    ${root.children.map(child => branch(child, 0)).join('')}</ul>`
}

function step(page, label, direction, url) {
  return page ? `<a class="${direction}" href="${url(page.href)}"><small>${label}</small>
    <span>${icon('arrow')}${escape(page.title)}</span></a>` : ''
}

export function renderPage(current, pages, embedded = false) {
  const ordered = [...pages.values()]
  const index = ordered.indexOf(current)
  const { html, headings } = current.article
  const base = embedded ? '../'.repeat(current.href.split('/').length - 2) || './' : '/'
  const url = href => base + href.slice(1)
  const product = embedded ? base + '../' : 'https://masashi-desu.github.io/Gargantua-browser/'
  const contents = headings.map(h => `<a href="#${encodeURIComponent(h.id)}">${escape(h.title)}</a>`).join('')
  const compact = `<details class="section-index"><summary>このページの内容${icon('down')}</summary>
    <nav aria-label="ページ内の目次">${contents}</nav></details>`
  const trail = []
  for (let page = current; page.parent; page = page.parent) {
    trail.unshift(`<a href="${url(page.href)}">${escape(page.title)}</a>`)
  }
  return `<!doctype html>
<html lang="ja"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="theme-color" content="#07080b">
<meta name="referrer" content="no-referrer">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self'; style-src 'self'; script-src 'self'; base-uri 'none'; form-action 'none'">
<title>${escape(current.title)} · Gargantua</title>
<link rel="icon" href="${base}favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="${base}style.css">
<script src="${base}ui.js" defer></script></head>
<body>
<a href="#main" class="skip">本文へ移動</a>
<header>
  <a class="logo" href="${base}"><img src="${base}logo.svg" width="42" height="42" alt="">Gargantua</a>
  <button id="menu" aria-label="目次を開閉" aria-controls="sidebar" aria-expanded="false">${icon('menu')}${icon('close')}</button>
  <nav aria-label="パンくず"><a href="${base}">設計ドキュメント</a>${trail.join('')}</nav>
  <div class="actions">
    <a class="product" href="${product}">製品紹介${icon('external')}</a>
    <button id="copy" title="ページのリンクをコピー" aria-label="ページのリンクをコピー">${icon('copy')}<span>リンクをコピー</span></button>
    <button id="theme" title="配色を切り替え" aria-label="配色を切り替え">${icon('sun')}${icon('moon')}</button>
  </div>
</header>
<aside id="sidebar">
  <label class="search">${icon('search')}<input type="search" placeholder="ページ・見出しを検索" aria-label="ページ・見出しを検索"><kbd>/</kbd></label>
  <nav aria-label="設計一覧">${navigation(ordered[0], current, url)}<p id="empty" hidden>該当するページがありません</p></nav>
  <a class="product" href="${product}">製品紹介${icon('external')}</a>
</aside>
<div id="backdrop"></div>
<main id="main">
  <div class="article">
    <div class="status" lang="en">Gargantua Docs</div>
    <article>${html.replace('<h2 ', () => compact + '<h2 ')}</article>
    <footer>${step(ordered[index - 1], '前のページ', 'prev', url)}${step(ordered[index + 1], '次のページ', 'next', url)}</footer>
  </div>
  <nav aria-label="ページ内の目次" class="toc" ${headings.length ? '' : 'hidden'}>
    <strong>このページの内容</strong>${contents}
  </nav>
</main>
<div id="notice" role="status"></div>
<dialog aria-label="拡大図"><button aria-label="図を閉じる">${icon('close')}</button><img alt=""></dialog>
<template id="zoom">${icon('zoom')}</template>
</body></html>`
}
