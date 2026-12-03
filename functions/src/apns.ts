import { getApp } from 'firebase-admin/app';
import { connect } from 'node:http2';
import { createPrivateKey, sign } from 'node:crypto';

interface Credentials { keyId: string; teamId: string; privateKey: string }
let cached: { jwt: string; expires: number } | undefined;
async function providerToken(): Promise<string> {
  if (cached && cached.expires > Date.now()) return cached.jwt;
  const credential = getApp().options.credential;
  if (!credential) throw Object.assign(new Error('Runtime credentials missing'), { code: 'APNS_NOT_CONFIGURED' });
  const auth = await credential.getAccessToken();
  const project = process.env.GCLOUD_PROJECT;
  if (!project) throw Object.assign(new Error('Project missing'), { code: 'APNS_NOT_CONFIGURED' });
  const response = await fetch(`https://secretmanager.googleapis.com/v1/projects/${project}/secrets/MEDINAG_APNS_CREDENTIALS/versions/latest:access`, {
    headers: { Authorization: `Bearer ${auth.access_token}` }, signal: AbortSignal.timeout(10_000)
  });
  if (!response.ok) throw Object.assign(new Error('APNs provider credential unavailable'), { code: `APNS_SECRET_${response.status}` });
  const value = await response.json() as { payload?: { data?: string } };
  const config = JSON.parse(Buffer.from(value.payload?.data ?? '', 'base64').toString()) as Credentials;
  if (!/^[A-Z0-9]{10}$/.test(config.keyId) || config.teamId !== 'ZHQLA4T47N') {
    throw Object.assign(new Error('APNs key/team configuration invalid'), { code: 'APNS_INVALID_CONFIG' });
  }
  const encode = (value: object): string => Buffer.from(JSON.stringify(value)).toString('base64url');
  const issued = Math.floor(Date.now() / 1000);
  const input = `${encode({ alg: 'ES256', kid: config.keyId })}.${encode({ iss: config.teamId, iat: issued })}`;
  const signature = sign('sha256', Buffer.from(input), { key: createPrivateKey(config.privateKey), dsaEncoding: 'ieee-p1363' }).toString('base64url');
  cached = { jwt: `${input}.${signature}`, expires: Date.now() + 45 * 60_000 };
  return cached.jwt;
}

/** Real HTTP/2 APNs provider request. HTTP 200 is acceptance, not a wake receipt. */
export async function sendPhonePing(token: string, environment: string, payload: Record<string, string>, expiresAt: number): Promise<string> {
  if (!/^[a-f0-9]+$/.test(token) || token.length % 2 || token.length > 512) {
    throw Object.assign(new Error('Invalid device token'), { code: 'APNS_INVALID_DEVICE_TOKEN' });
  }
  const jwt = await providerToken();
  return new Promise((resolve, reject) => {
    const session = connect(environment === 'development' ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com');
    const fail = (error: Error): void => { session.destroy(); reject(error); };
    session.on('error', fail);
    session.setTimeout(10_000, () => fail(Object.assign(new Error('APNs timeout'), { code: 'APNS_TIMEOUT' })));
    const request = session.request({ ':method': 'POST', ':path': `/3/device/${token}`,
      authorization: `bearer ${jwt}`, 'apns-topic': 'org.boardgamescafe.medinag',
      'apns-push-type': 'background', 'apns-priority': '5',
      'apns-expiration': String(Math.floor(expiresAt / 1000)), 'apns-collapse-id': 'medinag-phone-ping' });
    let status = 0, id = '', body = '';
    request.on('response', headers => { status = Number(headers[':status']); id = String(headers['apns-id'] ?? ''); });
    request.on('data', chunk => { if (body.length < 4096) body += String(chunk); });
    request.on('error', fail);
    request.on('end', () => {
      session.close();
      if (status === 200) resolve(id);
      else {
        let reason = `HTTP_${status}`;
        try { reason = String(JSON.parse(body).reason ?? reason); } catch { /* no provider body */ }
        reject(Object.assign(new Error('APNs dispatch rejected'), { code: `APNS_${reason}` }));
      }
    });
    request.end(JSON.stringify({ aps: { 'content-available': 1 }, ...payload }));
  });
}
