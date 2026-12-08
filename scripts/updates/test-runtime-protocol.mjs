import test from 'node:test'
import assert from 'node:assert/strict'
import { createHash, generateKeyPairSync } from 'node:crypto'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { authenticateRuntimeManifest, compareRuntimeVersions, isRuntimeAllowed, runtimeAssetName, signRuntimeManifest, validateRuntimeManifest } from './runtime-protocol.mjs'
import { createRuntimeManifest } from './sign-runtime.mjs'
import { discoverRuntime } from './discover-runtime.mjs'
import { track } from './track-upstream.mjs'

const version = '2.3.0.post1', commit = 'a'.repeat(40)
test('upstream patch ordering and range cover post zero, multi-digit patches and later 2.x minors', () => {
  assert.equal(compareRuntimeVersions('2.3.0.post0', '2.3.0'), 1)
  assert.equal(compareRuntimeVersions('2.3.0.post10', '2.3.0.post2'), 1)
  assert.equal(compareRuntimeVersions('2.3.10', '2.3.9.post1'), 1)
  assert.equal(compareRuntimeVersions(version, version), 0)
  for (const v of [version, '2.3.0.post2', '2.4.0', '2.10.0']) assert.ok(isRuntimeAllowed(v))
  for (const v of ['2.3.0', '2.2.1', '3.0.0']) assert.equal(isRuntimeAllowed(v), false)
  for (const v of ['2.3.1b2', '2.4.0rc1', '2.3.0.dev2', '2.03.0', '2.3.0+local', '2.4.0\n', '200000000000000000000.0.0']) assert.throws(() => isRuntimeAllowed(v))
})

function stable(v) { return { tag_name: 'v' + v, draft: false, prerelease: false } }
function metadata(v) {
  const filename = `qwenpaw-${v}-py3-none-any.whl`
  return { info: { name: 'qwenpaw', version: v, yanked: false }, urls: [{ filename, packagetype: 'bdist_wheel', yanked: false, size: 351, url: `https://files.pythonhosted.org/packages/ab/${filename}`, digests: { sha256: '2'.repeat(64) } }] }
}
test('discovery ignores prerelease, higher major, withdrawn, missing wheels and honors pagination', async () => {
  const calls = []
  const read = async (url) => {
    calls.push(url)
    if (url.includes('page=100&page=1')) return [
      ...Array(95).fill(stable('2.3.0')), stable('3.0.0'), stable('2.4.0'), stable('2.3.1'),
      { ...stable('2.4.1'), prerelease: true }, { ...stable('2.4.0.post1'), draft: true }
    ]
    if (url.includes('page=100&page=2')) return [stable(version), stable('2.3.2b1')]
    if (url.endsWith('/2.4.0/json')) return { info: { yanked: true } }
    if (url.endsWith('/2.3.1/json')) return null
    if (url.endsWith('/' + version + '/json')) return metadata(version)
    if (url.endsWith('/commits/v' + version)) return { sha: commit }
    assert.fail(url)
  }
  const result = await discoverRuntime({ read })
  assert.equal(result.version, version)
  assert.equal(result.commit, commit)
  assert.equal(result.wheel.sha256, '2'.repeat(64))
  assert.ok(calls.every(url => !url.includes('3.0.0/json')))
})
test('exact bootstrap selection requires official stable release and matching valid PyPI file', async () => {
  const read = async url => url.includes('/releases/') ? stable(version) : url.includes('/commits/') ? { sha: commit } : metadata(version)
  assert.equal((await discoverRuntime({ version, read })).tag, 'v' + version)
  for (const mutate of [
    m => { m.info.name = 'other' }, m => { m.info.version = '2.3.0' },
    m => { m.urls[0].url = 'https://example.test/file.whl' }, m => { m.urls[0].digests.sha256 = '' },
    m => { m.urls[0].yanked = true }, m => { m.urls[0].size = -1 }
  ]) {
    const altered = metadata(version); mutate(altered)
    await assert.rejects(discoverRuntime({ version, read: url => url.includes('pypi.org') ? altered : read(url) }))
  }
  await assert.rejects(discoverRuntime({ version: '3.0.0', read }))
  await assert.rejects(discoverRuntime({ version, read: () => ({ ...stable(version), draft: true }) }))
})
test('legacy tracking handles stable post releases and does not deduplicate an unrelated post number', async () => {
  const writes = []
  const api = async (url, body) => {
    if (body) { writes.push(body); return }
    if (url.endsWith('latest')) return stable(version)
    if (url.includes('/commits/')) return { sha: commit }
    return [{ title: '升级评估：QwenPaw 2.3.0.post10' }]
  }
  await track(api, '2.3.0', 'owner/repo')
  assert.equal(writes.length, 1)
})
test('signed component is independent of office release and binds source, target, digest, channel, interval and sequence', async () => {
  const keys = generateKeyPairSync('ed25519', { privateKeyEncoding: { type: 'pkcs8', format: 'pem' }, publicKeyEncoding: { type: 'spki', format: 'pem' } })
  const directory = await mkdtemp(join(tmpdir(), 'aios-component-sign-'))
  try {
    const now = Date.now(), context = { channel: 'pilot', productVersion: '1.8.0', now }
    const bytes = Buffer.from('wheel bundle fixture for protocol tests')
    await writeFile(join(directory, runtimeAssetName(version)), bytes)
    const m = await createRuntimeManifest(directory, { version, commit, sequence: 2, channel: context.channel, now })
    assert.equal(m.assets[0].sha256, createHash('sha256').update(bytes).digest('hex'))
    const raw = Buffer.from(JSON.stringify(m))
    const sig = signRuntimeManifest(raw, keys.privateKey, [keys.publicKey])
    assert.deepEqual(authenticateRuntimeManifest(raw, sig, [keys.publicKey], context), m)
    assert.throws(() => authenticateRuntimeManifest(Buffer.concat([raw, Buffer.from(' ')]), sig, [keys.publicKey], context))
    assert.throws(() => authenticateRuntimeManifest(raw, sig, [], context))
    assert.throws(() => authenticateRuntimeManifest(raw, sig, [keys.publicKey], { ...context, channel: 'stable' }))
    assert.throws(() => authenticateRuntimeManifest(raw, sig, [keys.publicKey], { ...context, productVersion: '1.7.0' }))
    assert.throws(() => authenticateRuntimeManifest(raw, sig, [keys.publicKey], { ...context, productVersion: '2.0.0' }))
    assert.throws(() => authenticateRuntimeManifest(raw, sig, [keys.publicKey], { ...context, now: Date.parse(m.expiresAt) }))
    assert.throws(() => authenticateRuntimeManifest(raw, sig, [keys.publicKey], { ...context, now: now - 1 }))
    for (const fields of [
      { schema: 1 }, { component: 'office-pack' }, { edition: 'standard' }, { upstreamRepository: 'other/repo' },
      { componentSequence: 0 }, { sourceCommit: 'a'.repeat(39) }, { componentVersion: '3.0.0' },
      { assets: [{ ...m.assets[0], name: '../runtime.zip' }] }, { assets: [{ ...m.assets[0], platform: 'linux' }] },
      { assets: [{ ...m.assets[0], sha256: 'a' }] }, { assets: [m.assets[0], m.assets[0]] }
    ]) assert.throws(() => validateRuntimeManifest({ ...m, ...fields }, context))
  } finally { await rm(directory, { recursive: true, force: true }) }
})
