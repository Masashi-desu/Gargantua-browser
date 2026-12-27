const $ = selector => document.querySelector(selector)
const root = document.documentElement
const media = matchMedia('(prefers-color-scheme: dark)')
const search = $('.search input')
const menu = $('#menu')
const tree = $('#tree')

function theme(name) {
  root.dataset.theme = name || (media.matches ? 'dark' : 'light')
}
theme(localStorage.getItem('gargantua-theme'))
media.addEventListener('change', () => theme(localStorage.getItem('gargantua-theme')))
$('#theme').onclick = () => {
  theme(root.dataset.theme === 'dark' ? 'light' : 'dark')
  localStorage.setItem('gargantua-theme', root.dataset.theme)
}

let timer
$('#copy').onclick = async () => {
  try {
    await navigator.clipboard.writeText(location.href)
    $('#notice').textContent = 'リンクをコピーしました'
  } catch {
    $('#notice').textContent = 'アドレス欄から URL をコピーしてください'
  }
  clearTimeout(timer)
  timer = setTimeout(() => { $('#notice').textContent = '' }, 2500)
}

const small = matchMedia('(max-width: 850px)')
function drawer(open) {
  root.classList.toggle('opened', open)
  menu.setAttribute('aria-expanded', String(open))
  $('main').inert = open
  if (open) $('#tree [aria-current]')?.scrollIntoView({ block: 'nearest' })
}
menu.onclick = () => drawer(!root.classList.contains('opened'))
$('#backdrop').onclick = () => drawer(false)
small.onchange = () => drawer(false)

function filter() {
  const term = search.value.trim().toLowerCase()
  let firstMatch
  for (const li of [...tree.querySelectorAll('li')].reverse()) {
    const link = li.querySelector(':scope > .row a')
    const own = link.querySelector('span').textContent.toLowerCase().includes(term)
    if (own) firstMatch = link
    const child = li.querySelector(':scope > ul > li:not([hidden])')
    li.hidden = !own && !child
  }
  $('#empty').hidden = Boolean(firstMatch)
  tree.classList.toggle('filtering', Boolean(term))
  return firstMatch
}
search.oninput = filter
search.onkeydown = event => {
  if (event.isComposing || event.keyCode === 229) return
  if (event.key === 'Enter' && search.value.trim()) filter()?.click()
}
for (const button of tree.querySelectorAll('button')) {
  button.onclick = () => {
    button.setAttribute('aria-expanded', String(button.getAttribute('aria-expanded') !== 'true'))
  }
}
if (!small.matches) $('#tree [aria-current]')?.scrollIntoView({ block: 'nearest' })

const modal = $('dialog')
document.addEventListener('keydown', event => {
  if (modal.open || event.isComposing || event.keyCode === 229) return
  if (event.key === '/' && event.target !== search && !event.ctrlKey && !event.metaKey) {
    event.preventDefault()
    if (small.matches) drawer(true)
    search.focus()
  }
  if (event.key === 'Escape') {
    if (search.value) {
      search.value = ''
      filter()
    } else if (small.matches) {
      drawer(false)
      menu.focus()
    } else search.blur()
  }
})

// Keep the controls outside the scrollable drawing, including at phone widths.
const enlarged = modal.querySelector('img')
const viewport = document.createElement('div')
viewport.className = 'figure-viewport'
viewport.tabIndex = 0
viewport.setAttribute('role', 'region')
viewport.setAttribute('aria-label', '図の表示領域')
const toolbar = document.createElement('div')
toolbar.className = 'figure-tools'
const closeFigure = modal.querySelector('button')
const scaleLabel = document.createElement('output')
function control(label, text, action) {
  const button = document.createElement('button')
  button.setAttribute('aria-label', label)
  button.title = label
  button.textContent = text
  button.onclick = action
  return button
}
const fitFigure = control('図全体を表示', '全体表示', () => resizeFigure(null))
const smaller = control('縮小', '−', () => resizeFigure(scale / 1.25))
const larger = control('拡大', '＋', () => resizeFigure(scale * 1.25))
toolbar.append(fitFigure, smaller, scaleLabel, larger, closeFigure)
viewport.append(enlarged)
modal.append(toolbar, viewport)

let scale = 1
let fit = false
function resizeFigure(requested, initial = false) {
  if (!modal.open || !enlarged.naturalWidth) return
  const { clientWidth: w, clientHeight: h } = viewport
  const minimum = Math.min(w / enlarged.naturalWidth, h / enlarged.naturalHeight)
  const x = (viewport.scrollLeft + w / 2) / viewport.scrollWidth
  const y = (viewport.scrollTop + h / 2) / viewport.scrollHeight
  scale = Math.max(minimum, Math.min(3, requested ?? minimum))
  fit = scale === minimum
  enlarged.width = Math.floor(scale * enlarged.naturalWidth)
  scaleLabel.textContent = Math.round(scale * 100) + '%'
  smaller.disabled = fit
  larger.disabled = scale === 3
  fitFigure.setAttribute('aria-pressed', String(fit))
  viewport.scrollLeft = initial ? 0 : x * viewport.scrollWidth - w / 2
  viewport.scrollTop = initial ? 0 : y * viewport.scrollHeight - h / 2
}
addEventListener('resize', () => resizeFigure(fit ? null : scale))
closeFigure.onclick = () => modal.close()
modal.onclick = event => { if (event.target === modal) modal.close() }

for (const image of document.querySelectorAll('article p > img:only-child')) {
  const open = document.createElement('button')
  open.className = 'figure'
  open.setAttribute('aria-label', image.alt + 'を拡大')
  image.replaceWith(open)
  open.append(image, $('#zoom').content.cloneNode(true))
  open.onclick = () => {
    enlarged.onload = () => resizeFigure(Math.max(1, viewport.clientWidth / enlarged.naturalWidth), true)
    enlarged.alt = image.alt
    enlarged.src = image.src
    modal.showModal()
    viewport.focus()
    if (enlarged.complete) enlarged.onload()
  }
}

const items = Array.from(document.querySelectorAll('.toc a'))
const titles = Array.from(document.querySelectorAll('article h2'))
function highlight() {
  let index = titles.findLastIndex(heading => heading.getBoundingClientRect().top <= 128)
  if (window.innerHeight + scrollY >= document.body.scrollHeight - 2) index = titles.length - 1
  items.forEach((link, i) => link.classList.toggle('active', i === Math.max(index, 0)))
}
highlight()
addEventListener('scroll', highlight, { passive: true })
addEventListener('resize', highlight)
