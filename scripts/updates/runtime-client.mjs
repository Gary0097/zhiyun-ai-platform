// The installed product and each runtime component advance independently.
import { createHash, randomUUID } from 'node:crypto'
import { spawnSync } from 'node:child_process'
import { createReadStream, createWriteStream, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { copyFile, rename } from 'node:fs/promises'
import { dirname, join, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { pipeline } from 'node:stream/promises'
import { Transform } from 'node:stream'
import { small, config } from './protocol.mjs'
import { authenticateRuntimeManifest, compareRuntimeVersions, runtimeMetadataNames } from './runtime-protocol.mjs'

const rootDir = resolve(dirname(fileURLToPath(import.meta.url)), '../..')
const metadataName = 'aios-runtime.json'
const signatureName = 'aios-runtime.sig'
const channels = new Set(['stable', 'pilot'])
const json = path => JSON.parse(readFileSync(path, 'utf8').replace(/^\uFEFF/, ''))
const runtimeDir = root => join(root, 'apps', 'zhizaoyunAIOS', 'runtime')

function settings(root) {
  return config(join(root, 'scripts', 'updates', 'channel.json'))
}

function checkedPath(root, ...parts) {
  const base = realpathSync(root)
  const path = resolve(base, ...parts)
  if (!path.startsWith(base + sep)) throw Error('Update staging is outside installation')
  for (let item = path; item !== base; item = dirname(item)) {
    // lstat also detects dangling links which existsSync treats as absent.
    const stat = lstatSync(item, { throwIfNoEntry: false })
    if (stat?.isSymbolicLink() || (stat && realpathSync(item).toLowerCase() !== item.toLowerCase())) {
      throw Error('Unexpected redirected update path: ' + relative(base, item))
    }
  }
  return path
}

function verifyEnvelope(root, raw, sig, channel, now) {
  if (!channels.has(channel)) throw Error('Unknown runtime channel')
  const { publicKeys } = settings(root)
  const product = json(join(root, 'apps/zhizaoyunAIOS/product.json'))
  return authenticateRuntimeManifest(raw, sig, publicKeys, { channel, productVersion: product.version, now })
}

function bounded(path, limit) {
  if (!statSync(path).isFile() || statSync(path).size > limit) throw Error('Invalid component metadata file')
  return readFileSync(path)
}

export function readInstalledRuntime(root) {
  const receiptFile = checkedPath(root, 'apps', 'zhizaoyunAIOS', 'runtime', 'active-runtime.json')
  if (!existsSync(receiptFile)) {
    return { version: json(join(root, 'apps/zhizaoyunAIOS/qwenpaw.lock.json')).version, componentSequence: 0 }
  }
  const receipt = JSON.parse(bounded(receiptFile, 2*1024*1024))
  const installedAt = Date.parse(receipt.installedAt)
  if (!Number.isFinite(installedAt) || installedAt > Date.now()+60_000) throw Error('Invalid installed runtime timestamp')
  // Expiration controls installation time. An offline site can keep using its
  // previously verified runtime after the release metadata expires.
  const signed = verifyEnvelope(root, Buffer.from(receipt.manifest, 'base64'),
    Buffer.from(receipt.signature, 'base64'), receipt.channel, installedAt)
  const asset = signed.assets.find(a => a.platform === 'win32' && a.arch === 'x64')
  if (!asset || signed.componentVersion !== receipt.version || signed.componentSequence !== receipt.componentSequence ||
      asset.sha256 !== receipt.sha256 || asset.size !== receipt.size) throw Error('Installed runtime receipt disagrees with signed component')
  return receipt
}

export async function discover(root, { channel = 'stable', bundleDirectory, fetcher = fetch } = {}) {
  if (!channels.has(channel)) throw Error('Unsupported runtime channel')
  const repository = settings(root).repository
  const feed = 'https://github.com/' + repository + '/releases/download/aios-runtime-' + channel + '/'
  const source = bundleDirectory ? realpathSync(bundleDirectory) : undefined
  let names = {manifest:metadataName, signature:signatureName, sequence:null}
  if (!source) {
    const tag = 'aios-runtime-' + channel
    const release = JSON.parse(await small('https://api.github.com/repos/' + repository + '/releases/tags/' + tag, 1024*1024, fetcher))
    if (release.tag_name !== tag || release.draft || release.prerelease) throw Error('Invalid component release channel')
    names = runtimeMetadataNames(release)
  }
  const [raw, sig] = source
    ? [bounded(join(source, metadataName), 65536), bounded(join(source, signatureName), 64)]
    : await Promise.all([small(feed + names.manifest, 65536, fetcher), small(feed + names.signature, 64, fetcher)])
  return componentState(root, raw, sig, channel, names.sequence, feed, source)
}

function componentState(root, raw, sig, channel, pointer=null, feed, source) {
  const manifest = verifyEnvelope(root, raw, sig, channel, Date.now())
  if (pointer !== null && pointer !== manifest.componentSequence) throw Error('Signed runtime sequence differs from channel pointer')
  const asset = manifest.assets.find(a => a.platform === 'win32' && a.arch === 'x64')
  if (!asset) throw Error('No Windows x64 runtime in signed manifest')
  const current = readInstalledRuntime(root)
  const version = manifest.componentVersion
  const sequence = manifest.componentSequence
  const delta = compareRuntimeVersions(version, current.version)
  if (sequence === current.componentSequence && (asset.sha256 !== current.sha256 || delta !== 0)) {
    throw Error('Previously installed sequence reused with different contents')
  }
  if (sequence < current.componentSequence || delta < 0) throw Error('Runtime feed is older than the installed component')
  const available = sequence > current.componentSequence && (delta > 0 || asset.sha256 !== current.sha256)
  return { available, current: current.version, version, componentSequence: sequence, channel,
    raw, sig, asset, feed, source }
}

async function hashFile(path) {
  const h = createHash('sha256')
  for await (const chunk of createReadStream(path)) h.update(chunk)
  return h.digest('hex')
}

export async function acquire(root, release, fetcher = fetch) {
  const { asset, source, feed } = release
  const cache = checkedPath(root, '.aios-updates', 'runtime-downloads')
  mkdirSync(cache, { recursive:true })
  const path = checkedPath(root, '.aios-updates', 'runtime-downloads', asset.sha256 + '.zip')
  if (existsSync(path) && statSync(path).size === asset.size && await hashFile(path) === asset.sha256) return path
  const tmp = path + '.' + randomUUID() + '.part'
  try {
    if (source) {
      const original = join(source, asset.name)
      if (statSync(original).size !== asset.size) throw Error('USB runtime component size mismatch')
      await copyFile(original, tmp)
    } else {
      const response = await fetcher(feed+asset.name, { signal: AbortSignal.timeout(60*60*1000) })
      if (!response.ok || !response.body) throw Error('Unable to download runtime component, HTTP ' + response.status)
      let size = 0
      const limit = new Transform({ transform(chunk, encoding, next) {
        size += chunk.length
        next(size > asset.size ? Error('Downloaded component exceeds signed size') : null, chunk)
      } })
      await pipeline(response.body, limit, createWriteStream(tmp, { flags:'wx', mode:0o600 }))
    }
    if (statSync(tmp).size !== asset.size || await hashFile(tmp) !== asset.sha256) throw Error('Runtime component digest mismatch')
    await rename(tmp, path)
  } finally { rmSync(tmp, { force:true }) }
  return path
}

function readyPath(root, channel) {
  if (!channels.has(channel)) throw Error('Unsupported runtime channel')
  return checkedPath(root,'.aios-updates','runtime-ready-' + channel + '.json')
}

export async function stageComponent(root, release, fetcher=fetch) {
  const archive = await acquire(root,release,fetcher)
  const path = readyPath(root,release.channel)
  const tmp = path + '.' + randomUUID() + '.tmp'
  writeFileSync(tmp,JSON.stringify({manifest:release.raw.toString('base64'),signature:release.sig.toString('base64')}), {flag:'wx',mode:0o600})
  try { await rename(tmp,path) } finally { rmSync(tmp,{force:true}) }
  return archive
}

export async function readStagedComponent(root, channel) {
  const ready = readyPath(root,channel)
  if (!existsSync(ready)) return null
  const saved = JSON.parse(bounded(ready,128*1024))
  const release = componentState(root,Buffer.from(saved.manifest,'base64'),Buffer.from(saved.signature,'base64'),channel)
  const archive = checkedPath(root,'.aios-updates','runtime-downloads',release.asset.sha256+'.zip')
  if (statSync(archive).size !== release.asset.size || await hashFile(archive) !== release.asset.sha256) throw Error('Cached component digest mismatch')
  return {release,archive}
}

class FeedUnreachable extends Error {}

export async function scheduledRelease(root, channel, fetcher = fetch) {
  // A network failure can leave an office site offline through the maintenance
  // window. An explicit server response or invalid signature must still surface.
  const remote = async (...args) => {
    try { return await fetcher(...args) }
    catch (error) {
      // Once the server supplies a channel pointer, do not pass over a release
      // it identifies just because its metadata cannot be downloaded.
      if (!args[0].startsWith('https://api.github.com/')) throw error
      throw new FeedUnreachable('Component feed unreachable: ' + error.message)
    }
  }
  try {
    return { release: await discover(root, { channel, fetcher: remote }), fromCache: false }
  } catch (error) {
    if (!(error instanceof FeedUnreachable)) throw error
    const staged = await readStagedComponent(root, channel)
    if (!staged) throw error
    return { release: staged.release, fromCache: true }
  }
}

function basePython(root) {
  // Use the packaged base interpreter, outside both replaceable virtualenvs.
  const managed = checkedPath(root, 'apps/zhizaoyunAIOS/runtime/cache/python')
  const choices = readdirSync(managed, { withFileTypes:true }).filter(e=>e.isDirectory() && /^cpython-3\.12\.[\d]+-windows-x86_64-(none|msvc)$/.test(e.name))
  const name = choices.sort((a,b)=>b.name.localeCompare(a.name, 'en', {numeric:true})).find(e=>existsSync(join(managed,e.name,'python.exe')))
  if (!name) throw Error('No managed Windows CPython 3.12 x64 interpreter available for update')
  return checkedPath(root, 'apps/zhizaoyunAIOS/runtime/cache/python', name.name, 'python.exe')
}

function invokeTransaction(root,args) {
  const p = spawnSync(basePython(root), ['-I',join(root,'scripts/updates/runtime-transaction.py'),...args], {
    cwd:root, stdio:'inherit', windowsHide:true,
  })
  if (p.error || p.status !== 0) throw p.error || Error('Runtime transaction failed (' + p.status + ')')
}

async function main() {
  const [op='check', channel='stable', dir] = process.argv.slice(2)
  if (op === 'expected-version') { console.log(readInstalledRuntime(rootDir).version); return }
  if (!['check','download','scheduled-download','apply-cached','recover'].includes(op)) throw Error('Unknown runtime update operation')
  if ((op==='recover' || op==='apply-cached') && (process.platform !== 'win32' || process.arch !== 'x64' || !process.env.AIOS_RUNTIME_UPDATE_MUTEX)) {
    throw Error('Start Windows updates using runtime-update.ps1')
  }
  if (op === 'recover') { invokeTransaction(rootDir,['recover',rootDir]); return }
  const cached = op==='apply-cached' ? await readStagedComponent(rootDir,channel) : null
  if (op==='apply-cached' && !cached) { console.log(JSON.stringify({available:false})); return }
  const scheduled = op === 'scheduled-download' ? await scheduledRelease(rootDir, channel) : null
  const release = cached?.release ?? scheduled?.release ?? await discover(rootDir,{ channel, bundleDirectory:dir })
  const {available,current,version,componentSequence,asset} = release
  const status = {available,current,version,componentSequence,channel,bytes:asset.size}
  if (!available && cached) rmSync(readyPath(rootDir,channel), {force:true})
  if (op === 'check' || !available) { console.log(JSON.stringify(status)); return }
  if (op === 'download' || scheduled) {
    if (!scheduled?.fromCache) await stageComponent(rootDir,release)
    console.log(JSON.stringify({...status, fromCache: scheduled?.fromCache ?? false}))
    return
  }
  const archive = cached.archive
  const receipt = {version,componentSequence,channel,sha256:asset.sha256,size:asset.size,
    manifest:release.raw.toString('base64'),signature:release.sig.toString('base64'),installedAt:new Date().toISOString()}
  const receiptPath = checkedPath(rootDir, '.aios-updates', 'runtime-downloads', randomUUID()+'.json')
  writeFileSync(receiptPath,JSON.stringify(receipt),{flag:'wx',mode:0o600})
  try { invokeTransaction(rootDir,['install',rootDir,archive,receiptPath]) }
  finally { rmSync(receiptPath,{force:true}) }
  if (readInstalledRuntime(rootDir).version !== version) throw Error('Post-install receipt validation failed')
  rmSync(readyPath(rootDir,channel),{force:true})
  console.log(JSON.stringify({...status,installed:true}))
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { await main() } catch (err) { console.error(err.message); process.exitCode = 1 }
}
