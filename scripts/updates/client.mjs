import { mkdirSync, readFileSync, existsSync, lstatSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { authenticate, compare, config, download, releaseAsset, small, validateManifest, VERSION } from './protocol.mjs'

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..')

export function installedProduct(directory) {
  const app = join(directory, 'apps', 'zhizaoyunAIOS')
  const marker = join(app, 'product.json')
  if (!existsSync(marker)) {
    if (existsSync(join(directory, 'skills', 'office', 'office-pack.json'))) {
      throw Error('办公发行标识缺失。请使用受信办公整包完成首次迁移或修复。')
    }
    return { edition: 'standard', version: JSON.parse(readFileSync(join(app, 'qwenpaw.lock.json'))).version }
  }
  const product = JSON.parse(readFileSync(marker, 'utf8'))
  if (product.id !== 'zhiyun-ai-os' || product.edition !== 'office') throw Error('无法识别已安装的产品版本。')
  compare(product.version, product.version)
  return product
}

// GitHub's Latest spans every edition. Release order can differ from version
// order, especially when the maintainers publish a maintenance build later.
async function latestForEdition(repository, edition, read) {
  const prefix = edition === 'office' ? 'aios-office-v' : 'v'
  let latest
  for (let page = 1; ; page++) {
    const url = `https://api.github.com/repos/${repository}/releases?per_page=20&page=${page}`
    const releases = JSON.parse(await read(url, 4 * 1024 * 1024))
    if (!Array.isArray(releases)) throw Error('更新频道返回无效的发布列表。')
    for (const release of releases) {
      if (release.draft || release.prerelease || !release.tag_name?.startsWith(prefix)) continue
      const version = release.tag_name.slice(prefix.length)
      if (!VERSION.test(version) || version.trim() !== version || !version.split('.').every(v => Number.isSafeInteger(+v))) continue
      if (!latest || compare(version, latest.version) > 0) latest = { release, version }
    }
    if (releases.length < 20) return latest
  }
}

export function validateOfficeManifest(m, tag) {
  if (m?.schema !== 2 || m.product !== 'zhiyun-ai-os' || m.edition !== 'office' || m.channel !== 'stable' ||
      tag !== 'aios-office-v' + m.version || compare(m.version, m.version) !== 0 ||
      !/^[a-f0-9]{40}$/.test(m.commit) || !Array.isArray(m.assets) || m.assets.length !== 1) {
    throw Error('办公整包签名清单的产品、标签、渠道或版本不匹配。')
  }
  const asset = m.assets[0]
  if (typeof asset?.publisherCertSha256 !== 'string' || asset.publisherCertSha256.length !== 64 || !/^[a-f0-9]{64}$/.test(asset.publisherCertSha256)) {
    throw Error('办公整包的签名清单缺少有效的 Authenticode 发布者证书摘要。安装已停止。')
  }
  if (asset.platform !== 'win32' || asset.arch !== 'x64' || asset.name !== `zhiyun-ai-os-v${m.version}-setup.exe` ||
      !/^[a-f0-9]{64}$/.test(asset.sha256) || !Number.isSafeInteger(asset.size) || asset.size < 1 || asset.size > 16 * 1024 ** 3) {
    throw Error('办公整包签名资产不匹配。')
  }
  return m
}

export async function findUpdate(settings, product, platform = process.platform, arch = process.arch, read = small) {
  const {repository, publicKeys} = settings
  const {version: current, edition} = product
  const office = edition === 'office'
  const latest = await latestForEdition(repository, edition, read)
  if (!latest || compare(latest.version, current) <= 0) {
    return {available:false, current, edition, message: office ? '当前没有更高版本的智造云办公整包。内核更新通过独立渠道检查。' : '当前没有更高版本的智造云标准版。'}
  }
  const {release, version} = latest
  const releaseUrl = `https://github.com/${repository}/releases/tag/${release.tag_name}`
  const prefix = office ? 'aios-office-update' : 'aios-update'
  if (office && !['.json','.sig'].every(ext => release.assets?.some(a => a.name === prefix + ext))) {
    return {available:false, current, edition, version, release:releaseUrl, status:'unsigned',
      message: `已发现办公版 ${version}，该版本尚未提供完整的办公更新签名。当前安装保持可用。`}
  }
  const [raw, signature] = await Promise.all([
    read(releaseAsset(release, prefix + '.json', repository), 65536),
    read(releaseAsset(release, prefix + '.sig', repository), 256),
  ])
  const manifest = authenticate(raw, signature, publicKeys, release.tag_name, office ? validateOfficeManifest : validateManifest)
  const asset = manifest.assets.find(a => a.platform === platform && (!office || a.arch === arch))
  if (!asset) return {available:false, current, edition, version, status:'unsupported-platform', message:'新版尚未提供当前平台的安装包。'}
  return {available:true, current, edition, version, size:asset.size, sha256:asset.sha256,
    ...(office ? {publisherCertSha256:asset.publisherCertSha256} : {}), release:releaseUrl, asset, assetUrl:releaseAsset(release, asset.name, repository)}
}

async function main(command) {
  if (!['check', 'download'].includes(command)) throw Error('用法：client.mjs check|download')
  const settings = config(join(root, 'scripts/updates/channel.json'))
  const { asset, assetUrl, ...result } = await findUpdate(settings, installedProduct(root))
  if (result.available && command === 'download') {
    const cache = join(root, '.aios-updates', 'downloads')
    for (let p = cache; ; p = dirname(p)) {
      if (lstatSync(p, {throwIfNoEntry:false})?.isSymbolicLink()) throw Error('更新路径包含链接')
      if (dirname(p) === p) break
    }
    mkdirSync(cache, { recursive: true, mode: 0o700 })
    const target = join(cache, `${Date.now()}-${asset.name}`)
    await download(assetUrl, asset, target)
    result.path = target
    result.sha256 = asset.sha256
  }
  console.log(JSON.stringify(result))
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { await main(process.argv[2] || 'check') } catch (e) { console.error(e.message); process.exitCode = 1 }
}
