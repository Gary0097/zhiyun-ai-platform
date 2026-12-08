import assert from 'node:assert/strict'
import test from 'node:test'
import {rolloutPlan} from './rollout-runtime.mjs'

const time = Date.parse('2026-12-08T00:00:00Z')
const day = 86_400_000
const candidate = {version: '2.3.0.post1', commit: 'a'.repeat(40)}
const latest = {componentVersion: candidate.version, sourceCommit: candidate.commit, assets: [{sha256: 'b'.repeat(64)}],
  issuedAt: new Date(time - day).toISOString(), expiresAt: new Date(time + 30 * day).toISOString()}

test('first component requires Windows qualification; observation does not promote early', () => {
  assert.equal(rolloutPlan(candidate, null, null, time).action, 'qualify')
  assert.equal(rolloutPlan(candidate, latest, null, time - 1).action, 'idle')
  assert.equal(rolloutPlan(candidate, latest, null, time).action, 'promote')
})
test('minor updates require 72 hours and an already published candidate cannot be substituted', () => {
  const minor = {...candidate, version: '2.4.0'}
  const pilot = {...latest, componentVersion: minor.version}
  assert.equal(rolloutPlan(minor, pilot, latest, time + day).action, 'idle')
  assert.equal(rolloutPlan(minor, pilot, latest, time + 2 * day).action, 'promote')
  assert.throws(() => rolloutPlan({...minor, commit: 'c'.repeat(40)}, pilot, latest, time), /changed/)
})
test('current channels do not rebuild; renewal uses the previously authenticated bytes', () => {
  assert.equal(rolloutPlan(candidate, null, latest, time).action, 'idle')
  assert.equal(rolloutPlan(candidate, null, latest, time + 25 * day).action, 'renew')
  assert.equal(rolloutPlan({...candidate, version: '2.2.2'}, latest, latest, time).action, 'idle')
})
