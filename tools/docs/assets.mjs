// Both the standalone viewer and the Pages build expose this exact set of files.
export const assets = new Map()
function asset(path, file = '.' + path) {
  const type = path.endsWith('.svg') ? 'image/svg+xml'
    : path.endsWith('.js') ? 'text/javascript; charset=utf-8' : 'text/css; charset=utf-8'
  assets.set(path, { file: new URL(file, import.meta.url), type })
}
asset('/style.css')
asset('/ui.js')
asset('/logo.svg')
asset('/favicon.svg', '../../pages/favicon.svg')
for (const name of ['codex', 'grok', 'opencode', 'openrouter']) {
  for (const theme of ['dark', 'light']) {
    const path = '/providers/' + name + '_' + theme + '.svg'
    asset(path, '../../design' + path)
  }
}
asset('/providers/lightning.svg', '../../design/providers/lightning.svg')
asset('/providers/chip.svg', '../../design/providers/chip.svg')
