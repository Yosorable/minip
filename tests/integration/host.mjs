import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { mkdir, mkdtemp, readFile, realpath, rm, stat, utimes, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs, promisify } from 'node:util';
import { createServer } from '../../packages/vite-plugin-minip/node_modules/vite/dist/node/index.js';

const run = promisify(execFile);
const { values } = parseArgs({ options: { app: { type: 'string' }, artifacts: { type: 'string' } } });
if (!values.app) throw new Error('Pass --app /path/to/Debug-iphonesimulator/minip.app after building the host.');
const appBundle = await realpath(values.app);
const developerDirectory = (await run('xcode-select', ['-p'])).stdout.trim();
const simulatorApplication = path.join(developerDirectory, 'Applications/Simulator.app');
if (!(await stat(simulatorApplication).catch(() => undefined))?.isDirectory()) {
  throw new Error('This manual integration test requires the Simulator graphical application to confirm iOS Open in Minip dialogs. Use test:bridge, test:tooling, and test:native in a headless environment.');
}
const artifacts = path.resolve(values.artifacts ?? path.join(tmpdir(), `minip-host-results-${randomUUID()}`));
await mkdir(artifacts, { recursive: true });
const root = await realpath(await mkdtemp(path.join(tmpdir(), 'minip-host-fixture-')));
const pluginPath = fileURLToPath(new URL('../../packages/vite-plugin-minip/dist/index.js', import.meta.url));
const bridgeDirectory = fileURLToPath(new URL('../../packages/bridge/dist/', import.meta.url));
const app = { appId: `host-test-${randomUUID()}`, apiVersion: 2, name: 'host-tests', homepage: 'index.html' };
const reports = new Map();
const waiters = new Map();
let server;
let device;

async function simctl(...args) {
  return (await run('xcrun', ['simctl', ...args], { timeout: 180_000, maxBuffer: 8 * 1024 * 1024 })).stdout.trim();
}

function waitFor(stage) {
  if (reports.has('error')) return Promise.reject(new Error(JSON.stringify(reports.get('error'))));
  if (reports.has(stage)) return Promise.resolve(reports.get(stage));
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => { waiters.delete(stage); reject(new Error(`Timed out waiting for ${stage}`)); }, 90_000);
    waiters.set(stage, { resolve(value) { clearTimeout(timeout); resolve(value); }, reject(error) { clearTimeout(timeout); reject(error); } });
  });
}

async function checkWebProfiles(serverURL) {
  const container = await simctl('get_app_container', device, 'com.lzyable.minip', 'data');
  const reportURL = new URL('__minip_tests__/report', serverURL).href;
  for (const name of ['A', 'B']) {
    const directory = path.join(container, 'Documents', name);
    await mkdir(directory);
    await writeFile(path.join(directory, 'app.json'), JSON.stringify({
      ...app, name, appId: `${app.appId}-${name}`, webServerEnabled: true,
    }));
    await writeFile(path.join(directory, 'index.html'), '<!doctype html><script src="main.js"></script>');
    const script = path.join(directory, 'main.js');
    await writeFile(script, `
      const owner = '${name}';
      const previous = localStorage.getItem('owner');
      const cookie = document.cookie;
      localStorage.setItem('owner', owner);
      document.cookie = 'owner=' + owner + '; Max-Age=3600; Path=/';
      fetch(${JSON.stringify(reportURL)}, {
        method: 'POST', body: JSON.stringify({ stage: 'profile', owner, previous, cookie, origin: location.origin })
      });
    `);
    // Both projects serve different scripts with identical paths, sizes and timestamps.
    await utimes(script, 1700000000, 1700000000);
  }
  for (const [name, previous] of [['A', null], ['B', null], ['A', 'A']]) {
    reports.delete('profile');
    await simctl('openurl', device, `minip://open/${app.appId}-${name}`);
    const result = await waitFor('profile');
    assert.equal(result.origin, 'http://127.0.0.1:60008');
    assert.equal(result.owner, name);
    assert.equal(result.previous, previous);
    assert.equal(result.cookie, previous ? `owner=${previous}` : '');
  }
  console.log('PASS same-origin projects isolate scripts, cookies and localStorage across A → B → A');
}

