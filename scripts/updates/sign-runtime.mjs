import { createHash } from 'node:crypto'
import { createReadStream, lstatSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { config } from './protocol.mjs'
import { discoverRuntime } from './discover-runtime.mjs'
import { runtimeAssetName, runtimePolicy, signRuntimeManifest, upstreamRepository, validateRuntimeManifest } from './runtime-protocol.mjs'

export async function createRuntimeManifest(directory, { version, commit, sequence, channel, now = Date.now() }) {
  const name = runtimeAssetName(version)
  const path = join(directory, name)
  if (!lstatSync(path).isFile()) throw Error('缺少内核组件文件')
  const hash = createHash('sha256')
  let size = 0
  for await (const chunk of createReadStream(path)) { hash.update(chunk); size += chunk.length }
  const manifest = {
    schema: 2, product: 'zhiyun-ai-os', edition: 'office', component: 'qwenpaw', channel,
    componentVersion: version, componentSequence: sequence, compatibleProductRange: runtimePolicy.compatibleProductRange,
    upstreamRepository, sourceCommit: commit, issuedAt: new Date(now).toISOString(),
    expiresAt: new Date(Number(now) + 90 * 24 * 3600000).toISOString(),
    assets: [{ platform: 'win32', arch: 'x64', name, size, sha256: hash.digest('hex') }]
  }
  return validateRuntimeManifest(manifest, { channel, productVersion: runtimePolicy.compatibleProductRange.min, now })
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const [directory, version, commit, seq, channel, ...extra] = process.argv.slice(2)
    if (!channel || extra.length || !/^[1-9][0-9]*$/.test(seq)) throw Error('用法：sign-runtime.mjs 资产目录 版本 上游提交 组件序号 pilot|stable')
    // Recheck the official release and withdrawal state at signing time.
    const candidate = await discoverRuntime({ version })
    if (candidate.commit !== commit) throw Error('候选的准确提交与上游标签不一致')
    const manifest = await createRuntimeManifest(directory, { version, commit, sequence: Number(seq), channel })
    const raw = Buffer.from(JSON.stringify(manifest, null, 2) + '\n')
    const { publicKeys } = config(new URL('./channel.json', import.meta.url))
    const signature = signRuntimeManifest(raw, process.env.AIOS_UPDATE_PRIVATE_KEY || '', publicKeys)
    writeFileSync(join(directory, 'aios-runtime.json'), raw)
    writeFileSync(join(directory, 'aios-runtime.sig'), signature)
    console.log(`Signed ${channel} runtime ${version}, sequence ${seq}`)
  } catch (e) { console.error(e.message); process.exitCode = 1 }
}
