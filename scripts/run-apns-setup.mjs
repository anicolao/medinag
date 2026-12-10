// Load dotenv data, never execute it as shell code or print credentials.
import { readFileSync, chmodSync } from 'node:fs';
import { parseEnv } from 'node:util';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('..', import.meta.url));
const filename = path.join(root, '.env');
let settings = {};
try {
  settings = parseEnv(readFileSync(filename, 'utf8'));
  if (settings.FASTLANE_PASSWORD) chmodSync(filename, 0o600);
} catch (error) { if (error.code !== 'ENOENT') throw error; }
const username = process.env.MEDINAG_APPLE_ID || settings.MEDINAG_APPLE_ID;
if (!username) throw new Error('Set MEDINAG_APPLE_ID to the Apple ID for team ZHQLA4T47N.');
const ruby = process.env.MEDINAG_APNS_RUBY;
const directory = process.env.MEDINAG_APNS_TOOL_DIR;
if (!ruby || !directory) throw new Error('Use npm run apns:configure to select the pinned Ruby and fastlane.');
const environment = {
  ...process.env,
  GEM_HOME: directory, GEM_PATH: directory,
  MEDINAG_APPLE_ID: username,
  FASTLANE_OPT_OUT_USAGE: '1', FASTLANE_SKIP_UPDATE_CHECK: '1',
  FASTLANE_HIDE_CHANGELOG: '1', FASTLANE_HIDE_GITHUB_ISSUES: '1'
};
const password = process.env.FASTLANE_PASSWORD || settings.FASTLANE_PASSWORD;
if (password) environment.FASTLANE_PASSWORD = password;
delete environment.SPACESHIP_DEBUG;
const result = spawnSync(ruby, [path.join(directory, 'bin/fastlane'), 'configure_apns'], {
  cwd: root, env: environment, stdio: 'inherit'
});
if (result.error) throw result.error;
process.exit(result.status ?? 1);
