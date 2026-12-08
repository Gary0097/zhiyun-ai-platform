import { createHash } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { appendFile, mkdir, readFile, writeFile } from 'node:fs/promises'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { download, releaseAsset, small } from './protocol.mjs'
import { authenticateRuntimeManifest, compareRuntimeVersions, runtimeMetadataNames, runtimePolicy } from './runtime-protocol.mjs'

const repository = 'Gary0097/zhiyun-ai-platform'
const day = 24 * 60 * 60 * 1000
const channelConfig = JSON.parse(await readFile(new URL('./channel.json', import.meta.url), 'utf8'))
const officeVersion = JSON.parse(await readFile(new URL('../../apps/zhizaoyunAIOS/product.json', import.meta.url), 'utf8')).version

// A publisher may renew its own expired metadata. Clients must always use their real clock.
export async function readRuntimeChannel(channel, { allowExpired = false, keys = channelConfig.publicKeys, fetcher = fetch } = {}) {
  if (!['pilot', 'stable'].includes(channel)) throw Error('Unknown runtime channel')
  const tag = 'aios-runtime-' + channel
  const response = await fetcher('https://api.github.com/repos/' + repository + '/releases/tags/' + tag, {
    headers: { Accept: 'application/vnd.github+json', 'User-Agent': 'AIOS-runtime-publisher' },
    signal: AbortSignal.timeout(30000)
  })
  if (response.status === 404) return null
  if (!response.ok) throw Error('Cannot read runtime channel: HTTP ' + response.status)
  const release = await response.json()
  if (release.draft || release.prerelease || release.tag_name !== tag) throw Error('Unexpected channel release')
  const url = name => releaseAsset(release, name, repository)
  const names = runtimeMetadataNames(release)
  const [raw, signature] = await Promise.all([small(url(names.manifest), 65536, fetcher), small(url(names.signature), 64, fetcher)])
  const issued = Date.parse(JSON.parse(raw.toString('utf8')).issuedAt)
  if (!Number.isFinite(issued) || issued > Date.now()) throw Error('Invalid channel issue time')
  const manifest = authenticateRuntimeManifest(raw, signature, keys, {
    channel, productVersion: officeVersion, now: allowExpired ? issued : Date.now()
  })
  if (names.sequence !== null && names.sequence !== manifest.componentSequence) throw Error('Channel pointer mismatches signed sequence')
  return {manifest, raw, signature, url: url(manifest.assets[0].name)}
}

export function rolloutPlan(candidate, pilot, stable, now = Date.now()) {
  if (stable) {
    const order = compareRuntimeVersions(candidate.version, stable.componentVersion)
    if (order < 0) return {action: 'idle', reason: 'Stable channel already newer'}
    if (order === 0) {
      if (stable.sourceCommit !== candidate.commit) throw Error('Upstream changed an already accepted tag')
      if (Date.parse(stable.expiresAt) - now > 7 * day) return {action: 'idle', reason: 'Stable is current'}
      return {action: 'renew', digest: stable.assets[0].sha256}
    }
  }
  if (!pilot || compareRuntimeVersions(candidate.version, pilot.componentVersion) > 0) return {action: 'qualify'}
  if (pilot.componentVersion !== candidate.version) return {action: 'idle', reason: 'Awaiting a new eligible candidate'}
  if (pilot.sourceCommit !== candidate.commit) throw Error('Upstream source changed after pilot qualification')
  const previous = stable?.componentVersion ?? runtimePolicy.minVersion
  const sameMinor = previous.split('.').slice(0, 2).join('.') === candidate.version.split('.').slice(0, 2).join('.')
  const observe = sameMinor ? day : 3 * day
  if (now - Date.parse(pilot.issuedAt) < observe) return {action: 'idle', reason: 'Pilot observation in progress'}
  return {action: 'promote', digest: pilot.assets[0].sha256}
}

async function main() {
  const [command, version, commit, arg, destination, digest] = process.argv.slice(2)
  if (command === 'plan') {
    const [pilot, stable] = await Promise.all([readRuntimeChannel('pilot', {allowExpired:true}), readRuntimeChannel('stable', {allowExpired:true})])
    const result = rolloutPlan({version, commit}, pilot?.manifest, stable?.manifest)
    console.log(JSON.stringify(result))
    if (process.env.GITHUB_OUTPUT) await appendFile(process.env.GITHUB_OUTPUT,
      'action=' + result.action + '\ndigest=' + (result.digest ?? '') + '\n')
    return
  }
  if (command === 'fetch-verified') {
    const snapshot = await readRuntimeChannel(arg, {allowExpired:true})
    const manifest = snapshot?.manifest
    if (!manifest || manifest.componentVersion !== version || manifest.sourceCommit !== commit ||
        manifest.assets[0].sha256 !== digest) throw Error('Channel changed after rollout planning')
    await mkdir(destination, {recursive: true})
    await download(snapshot.url, manifest.assets[0], join(destination, manifest.assets[0].name))
    await writeFile(join(destination, 'verified-channel.json'), JSON.stringify(manifest))
    return
  }
  if (command === 'verify-bytes') {
    const hash = createHash('sha256')
    for await (const chunk of createReadStream(arg)) hash.update(chunk)
    if (!destination || hash.digest('hex') !== destination) throw Error('Qualified component digest mismatch')
    return
  }
  throw Error('Expected plan, fetch-verified or verify-bytes')
}
if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(e => { console.error(e.message); process.exitCode = 1 })
}
