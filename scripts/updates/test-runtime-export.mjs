import { createHash, generateKeyPairSync, sign } from 'node:crypto'
import { mkdtemp, mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import assert from 'node:assert/strict'
import { exportUsb } from './export-usb.mjs'
import { acquire, discover } from './runtime-client.mjs'

async function fixture(t, channel) {
  const root = await mkdtemp(join(tmpdir(), 'aios-usb-export-'))
  t.after(() => rm(root, {recursive:true,force:true}))
  const app = join(root, 'apps/zhizaoyunAIOS')
  const etc = join(root, 'scripts/updates')
  const dest = join(root, 'U 盘')
  for (const d of [join(app, 'runtime'),etc,dest]) await mkdir(d, {recursive:true})
  const { privateKey, publicKey } = generateKeyPairSync('ed25519')
  const keys = [publicKey.export({type:'spki', format:'pem'})]
  const repo = 'Gary0097/zhiyun-ai-platform'
  await writeFile(join(etc, 'channel.json'), JSON.stringify({schema:1,repository:repo,publicKeys:keys}))
  await writeFile(join(app, 'product.json'), JSON.stringify({version:'1.8.0'}))
  await writeFile(join(app, 'qwenpaw.lock.json'), JSON.stringify({version:'2.3.0.post1'}))
  const version = '2.3.0.post2', name = 'aios-runtime-' + version + '-win32-x64.zip'
  const payload = Buffer.from('fixture bytes used for signature and digest verification')
  const m = {schema:2, product:'zhiyun-ai-os', edition:'office', component:'qwenpaw', channel, componentVersion:version,
    componentSequence:7, compatibleProductRange:{min:'1.8.0',maxExclusive:'2.0.0'}, sourceCommit:'a'.repeat(40),
    upstreamRepository:'agentscope-ai/QwenPaw', issuedAt:new Date(Date.now()-2000).toISOString(), expiresAt:new Date(Date.now()+60000).toISOString(),
    assets:[{platform:'win32', arch:'x64', name, size:payload.length, sha256:createHash('sha256').update(payload).digest('hex')}]}
  const raw = Buffer.from(JSON.stringify(m)), sig = sign(null, raw, privateKey)
  const tag = 'aios-runtime-' + channel, feed = 'https://github.com/' + repo + '/releases/download/' + tag + '/'
  const files = new Map([['aios-runtime-7.json',raw],['aios-runtime-7.sig',sig],[name,payload]])
  const release = {tag_name:tag, draft:false, prerelease:false, body:'aios-runtime-sequence: 7',
    assets:[...files.keys()].map(n=>({name:n,browser_download_url:feed+n}))}
  const requests = []
  const fetcher = async url => {
    requests.push(url)
    if (url === 'https://api.github.com/repos/' + repo + '/releases/tags/' + tag) return Response.json(release)
    if (!url.startsWith(feed) || !files.has(url.slice(feed.length))) return new Response('',{status:404})
    return new Response(files.get(url.slice(feed.length)))
  }
  return {root, dest, keys, raw, sig, name, payload, fetcher, files, release, requests, m}
}

for (const channel of ['stable','pilot']) {
  test('online ' + channel + ' export is directly importable offline and repeatable', async t => {
    const f = await fixture(t, channel)
    const options = {keys:f.keys, fetcher:f.fetcher}
    const [target, concurrent] = await Promise.all([exportUsb(channel, f.dest, options), exportUsb(channel, f.dest, options)])
    assert.equal(target, concurrent)
    assert.deepEqual((await readdir(target)).sort(), ['aios-runtime.json','aios-runtime.sig', f.name].sort())
    assert.deepEqual(await readFile(join(target, 'aios-runtime.json')), f.raw)
    assert.deepEqual(await readFile(join(target, 'aios-runtime.sig')), f.sig)
    const before = f.requests.length
    assert.equal(await exportUsb(channel, f.dest, options), target)
    assert.equal(f.requests.length-before,3) // Reverify metadata and local bytes without redownloading the ZIP.
    const offline = await discover(f.root, {channel, bundleDirectory:target, fetcher:()=>assert.fail('offline import tried to use the network')})
    assert.ok(offline.available)
    assert.equal(offline.componentSequence, 7)
    assert.deepEqual(await readFile(await acquire(f.root, offline, ()=>assert.fail('unexpected network'))), f.payload)
  })
}

test('export rejects missing release, corrupted transfer, a mismatched pointer or untrusted asset URL without exposing a partial directory', async t => {
  const f = await fixture(t,'stable'), options = {keys:f.keys, fetcher:f.fetcher}
  for (const bad of [Buffer.alloc(1),Buffer.alloc(f.payload.length)]) {
    f.files.set(f.name, bad)
    await assert.rejects(exportUsb('stable',f.dest,options), /校验/)
    assert.deepEqual(await readdir(f.dest), [])
  }
  f.files.set(f.name,f.payload)
  f.release.assets.find(a=>a.name === f.name).browser_download_url = 'https://example.invalid/file'
  await assert.rejects(exportUsb('stable', f.dest, options), /可信资产/)
  assert.deepEqual(await readdir(f.dest), [])
  f.release.body = 'aios-runtime-sequence: 6'
  await assert.rejects(exportUsb('stable', f.dest, options))
  await assert.rejects(exportUsb('stable', f.dest, {keys:f.keys,fetcher:async()=>new Response('',{status:404})}), /尚未发布/)
  assert.deepEqual(await readdir(f.dest), [])
})
