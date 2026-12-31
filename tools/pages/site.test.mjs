import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'
import { buildPages } from './build.mjs'
import { projectRearPlane, traceLight } from '../../pages/lensing.js'
import { lensMatrix, projectLens, readingLimit, readingPin } from '../../pages/page.js'

const rays = traceLight()
const { table, deflection, columns, rows } = rays
const critical = (columns - 1) / 3
const refined = traceLight(columns, 4 * (rows - 1) / 3)

test('the ray at the shadow edge approaches the Schwarzschild photon sphere', () => {
  // Exact critical trajectory for u(0) = 0, u′(0) = 2 / (3√3).
  for (let i = 0; i < rows; i++) {
    const angle = i * 3 * Math.PI / (rows - 1)
    const u = 2 / 3 - 1 / Math.cosh(angle / 2 + Math.acosh(Math.sqrt(1.5))) ** 2
    assert.ok(Math.abs(table[i * columns + critical] - u) < 1e-6, `angle ${angle}`)
  }
})

test('rays stop at the horizon or escape without crossing the disc again', () => {
  for (let x = 0; x < columns; x++) {
    let boundary
    for (let i = x + columns; i < table.length; i += columns) {
      const u = table[i]
      assert.ok(u >= 0 && u <= 1)
      if (boundary !== undefined) assert.equal(u, boundary)
      if (u === 0 || u === 1) boundary = u
    }
    // Rays very close to the critical orbit can take longer than three half turns.
    if (x < critical * 0.9) assert.equal(boundary, 1)
    if (x > critical * 1.1) assert.equal(boundary, 0)
    if (boundary !== 0) assert.equal(deflection[x], 0)
  }
})

test('escaping rays bend the background more near the shadow and converge with smaller steps', () => {
  let previous = Infinity
  // The sky becomes visible at b = 1.02 times the critical impact parameter.
  for (let x = Math.ceil(critical * (1 + Math.sqrt(0.02))); x < columns; x++) {
    const angle = deflection[x]
    assert.ok(angle > 0 && angle < previous, `deflection at column ${x}`)
    assert.ok(Math.abs(angle - refined.deflection[x]) < 1e-6)
    previous = angle
  }
})

test('rays on both sides of the shadow see the same source point for text and the browser image', () => {
  const halfTurn = (rows - 1) / 3
  for (const distance of [4, 8.5]) {
    const source = projectRearPlane(rays, distance)
    const reference = projectRearPlane(refined, distance)
    const ring = source.findIndex(value => value >= 0)
    // At the Einstein ring the ray crosses the optical axis at phi = pi
    // exactly on the text plane. Check this independently in the orbit table.
    assert.ok(ring > critical)
    assert.ok(table[halfTurn * columns + ring - 1] > 1 / distance)
    assert.ok(table[halfTurn * columns + ring] <= 1 / distance)
    for (let i = 1; i < columns; i++) {
      if (Math.abs(source[i]) > 3.4) continue
      assert.ok(i > critical && source[i] > source[i - 1])
      assert.ok(Math.abs(source[i] - reference[i]) < 1e-4, `plane ${distance}, column ${i}`)
    }
    // For a glyph below the axis the upper image has a negative source
    // coordinate. Its opposite screen direction cancels that sign.
    const upper = source.findIndex(value => value >= -0.3)
    const lower = source.findIndex(value => value >= 0.3)
    assert.ok(critical < upper && upper < ring && ring < lower)
    assert.ok(Math.abs(source[upper] + 0.3) < 0.05)
    assert.ok(Math.abs(source[lower] - 0.3) < 0.05)
  }
})

