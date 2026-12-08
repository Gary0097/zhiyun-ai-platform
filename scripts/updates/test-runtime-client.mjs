import test from 'node:test'
import assert from 'node:assert/strict'
import { createHash, generateKeyPairSync, sign } from 'node:crypto'
import { mkdtempSync,mkdirSync,writeFileSync,rmSync,readFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { acquire, discover, readInstalledRuntime, stageComponent, readStagedComponent, scheduledRelease } from './runtime-client.mjs'

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(),'aios-component-'))
  t.after(()=>rmSync(root,{recursive:true,force:true}))
  const app = join(root,'apps/zhizaoyunAIOS')
  const etc = join(root,'scripts/updates')
  const usb = join(root,'usb')
  for (const dir of [join(app,'runtime'),etc,usb]) mkdirSync(dir,{recursive:true})
  const {privateKey,publicKey}=generateKeyPairSync('ed25519')
  writeFileSync(join(etc,'channel.json'),JSON.stringify({schema:1,repository:'Gary0097/zhiyun-ai-platform',publicKeys:[publicKey.export({format:'pem',type:'spki'})]}))
  writeFileSync(join(app,'product.json'),JSON.stringify({version:'1.8.0'}))
  writeFileSync(join(app,'qwenpaw.lock.json'),JSON.stringify({version:'2.3.0.post1'}))
  const payload=Buffer.from('test component')
  const version='2.3.0.post2'
  const asset={platform:'win32',arch:'x64',name:'aios-runtime-'+version+'-win32-x64.zip',size:payload.length,sha256:createHash('sha256').update(payload).digest('hex')}
  const m={schema:2,product:'zhiyun-ai-os',edition:'office',channel:'stable',component:'qwenpaw',componentVersion:version,componentSequence:35,
    compatibleProductRange:{min:'1.8.0',maxExclusive:'2.0.0'},sourceCommit:'a'.repeat(40),upstreamRepository:'agentscope-ai/QwenPaw',
    issuedAt:new Date(Date.now()-1000).toISOString(),expiresAt:new Date(Date.now()+60_000).toISOString(),assets:[asset]}
  const raw=Buffer.from(JSON.stringify(m)), sig=sign(null,raw,privateKey)
  writeFileSync(join(usb,'aios-runtime.json'),raw)
  writeFileSync(join(usb,'aios-runtime.sig'),sig)
  writeFileSync(join(usb,asset.name),payload)
  return {root,app,usb,payload,asset,m,raw,sig}
}

test('USB and authenticated component receipt are independent of office version', async t=>{
  const f=fixture(t)
  const release=await discover(f.root,{bundleDirectory:f.usb})
  assert.equal(release.available,true)
  const out=await acquire(f.root,release)
  assert.deepEqual(readFileSync(out),f.payload)
  const receipt={version:f.m.componentVersion,componentSequence:f.m.componentSequence,sha256:f.asset.sha256,size:f.asset.size,channel:'stable',
    installedAt:new Date().toISOString(),manifest:f.raw.toString('base64'),signature:f.sig.toString('base64')}
  writeFileSync(join(f.app,'runtime/active-runtime.json'),JSON.stringify(receipt))
  assert.equal(readInstalledRuntime(f.root).version,f.m.componentVersion)
  assert.equal((await discover(f.root,{bundleDirectory:f.usb})).available,false)
  writeFileSync(join(f.app,'runtime/active-runtime.json'),JSON.stringify({...receipt,version:'3.0.0'}))
  assert.throws(()=>readInstalledRuntime(f.root),/disagrees/)
})
test('corrupt USB component never promoted to cache',async t=>{
  const f=fixture(t), release=await discover(f.root,{bundleDirectory:f.usb})
  writeFileSync(join(f.usb,f.asset.name),Buffer.alloc(f.payload.length))
  await assert.rejects(()=>acquire(f.root,release),/digest mismatch/)
})
test('network pointer selects immutable signed metadata and matches sequence',async t=>{
  const f=fixture(t)
  const urls=[]
  const fetcher=async url=>{
    urls.push(url)
    if (url.includes('api.github.com')) return new Response(JSON.stringify({tag_name:'aios-runtime-stable',body:'aios-runtime-sequence: 35'}))
    if (url.endsWith('aios-runtime-35.json')) return new Response(f.raw)
    if (url.endsWith('aios-runtime-35.sig')) return new Response(f.sig)
    if (url.endsWith(f.asset.name)) return new Response(f.payload)
    throw Error('Unexpected URL')
  }
  const release=await discover(f.root,{fetcher})
  const packagePath=await acquire(f.root,release,fetcher)
  assert.deepEqual(readFileSync(packagePath),f.payload)
  assert.equal(urls.length,4)
  const bad=async url=>url.includes('api.github.com') ? new Response(JSON.stringify({tag_name:'aios-runtime-stable',body:'aios-runtime-sequence: 36'})) : new Response(url.endsWith('.json')?f.raw:f.sig)
  await assert.rejects(()=>discover(f.root,{fetcher:bad}),/pointer/)
})

test('verified staging activates offline even after the removable feed is gone', async t=>{
  const f=fixture(t)
  const release=await discover(f.root,{bundleDirectory:f.usb})
  const archive=await stageComponent(f.root,release)
  rmSync(f.usb,{recursive:true})
  const staged=await readStagedComponent(f.root,'stable')
  assert.equal(staged.archive,archive)
  assert.equal(staged.release.version,release.version)
  writeFileSync(archive,Buffer.alloc(f.asset.size))
  await assert.rejects(()=>readStagedComponent(f.root,'stable'),/digest mismatch/)
})

test('offline maintenance uses authenticated staging only when the channel pointer is unreachable', async t=>{
  const f = fixture(t)
  const offline = async () => { throw new TypeError('network unavailable') }
  await assert.rejects(() => scheduledRelease(f.root, 'stable', offline), /unreachable/)
  const release = await discover(f.root, {bundleDirectory:f.usb})
  const archive = await stageComponent(f.root, release)
  const saved = await scheduledRelease(f.root, 'stable', offline)
  assert.equal(saved.fromCache, true)
  assert.deepEqual(saved.release.asset, f.asset)
  await assert.rejects(() => scheduledRelease(f.root, 'stable', async () => new Response('', {status:404})), /404/)
  const partial = async url => {
    if (url.startsWith('https://api.github.com/')) return new Response(JSON.stringify({tag_name:'aios-runtime-stable',body:'aios-runtime-sequence: 36'}))
    throw Error('updated metadata unreachable')
  }
  await assert.rejects(() => scheduledRelease(f.root, 'stable', partial), /updated metadata unreachable/)
  writeFileSync(archive,Buffer.alloc(f.asset.size))
  await assert.rejects(() => scheduledRelease(f.root, 'stable', offline), /digest mismatch/)
})
