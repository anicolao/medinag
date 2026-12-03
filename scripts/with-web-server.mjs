import { spawn } from 'node:child_process';
import process from 'node:process';
import { build, preview } from 'vite';

const separator = process.argv.indexOf('--');
if (separator < 0 || separator === process.argv.length - 1) {
  throw new Error('usage: node scripts/with-web-server.mjs -- <command> [args...]');
}

// Automated connected stories exercise the same compiled assets we publish,
// against their real Auth/Firestore emulators. Finish compilation before the
// story starts: a listening dev server can still be cold-compiling Firebase
// dependencies when the first two-second navigation/assertion begins.
await build({ configFile: 'web/vite.config.ts' });
const server = await preview({
  configFile: 'web/vite.config.ts',
  preview: { host: '127.0.0.1', port: 5174, strictPort: true }
});

const [command, ...arguments_] = process.argv.slice(separator + 1);
const child = spawn(command, arguments_, {
  stdio: 'inherit',
  env: { ...process.env, MEDINAG_E2E_EXTERNAL_WEB_SERVER: 'true' }
});
for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => child.kill(signal));
}
try {
  const result = await new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('exit', (code, signal) => resolve({ code, signal }));
  });
  process.exitCode = result.code ?? 1;
} finally {
  server.httpServer.closeAllConnections();
  await new Promise((resolve, reject) => server.httpServer.close(error => error ? reject(error) : resolve()));
}
