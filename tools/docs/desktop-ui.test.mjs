import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync, readdirSync } from 'node:fs'

const root = new URL('../../', import.meta.url)
const read = file => readFileSync(new URL(file, root), 'utf8')
const source = read('docs/02-bridges/03-ui/README.md')
const templates = 'desktop/ui/templates/'
const slots = read('desktop/ui/src/layout.rs')
const config = JSON.parse(read('desktop/ui/tauri.conf.json'))

const names = cell => [...cell.matchAll(/`(\w+)`/g)].map(match => match[1]).sort()

test('each documented screen has exactly the listed editable slots and required components', () => {
  const roles = readdirSync(new URL(templates, root), { withFileTypes: true })
    .filter(entry => entry.isDirectory()).map(entry => entry.name).sort()
  const rows = source.split('### 編集できる部品\n')[1].split('\n\nHTML')[0]
    .split('\n').filter(line => line.startsWith('| `'))
  assert.deepEqual(rows.map(row => names(row.split('|')[1])[0]).sort(), roles)
  for (const role of roles) {
    const row = rows.find(line => names(line.split('|')[1])[0] === role)
    assert.ok(row, role)
    const [, , required, optional] = row.split('|')
    const expected = [...names(required), ...names(optional)].sort()
    const html = read(templates + role + '/layout.html')
    assert.deepEqual([...html.matchAll(/data-ui="(\w+)"/g)].map(match => match[1]).sort(), expected, role)
    const variant = role[0].toUpperCase() + role.slice(1)
    const arm = new RegExp('Self::' + variant + ' => &\\[([^\\]]+)\\]', 'g')
    const [all, mandatory] = [...slots.matchAll(arm)].map(match => [...match[1].matchAll(/"(\w+)"/g)]
      .map(field => field[1]).sort())
    assert.deepEqual(all, expected, role + ' allowed slots')
    assert.deepEqual(mandatory, names(required), role + ' required slots')
  }
})

test('each UI document has a restricted bridge, including the inert preview and its separate toolbar', () => {
  const expected = {
    shell: ['allow-shell-action', 'allow-measure', 'allow-window-action'],
    agent: ['allow-agent-action'],
    directory: ['allow-directory-action'],
    settings: ['allow-settings-action'],
    sample: ['allow-measure'],
    review: ['allow-review-action', 'allow-window-action']
  }
  assert.equal(config.app.security.capabilities.length, Object.keys(expected).length)
  for (const [role, actions] of Object.entries(expected)) {
    const capability = config.app.security.capabilities.find(item => item.identifier === role)
    assert.deepEqual(capability.webviews, [role])
    assert.equal(capability.remote, undefined)
    assert.equal(capability.windows, undefined)
    assert.deepEqual([...capability.permissions].sort(), ['allow-present', ...actions].sort())
  }
})

