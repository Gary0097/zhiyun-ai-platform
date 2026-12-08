import { createHash } from 'node:crypto'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import assert from 'node:assert/strict'
import test from 'node:test'
import { publishChannel } from './publish-runtime.mjs'
import { createRuntimeManifest } from './sign-runtime.mjs'
import { runtimeAssetName, runtimeMetadataNames } from './runtime-protocol.mjs'

test('channel pointer accepts only a unique bounded positive sequence; fixed pair remains readable', () => {
  assert.equal(runtimeMetadataNames({}).manifest, 'aios-runtime.json')
  assert.deepEqual(runtimeMetadataNames({body: 'release notes\r\naios-runtime-sequence: 52\r\n'}),
    {manifest: 'aios-runtime-52.json', signature: 'aios-runtime-52.sig', sequence: 52})
  for (const body of ['aios-runtime-sequence: 0', 'aios-runtime-sequence: 1\naios-runtime-sequence: 1',
    'aios-runtime-sequence: abc', 'aios-runtime-sequence: 99999999999999999999']) assert.throws(() => runtimeMetadataNames({body}))
})

test('publishing can resume partial uploads, same bytes are idempotent, and a failed upload preserves the previous pointer', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'runtime-publish-test-')), version = '2.3.0.post1'
  try {
    const payload = Buffer.from('fixture')
    await writeFile(join(dir, runtimeAssetName(version)), payload)
    const manifest = await createRuntimeManifest(dir, { version, commit: 'a'.repeat(40), sequence: 12, channel: 'pilot' })
    const raw = Buffer.from(JSON.stringify(manifest))
    const sig = Buffer.alloc(64)
    const release = { tag_name: 'aios-runtime-pilot', body: 'aios-runtime-sequence: 11', prerelease: false }
    const items = new Map()
    let fail = true, uploads = 0
    const api = {
      open: () => release, assets: () => [...items.values()], removeIncomplete: id => {
        for (const [name, item] of items) if (item.id === id) items.delete(name)
      },
      upload: (id, item) => {
        if (item.name.endsWith('.sig') && fail) throw Error('interrupted')
        const a = {id: ++uploads, name: item.name, state: 'uploaded', size: item.size, digest: 'sha256:' + item.sha256}
        items.set(item.name, a)
        return a
      },
      point: (id, tag, sequence) => { release.body = 'aios-runtime-sequence: ' + sequence }
    }
    const publish = () => publishChannel(manifest, raw, sig, dir, api)
    await assert.rejects(publish(), /interrupted/)
    assert.equal(runtimeMetadataNames(release).sequence, 11)
    assert.equal(uploads, 2)
    // A failed empty GitHub starter entry on retry can be safely replaced.
    items.set('aios-runtime-12.sig', {id: 90, name: 'aios-runtime-12.sig', size: 0, state: 'starter'})
    fail = false
    await publish()
    assert.equal(runtimeMetadataNames(release).sequence, 12)
    assert.equal(uploads, 3)
    await publish()
    assert.equal(uploads, 3)
    items.get(runtimeAssetName(version)).digest = 'sha256:' + createHash('sha256').update('unrelated').digest('hex')
    await assert.rejects(publish(), /Immutable asset/)
    release.body = 'aios-runtime-sequence: 13'
    await assert.rejects(publish(), /backwards/)
    assert.equal(runtimeMetadataNames(release).sequence, 13)
  } finally { await rm(dir, {recursive:true,force:true}) }
})
