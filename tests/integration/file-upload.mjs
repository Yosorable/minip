import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';

// Run against a started Minip file server with FILE_SERVER_URL=http://host:8080.
const server = process.env.FILE_SERVER_URL;

test('uploads require a known length, preserve interrupted replacements and allow slow transfers', { skip: !server }, async () => {
  const directory = `upload-test-${randomUUID()}`;
  const name = 'large.bin';
  const uploadURL = new URL('/upload', server);
  uploadURL.searchParams.set('dir', directory);
  uploadURL.searchParams.set('filename', name);

  async function mutate(route, payload) {
    const response = await fetch(new URL(route, server), {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload),
    });
    assert.equal(response.status, 200);
  }

  function upload(body, length) {
    const headers = { 'Content-Type': 'application/octet-stream' };
    if (length !== undefined) headers['Content-Length'] = String(length);
    return fetch(uploadURL, {
      method: 'POST', duplex: 'half', body, headers,
    });
  }

  async function download() {
    const response = await fetch(new URL(`/file/${directory}/${name}`, server));
    assert.equal(response.status, 200);
    return Buffer.from(await response.arrayBuffer());
  }

  await mutate('/create', { path: '', file: directory, type: 'folder' });
  try {
    assert.equal((await upload(Buffer.alloc(0), 0)).status, 200);
    assert.deepEqual(await download(), Buffer.alloc(0));

    const original = Buffer.from('previous version');
    assert.equal((await upload(original, original.length)).status, 200);
    assert.equal((await upload(new Blob(['replacement']).stream())).status, 411);
    assert.deepEqual(await download(), original);
    const blockSize = 512 * 1024;
    const contents = randomBytes(8 * blockSize);

    async function* interrupted() {
      yield contents.subarray(0, blockSize);
      await delay(250);
      throw new Error('Client canceled the transfer');
    }
    await assert.rejects(upload(interrupted(), contents.length));
    assert.deepEqual(await download(), original);

    async function* slow() {
      for (let offset = 0; offset < contents.length; offset += blockSize) {
        if (offset > 0) await delay(2500);
        yield contents.subarray(offset, offset + blockSize);
      }
    }
    // Seven intervals keep the request active past FlyingFox's default 15-second deadline.
    assert.equal((await upload(slow(), contents.length)).status, 200);
    assert.deepEqual(await download(), contents);
  } finally {
    await mutate('/delete', { path: '', file: directory });
  }
});
