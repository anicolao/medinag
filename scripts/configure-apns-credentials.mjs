#!/usr/bin/env node
// Stores a real Apple APNs provider key and grants only this secret to the
// deployed ping sender. Never prints key material or writes it to the repo.
import { readFile, realpath } from 'node:fs/promises';
import { createPrivateKey } from 'node:crypto';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const args = process.argv.slice(2);
const value = name => args[args.indexOf(name) + 1];
const keyId = args.includes('--key-id') ? value('--key-id') : '';
const filename = args.includes('--private-key') ? value('--private-key') : '';
if (!/^[A-Z0-9]{10}$/.test(keyId) || !filename) {
  throw new Error('Usage: node scripts/configure-apns-credentials.mjs --key-id APPLE_APNS_KEY_ID --private-key /private/path/AuthKey_ID.p8 (NOT the App Store Connect upload key)');
}
const keyPath = await realpath(filename);
const repository = fileURLToPath(new URL('..', import.meta.url));
if (keyPath.startsWith(repository.endsWith(path.sep) ? repository : `${repository}${path.sep}`)) throw new Error('Keep the provider private key outside this repository.');
if (keyId === (process.env.MEDINAG_ASC_KEY_ID || process.env.HUNGER_ASC_KEY_ID)) throw new Error('An App Store Connect key cannot be used as an APNs provider key.');
const privateKey = await readFile(keyPath, 'utf8');
const parsed = createPrivateKey(privateKey);
if (parsed.asymmetricKeyType !== 'ec' || parsed.asymmetricKeyDetails.namedCurve !== 'prime256v1') throw new Error('An Apple APNs ES256 (.p8) private key is required.');
const require = createRequire(import.meta.url);
const auth = require('firebase-tools/lib/auth.js');
const account = auth.getAllAccounts().find(account => account.user.email === 'alex@boardgamescafe.org');
if (!account) throw new Error('Sign into firebase-tools as alex@boardgamescafe.org without revoking other accounts.');
const token = await auth.getAccessToken(account.tokens.refresh_token, ['https://www.googleapis.com/auth/cloud-platform']);
const headers = { Authorization: `Bearer ${token.access_token}`, 'Content-Type': 'application/json' };
const request = async (url, method = 'GET', body) => {
  const response = await fetch(url, { method, headers, body: body ? JSON.stringify(body) : undefined });
  if (!response.ok) throw new Error(`Cloud setup request failed (${response.status}); no credentials printed.`);
  return response.json();
};
const fn = await request('https://cloudfunctions.googleapis.com/v2/projects/medinag/locations/us-central1/functions/dispatchPhonePing');
const principal = fn.serviceConfig?.serviceAccountEmail;
if (!principal) throw new Error('Deploy dispatchPhonePing before granting its runtime access.');
const base = 'https://secretmanager.googleapis.com/v1/projects/medinag';
const secret = `${base}/secrets/MEDINAG_APNS_CREDENTIALS`;
const existing = await fetch(secret, { headers });
if (existing.status === 404) await request(`${base}/secrets?secretId=MEDINAG_APNS_CREDENTIALS`, 'POST', { replication: { automatic: {} } });
else if (!existing.ok) throw new Error(`Cannot inspect provider secret (${existing.status}).`);
const version = await request(`${secret}:addVersion`, 'POST', {
  payload: { data: Buffer.from(JSON.stringify({ keyId, teamId: 'ZHQLA4T47N', privateKey })).toString('base64') }
});
const policy = await request(`${secret}:getIamPolicy?options.requestedPolicyVersion=3`);
policy.bindings ??= [];
let binding = policy.bindings.find(binding => binding.role === 'roles/secretmanager.secretAccessor' && !binding.condition);
if (!binding) { binding = { role: 'roles/secretmanager.secretAccessor', members: [] }; policy.bindings.push(binding); }
const member = `serviceAccount:${principal}`;
if (!binding.members.includes(member)) binding.members.push(member);
await request(`${secret}:setIamPolicy`, 'POST', { policy });
console.log(`Stored APNs credential in ${version.name}; granted this secret only to ${principal}. Existing keys were not revoked. Redeploy dispatchPhonePing to clear any cached provider JWT after rotating an existing key.`);
