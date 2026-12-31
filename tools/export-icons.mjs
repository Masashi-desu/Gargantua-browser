import { execFileSync } from 'node:child_process'
import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import sharp from 'sharp'
import { box, file, grid, mark, path, save, strokeWidth, tile } from './icon-art.mjs'

// Same artwork on all clients. Respect the vendor files' clear space,
// especially the full Blossom canvas. No recoloring or network at runtime.
const appleIcons = 'macOS/Sources/GargantuaSync/ProviderIcons'
for (const theme of ['light', 'dark']) {
  const drawable = 'android/app/src/main/res/drawable' + (theme === 'dark' ? '-night' : '') + '-nodpi'
  for (const dir of [appleIcons, drawable]) {
    if (!process.argv.includes('--check')) await mkdir(file(dir), { recursive: true })
  }
  for (const id of ['codex', 'grok', 'opencode', 'groq', 'openrouter', 'google']) {
    const symbol = { groq: 'lightning', google: 'chip' }[id]
    const source = symbol ?? id + '_' + theme
    const inset = id === 'codex' ? 0 : 32
    const vertical = id === "opencode" ? 24 : inset
    const size = 128 - inset * 2
    const background = '#00000000'
    const png = await sharp(file('design/providers/' + source + '.svg'), { density: 432 })
      .resize(size, 128 - 2 * vertical, { fit: 'contain', background })
      .extend({ top: vertical, right: inset, bottom: vertical, left: inset, background })
      .png({ compressionLevel: 9 }).toBuffer()
    await save(appleIcons + '/' + id + '_' + theme + '.png', png)
    // Android and CEF also use the neutral chip for unbranded connections.
    const asset = symbol === 'chip' ? 'chip' : id
    if (theme === 'light' || !symbol) await save(drawable + '/provider_' + asset + '.png', png)
    if (theme === 'light') await save('desktop/assets/provider_' + asset + '.png', png)
  }
}

await save('desktop/assets/gargantua.svg', tile(512))

const assets = 'iOS/Sources/Assets.xcassets'
await save(assets + '/GargantuaMark.imageset/GargantuaMark.svg',
  `<svg xmlns="http://www.w3.org/2000/svg" ${box} width="${grid}" height="${grid}">${mark('#000', strokeWidth)}</svg>\n`)
// The adaptive launcher foreground must fit the central 66 dp of the 108 dp layer.
await save('android/app/src/main/res/drawable/orbit.xml', `<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp" android:height="108dp" android:viewportWidth="${grid}" android:viewportHeight="${grid}">
    <group android:scaleX="0.48" android:scaleY="0.48" android:pivotX="${grid / 2}" android:pivotY="${grid / 2}">
        <path android:fillColor="#FFFFFF" android:strokeColor="#FFFFFF" android:strokeWidth="${strokeWidth}" android:strokeLineJoin="round"
              android:pathData="${path}" />
    </group>
</vector>
`)

function png(size, inset = 0, opaque = false) {
  const art = sharp(Buffer.from(tile(size, inset, !opaque)), { density: 216 }).resize(size)
  return (opaque ? art.removeAlpha() : art).png({ compressionLevel: 9 }).toBuffer()
}
await save(assets + '/AppIcon.appiconset/Gargantua.png', await png(1024, 0, true))

// Windows ICO directory followed by the same PNGs used by the CEF windows.
const sizes = [16, 20, 24, 32, 40, 48, 64, 96, 128, 256]
const images = await Promise.all(sizes.map(size => png(size)))
await save('desktop/assets/titlebar.png', images[0])
await save('desktop/assets/gargantua.png', images[sizes.indexOf(128)])
const directory = Buffer.alloc(6 + 16 * sizes.length)
directory.writeUInt16LE(1, 2)
directory.writeUInt16LE(sizes.length, 4)
let offset = directory.length
images.forEach((image, i) => {
  const entry = 6 + 16 * i
  directory[entry] = directory[entry + 1] = sizes[i] % 256
  directory.writeUInt16LE(1, entry + 4)
  directory.writeUInt16LE(32, entry + 6)
  directory.writeUInt32LE(image.length, entry + 8)
  directory.writeUInt32LE(offset, entry + 12)
  offset += image.length
})
await save('desktop/windows/gargantua.ico', Buffer.concat([directory, ...images]))

// Let iconutil encode the 16 and 32 px variants in macOS's native format.
if (process.platform === 'darwin') {
  const dir = await mkdtemp(join(tmpdir(), 'gargantua-'))
  try {
    const set = join(dir, 'Gargantua.iconset')
    const icns = join(dir, 'Gargantua.icns')
    await mkdir(set)
    for (const size of [16, 32, 128, 256, 512]) {
      for (const scale of [1, 2]) {
        const name = `icon_${size}x${size}${scale === 2 ? '@2x' : ''}.png`
        await writeFile(join(set, name), await png(size * scale, 1000 * 100 / 1024))
      }
    }
    execFileSync('iconutil', ['-c', 'icns', '-o', icns, set])
    await save('macOS/Sources/GargantuaApp/Resources/Gargantua.icns', await readFile(icns))
  } finally {
    await rm(dir, { recursive: true, force: true })
  }
} else {
  console.warn('Skipping Gargantua.icns. Run on macOS to include the Mac app icon.')
}