try {
  await mkdir(path.join(root, 'public'));
  await writeFile(path.join(root, 'app.json'), JSON.stringify(app));
  await writeFile(path.join(root, 'index.html'), '<!doctype html><meta name="viewport" content="width=device-width"><h1>Minip filesystem integration tests</h1><pre id="result">Running…</pre><script type="module" src="/main.js"></script>');
  await writeFile(path.join(root, 'public', 'seed.txt'), 'initial');
  await writeFile(path.join(root, 'vite.config.mjs'), `import minip from ${JSON.stringify(pluginPath)}; export default {
    plugins: [minip({ qrCode: false })],
    resolve: { alias: {
      'minip-bridge/fs': ${JSON.stringify(path.join(bridgeDirectory, 'fs/index.mjs'))},
      'minip-bridge/path': ${JSON.stringify(path.join(bridgeDirectory, 'path/index.mjs'))},
      'minip-bridge': ${JSON.stringify(path.join(bridgeDirectory, 'index.mjs'))}
    } }
  };`);
  await writeFile(path.join(root, 'main.js'), `
import * as fs from 'minip-bridge/fs';
import * as path from 'minip-bridge/path';
import { sqliteOpenDB, sqliteCloseDB, sqliteExecute } from 'minip-bridge';
const check = (condition, message) => { if (!condition) throw new Error(message); };
async function report(value) {
  document.querySelector('#result').textContent = JSON.stringify(value, null, 2);
  await fetch(new URL('__minip_tests__/report', '__MINIP_TEST_SERVER_URL__'), { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(value) });
}
(async () => {
try {
  const apiVersion = window.__minipRuntime.apiVersion;
  if (apiVersion === 2) {
    check(location.protocol === 'file:', 'API 2 must execute the synchronized package');
    check(!document.querySelector('script[src*="/@vite/client"]'), 'Native package pages must not connect to Vite HMR');
    check(JSON.stringify(await fs.readdir('/')) === JSON.stringify(['app', 'data', 'tmp']), 'Virtual root listing');
    check(fs.statSync('/').isDirectory(), 'Virtual root stat');
    check(path.resolve('durable.txt') === '/data/durable.txt', 'Version 2 working directory');
    const manifest = JSON.parse(await fs.readFile('/app/app.json', 'utf-8'));
    check(manifest.apiVersion === 2, 'Mirrored app.json');
    let rejected = false;
    try { await fs.writeFile('/app/seed.txt', 'must not write'); } catch (error) { rejected = error.code === 'PERMISSION_DENIED'; }
    check(rejected, 'Read-only package write rejection');
    const seed = await fs.readFile('/app/seed.txt', 'utf-8');
    if (seed === 'initial') {
      if (!fs.existsSync('durable.txt')) await fs.writeFile('durable.txt', 'persistent');
      if (!fs.existsSync('/tmp/session.txt')) fs.writeFileSync('/tmp/session.txt', String(Date.now()));
      const database = await sqliteOpenDB('/data/test.db');
      await sqliteExecute(database, 'CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, value TEXT)', []);
      await sqliteExecute(database, 'INSERT OR IGNORE INTO notes VALUES (1, ?)', ['persistent row']);
      await sqliteCloseDB(database);
      await report({ stage: 'modern-initial', apiVersion, token: fs.readFileSync('/tmp/session.txt', 'utf-8') });
    } else {
      check(seed === 'updated', 'Updated package bytes');
      check(await fs.readFile('durable.txt', 'utf-8') === 'persistent', 'Data survived reload');
      const database = await sqliteOpenDB('test.db');
      const rows = await sqliteExecute(database, 'SELECT value FROM notes WHERE id = 1', []);
      check(rows.reader && rows.entityData[0].value === 'persistent row', 'SQLite survived reload');
      await sqliteCloseDB(database);
      await report({ stage: 'modern-updated', apiVersion, token: fs.readFileSync('/tmp/session.txt', 'utf-8') });
    }
  } else {
    check(apiVersion === 1, 'Legacy API version');
    check(path.resolve('durable.txt') === '/durable.txt', 'Legacy working root');
    check(await fs.readFile('/durable.txt', 'utf-8') === 'persistent', 'Legacy path accesses original data');
    check((await fs.readdir('/')).includes('test.db'), 'Legacy root enumerates data');
    if (!fs.existsSync('/app')) await fs.mkdir('/app');
    await fs.writeFile('/app/old-name.txt', 'legacy namespace');
    check(fs.readFileSync('app/old-name.txt', 'utf-8') === 'legacy namespace', 'Legacy /app stays a data subdirectory');
    await report({ stage: 'legacy', apiVersion });
  }
} catch (error) {
  await report({ stage: 'error', message: error.message, code: error.code, stack: error.stack });
}
})();
`);

  server = await createServer({
    root, logLevel: 'warn',
    server: { host: '127.0.0.1', port: 0, fs: { allow: [root, bridgeDirectory] } },
    plugins: [{
      name: 'minip:host-test-reports',
      apply: 'serve',
      configureServer(vite) {
        let requested = false;
        vite.middlewares.use((request, _response, next) => {
          if (!requested && request.url?.startsWith('/__minip__/app.json')) {
            requested = true;
            console.log('Host requested development files');
          }
          next();
        });
        vite.middlewares.use('/__minip_tests__/report', (request, response) => {
          response.setHeader('Access-Control-Allow-Origin', '*');
          response.setHeader('Access-Control-Allow-Headers', 'Content-Type');
          response.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
          if (request.method === 'OPTIONS') { response.statusCode = 204; response.end(); return; }
          if (request.method !== 'POST') { response.statusCode = 405; response.end(); return; }
          const chunks = [];
          request.on('data', (chunk) => chunks.push(chunk));
          request.on('end', () => {
            const value = JSON.parse(Buffer.concat(chunks).toString());
            reports.set(value.stage, value);
            if (value.stage === 'error') {
              for (const waiter of waiters.values()) waiter.reject(new Error(JSON.stringify(value)));
              waiters.clear();
            } else {
              waiters.get(value.stage)?.resolve(value);
              waiters.delete(value.stage);
            }
            response.end('ok');
          });
        });
      },
    }],
  });
  await server.listen();
  const serverURL = `http://127.0.0.1:${server.httpServer.address().port}/`;
  const sourcePath = path.join(root, 'main.js');
  await writeFile(sourcePath, (await readFile(sourcePath, 'utf8')).replace('__MINIP_TEST_SERVER_URL__', serverURL));
  const link = `minip://dev/${encodeURIComponent(serverURL)}`;
  const available = JSON.parse(await simctl('list', '--json'));
  const runtimes = available.runtimes.filter((entry) => entry.isAvailable && entry.name.startsWith('iOS ')).sort((left, right) => right.version.localeCompare(left.version, undefined, { numeric: true }));
  const runtime = runtimes.find((entry) => entry.supportedDeviceTypes?.some((type) => type.name === 'iPhone 17')) ?? runtimes[0];
  const type = runtime?.supportedDeviceTypes?.find((entry) => entry.name === 'iPhone 17')
    ?? runtime?.supportedDeviceTypes?.find((entry) => entry.productFamily === 'iPhone')
    ?? available.devicetypes.find((entry) => entry.name.startsWith('iPhone'));
  assert.ok(runtime && type, 'An iOS simulator runtime and phone device type are required');
  device = await simctl('create', `Minip API tests ${randomUUID()}`, type.identifier, runtime.identifier);
  console.log(`Booting isolated simulator ${device}`);
  await simctl('boot', device);
  await simctl('bootstatus', device, '-b');
  await run('open', ['-a', simulatorApplication, '--args', '-CurrentDeviceUDID', device]);
  await simctl('install', device, appBundle);
  console.log('Accept the iOS Open in Minip dialog in Simulator to continue this manual test.');
  await simctl('openurl', device, link);
  console.log('Development link opened');
  const initial = await waitFor('modern-initial');
  console.log('PASS native runtime selection, package reads, read-only errors, data/temp writes, and SQLite');
  await writeFile(path.join(root, 'public', 'seed.txt'), 'updated');
  const updated = await waitFor('modern-updated');
  assert.equal(updated.token, initial.token, 'Temporary files must survive package reloads');
  console.log('PASS complete package refresh preserves temporary and persistent data');
  await writeFile(path.join(root, 'app.json'), JSON.stringify({ ...app, apiVersion: 1 }));
  await simctl('openurl', device, link);
  await waitFor('legacy');
  console.log('PASS API 1 keeps old paths and reads the same persistent files');
  await checkWebProfiles(serverURL);
  await writeFile(path.join(artifacts, 'reports.json'), JSON.stringify([...reports.values()], null, 2));
  console.log(`Host integration reports: ${artifacts}`);
} catch (error) {
  if (device) {
    await simctl('io', device, 'screenshot', path.join(artifacts, 'failure.png')).catch(() => {});
    const logs = await simctl('spawn', device, 'log', 'show', '--last', '3m', '--debug', '--style', 'compact', '--predicate', 'process == "minip"').catch(() => '');
    await writeFile(path.join(artifacts, 'host.log'), logs);
  }
  await writeFile(path.join(artifacts, 'reports.json'), JSON.stringify([...reports.values()], null, 2));
  console.error(`Host integration failed; artifacts: ${artifacts}`);
  throw error;
} finally {
  for (const waiter of waiters.values()) waiter.reject(new Error('Test session closed'));
  if (device) {
    await simctl('shutdown', device).catch(() => {});
    await simctl('delete', device).catch(() => {});
  }
  await server?.close();
  await rm(root, { recursive: true, force: true });
}
