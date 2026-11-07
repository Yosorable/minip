import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { afterEach, test } from 'node:test';
import vm from 'node:vm';
import * as fs from '../../packages/bridge/dist/fs/index.mjs';
import * as path from '../../packages/bridge/dist/path/index.mjs';

const require = createRequire(new URL('../../packages/bridge/package.json', import.meta.url));
const { encode, decode } = require('@msgpack/msgpack');
const runtimeSource = await readFile(new URL('../../ios/minip/Resources/BridgeRuntime/minip-runtime.js', import.meta.url), 'utf8');

afterEach(() => { delete globalThis.window; });

function host(apiVersion) {
  const calls = [];
  const invoke = (request) => {
    calls.push(request);
    return request.api === 'fsReadFile' ? new TextEncoder().encode('contents') : undefined;
  };
  globalThis.window = {
    __minipRuntime: { version: 1, apiVersion, invoke: async (request) => invoke(request), invokeSync: invoke },
  };
  return calls;
}

test('API 1 keeps the original working root and passes old paths unchanged', async () => {
  const calls = host(1);
  assert.equal(path.resolve('notes.txt'), '/notes.txt');
  assert.equal(path.resolve(), '/');
  assert.equal(path.relative('/a', '/a'), '.');
  assert.equal(await fs.readFile('/app/old-user-file.txt', 'utf-8'), 'contents');
  assert.equal(calls[0].data.path, '/app/old-user-file.txt');
});

test('API 2 path utilities use /data consistently with the native filesystem', () => {
  host(2);
  assert.equal(path.resolve(), '/data');
  assert.equal(path.resolve('notes', '../settings.json'), '/data/settings.json');
  assert.equal(path.resolve('/tmp', '..', 'app', 'app.json'), '/app/app.json');
  assert.equal(path.resolve('../app/seed.db'), '/app/seed.db');
  assert.equal(path.relative('notes/a.txt', '/data/notes/b.txt'), '../b.txt');
  assert.equal(path.relative('notes', '/data/notes'), '');
  assert.equal(path.relative('/app', 'main.db'), '../data/main.db');
  assert.equal(path.join('/app', '文件 #1?%20.txt'), '/app/文件 #1?%20.txt');
  assert.equal(path.dirname('/app/app.json'), '/app');
  assert.equal(path.normalize('/../../tmp/./a'), '/tmp/a');
});

test('Both synchronous and asynchronous writes reject hosts without API version support', async () => {
  const calls = host(2);
  delete window.__minipRuntime.apiVersion;
  await assert.rejects(fs.writeFile('/tmp/export.txt', 'data'), { code: 'BRIDGE_UNAVAILABLE' });
  assert.throws(() => fs.writeFileSync('/app/app.json', 'data'), { code: 'BRIDGE_UNAVAILABLE' });
  assert.throws(() => path.resolve('relative.txt'), { code: 'BRIDGE_UNAVAILABLE' });
  assert.equal(calls.length, 0, 'An older host must never reinterpret a new path');
});

test('Unsupported API versions fail before calling a native operation', async () => {
  for (const version of [0, 3, 1.5, NaN]) {
    const calls = host(version);
    await assert.rejects(fs.writeFile('/data/file.txt', 'data'), { code: 'NOT_SUPPORTED' });
    assert.equal(calls.length, 0);
  }
});

test('Path utilities work without a host and native APIs still require one', async () => {
  delete globalThis.window;
  assert.equal(path.resolve('file.txt'), '/data/file.txt');
  assert.equal(path.resolve('/app', 'app.json'), '/app/app.json');
  await assert.rejects(fs.readFile('/app/app.json'), { code: 'BRIDGE_UNAVAILABLE' });
});

function injectedRuntime(version) {
  const calls = [];
  let active = false;
  function reply(message) {
    const request = decode(Uint8Array.from(message, (character) => character.charCodeAt(0)));
    calls.push(request.api);
    let result;
    if (request.api === 'getAPIVersion') {
      result = active
        ? { ok: true, data: version }
        : { ok: false, error: { code: 'INVALID_STATE', message: 'No project is active' } };
    } else {
      result = { ok: true, data: request.data };
    }
    return String.fromCharCode(...encode(result));
  }
  const context = vm.createContext({
    TextEncoder, TextDecoder,
    window: {
      webkit: { messageHandlers: { MinipNativeInteractionV2: { postMessage: async (message) => reply(message) } } },
      prompt: reply,
    },
  });
  vm.runInContext(runtimeSource, context, { filename: 'minip-runtime.js', displayErrors: false });
  return { context, calls, activate() { active = true; }, evaluate(code) { return vm.runInContext(code, context, { displayErrors: false }); } };
}

test('The injected runtime resolves API version lazily and retries after an inactive page', () => {
  const runtime = injectedRuntime(2);
  assert.equal(runtime.calls.length, 0, 'WebView pool creation must not access a project');
  assert.throws(() => runtime.evaluate('window.__minipRuntime.apiVersion'), { code: 'INVALID_STATE' });
  runtime.activate();
  assert.equal(runtime.evaluate('window.__minipRuntime.apiVersion'), 2);
  assert.equal(runtime.evaluate('window.__minipRuntime.apiVersion'), 2);
  assert.deepEqual(runtime.calls, ['getAPIVersion', 'getAPIVersion']);
  assert.equal(runtime.evaluate('Object.isFrozen(window.__minipRuntime)'), true);
  assert.throws(() => runtime.evaluate('"use strict"; window.__minipRuntime.apiVersion = 1'), /TypeError/);
});

test('API version belongs to each document and the original raw transport remains usable', async () => {
  const legacy = injectedRuntime(1);
  const modern = injectedRuntime(2);
  legacy.activate();
  modern.activate();
  assert.equal(legacy.evaluate('window.__minipRuntime.apiVersion'), 1);
  assert.equal(modern.evaluate('window.__minipRuntime.apiVersion'), 2);
  assert.equal(legacy.evaluate('window.__minipRuntime.version'), 1);
  assert.equal(modern.evaluate('window.__minipRuntime.version'), 1);
  assert.equal(legacy.evaluate('window.__minipRuntime.invokeSync({ api: "ping", data: { text: "old caller" } }).text'), 'old caller');
  const result = await modern.evaluate('window.__minipRuntime.invoke({ api: "ping", data: { text: "new caller" } })');
  assert.equal(result.text, 'new caller');
});