test('the shadow settles at the measured section limit while the sky keeps scrolling', () => {
  for (const layout of [
    { width: 1440, height: 900, x: 1058, y: 450, radius: 207, speed: 0.66 },
    { width: 1310, height: 650, viewport: 610, x: 963, y: 325, radius: 148, speed: 0.66 },
    { width: 740, height: 750, viewport: 320, x: 370, y: 191, radius: 83.75, speed: 0.29 },
    { width: 740, height: 750, viewport: 680, x: 370, y: 191, radius: 83.75, speed: 0.29 },
    { width: 390, height: 844, x: 195, y: 236, radius: 101, speed: 0.29 },
    { width: 390, height: 720, viewport: 600, x: 195, y: 191, radius: 83.75, speed: 0.29 },
    { width: 320, height: 1050, x: 160, y: 293, radius: 83.2, speed: 0.29 },
    { width: 820, height: 900, x: 623, y: 450, radius: 123, speed: 0.66 },
    { width: 1024, height: 1100, x: 753, y: 550, radius: 153.6, speed: 0.66 },
    { width: 1024, height: 1024, x: 753, y: 512, radius: 153.6, speed: 0.66 },
  ]) {
    const viewport = layout.viewport ?? layout.height
    const radius = layout.radius * (layout.x < layout.width * 0.6 ? 1 : 0.9)
    const margin = Math.max(0, viewport - 780)
    const image = { left: 60, right: layout.width / 2, top: margin + 180, reach: 2.68 }
    const limit = readingLimit(layout.width, radius, margin, [image])
    const pin = readingPin([{ end: layout.height, limit }])
    const at = scroll => projectLens({ ...layout, pin }, scroll, viewport)
    const start = at(0)
    assert.equal(start.cx, layout.x)
    assert.equal(start.cy, layout.y)
    assert.equal(start.radius, layout.radius)
    const threshold = layout.y / layout.speed
    const before = at(threshold - 1)
    const pinned = at(threshold + 1)
    assert.ok(before.cy > pinned.cy && before.cy - pinned.cy < 1)
    for (let scroll = 1; scroll < threshold; scroll++) {
      const current = at(scroll)
      assert.ok(current.cy <= at(scroll - 1).cy)
      if (current.stacked) assert.equal(current.cx, start.cx)
    }
    assert.equal(pinned.radius, layout.radius * (pinned.stacked ? 1 : 0.9))
    assert.equal(pinned.cx, layout.width / 2)
    assert.equal(pinned.cy, pin.y)
    assert.ok(pinned.cy + pinned.radius <= margin + 1e-9)
    assert.ok(pinned.cy + pinned.radius * image.reach <= image.top + 1e-9)
    for (const delta of [0.5, 128, 4 * layout.height]) {
      const later = at(threshold + 1 + delta)
      assert.deepEqual(later, { ...pinned, dy: later.dy })
      assert.ok(Math.abs(later.dy - pinned.dy - delta) < 1e-9)
    }
    // Two pixels of page travel straddle the pin. Account for the last
    // fraction of a pixel moved by the lens itself.
    assert.ok(Math.abs((pinned.dy - before.dy) - (pinned.cy - before.cy) - 2) < 1e-9)
    assert.deepEqual(at(0), start)
  }
})

test('the desktop lens climbs from the start and turns smoothly into a vertical tangent', () => {
  const layout = { width: 1440, height: 900, x: 1058, y: 450, radius: 207, pin: { y: -162, release: 2054 } }
  const at = t => projectLens(layout, t * layout.y / 0.66)
  let previous = at(0), slope = 0
  for (let i = 1; i <= 40; i++) {
    const current = at(i / 40)
    const left = previous.cx - current.cx, up = previous.cy - current.cy
    assert.ok(left > 0 && up > 0)
    assert.ok(up / left > slope)
    slope = up / left
    previous = current
  }
  assert.ok(layout.y - at(0.2).cy > 30)
  assert.ok(layout.x - at(0.5).cx > 0.75 * (layout.x - at(1).cx))
  assert.ok(at(0.5).cy > (layout.y + at(1).cy) / 2)
  assert.ok(at(0.9).cx - at(1).cx < 1)
  assert.equal(at(1).cx, at(2).cx)
  assert.equal(at(1).cy, at(2).cy)
})

test('a taller section lifts the pinned shadow without clipping its surrounding field', () => {
  const layout = { width: 1310, height: 650, x: 963, y: 325, radius: 148 }
  const withSpace = space => {
    const limit = readingLimit(layout.width, layout.radius * 0.9, space, [])
    return projectLens({ ...layout, pin: readingPin([{ end: 1500, limit }]) }, 1200)
  }
  const roomy = withSpace(90), tight = withSpace(40)
  assert.equal(tight.radius, roomy.radius)
  assert.equal(tight.cx, roomy.cx)
  assert.equal(tight.cy - roomy.cy, -50)
  assert.equal(tight.dy - roomy.dy, -50)
  // A heading below the bottom of the visible shadow still bends.
  assert.ok(lensMatrix(0, tight.radius + 50, 2.15 * tight.radius, 0.73))
})

