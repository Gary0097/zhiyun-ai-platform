// Publisher-side release metadata for a final Authenticode-signed offline office installer.
import { createHash, sign } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { readFile, writeFile } from 'node:fs/promises'
import { execFileSync } from 'node:child_process'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { config } from './protocol.mjs'
import { validateOfficeManifest } from './client.mjs'
import { verifyPublisherKey } from './verify-publisher-key.mjs'

const [directory] = process.argv.slice(2)
try {
  if (!directory || process.argv.length !== 3 || process.platform !== 'win32') throw Error('在受控 Windows 发布环境中运行 sign-office-release.mjs 已验收的安装包目录')
  const root = fileURLToPath(new URL('../../', import.meta.url))
  const product = JSON.parse(await readFile(join(root, 'apps/zhizaoyunAIOS/product.json'), 'utf8'))
  const version = product.version, tag = 'aios-office-v' + version
  const commit = execFileSync('git', ['rev-parse', `refs/tags/${tag}^{commit}`], {cwd:root,encoding:'utf8'}).trim()
  if (commit !== execFileSync('git', ['rev-parse','HEAD'], {cwd:root,encoding:'utf8'}).trim()) throw Error('请从该正式办公标签的提交签发清单')
  const keys = config(join(root, 'scripts/updates/channel.json')).publicKeys
  const privateKey = process.env.AIOS_UPDATE_PRIVATE_KEY
  verifyPublisherKey(keys, privateKey)
  const expected = process.env.AIOS_OFFICE_PUBLISHER_CERT_SHA256
  if (!expected || expected.length !== 64 || !/^[0-9a-f]{64}$/i.test(expected)) throw Error('缺少已审核的 Windows 发布者证书 SHA-256')
  const name = `zhiyun-ai-os-v${version}-setup.exe`, file = resolve(directory, name)
  const helper = join(root, 'scripts/updates/assert-office-publisher.ps1')
  const powershell = join(process.env.SystemRoot, 'System32/WindowsPowerShell/v1.0/powershell.exe')
  const publisherCertSha256 = execFileSync(powershell, ['-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',helper,
    '-Installer',file,'-PublisherCertSha256',expected], {encoding:'utf8', windowsHide:true}).trim()
  const hash = createHash('sha256')
  let size = 0
  for await (const chunk of createReadStream(file)) { hash.update(chunk); size += chunk.length }
  const manifest = validateOfficeManifest({schema:2, product:product.id, edition:product.edition, channel:'stable', version, commit,
    assets:[{platform:'win32',arch:'x64',name,size,sha256:hash.digest('hex'),publisherCertSha256}]}, tag)
  const raw = Buffer.from(JSON.stringify(manifest,null,2) + '\n')
  await writeFile(join(directory,'aios-office-update.json'),raw)
  await writeFile(join(directory,'aios-office-update.sig'),sign(null,raw,privateKey))
  console.log(`Signed metadata for ${tag}. Verify the published installer and both metadata files together.`)
} catch (e) { console.error(e.message); process.exitCode = 1 }
