import { appendFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { compareRuntimeVersions, isRuntimeAllowed, runtimePolicy, upstreamRepository } from './runtime-protocol.mjs'

const github = `https://api.github.com/repos/${upstreamRepository}`
const pypi = 'https://pypi.org/pypi/qwenpaw'

async function readJson(url, { allowMissing = false } = {}) {
  const headers = { 'User-Agent': 'Zhizaoyun-AIOS-Release' }
  if (new URL(url).origin === 'https://api.github.com' && process.env.GH_TOKEN) {
    headers.Authorization = `Bearer ${process.env.GH_TOKEN}`
  }
  const response = await fetch(url, { headers, redirect: 'error', signal: AbortSignal.timeout(30000) })
  if (allowMissing && response.status === 404) return null
  if (!response.ok) throw Error(`Upstream metadata: HTTP ${response.status} for ${url}`)
  return response.json()
}

async function candidateFor(read, version) {
  const metadata = await read(`${pypi}/${version}/json`, { allowMissing: true })
  if (!metadata || metadata.info?.yanked) return null
  if (metadata.info?.name?.toLowerCase() !== 'qwenpaw' || metadata.info?.version !== version || !Array.isArray(metadata.urls)) {
    throw Error('PyPI 项目名或版本不匹配')
  }
  const filename = `qwenpaw-${version}-py3-none-any.whl`
  const wheels = metadata.urls.filter(f => f.packagetype === 'bdist_wheel' && f.filename === filename && f.yanked === false)
  if (wheels.length !== 1) return null
  const f = wheels[0], url = new URL(f.url), digest = f.digests?.sha256
  if (url.origin !== 'https://files.pythonhosted.org' || url.username || url.password || url.search || url.hash ||
      url.pathname.split('/').at(-1) !== filename || !Number.isSafeInteger(f.size) || f.size <= 0 ||
      typeof digest !== 'string' || digest.length !== 64 || !/^[0-9a-f]{64}$/.test(digest)) {
    throw Error('PyPI wheel 来源、名称、大小或摘要无效')
  }
  const tag = `v${version}`
  const { sha } = await read(`${github}/commits/${tag}`)
  if (typeof sha !== 'string' || sha.length !== 40 || !/^[0-9a-f]{40}$/.test(sha)) throw Error('GitHub 提交无效')
  return { version, commit: sha, tag, wheel: { filename, url: url.href, sha256: digest, size: f.size } }
}

export async function discoverRuntime({ version, read = readJson, policy = runtimePolicy } = {}) {
  if (version !== undefined) {
    if (!isRuntimeAllowed(version, policy)) throw Error('指定内核版本超出客户端策略')
    const release = await read(`${github}/releases/tags/v${version}`)
    if (release.draft !== false || release.prerelease !== false || release.tag_name !== `v${version}`) throw Error('上游未发布该正式标签')
    const result = await candidateFor(read, version)
    if (!result) throw Error('该上游正式版缺少未被撤回且可用的 wheel')
    return result
  }
  const versions = new Set()
  for (let page = 1; ; page++) {
    const list = await read(`${github}/releases?per_page=100&page=${page}`)
    if (!Array.isArray(list)) throw Error('GitHub 发布列表无效')
    for (const release of list) {
      if (release.draft !== false || release.prerelease !== false || !release.tag_name?.startsWith('v')) continue
      const v = release.tag_name.slice(1)
      try { if (isRuntimeAllowed(v, policy)) versions.add(v) } catch { /* Other tag formats are not runtime candidates. */ }
    }
    if (list.length < 100) break
  }
  // A beta, a withdrawn release, or a newer major must not hide a supported maintenance release.
  for (const v of [...versions].sort((a, b) => compareRuntimeVersions(b, a))) {
    const result = await candidateFor(read, v)
    if (result) return result
  }
  return null
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const args = process.argv.slice(2)
    if (args.length && (args.length !== 2 || args[0] !== '--version')) throw Error('用法：discover-runtime.mjs [--version x.y.z[.postN]]')
    const result = await discoverRuntime({ version: args[1] })
    if (process.env.GITHUB_OUTPUT && result) {
      const { version, commit, tag, wheel } = result
      const outputs = { version, commit, tag, wheel_name: wheel.filename, wheel_url: wheel.url, wheel_sha256: wheel.sha256, wheel_size: wheel.size }
      appendFileSync(process.env.GITHUB_OUTPUT, Object.entries(outputs).map(([k, v]) => `${k}=${v}\n`).join(''))
    }
    console.log(JSON.stringify(result))
  } catch (e) { console.error(e.message); process.exitCode = 1 }
}
