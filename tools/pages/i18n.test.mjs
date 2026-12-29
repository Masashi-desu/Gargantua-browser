import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { pageLanguage, translations } from '../../pages/i18n.js'

const html = readFileSync(new URL('../../pages/index.html', import.meta.url), 'utf8')

test('the device locale selects the base language, with English as the fallback', () => {
  for (const locale of ['ja', 'ja-JP', 'JA_jp']) assert.equal(pageLanguage(locale), 'ja')
  for (const locale of ['en', 'en-GB', 'fr-FR', 'zh-Hant', '', undefined]) {
    assert.equal(pageLanguage(locale), 'en')
  }
})

test('a supported footer choice overrides the device language', () => {
  assert.equal(pageLanguage('ja-JP', 'en'), 'en')
  assert.equal(pageLanguage('en-US', 'ja'), 'ja')
  assert.equal(pageLanguage('ja-JP', 'fr'), 'ja')
  assert.equal(pageLanguage('ja-JP', 'constructor'), 'ja')
})

test('the footer offers English and every translated language', () => {
  assert.match(html, /<html lang="en">/)
  const picker = html.match(/<footer\b[\s\S]*?<select id="language"[^>]*>([\s\S]*?)<\/select>/)[1]
  const choices = [...picker.matchAll(/<option\b[^>]*value="([^"]+)"/g)].map(m => m[1])
  assert.deepEqual(choices.sort(), ['en', ...Object.keys(translations)].sort())
  assert.match(picker, />日本語<\/option>/)
  assert.match(picker, />English<\/option>/)
})

test('translations cover page text, metadata and accessible names and preserve line breaks', () => {
  const keys = new Set([...html.matchAll(/\bdata-i18n(?:-aria-label|-content)?="([^"]+)"/g)].map(m => m[1]))
  const text = /<([a-z0-9]+)\b[^>]*\bdata-i18n="([^"]+)"[^>]*>([\s\S]*?)<\/\1>/g
  for (const messages of Object.values(translations)) {
    assert.deepEqual(new Set(Object.keys(messages)), keys)
    for (const key of keys) assert.ok(messages[key].trim(), key)
    for (const [, , key, body] of html.matchAll(text)) {
      assert.equal(messages[key].split('\n').length, body.split('<br>').length, key)
    }
  }
})
