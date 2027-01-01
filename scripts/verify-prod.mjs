#!/usr/bin/env node
// Post-deploy live verification (P0 checklist). Read-only GET only,
// formal custom domain only, no token, never opens a room or sends data.
// Usage: node scripts/verify-prod.mjs [--expected-version <x>] [--selftest]
// Note: the relay exposes protocol version ({"ok":true,"version":1}) at
// /v1/health, not the app release version; --expected-version is accepted
// and reported but cannot be enforced against the relay today.
const BASE = 'https://agent-bridge.craftstead.app';
const args = process.argv.slice(2);
const expectedVersion = args.includes('--expected-version')
  ? args[args.indexOf('--expected-version') + 1]
  : null;
const selftest = args.includes('--selftest');

// Route inventory from apps/relay/src/index.ts.
const probes = [
  { path: '/', expect: [200], note: 'web client shell' },
  { path: '/v1/health', expect: [200], note: 'relay health, protocol version', health: true },
  { path: '/v1/ws', expect: [426], note: 'ws route exists, plain GET rejected (no room opened)' },
];
if (selftest) probes.push({ path: '/v1/__p0_verify_missing__', expect: [404], note: 'selftest: missing route must 404' });

let pass = 0;
let fail = 0;
for (const p of probes) {
  try {
    const res = await fetch(BASE + p.path, { method: 'GET', redirect: 'manual' });
    let ok = p.expect.includes(res.status);
    let extra = '';
    if (p.health) {
      const body = await res.json().catch(() => null);
      extra = ` ok=${body?.ok} protocolVersion=${body?.version}`;
      if (body?.ok !== true) ok = false;
    }
    console.log(`${ok ? 'PASS' : 'FAIL'} GET ${p.path} -> ${res.status} (expect ${p.expect.join('/')})${extra} ${p.note}`);
    ok ? pass++ : fail++;
  } catch (e) {
    console.log(`FAIL GET ${p.path} -> ${e.message} ${p.note}`);
    fail++;
  }
}
if (expectedVersion) {
  console.log(`INFO --expected-version ${expectedVersion}: relay exposes no app version endpoint, not enforced (compare GitHub release / CHANGELOG instead)`);
}
console.log(`verify:prod ${pass} passed, ${fail} failed (${BASE})`);
process.exit(fail ? 1 : 0);
