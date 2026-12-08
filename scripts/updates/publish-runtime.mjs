// Run only in the protected publisher job. Channel metadata is switched in one PATCH
// after every immutable payload and both pieces of signed metadata exist.
import { createHash } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { readFile, stat } from 'node:fs/promises'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { config } from './protocol.mjs'
import { authenticateRuntimeManifest, runtimeMetadataNames, runtimePolicy } from './runtime-protocol.mjs'

const repository = 'Gary0097/zhiyun-ai-platform'
const base = 'https://api.github.com/repos/' + repository
const agent = { 'User-Agent': 'AIOS-component-publisher' }

async function request(url, options = {}, missing = false) {
  const res = await fetch(url, { ...options, redirect: 'error', headers: {
    ...agent, Accept: 'application/vnd.github+json', Authorization: 'Bearer ' + process.env.GH_TOKEN, ...options.headers
  }, signal: AbortSignal.timeout(20 * 60_000) })
  if (missing && res.status === 404) return null
  if (!res.ok) throw Error(`GitHub publisher returned ${res.status} for ${options.method || 'GET'} ${new URL(url).pathname}`)
  return res.status === 204 ? null : res.json()
}

const jsonRequest = (method, body) => ({method, body: JSON.stringify(body), headers: {'Content-Type': 'application/json'}})

async function findRelease(tag) {
  // The tag endpoint may not return unpublished releases. This also prevents
  // a retry from creating a second unpublished release with the same tag.
  const publicRelease = await request(base + '/releases/tags/' + tag, {}, true)
  if (publicRelease && !publicRelease.draft) return publicRelease
  let found = null
  for (let page = 1; ; page++) {
    const list = await request(base + '/releases?per_page=100&page=' + page)
    for (const release of list.filter(r => r.tag_name === tag)) {
      if (found) throw Error('Duplicate channel drafts; publisher requires a unique release')
      found = release
    }
    if (list.length < 100) break
  }
  return found
}

async function fileDigest(path) {
  const hash = createHash('sha256')
  for await (const chunk of createReadStream(path)) hash.update(chunk)
  return hash.digest('hex')
}

function assetMatches(asset, expected) {
  return asset.state === 'uploaded' && asset.size === expected.size && asset.digest === 'sha256:' + expected.sha256
}

export async function publishChannel(manifest, raw, signature, directory, api) {
  const tag = 'aios-runtime-' + manifest.channel
  const release = await api.open(tag)
  const expected = manifest.assets[0]
  if (release.tag_name !== tag || release.prerelease) throw Error('Unexpected channel release')
  const sequence = runtimeMetadataNames(release).sequence
  if (sequence !== null && sequence > manifest.componentSequence) throw Error('Cannot move a channel backwards')
  const names = runtimeMetadataNames({body: 'aios-runtime-sequence: ' + manifest.componentSequence})
  const items = [
    {...expected, path: join(directory, expected.name)},
    ...[[names.manifest, raw], [names.signature, signature]].map(([name, bytes]) =>
      ({name, size: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex'), bytes}))
  ]
  if (await fileDigest(items[0].path) !== expected.sha256 || (await stat(items[0].path)).size !== expected.size) {
    throw Error('Signed component does not match the upload bytes')
  }
  const listed = await api.assets(release.id)
  for (const item of items) {
    const entries = listed.filter(a => a.name === item.name)
    if (entries.length > 1) throw Error('Ambiguous existing channel asset')
    if (entries.length) {
      const existing = entries[0]
      if (assetMatches(existing, item)) continue
      // GitHub may leave an empty "starter" record after a network failure.
      // Only remove an unfinished zero-byte record, never a completed artifact.
      if (existing.state !== 'starter' || existing.size !== 0) throw Error('Immutable asset collision: ' + item.name)
      await api.removeIncomplete(existing.id)
    }
    const uploaded = await api.upload(release.id, item)
    if (!assetMatches(uploaded, item)) throw Error('Server digest/size differs for ' + item.name)
  }
  await api.point(release.id, tag, manifest.componentSequence)
}

const githubApi = {
  open: async tag => {
    const found = await findRelease(tag)
    if (found) return found
    return request(base + '/releases', jsonRequest('POST', {
      tag_name: tag, target_commitish: process.env.GITHUB_SHA, name: tag, draft: true, prerelease: false, make_latest: 'false'
    }))
  },
  assets: async id => {
    const assets = []
    for (let page = 1; ; page++) {
      const list = await request(`${base}/releases/${id}/assets?per_page=100&page=${page}`)
      assets.push(...list)
      if (list.length < 100) return assets
    }
  },
  removeIncomplete: id => request(`${base}/releases/assets/${id}`, {method: 'DELETE'}),
  upload: (id, item) => request(`https://uploads.github.com/repos/${repository}/releases/${id}/assets?name=${encodeURIComponent(item.name)}`, {
    method: 'POST', headers: {'Content-Type': 'application/octet-stream', 'Content-Length': String(item.size)},
    body: item.bytes ?? createReadStream(item.path), duplex: 'half'
  }),
  point: (id, tag, seq) => request(`${base}/releases/${id}`, jsonRequest('PATCH', {
    body: '智造云 AIOS 办公版签名内核组件\n\naios-runtime-sequence: ' + seq + '\n', draft: false, make_latest: 'false'
  }))
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    if (process.env.GITHUB_REF !== 'refs/heads/master' || process.env.GITHUB_REPOSITORY !== repository || !process.env.GH_TOKEN) {
      throw Error('Publishing requires the protected master repository job')
    }
    const [directory, channel] = process.argv.slice(2)
    const raw = await readFile(join(directory, 'aios-runtime.json'))
    const signature = await readFile(join(directory, 'aios-runtime.sig'))
    const keys = config(new URL('./channel.json', import.meta.url)).publicKeys
    const m = authenticateRuntimeManifest(raw, signature, keys, {channel, productVersion: runtimePolicy.compatibleProductRange.min})
    await publishChannel(m, raw, signature, directory, githubApi)
    console.log(`Published ${m.componentVersion} on the ${channel} channel`)
  } catch (e) { console.error(e.message); process.exitCode = 1 }
}
