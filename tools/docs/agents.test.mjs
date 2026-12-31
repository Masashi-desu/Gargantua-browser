import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { catalog } from './catalog.mjs'

const read = path => readFileSync(new URL('../../' + path, import.meta.url), 'utf8')
const { pages } = catalog(fileURLToPath(new URL('../../docs/', import.meta.url)))
const agents = '/05-integrations/04-agents/'
const models = pages.get(agents + '01-models/')
const contract = pages.get('/02-bridges/').source.split('## エージェントの操作\n')[1].split('\n## ')[0]
const types = read('core/peers/src/harness.rs')

// Check the discriminants and field names shared with clients. Display names,
// behavior and consent requirements still need a review against the actual UI.
function capture(source, pattern) {
  const values = [...source.matchAll(pattern)].map(match => match[1])
  assert.ok(values.length, 'Expected a non-empty contract for ' + pattern)
  return values.sort()
}

const wireName = name => name[0].toLowerCase() + name.slice(1)

test('the agent bridge reference tracks the internal methods and wire actions', () => {
  const runtime = read('core/runtime/src/harness.rs')
  const methods = capture(runtime, /"(harness\.[\w.]+)"\s*(?:=>|\|)/g)
  assert.deepEqual(capture(contract, /^\| `(harness\.[\w.]+)` \|/gm), methods,
    'Update the internal methods in docs/02-bridges/README.md')

  const action = types.match(/pub enum Action\s*\{([\s\S]*?)^\}/m)[1]
  const kinds = capture(action, /^    ([A-Z]\w*)\s*[{,(]/gm).map(wireName).sort()
  assert.deepEqual(capture(contract, /^\| `(\w+)` \|/gm), kinds,
    'Update the request.action.kind table in docs/02-bridges/README.md')
  const inputs = new Map([...contract.matchAll(/^\| `(\w+)` \| ([^|]+) \|/gm)]
    .map(([, kind, fields]) => [kind, capture(fields, /`(\w+)`/g)]))
  for (const [, name, body] of action.matchAll(/^    (\w+)\s*\{([^}]*)\}/gm)) {
    const kind = wireName(name)
    assert.deepEqual(inputs.get(kind), capture(body, /\b(\w+):\s/g),
      'Update the inputs for ' + kind + ' in docs/02-bridges/README.md')
  }
})

test('the setup guide lists the operations accepted from the local UI', () => {
  const setup = read('core/peers/src/harness/host/setup.rs').match(/pub enum Setup\s*\{([\s\S]*?)^\}/m)[1]
  // Internal variants annotated with serde(skip) never come from the UI.
  const operations = capture(setup.replace(/#\[serde\(skip\)\]\s+\w+/g, ''), /^    (\w+)\s*[,({]/gm)
  const row = contract.split('\n').find(line => line.startsWith('| `harness.setup` |'))
  assert.deepEqual(capture(row, /`(\w+)`/g), operations.map(wireName).sort(),
    'Update harness.setup in docs/02-bridges/README.md')
})

test('each harness and native key form is documented under its own heading', () => {
  const provider = types.match(/impl Provider\s*\{([\s\S]*?)^\}/m)[1]
  const ids = capture(provider, /Self::\w+\s*=>\s*"(\w+)"/g)
  const settings = models.article.sections.map(s => s.id)
  const documented = [...contract.matchAll(/^\| \[.+?\]\(.+?01-models\/README\.md#([\w-]+)\) \| `(\w+)` \|/gm)]
  assert.deepEqual(documented.map(([, , id]) => id).sort(), ids, 'Update the CLI table in docs/02-bridges/README.md')
  for (const [, anchor, id] of documented) {
    assert.ok(settings.includes(anchor), 'Document the setup and model choices for ' + id)
  }
  const native = read('core/peers/src/harness/host/opencode.rs').match(/const SERVICES:[^=]+=\s*\[([^\]]+)\]/)[1]
  for (const connection of capture(native, /"([^"]+)"/g)) {
    const anchor = connection === 'google' ? 'google-ai-studio' : connection
    assert.ok(settings.includes(anchor), 'Document the OpenCode connection for ' + connection)
  }
})

test('the OpenCode guide covers provider consent, discovery and the CLI handoff', () => {
  for (const field of ['termsAccepted', 'integrations', 'acceptsKey', 'cliLogin', 'connections']) {
    assert.ok(contract.includes(field), 'Document ' + field + ' in the PC bridge contract')
  }
  const google = models.source.split('### Google AI Studio\n')[1].split('\n##')[0]
  for (const url of ['https://aistudio.google.com/apikey', 'https://developers.google.com/terms',
    'https://ai.google.dev/gemini-api/terms', 'https://ai.google.dev/gemini-api/docs/available-regions']) {
    assert.ok(google.includes(url), 'Keep the Google setup and terms link for ' + url)
  }
  for (const url of ['https://console.groq.com/docs/models', 'https://openrouter.ai/pricing',
    'https://ai.google.dev/gemini-api/docs/pricing']) {
    assert.ok(models.source.includes(url), 'Document model pricing for ' + url)
  }
  for (const feature of ['「接続先を追加」', '無料・有料', '`:free`', '/connect', '同意', '再確認', 'model.list']) {
    assert.ok(models.source.includes(feature), 'Update OpenCode instructions for ' + feature)
  }
})

test('the model example keeps same-name routes and provider fields distinct', () => {
  const examples = JSON.parse(models.source.match(/^```json\n([\s\S]+?)\n```$/m)[1])
  assert.ok(examples.length >= 2)
  assert.equal(new Set(examples.map(choice => choice.name)).size, 1)
  assert.equal(new Set(examples.map(choice => choice.id)).size, examples.length)
  assert.equal(new Set(examples.map(choice => choice.llmProvider.id)).size, examples.length)
  for (const { id, llmProvider, name } of examples) {
    assert.equal(id.split('/')[0], llmProvider.id)
    assert.ok(name && !name.includes('/') && !name.includes(llmProvider.name))
    assert.ok(models.source.includes('| ' + llmProvider.name + ' | ' + name + ' |'))
  }
})
