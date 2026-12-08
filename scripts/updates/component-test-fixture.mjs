// Build two offline manifests for the disposable Windows installation test.
// Private signing material remains in memory; customer installations are refused.
import { generateKeyPairSync, sign, createHash } from 'node:crypto'
import { createReadStream, existsSync, readFileSync, statSync, writeFileSync, linkSync, copyFileSync } from 'node:fs'
import { join, dirname, basename } from 'node:path'

const [root, work, archive, invalid] = process.argv.slice(2)
if (readFileSync(join(root,'.synthetic-runtime-acceptance'),'utf8').trim() !== 'synthetic-only' ||
    existsSync(join(root,'apps/zhizaoyunAIOS/runtime/active-runtime.json'))) throw Error('Fresh synthetic installation required')
const metadata=JSON.parse(readFileSync(join(dirname(archive),'runtime-build.json')))
const {privateKey,publicKey}=generateKeyPairSync('ed25519')
const configPath=join(root,'scripts/updates/channel.json')
const config=JSON.parse(readFileSync(configPath))
config.publicKeys.push(publicKey.export({type:'spki',format:'pem'}))
writeFileSync(configPath,JSON.stringify(config))
for (const [sequence,source,folder] of [[100,archive,'good'],[101,invalid,'broken']]) {
  const hash=createHash('sha256')
  for await (const chunk of createReadStream(source)) hash.update(chunk)
  const asset={name:basename(archive),platform:'win32',arch:'x64',size:statSync(source).size,sha256:hash.digest('hex')}
  const dir=join(work,folder)
  try { linkSync(source,join(dir,asset.name)) } catch { copyFileSync(source,join(dir,asset.name)) }
  const manifest={schema:2,product:'zhiyun-ai-os',edition:'office',component:'qwenpaw',channel:'stable',componentVersion:metadata.componentVersion,
    componentSequence:sequence,compatibleProductRange:{min:'1.8.0',maxExclusive:'2.0.0'},upstreamRepository:'agentscope-ai/QwenPaw',
    sourceCommit:metadata.sourceCommit,issuedAt:new Date(Date.now()-60_000).toISOString(),expiresAt:new Date(Date.now()+24*3600_000).toISOString(),assets:[asset]}
  const raw=Buffer.from(JSON.stringify(manifest))
  writeFileSync(join(dir,'aios-runtime.json'),raw)
  writeFileSync(join(dir,'aios-runtime.sig'),sign(null,raw,privateKey))
}
