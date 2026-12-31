const $ = selector => document.querySelector(selector)
const root = document.documentElement
const search = $('.search input')
const menu = $('#menu')
const tree = $('#tree')
const figures = document.querySelectorAll('article p > img:only-child')

const modal = $('dialog')
const enlarged = modal.querySelector('img')
const themeButton = $('#theme')
const zoomTheme = themeButton.cloneNode(true)
zoomTheme.removeAttribute('id')
const appearance = document.createElement('select')
appearance.append(new Option('端末に合わせる', 'auto'), new Option('ライトモード', 'light'), new Option('ナイトモード', 'dark'))
const appearanceLabel = document.createElement('label')
appearanceLabel.className = 'appearance'
appearanceLabel.append('外観', appearance)
$('#sidebar nav').after(appearanceLabel)
const systemDark = matchMedia('(prefers-color-scheme: dark)')
const themeKey = 'gargantua-theme'
let preference
try { preference = localStorage.getItem(themeKey) } catch { /* Session only. */ }

function figureTheme(name) {
  for (const image of [...figures, enlarged]) {
    if (!image.src) continue
    const src = new URL(image.src)
    if (!src.pathname.endsWith('.svg')) continue
    // WebKit can reuse the old drawing if only the SVG fragment changes.
    src.searchParams.set('theme', name)
    src.hash = name
    if (src.href !== image.src) image.src = src.href
  }
}
addEventListener('beforeprint', () => figureTheme('light'))
addEventListener('afterprint', () => figureTheme(root.dataset.theme))

function applyTheme() {
  const manual = preference === 'light' || preference === 'dark'
  appearance.value = manual ? preference : 'auto'
  const name = manual ? preference : systemDark.matches ? 'dark' : 'light'
  root.dataset.theme = name
  figureTheme(name)
  const label = name === 'light' ? 'ナイトモードに切り替え' : 'ライトモードに切り替え'
  for (const button of [themeButton, zoomTheme]) {
    button.setAttribute('aria-label', label)
    button.title = label
  }
  $('meta[name="theme-color"]')?.setAttribute('content', getComputedStyle(root).getPropertyValue('--paper').trim())
}
function chooseTheme(name) {
  preference = name
  applyTheme()
  try {
    if (name === 'auto') localStorage.removeItem(themeKey)
    else localStorage.setItem(themeKey, name)
  } catch { /* Session only. */ }
}
themeButton.onclick = zoomTheme.onclick = () => chooseTheme(root.dataset.theme === 'dark' ? 'light' : 'dark')
appearance.onchange = () => chooseTheme(appearance.value)
systemDark.onchange = applyTheme
addEventListener('storage', event => {
  if (event.key !== themeKey && event.key !== null) return
  preference = event.newValue
  applyTheme()
})
applyTheme()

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

const normalize = value => value.normalize('NFKC').trim().toLowerCase()
const entries = [...tree.querySelectorAll('li')].reverse().map(li => {
  const link = li.querySelector(':scope > .row a')
  const label = link.querySelector('span')
  const title = normalize(label.textContent)
  const sections = JSON.parse(link.parentElement.dataset.sections || '[]')
  return { li, link, label, title, sections }
})
tree.addEventListener('click', event => {
  if (small.matches && event.target.closest('a')) drawer(false)
})
function filter() {
  const term = normalize(search.value)
  let firstMatch, best = Infinity
  for (const { li, link, label, title, sections } of entries) {
    const exact = sections.find(([text]) => normalize(text) === term)
    const hit = title.includes(term) ? null : exact ?? sections.find(([text]) => normalize(text).includes(term))
    const own = title.includes(term) || Boolean(hit)
    if (hit) {
      link.hash = hit[1]
      label.dataset.hit = hit[0]
    } else {
      link.hash = ''
      delete label.dataset.hit
    }
    const score = title === term ? 0 : title.includes(term) ? 1 : exact ? 2 : 3
    if (own && score <= best) {
      firstMatch = link
      best = score
    }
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
const overview = tree.querySelector('.root [aria-current]')
for (const button of tree.querySelectorAll('button')) {
  const current = button.closest('li').querySelector('[aria-current]')
  if (!current && (!overview || small.matches)) button.setAttribute('aria-expanded', 'false')
  button.onclick = () => {
    button.setAttribute('aria-expanded', String(button.getAttribute('aria-expanded') !== 'true'))
  }
}
if (!small.matches) $('#tree [aria-current]')?.scrollIntoView({ block: 'nearest' })
const compact = $('.section-index')
compact?.addEventListener('click', event => {
  if (event.target.closest('a')) compact.open = false
})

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
toolbar.append(fitFigure, smaller, scaleLabel, larger, zoomTheme, closeFigure)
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

for (const image of figures) {
  const open = document.createElement('button')
  open.className = 'figure'
  open.setAttribute('aria-label', image.alt + 'を拡大')
  image.replaceWith(open)
  open.append(image, $('#zoom').content.cloneNode(true))
  open.onclick = () => {
    enlarged.onload = () => {
      enlarged.onload = null
      resizeFigure(Math.max(1, viewport.clientWidth / enlarged.naturalWidth), true)
    }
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
