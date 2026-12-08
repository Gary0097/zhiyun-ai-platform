// An export is an exact signed online release in the layout the offline reader expects.
import { createHash } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { lstat, mkdtemp, readFile, realpath, rename, rm, writeFile } from 'node:fs/promises'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { download } from './protocol.mjs'
import { readRuntimeChannel } from './rollout-runtime.mjs'

async function existing(path) {
  try { return await lstat(path) } catch (e) { if (e.code !== 'ENOENT') throw e }
}

async function matchesExport(path, release) {
  const folder = await existing(path)
  if (!folder) return false
  if (!folder.isDirectory() || folder.isSymbolicLink()) throw Error('导出目标已存在且不是普通目录')
  const asset = release.manifest.assets[0]
  for (const [name, bytes] of [['aios-runtime.json',release.raw], ['aios-runtime.sig',release.signature]]) {
    const target = join(path, name)
    const st = await existing(target)
    if (!st?.isFile() || st.size !== bytes.length || !(await readFile(target)).equals(bytes)) throw Error('目标目录已有不同内容，请选择其他位置')
  }
  const file = join(path, asset.name), st = await existing(file)
  if (!st?.isFile() || st.size !== asset.size) throw Error('已有导出的组件大小不符')
  const hash = createHash('sha256')
  for await (const chunk of createReadStream(file)) hash.update(chunk)
  if (hash.digest('hex') !== asset.sha256) throw Error('已有导出的组件摘要不符')
  return true
}

export async function exportUsb(channel, parent, options = {}) {
  const directory = await realpath(parent)
  if (!(await lstat(directory)).isDirectory()) throw Error('请选择现有 U 盘或其他目标目录')
  const release = await readRuntimeChannel(channel, { keys: options.keys, fetcher: options.fetcher })
  if (!release) throw Error('所选渠道尚未发布内核组件')
  const m = release.manifest, asset = m.assets[0]
  const target = join(directory, `AIOS-${channel}-${m.componentVersion}-${m.componentSequence}`)
  if (await matchesExport(target, release)) return target
  // Staging and final destination share a filesystem, including when exporting directly to removable media.
  const stage = await mkdtemp(join(directory, '.aios-export-'))
  try {
    await download(release.url, asset, join(stage, asset.name), options.fetcher)
    await writeFile(join(stage, 'aios-runtime.sig'), release.signature, { flag:'wx' })
    await writeFile(join(stage, 'aios-runtime.json'), release.raw, { flag:'wx' })
    if (Date.parse(m.expiresAt) <= Date.now()) throw Error('下载期间清单已过期，请重新检查渠道')
    if (await matchesExport(target, release)) return target
    try { await rename(stage, target) } catch (err) {
      // Concurrent identical exports can finish in either order.
      if (!await matchesExport(target, release)) throw err
    }
    return target
  } finally { await rm(stage, { recursive:true, force:true }) }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const [channel, parent, ...extra] = process.argv.slice(2)
    if (!parent || extra.length) throw Error('用法：export-usb.mjs stable|pilot 导出目标目录')
    console.log(await exportUsb(channel, parent))
  } catch (e) { console.error(e.message); process.exitCode = 1 }
}
