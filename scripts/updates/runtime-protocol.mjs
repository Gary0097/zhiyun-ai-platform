import { createPublicKey, sign, verify } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { compare } from './protocol.mjs'
import { verifyPublisherKey } from './verify-publisher-key.mjs'

export const upstreamRepository = 'agentscope-ai/QwenPaw'
export const runtimePolicy = JSON.parse(readFileSync(new URL('../../apps/zhizaoyunAIOS/runtime-policy.json', import.meta.url)))
const numeric = '(0|[1-9][0-9]*)'
const stableRelease = new RegExp('^' + [numeric, numeric, numeric].join('\\.') + '(?:\\.post' + numeric + ')?$')

function parts(version) {
  const matched = typeof version === 'string' && version.length <= 64 && stableRelease.exec(version)
  if (!matched || matched[0] !== version) throw Error('内核版本必须为正式 x.y.z 或 x.y.z.postN')
  const result = matched.slice(1).map(value => value === undefined ? -1 : Number(value))
  if (!result.every(Number.isSafeInteger)) throw Error('内核版本号超出范围')
  return result
}

export function compareRuntimeVersions(a, b) {
  const left = parts(a), right = parts(b)
  for (let i = 0; i < left.length; i++) {
    if (left[i] !== right[i]) return Math.sign(left[i] - right[i])
  }
  return 0
}

export function isRuntimeAllowed(version, policy = runtimePolicy) {
  return compareRuntimeVersions(version, policy.minVersion) >= 0 &&
    compareRuntimeVersions(version, policy.maxExclusive) < 0 &&
    !policy.blockedVersions.includes(version)
}

export function runtimeAssetName(version) {
  parts(version)
  return `aios-runtime-${version}-win32-x64.zip`
}

// The release body is a mutable pointer. Its value must match the signed sequence.
export function runtimeMetadataNames(release) {
  const pointers = String(release.body ?? '').split(/\r?\n/).filter(line => line.startsWith('aios-runtime-sequence:'))
  if (!pointers.length) return { manifest: 'aios-runtime.json', signature: 'aios-runtime.sig', sequence: null }
  if (pointers.length !== 1) throw Error('重复的内核渠道指针')
  const m = /^aios-runtime-sequence: ([1-9][0-9]*)$/.exec(pointers[0])
  if (!m || !Number.isSafeInteger(Number(m[1]))) throw Error('无效的内核渠道指针')
  const prefix = 'aios-runtime-' + m[1]
  return { manifest: prefix + '.json', signature: prefix + '.sig', sequence: Number(m[1]) }
}

export function validateRuntimeManifest(m, { channel, productVersion, now = Date.now(), policy = runtimePolicy }) {
  if (!m || m.schema !== 2 || m.product !== 'zhiyun-ai-os' || m.edition !== 'office' || m.component !== 'qwenpaw') {
    throw Error('内核清单产品、版本或组件不匹配')
  }
  if (!['stable', 'pilot'].includes(channel) || m.channel !== channel) throw Error('内核渠道不匹配')
  const range = m.compatibleProductRange
  if (!range || compare(productVersion, range.min) < 0 || compare(productVersion, range.maxExclusive) >= 0) {
    throw Error('当前办公版本不在兼容范围内')
  }
  if (!isRuntimeAllowed(m.componentVersion, policy) || !Number.isSafeInteger(m.componentSequence) || m.componentSequence < 1) {
    throw Error('内核版本或组件序号不符合策略')
  }
  if (m.upstreamRepository !== upstreamRepository || typeof m.sourceCommit !== 'string' || !/^[0-9a-f]{40}$/.test(m.sourceCommit) || m.sourceCommit.length !== 40) {
    throw Error('上游来源或源码提交不匹配')
  }
  const issued = Date.parse(m.issuedAt), expires = Date.parse(m.expiresAt)
  if (!Number.isFinite(Number(now)) || !Number.isFinite(issued) || !Number.isFinite(expires) ||
      m.issuedAt !== new Date(issued).toISOString() || m.expiresAt !== new Date(expires).toISOString() ||
      issued > Number(now) || expires <= Number(now) || expires <= issued) {
    throw Error('内核清单已过期或时间无效')
  }
  if (!Array.isArray(m.assets) || m.assets.length !== 1) throw Error('内核清单需单一 Windows x64 资产')
  const asset = m.assets[0]
  if (!asset || asset.platform !== 'win32' || asset.arch !== 'x64' || asset.name !== runtimeAssetName(m.componentVersion) ||
      typeof asset.sha256 !== 'string' || asset.sha256.length !== 64 || !/^[0-9a-f]{64}$/.test(asset.sha256) ||
      !Number.isSafeInteger(asset.size) || asset.size < 1 || asset.size > 16 * 1024 ** 3) {
    throw Error('内核清单的资产无效')
  }
  return m
}

export function authenticateRuntimeManifest(raw, signature, keys, context) {
  if (!Buffer.isBuffer(raw) || raw.length > 65536 || !Buffer.isBuffer(signature) || signature.length !== 64 || !Array.isArray(keys)) {
    throw Error('内核清单或签名格式无效')
  }
  const valid = keys.some(pem => {
    try {
      const key = createPublicKey(pem)
      return key.asymmetricKeyType === 'ed25519' && verify(null, raw, key, signature)
    } catch { return false }
  })
  if (!valid) throw Error('内核清单签名无效')
  return validateRuntimeManifest(JSON.parse(raw.toString('utf8')), context)
}

export function signRuntimeManifest(raw, privateKey, publicKeys) {
  verifyPublisherKey(publicKeys, privateKey)
  const manifest = JSON.parse(raw.toString('utf8'))
  validateRuntimeManifest(manifest, { channel: manifest.channel, productVersion: runtimePolicy.compatibleProductRange.min })
  return sign(null, raw, privateKey)
}