test('reading position reserves the margins and clears only elements in the path of the lens', () => {
  const width = 1400, radius = 130
  const title = { left: 84, right: 350, top: 80, reach: 2.15 }
  const image = { left: 84, right: 720, top: 180, reach: 2.68 }
  const link = { left: 800, right: 1300, top: 200, reach: 2.15 }
  // The left-aligned title is outside the field. With no other content in
  // its path the shadow may fill all the space before the top margin.
  assert.equal(readingLimit(width, radius, 90, [title]), 90 - radius)
  assert.equal(readingLimit(width, radius, 0, [title]), -radius)
  assert.equal(readingLimit(width, radius, 90, [title, image]), image.top - image.reach * radius)
  const offset = readingLimit(width, radius, 180, [title, link])
  assert.ok(Math.abs(Math.hypot(link.top - offset, link.left - width / 2) - link.reach * radius) < 1e-9)
})

test('the highest reading position stays fixed across sections and their boundary', () => {
  const layout = { width: 1440, height: 900, x: 1058, y: 450, radius: 207 }
  const features = { end: 936, limit: -162 }
  const platforms = { end: 2054, limit: -20 }
  const pin = readingPin([features, platforms])
  assert.deepEqual(pin, { y: -162, release: 2054 })
  assert.deepEqual(readingPin([platforms, features]), pin)
  const at = scroll => projectLens({ ...layout, pin }, scroll)
  const start = at(900)
  assert.equal(start.cy, pin.y)
  for (let scroll = 900; scroll <= pin.release; scroll++) {
    const now = at(scroll)
    assert.equal(now.cx, start.cx)
    assert.equal(now.cy, start.cy)
    assert.equal(now.radius, start.radius)
    assert.equal(now.dy - start.dy, scroll - 900)
  }
  // A new viewport may make the OS links the tighter constraint.
  const other = readingPin([{ end: 750, limit: -50 }, { end: 1510, limit: -95 }])
  assert.equal(projectLens({ ...layout, pin: other }, 1200, 750).cy, -95)
  assert.equal(readingPin([{ end: 800, limit: 30 }, { end: 1580, limit: 8 }]).y, 0)
})

test('the bonus descent waits until the last reading area has scrolled past', () => {
  const layout = {
    width: 1440, height: 900, x: 1058, y: 450, radius: 207,
    pin: { y: -162, release: 2054 },
    bonus: { x: 1037, y: 2988, radius: 110, bottom: 3413 },
  }
  assert.equal(projectLens(layout, 2054).arrival, 0)
  assert.ok(projectLens(layout, 2200).arrival > 0)
  assert.equal(projectLens(layout, 2513).arrival, 1)
})

test('content crosses the pinned lens and returns to normal outside its reach', () => {
  const radius = 300, top = 1400
  const warp = scroll => lensMatrix(60, top - scroll, radius, 0.35)
  assert.equal(warp(1000), null)
  assert.equal(warp(1230).length, 6)
  assert.notDeepEqual(warp(1230), warp(1300))
  assert.equal(warp(1800), null)
  assert.equal(lensMatrix(radius, 0, radius, 0.35), null)
})

test('foreground glyphs tip around the disc axis without flipping', () => {
  const project = (x, y, tilt) => lensMatrix(x, y, 240, 1, tilt)
  const angle = 12 * Math.PI / 180
  const cos = Math.cos(angle), sin = Math.sin(angle)
  for (const tilt of [3.2, 35, 85]) {
    const [a, b, c, d, tx, ty] = project(0, 0, tilt)
    const normal = Math.hypot(a * sin + c * cos, b * sin + d * cos)
    const tangent = Math.hypot(a * cos - c * sin, b * cos - d * sin)
    assert.ok(Math.abs(normal - Math.sin(tilt * Math.PI / 180)) < 1e-5)
    assert.ok(tangent > 1)
    assert.equal(Math.hypot(tx, ty), 0)
  }
  for (let y = -232; y < 240; y += 16) {
    for (let x = -232; x < 240; x += 16) {
      if (Math.hypot(x, y) >= 240) continue
      const [a, b, c, d] = project(x, y, 3.2)
      assert.ok(a * d - b * c > 0)
    }
  }
})

