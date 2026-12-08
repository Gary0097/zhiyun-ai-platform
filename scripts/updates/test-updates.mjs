import test from 'node:test'
import assert from 'node:assert/strict'
import { generateKeyPairSync, sign, createHash, createPublicKey } from 'node:crypto'
import { mkdtempSync, mkdirSync, readFileSync, existsSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { authenticate, compare, config, download, releaseAsset, small, validateManifest } from './protocol.mjs'
import { track } from './track-upstream.mjs'
import { verifyPublisherKey } from './verify-publisher-key.mjs'

const { privateKey, publicKey } = generateKeyPairSync('ed25519')
const keys = [publicKey.export({ type: 'spki', format: 'pem' })]
const data = Buffer.from('test installer bytes: never executable')
const asset = { platform: 'win32', name: 'zhiyun-ai-os-v2.2.1-setup.exe', size: data.length, sha256: createHash('sha256').update(data).digest('hex') }
const manifest = { schema: 1, product: 'zhiyun-ai-os', version: '2.2.1', commit: 'a'.repeat(40), assets: [asset] }
const raw = Buffer.from(JSON.stringify(manifest))
test('release channel contains distinct valid Ed25519 public trust roots', () => {
  const channel = config(new URL('./channel.json', import.meta.url))
  assert.ok(channel.publicKeys.length > 0, 'Production signing bootstrap requires a public trust root')
  const fingerprints = channel.publicKeys.map(pem => {
    assert.ok(!pem.includes('PRIVATE KEY'), 'Private material must never enter the client channel')
    const key = createPublicKey(pem)
    assert.equal(key.asymmetricKeyType, 'ed25519')
    return createHash('sha256').update(key.export({ format: 'der', type: 'spki' })).digest('hex')
  })
  assert.equal(new Set(fingerprints).size, fingerprints.length)
})
test('publisher verification proves key pairing without publishing an artifact', () => {
  const pem = privateKey.export({ type: 'pkcs8', format: 'pem' })
  assert.match(verifyPublisherKey(keys, pem), /^[a-f0-9]{64}$/)
  assert.throws(() => verifyPublisherKey([], pem))
  assert.throws(() => verifyPublisherKey(keys, generateKeyPairSync('ed25519').privateKey.export({ type: 'pkcs8', format: 'pem' })))
  assert.throws(() => verifyPublisherKey(keys, ''))
})
test('stable version comparison rejects pre-releases and malformed versions', () => {
  assert.equal(compare('2.10.0', '2.2.9'), 1)
  assert.equal(compare('2.2.0', '2.2.0'), 0)
  assert.equal(compare('1.9.9', '2.0.0'), -1)
  for (const v of ['2.2.1-beta', '02.2.1', '../2.2.1', '1.2.3.4', '99999999999999999999.1.0']) assert.throws(() => compare(v, '2.2.0'))
})
test('only matching Ed25519 publisher signature authenticates exact manifest bytes', () => {
  const signature = sign(null, raw, privateKey)
  assert.deepEqual(authenticate(raw, signature, keys, 'v2.2.1'), manifest)
  assert.throws(() => authenticate(raw, signature, [], 'v2.2.1'))
  assert.throws(() => authenticate(Buffer.concat([raw, Buffer.from(' ')]), signature, keys, 'v2.2.1'))
  assert.throws(() => authenticate(raw, signature, keys, 'v2.2.2'))
  assert.throws(() => authenticate(raw, sign(null, raw, generateKeyPairSync('ed25519').privateKey), keys, 'v2.2.1'))
})
test('manifest and source reject wrong products, duplicate platforms and external assets', () => {
  assert.throws(() => validateManifest({ ...manifest, product: 'QwenPaw' }, 'v2.2.1'))
  assert.throws(() => validateManifest({ ...manifest, assets: [asset, asset] }, 'v2.2.1'))
  assert.throws(() => validateManifest({ ...manifest, assets: [{ ...asset, name: '../x.exe' }] }, 'v2.2.1'))
  assert.throws(() => releaseAsset({ tag_name: 'v2.2.1', assets: [{ name: asset.name, browser_download_url: 'https://attacker.example/x' }] }, asset.name, 'Gary0097/zhiyun-ai-platform'))
})
test('streaming download accepts exact digest, cleans up truncation, excess, wrong hash and HTTP failures', async () => {
  const directory = mkdtempSync(join(tmpdir(), 'aios-update-test-'))
  try {
    const target = join(directory, 'installer')
    await download('https://example.invalid', asset, target, async () => new Response(data))
    assert.deepEqual(readFileSync(target), data)
    rmSync(target)
    writeFileSync(target + '.part', 'another download')
    await assert.rejects(download('https://example.invalid', asset, target, async () => new Response(data)))
    assert.equal(readFileSync(target + '.part', 'utf8'), 'another download')
    rmSync(target + '.part')
    for (const response of [new Response(data.subarray(1)), new Response(Buffer.concat([data, data])), new Response(Buffer.alloc(data.length)), new Response('', { status: 503 })]) {
      await assert.rejects(download('https://example.invalid', asset, target, async () => response))
      assert.equal(existsSync(target), false)
      assert.equal(existsSync(target + '.part'), false)
    }
  } finally { rmSync(directory, { recursive: true, force: true }) }
})
test('metadata fetch enforces size and fails closed on network errors', async () => {
  await assert.rejects(small('unused', 2, async () => new Response('123')))
  await assert.rejects(small('unused', 2, async () => { throw Error('offline') }))
})
test('upstream tracking creates one task with precise commit and deduplicates closed tasks', async () => {
  const writes = []; let existing = []
  const api = async (path, body) => {
    if (body) { writes.push(body); return {} }
    if (path.endsWith('/releases/latest')) return { tag_name: 'v2.2.1', prerelease: false, draft: false }
    if (path.includes('/commits/')) return { sha: 'c'.repeat(40) }
    return existing
  }
  await track(api, '2.2.0', 'owner/repo')
  assert.equal(writes.length, 1)
  assert.ok(writes[0].body.includes('c'.repeat(40)))
  existing = [{ body: writes[0].body, state: 'closed' }]
  await track(api, '2.2.0', 'owner/repo')
  assert.equal(writes.length, 1)
  await track(api, '2.2.1', 'owner/repo')
  assert.equal(writes.length, 1)
})
test('upstream beta or unavailable commit never creates an upgrade task', async () => {
  let writes = 0
  await assert.rejects(track(async (path, body) => { if (body) writes++; return { tag_name: 'v2.3.0-beta', prerelease: true } }, '2.2.0', 'owner/repo'))
  assert.equal(writes, 0)
})

// Release verification is stricter than client platform selection.
test('dual-entry publication rejects missing, tampered or mismatched signed assets', async () => {
  const { verifyReleaseAssets } = await import('./verify-release-assets.mjs')
  const directory = mkdtempSync(join(tmpdir(), 'aios-release-test-'))
  const linux = { ...asset, platform: 'linux', name: 'zhiyun-ai-os-v2.2.1-online-installer.zip' }
  const full = { ...manifest, assets: [asset, linux] }
  function writeManifest(value) {
    const bytes = Buffer.from(JSON.stringify(value))
    writeFileSync(join(directory, 'aios-update.json'), bytes)
    writeFileSync(join(directory, 'aios-update.sig'), sign(null, bytes, privateKey))
  }
  const verify = () => verifyReleaseAssets(directory, 'v2.2.1', manifest.commit, keys)
  try {
    for (const item of full.assets) writeFileSync(join(directory, item.name), data)
    writeManifest(full)
    assert.deepEqual(await verify(), full)
    writeManifest(manifest)
    await assert.rejects(verify(), /同时包含/)
    writeManifest({ ...full, commit: 'b'.repeat(40) })
    await assert.rejects(verify(), /提交/)
    writeManifest(full)
    await assert.rejects(verifyReleaseAssets(directory, 'v2.2.2', manifest.commit, keys))
    writeFileSync(join(directory, 'aios-update.sig'), Buffer.alloc(64))
    await assert.rejects(verify(), /签名/)
    writeManifest(full)
    rmSync(join(directory, linux.name))
    await assert.rejects(verify())
    writeFileSync(join(directory, linux.name), Buffer.alloc(data.length))
    await assert.rejects(verify(), /摘要/)
    writeFileSync(join(directory, linux.name), Buffer.concat([data, data]))
    await assert.rejects(verify(), /大小/)
    writeFileSync(join(directory, linux.name), data.subarray(1))
    await assert.rejects(verify(), /大小/)
    writeFileSync(join(directory, linux.name), data)
    rmSync(join(directory, 'aios-update.json'))
    await assert.rejects(verify())
  } finally { rmSync(directory, { recursive: true, force: true }) }
})

test('office product selects only its edition across release pages and reports unsigned updates without a download', async () => {
  const { findUpdate } = await import('./client.mjs')
  const settings = {repository:'org/repo', publicKeys:keys}
  const product = {edition:'office', version:'1.8.0'}
  const standard = {tag_name:'v20.0.0', assets:[]}
  const first = [standard, {tag_name:'aios-office-v1.8.0', assets:[]}, ...Array(18).fill({tag_name:'v3.0.0-beta'})]
  const old = {tag_name:'aios-office-v1.6.1', assets:[]}
  const check = (pages) => findUpdate(settings, product, 'win32', 'x64', async url => {
    assert.match(url, /\/releases\?per_page=20&page=\d+$/)
    return Buffer.from(JSON.stringify(pages[Number(new URL(url).searchParams.get('page')) - 1]))
  })
  const unchanged = await check([first,[old,{tag_name:'aios-office-v4.0.0',draft:true},{tag_name:'aios-office-v2.0.0',prerelease:true}]])
  assert.equal(unchanged.available, false)
  assert.equal(unchanged.current, '1.8.0')
  const pending = await check([first,[old,{tag_name:'aios-office-v1.9.0',assets:[]}]])
  assert.equal(pending.status, 'unsigned')
  assert.equal(pending.available, false)
  assert.equal(pending.assetUrl, undefined)
})

test('office full installer checks exact office tag, signed edition, architecture and trusted asset source', async () => {
  const { findUpdate } = await import('./client.mjs')
  const repo = 'org/repo'
  const tag = 'aios-office-v1.9.0'
  const base = `https://github.com/${repo}/releases/download/${tag}/`
  const installer = {...asset, name:'zhiyun-ai-os-v1.9.0-setup.exe', arch:'x64', publisherCertSha256:'f'.repeat(64)}
  const signed = {schema:2, product:'zhiyun-ai-os', edition:'office', channel:'stable',
    version:'1.9.0', commit:'b'.repeat(40), assets:[installer]}
  const check = (value, arch = 'x64', good = true) => {
    const names = ['aios-office-update.json', 'aios-office-update.sig', installer.name]
    const release = {tag_name:tag, assets:names.map(name => ({name, browser_download_url:base + name}))}
    const raw = Buffer.from(JSON.stringify(value))
    return findUpdate({repository:repo, publicKeys:keys}, {edition:'office',version:'1.8.0'},
      'win32', arch, async url => {
        if (url.includes('/releases?')) return Buffer.from(JSON.stringify([release]))
        if (url === base + names[0]) return raw
        if (url === base + names[1]) return good ? sign(null, raw, privateKey) : Buffer.alloc(64)
        throw Error('unexpected URL: ' + url)
      })
  }
  assert.equal((await check(signed)).assetUrl, base + installer.name)
  assert.equal((await check(signed)).publisherCertSha256, installer.publisherCertSha256)
  for (const value of [undefined, '', '0'.repeat(40), 'Q'.repeat(64)]) {
    await assert.rejects(check({...signed, assets:[{...installer, publisherCertSha256:value}]}), /证书摘要/)
  }
  assert.equal((await check(signed, 'arm64')).available, false)
  await assert.rejects(check({...signed, edition:'standard'}))
  await assert.rejects(check({...signed, version:'1.8.3'}))
  await assert.rejects(check(signed, 'x64', false), /签名/)
})

test('legacy installed product trusts only the original standard signature format and v-prefixed tags', async () => {
  const { findUpdate } = await import('./client.mjs')
  const repo = 'org/repo', tag = 'v2.2.1'
  const base = `https://github.com/${repo}/releases/download/${tag}/`
  const names = ['aios-update.json','aios-update.sig',asset.name]
  const release = {tag_name:tag, assets:names.map(name => ({name,browser_download_url:base + name}))}
  const result = await findUpdate({repository:repo, publicKeys:keys},
    {edition:'standard',version:'2.2.0'}, 'win32', 'x64', async url => {
      if (url.includes('/releases?')) return Buffer.from(JSON.stringify([{tag_name:'aios-office-v99.0.0'},release]))
      if (url === base + names[0]) return raw
      if (url === base + names[1]) return sign(null, raw, privateKey)
      throw Error('unexpected URL: ' + url)
    })
  assert.equal(result.assetUrl, base + asset.name)
  assert.equal(result.version, '2.2.1')
})

test('a missing office product marker cannot fall back to a standard installation', async () => {
  const { installedProduct } = await import('./client.mjs')
  const directory = mkdtempSync(join(tmpdir(), 'aios-product-id-'))
  try {
    const app = join(directory, 'apps', 'zhizaoyunAIOS')
    const skills = join(directory, 'skills', 'office')
    mkdirSync(app, {recursive:true})
    writeFileSync(join(app, 'qwenpaw.lock.json'), '{"version":"2.2.1"}')
    assert.deepEqual(installedProduct(directory), {edition:'standard', version:'2.2.1'})
    mkdirSync(skills, {recursive:true})
    writeFileSync(join(skills, 'office-pack.json'), '{}')
    assert.throws(() => installedProduct(directory), /办公发行标识/)
    writeFileSync(join(app, 'product.json'), '{"id":"zhiyun-ai-os","edition":"office","version":"1.8.0"}')
    assert.equal(installedProduct(directory).version, '1.8.0')
  } finally { rmSync(directory, {recursive:true,force:true}) }
})
