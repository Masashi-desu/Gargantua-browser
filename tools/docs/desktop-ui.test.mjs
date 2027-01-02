import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync, readdirSync } from 'node:fs'
import { dark, light } from './diagrams.mjs'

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

test('the preview names every public component', () => {
  const script = read('desktop/ui/web/ui.js')
  const catalog = script.split('const componentNames = {')[1].split('};')[0]
  const labels = [...catalog.matchAll(/(\w+):'[^']+'/g)].map(match => match[1])
  const roles = source.split('### 編集できる部品\n')[1].split('\n\nHTML')[0]
    .split('\n').filter(line => line.startsWith('| `'))
  const components = roles.flatMap(row => names(row.split('|').slice(2).join(' ')))
  assert.deepEqual(labels.sort(), [...new Set(components)].sort())
  const screens = script.split('const reviewScreens = [')[1].split('];')[0]
  assert.ok(screens.includes("['components','コンポーネント']"))
  for (const [, name] of screens.matchAll(/\['\w+','([^']+)'\]/g)) {
    assert.ok(source.includes('「' + name + '」'), name)
  }
})

test('one preview uses the current settings and working files require explicit menu import', () => {
  const script = read('desktop/ui/web/ui.js')
  assert.equal(script.match(/button\('プレビュー'/g)?.length, 1)
  assert.doesNotMatch(script, /色を確認|編集内容をプレビュー|importDraft/)
  assert.ok(script.includes("send('preview', value === initial ? {} : {value})"))
  const menu = read('desktop/ui/src/host/window.rs')
  assert.ok(menu.includes('"importDraft", "編集用フォルダから読み込む"'))
  assert.ok(source.includes('「編集用フォルダから読み込む」'))
})

test('each UI document has a restricted bridge, including the interactive gallery and its separate toolbar', () => {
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

test('the settings overview documents each host route once in the correct scope and category', () => {
  const rows = source.split('| 対象 | 分類 | 項目 | macOS | Windows・Linux |\n')[1]
    .split('\n\n')[0].split('\n').slice(1)
  const mac = read('macOS/Sources/GargantuaCore/GargantuaInternalURL.swift')
    .split('public enum InternalSettingsPage:')[1].split('}')[0]
  assert.match(read('macOS/Sources/GargantuaApp/DesktopSnapshot.swift'), /"sections": InternalSettingsPage\.allCases\.map/)
  const desktop = read('desktop/host/window.cc').split('kSettingsSections[] = {')[1].split('};')[0]
  const listed = [...desktop.matchAll(/\{"([^"]+)",[^}]+\}/g)].filter(match => !match[0].includes('false'))
  const script = read('desktop/ui/web/ui.js')
  const menu = script.split('const settingsCategories = [')[1].split('\n  ];')[0]
  const global = new Set([...script.split('const globalSettings = new Set([')[1].split(']')[0]
    .matchAll(/'(\w+)'/g)].map(match => match[1]))
  const entries = [...menu.matchAll(/\['\w+','([^']+)',\[([\s\S]*?)\]\]/g)].flatMap(([,category,items]) =>
    [...items.matchAll(/\['(\w+)',/g)].map(([,id]) => [category,id]))
  const scoped = ['プロフィール', 'グローバル'].flatMap(scope => entries
    .filter(([,id]) => global.has(id) === (scope === 'グローバル'))
    .map(([category,id]) => [scope,category,id]))
  assert.deepEqual([...global].sort(), ['automation','editor','files','packages','profiles','providers','routing','sync'])
  const verify = (routes, column) => {
    const documented = rows.flatMap(row => {
      const cells = row.split('|')
      const id = cells[column].match(/`\/(\w+)`/)?.[1]
      return id ? [[cells[1].trim(), cells[2].trim(), id]] : []
    })
    assert.deepEqual(documented.map(([,,id]) => id).sort(), [...routes].sort())
    assert.deepEqual(scoped.filter(([,,id]) => routes.includes(id)), documented)
  }
  verify([...mac.matchAll(/case (\w+)/g)].map(match => match[1]), 4)
  verify(listed.map(match => match[1]), 5)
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
  for (const key of ['data-page', 'data-scope', 'data-group', 'data-profile-row', 'data-control', 'aria-checked']) {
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
  const changes = read(templates + 'settings/layout.html').match(/<section class="designChanges">([\s\S]*?)<\/section>/)[1]
  assert.deepEqual([...changes.matchAll(/data-ui="(\w+)"/g)].map(m => m[1]), ['designs', 'recovery'])
  for (const action of ['編集用フォルダ', 'プレビュー', 'デザインを読み込む', '書き出す', '直前のデザインを確認', '標準に戻す']) {
    assert.ok(settings.includes("control('" + action + "'") || settings.includes("button('" + action + "'"))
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

test('the standard template separates tab visibility, opening and the four targets', () => {
  const html = read(templates + 'shell/layout.html')
  const slotsIn = fragment => [...fragment.matchAll(/data-ui="(\w+)"/g)].map(match => match[1])
  const actions = ['newTab', 'agent', 'directory', 'settings']
  const group = html.match(/<div class="tabActions">([\s\S]*?)<\/section>/)[1]
  assert.deepEqual(slotsIn(group), ['openTab', ...actions])
  const nav = html.match(/<nav class="navigation">([\s\S]*?)<\/nav>/)[1]
  assert.deepEqual(slotsIn(nav), ['toggleTabs','back','forward','reload','address','engine','profile'])
  const css = read(templates + 'shell/style.css')
  assert.ok(css.includes('[data-tabs-hidden="true"]'))
  for (const state of ['data-tabs-hidden', 'data-tab-orientation']) {
    assert.ok(css.includes(state))
    assert.ok(read('desktop/ui/src/cli.rs').includes('"' + state + '"'))
    assert.ok(source.includes(state))
  }
  assert.ok(css.includes('var(--window-controls-left)'))
  assert.ok(source.includes('`--window-controls-left`'))
  const snippet = source.match(/<section class="collection">([\s\S]*?)<\/section>/)[1]
  assert.deepEqual(slotsIn(snippet), ['tabCollection','openTab', ...actions])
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
  const defaults = standard.map(rule => rule.match(/#[\da-f]{6}/)[0]).join(' ')
  assert.ok(controller.includes("['gargantua','ガルガンチュア','" + defaults + "']"))
  assert.ok(dual.includes('「テーマ」の初期値は「ガルガンチュア」'))
  for (const theme of ['light', 'dark']) assert.ok(dual.includes(':root[data-theme="' + theme + '"]'))
})

test('desktop and mobile default palettes match the documentation in both modes', () => {
  const mobile = [
    ['brand', 'accent', 'AccentColor'],
    ['paper', 'page', 'BrowserBackground'],
    ['text', 'text', 'BrowserText'],
    ['muted', 'muted', 'BrowserMuted'],
    ['panel', 'surface', 'BrowserPanel']
  ]
  for (const [mode, palette] of [['light', light], ['dark', dark]]) {
    const night = mode === 'dark'
    for (const file of [templates + 'palette.css', 'desktop/ui/web/base.css']) {
      const selector = night ? ':root[data-theme="dark"]' : ':root'
      const rules = read(file).split(selector + ' {')[1].split('}')[0]
      const colors = Object.fromEntries([...rules.matchAll(/--(accent|surface|text):\s*(#[\da-f]{6});/g)]
        .map(([, name, value]) => [name, value]))
      assert.deepEqual(colors, { accent: palette.brand, surface: palette.paper, text: palette.text }, file + ' ' + mode)
    }
    const values = 'android/app/src/main/res/' + (night ? 'values-night/' : 'values/')
    const styles = read(values + 'styles.xml')
    assert.match(styles, /name="android:colorAccent">@color\/accent</)
    assert.match(styles, /name="android:windowBackground">@color\/page</)
    const android = Object.fromEntries([...read(values + 'colors.xml').matchAll(/<color name="(\w+)">(#[\da-f]{6})</gi)]
      .map(([, name, value]) => [name, value.toLowerCase()]))
    for (const [token, resource, asset] of mobile) {
      assert.equal(android[resource], palette[token], 'Android ' + mode + ' ' + resource)

      const ios = JSON.parse(read('iOS/Sources/Assets.xcassets/' + asset + '.colorset/Contents.json'))
      const { color } = ios.colors.find(entry => (entry.appearances?.some(a => a.value === 'dark') ?? false) === night)
      const rgb = ['red', 'green', 'blue'].map(channel => Number(color.components[channel]))
      assert.deepEqual(rgb, palette[token].slice(1).match(/../g).map(hex => parseInt(hex, 16)), 'iOS ' + mode + ' ' + asset)
    }
  }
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