test('the stars stay in document coordinates before, across and after the pin', () => {
  const layout = { width: 1358, height: 650, x: 998, y: 325, radius: 148, pin: { y: -179, release: 1422 } }
  const stop = layout.y / 0.66
  // The shader samples the star field in coordinates relative to the lens,
  // then adds the camera offset. At a fixed page point the sum stays constant.
  for (const scroll of [0, 180, stop - 0.5, stop, stop + 0.5, 2100, 3600, 950, 0]) {
    const { cx, cy, dx, dy } = projectLens(layout, scroll, 610)
    assert.ok(Math.abs(cx - dx - layout.x) < 1e-9)
    assert.ok(Math.abs(cy - dy - (layout.y - scroll)) < 1e-9)
  }
})

test('one lens leaves the pin and follows the bonus artwork through the last scroll pixel', () => {
  for (const layout of [
    { width: 1394, height: 650, viewport: 610, x: 1025, y: 325, radius: 148,
      pin: { y: -179, release: 1422 },
      bonus: { x: 1004, y: 2382, radius: 99, bottom: 2770 } },
    { width: 390, height: 844, viewport: 844, x: 195, y: 236, radius: 101,
      pin: { y: -166, release: 1802 },
      bonus: { x: 195, y: 2790, radius: 48, bottom: 3376 } },
    { width: 1440, height: 1080, viewport: 1080, x: 1058, y: 540, radius: 216,
      pin: { y: -80, release: 1470 },
      bonus: { x: 1037, y: 2850, radius: 110, bottom: 3333 } },
  ]) {
    const { bonus, viewport } = layout
    const at = scroll => projectLens(layout, scroll, viewport)
    const bottom = bonus.bottom - viewport
    const pinned = at(bottom - viewport)
    assert.equal(pinned.arrival, 0)
    assert.equal(pinned.cx, layout.width / 2)
    const positions = []
    for (let scroll = bottom - viewport; scroll <= bottom; scroll++) {
      const p = at(scroll)
      const last = positions.at(-1) ?? pinned
      assert.ok(p.arrival >= last.arrival)
      assert.ok(Math.hypot(p.cx - last.cx, p.cy - last.cy) < 5)
      assert.ok(Math.abs(p.radius - last.radius) < 1)
      assert.ok(Math.abs(p.cy - p.dy + scroll - layout.y) < 1e-9)
      assert.ok(Math.abs(p.cx - p.dx - layout.x) < 1e-9)
      positions.push(p)
    }
    assert.ok(positions.some(p => p.arrival > 0 && p.arrival < 1))
    const docked = positions.at(-1)
    assert.equal(docked.arrival, 1)
    assert.equal(docked.cx, bonus.x)
    assert.equal(docked.cy + bottom, bonus.y)
    assert.equal(docked.radius, bonus.radius)
    assert.deepEqual(at(bottom - viewport), pinned)
  }
})

test('the viewer opens continuously from the current scroll position and reverses the same path', () => {
  const layout = { width: 1394, height: 650, x: 1025, y: 325, radius: 148,
    pin: { y: -179, release: 1422 },
    bonus: { x: 1004, y: 2382, radius: 99, bottom: 2770 } }
  // The expand button may already be reachable before the disc settles.
  for (const scroll of [1910, 2050, 2160]) {
    const at = t => projectLens(layout, scroll, 610, t)
    const start = projectLens(layout, scroll, 610)
    const full = at(1)
    assert.equal(full.cx, layout.width / 2)
    assert.equal(full.cy, 305)
    assert.ok(full.radius > start.radius)
    const steps = Array.from({ length: 61 }, (_, i) => at(i / 60))
    for (let i = 60; i > 0; i--) {
      const p = at((i - 1) / 60)
      assert.deepEqual(p, steps[i - 1])
      assert.ok(p.cx > steps[i].cx && p.radius < steps[i].radius)
      assert.ok(Math.hypot(p.cx - steps[i].cx, p.cy - steps[i].cy) < 6)
    }
    assert.deepEqual(at(0), start)
  }
})