test('the management card documents the settings routes offered by each desktop host', () => {
  const rows = source.split('| 管理カードの項目 | macOS | Windows・Linux |\n')[1]
    .split('\n\n')[0].split('\n').slice(1)
  const routes = column => rows.flatMap(row => [...row.split('|')[column].matchAll(/`\/(\w+)`/g)]
    .map(match => match[1])).sort()
  const mac = read('macOS/Sources/GargantuaApp/DesktopSnapshot.swift')
    .split('static let management: [Self] = [')[1].split(']')[0]
  const desktop = read('desktop/host/window.cc').split('kSettingsSections[] = {')[1].split('};')[0]
  const listed = [...desktop.matchAll(/\{"([^"]+)",[^}]+\}/g)].filter(match => !match[0].includes('false'))
  assert.deepEqual(routes(2), [...mac.matchAll(/\.(\w+)/g)].map(match => match[1]).sort())
  assert.deepEqual(routes(3), listed.map(match => match[1]).sort())
})

test('the CLI, sample and both hosts describe the same editable settings pages', () => {
  const script = read('desktop/ui/web/ui.js')
  const cli = read('desktop/ui/src/cli.rs')
  const sample = read('desktop/ui/src/host/review.rs')
  const parts = source.split('| 対象 | 指定できる部分 |')[1].split('\n\n')[0]
  const published = cli.split('"parts":[')[1].split(']')[0]
  const announced = [...published.matchAll(/"(\w+)"/g)].map(match => match[1]).sort()
  assert.deepEqual([...new Set(names(parts))].sort(), announced, 'all CLI/MCP parts are documented')
  for (const part of new Set(names(parts))) {
    assert.ok(cli.includes('"' + part + '"'), 'CLI and MCP part ' + part)
    assert.ok(script.includes("'" + part + "'"), 'renderer part ' + part)
  }
  for (const key of ['data-page', 'data-group', 'data-control', 'aria-checked']) {
    assert.ok(source.includes(key) && cli.includes('"' + key + '"'), key)
  }
  const pageSlots = script.split('const pageSlots = [')[1].split(']')[0]
  const layout = read(templates + 'settings/layout.html')
  for (const [, slot] of pageSlots.matchAll(/'(\w+)'/g)) {
    const markup = 'data-ui="' + slot + '"'
    assert.ok(layout.includes(markup) && source.includes(markup), markup)
  }
  assert.match(sample, /"page":"bookmarks"/)
  for (const host of ['desktop/host/management.cc', 'macOS/Sources/GargantuaSync/DesktopSettingsDocument.swift']) {
    const document = read(host)
    for (const field of ['title', 'detail', 'items', 'controls', 'kind', 'id', 'disabled', 'confirm']) {
      assert.ok(document.includes('"' + field + '"'), host + ' ' + field)
    }
    assert.doesNotMatch(document, /<html|<script|StaticView\(/)
  }
})

test('the standard desktop shell can be customized without choosing a layout', () => {
  const controller = read('desktop/ui/web/ui.js')
  const settings = controller.split('function settings(data) {')[1].split('function review() {')[0]
  assert.doesNotMatch(settings, /arrangement|send\(['"]layout['"]|タブとウ[ィイ]ンドウ/)
  assert.doesNotMatch(source, /「タブとウ[ィイ]ンドウ」/)
  for (const action of ['編集用フォルダ', 'プレビュー', '読み込む', '書き出す']) {
    assert.ok(settings.includes("control('" + action + "'"))
    assert.ok(source.includes('「' + action + '」'))
  }
  for (const file of ['shell/layout.html', 'shell/style.css']) {
    assert.ok(source.includes(file))
    assert.ok(read(templates + file).length > 0)
  }
  assert.ok(source.includes('`desktop/ui/examples/`'))
  for (const id of ['horizontal', 'compact', 'classic']) {
    assert.ok(source.includes('`' + id + '.css`'))
    const css = read('desktop/ui/examples/' + id + '.css')
    assert.ok(css.includes('--window-titlebar: ' + (id === 'classic' ? 'separate' : 'unified')))
    assert.ok(css.includes('var(--window-left)') && css.includes('var(--window-right)'))
  }
  const standard = read(templates + 'shell/style.css')
  assert.ok(standard.includes('"navigation navigation" "tabs content"'))
  assert.ok(standard.includes('clamp(176px, 18vw, 248px)'))
  assert.ok(read('desktop/ui/examples/compact.css').includes('(min-width: 1100px)'))
})

test('the standard template groups all four tab actions outside navigation', () => {
  const html = read(templates + 'shell/layout.html')
  const slotsIn = fragment => [...fragment.matchAll(/data-ui="(\w+)"/g)].map(match => match[1])
  const actions = ['newTab', 'agent', 'directory', 'settings']
  const group = html.match(/<div class="tabActions">([\s\S]*?)<\/section>/)[1]
  assert.deepEqual(slotsIn(group), actions)
  const nav = html.match(/<nav class="navigation">([\s\S]*?)<\/nav>/)[1]
  assert.ok(slotsIn(nav).includes('address'))
  assert.ok(!slotsIn(nav).some(id => actions.includes(id)))
  const snippet = source.match(/<section class="collection">([\s\S]*?)<\/section>/)[1]
  assert.deepEqual(slotsIn(snippet), ['tabCollection', ...actions])
})

test('the three mode choices and both editable palettes match the documented defaults', () => {
  const controller = read('desktop/ui/web/ui.js')
  const store = read('desktop/ui/src/store.rs')
  assert.match(store, /enum Appearance \{\s*#\[default\]\s*System,/)
  for (const [id, name] of [['system', 'システム'], ['dark', 'ナイトモード'], ['light', 'ライトモード']]) {
    assert.ok(controller.includes(id + ":'" + name + "'"))
    assert.ok(source.includes(name) && source.includes('`' + id + '`'))
  }
  const colors = css => [...css.matchAll(/--(accent|surface|text): (#[\da-f]{6});/g)].map(m => m[0])
  const standard = colors(read(templates + 'palette.css'))
  assert.equal(standard.length, 6)
  const dual = source.split('### 表示モードと配色')[1].split('## デザインを変更する')[0]
  assert.deepEqual(colors(dual), standard)
  for (const theme of ['light', 'dark']) assert.ok(dual.includes(':root[data-theme="' + theme + '"]'))
})

test('host capabilities and stable IDs drive actions regardless of styling', () => {
  const script = read('desktop/ui/web/ui.js')
  assert.doesNotMatch(script, /\.platform\s*[!=]=|(?:closest|matches)\(['"]\./)
  assert.match(script, /html\.dataset\.platform = next\.platform/)
  for (const feature of ['nativeCaption', 'launcherColors', 'trackMoveClicks']) {
    assert.ok(script.includes('state.features.' + feature))
    assert.ok(read('desktop/ui/src/host.rs').includes('"' + feature + '"'))
  }
  for (const host of ['desktop/host/window.cc', 'macOS/Sources/GargantuaApp/DesktopSnapshot.swift']) {
    assert.ok(read(host).includes('"openOnDoubleClick"'), host)
  }
})