test('the last section is the only entry point to the full preview', () => {
  const html = readFileSync(new URL('../../pages/index.html', import.meta.url), 'utf8')
  const sections = [...html.matchAll(/<section\b[\s\S]*?<\/section>/g)].map(match => match[0])
  assert.doesNotMatch(sections[0], /<button|Live render/i)
  assert.match(sections.at(-1), /id="bonus"/)
  assert.match(sections.at(-1), /<button[^>]*aria-controls="viewer"/)
  assert.equal(html.match(/aria-haspopup="dialog"/g).length, 1)
  assert.match(html, /<dialog id="viewer"/)
})

test('the brand, favicon and lensed tab use the same filled arcs from IconYard', () => {
  const read = path => readFileSync(new URL('../../' + path, import.meta.url), 'utf8')
  const project = JSON.parse(read('design/Gargantua.iconyard.json'))
  const icon = project.icons.find(item => item.id === 'gargantua')
  assert.equal(icon.paths.length, 1)
  assert.ok(icon.paths[0].closed)
  assert.ok(icon.fills.length)
  const path = icon.svg.match(/<path d="([^"]+ A [^"]+ Z)"\/>/)[1]
  for (const file of ['pages/mark.svg', 'pages/favicon.svg', 'pages/index.html']) {
    const glyph = read(file).match(/<path [^>]*>/g).find(tag => tag.includes(`d="${path}"`))
    assert.match(glyph, /fill="#fff"/, file)
  }
})

test('assets and internal links resolve under the GitHub Pages project path', t => {
  const out = mkdtempSync(join(tmpdir(), 'gargantua-pages-'))
  t.after(() => rmSync(out, { recursive: true, force: true }))
  const { pages, diagrams } = buildPages(out)
  const root = pathToFileURL(out + '/')
  const html = readFileSync(new URL('index.html', root), 'utf8')
  const base = new URL('https://example.org/Gargantua-browser/')
  assert.equal(html.match(/href="\.\/docs\/"/g)?.length, 2)
  const files = new Map()
  const fragments = []
  const pending = new Set([base.href])
  for (const current of pending) {
    const url = new URL(current)
    const source = readFileSync(new URL(url.pathname.slice(base.pathname.length) +
      (url.pathname.endsWith('/') ? 'index.html' : ''), root), 'utf8')
    assert.ok(source.length > 0, current)
    files.set(current, source)
    if (!url.pathname.endsWith('/') && !url.pathname.endsWith('.css')) continue
    for (const [, ref] of source.matchAll(/(?:src="|href="|url\(["']?)([^"')]+)/g)) {
      const target = new URL(ref, current)
      if (target.origin !== base.origin) continue
      assert.ok(target.href.startsWith(base.href), current + ' → ' + ref)
      const fragment = decodeURIComponent(target.hash.slice(1))
      target.hash = ''
      target.search = ''
      if (fragment) fragments.push([target.href, fragment])
      pending.add(target.href)
    }
  }
  const urls = [...files.keys()]
  assert.equal(urls.filter(path => path.endsWith('/')).length, pages + 1)
  for (const [url, fragment] of fragments) assert.ok(files.get(url).includes(`id="${fragment}"`), url + '#' + fragment)
  const figures = urls.filter(path => path.startsWith(base + 'docs/') && files.get(path).includes('aria-labelledby="title desc"'))
  assert.equal(figures.length, diagrams)
  for (const url of figures) {
    const ref = url.slice(base.href.length)
    assert.equal(files.get(url), readFileSync(new URL('../../' + ref, import.meta.url), 'utf8'), ref)
  }
  assert.match(files.get(base + 'docs/'), /<h1>全体アーキテクチャ<\/h1>/)
  assert.ok(files.get(base + 'docs/05-integrations/04-agents/01-models/').includes('OpenRouter'))
})
