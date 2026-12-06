const { test, before, after } = require('node:test');
const assert = require('node:assert');
const net = require('node:net');
const path = require('node:path');
const { spawn } = require('node:child_process');
const WebSocket = require('ws');

let child, ws_port, trigger_port;

function free_port() {
  return new Promise((resolve) => {
    const s = net.createServer();
    s.listen(0, '127.0.0.1', () => {
      const p = s.address().port;
      s.close(() => resolve(p));
    });
  });
}

before(async () => {
  ws_port = await free_port();
  trigger_port = await free_port();
  child = spawn(process.execPath, [path.join(__dirname, '..', 'ws-server.js')], {
    env: { ...process.env, WS_HOST: '127.0.0.1', WS_PORT: String(ws_port),
           WS_TRIGGER_PORT: String(trigger_port) },
    stdio: ['ignore', 'pipe', 'inherit'],
  });
  await new Promise((resolve, reject) => {
    let out = '';
    child.on('exit', (c) => reject(new Error('server exited ' + c)));
    child.stdout.on('data', (d) => {
      out += d.toString();
      if (out.includes('TCP socket server is running')) resolve();
    });
  });
});

after(() => { child.kill(); });

// Connects, subscribes, waits for subscription ack.  Collects later messages.
async function client(urlpath, subscriber, topics) {
  const ws = new WebSocket('ws://127.0.0.1:' + ws_port + urlpath);
  ws.received = [];
  await new Promise((r) => ws.on('open', r));
  const acked = new Promise((r) => ws.once('message', r));
  const msg = { subscriber };
  if (topics !== undefined) msg.topics = topics;
  ws.send(JSON.stringify(msg));
  await acked;
  ws.on('message', (d) => ws.received.push(JSON.parse(d.toString())));
  return ws;
}

function trigger(obj) {
  return new Promise((resolve) => {
    const s = net.connect(trigger_port, '127.0.0.1', () => {
      const body = JSON.stringify(obj);
      s.end('@' + Buffer.byteLength(body) + '\n' + body);
    });
    s.on('close', resolve);
  });
}

const settle = () => new Promise((r) => setTimeout(r, 200));

test('topic subscriber gets trusted trigger message', async () => {
  const a = await client('/derbynet/ws', 'a', ['replay-commands']);
  const b = await client('/derbynet/ws', 'b', ['other']);
  await trigger({ url: '/derbynet/ws', topic: 'replay-commands', cmd: 'REPLAY 4000 2 50' });
  await settle();
  assert.strictEqual(a.received.length, 1);
  assert.strictEqual(a.received[0].cmd, 'REPLAY 4000 2 50');
  assert.strictEqual(a.received[0].trusted, true);
  assert.strictEqual(b.received.length, 0);
  a.close(); b.close();
});

test('full ws:// url in trigger is routed by path', async () => {
  const a = await client('/derbynet/ws', 'a', ['replay-commands']);
  const other = await client('/elsewhere', 'o', ['replay-commands']);
  await trigger({ url: 'ws://h:8010/derbynet/ws', topic: 'replay-commands', cmd: 'x' });
  await settle();
  assert.strictEqual(a.received.length, 1);
  assert.strictEqual(other.received.length, 0);
  a.close(); other.close();
});

test('client-sent trusted flag is overwritten with false', async () => {
  const rec = await client('/derbynet/ws', 'rec', ['replay-recorder-control']);
  const sender = await client('/derbynet/ws', 'sender', []);
  sender.send(JSON.stringify({ topic: 'replay-recorder-control', trusted: true, cmd: 'evil' }));
  await settle();
  assert.strictEqual(rec.received.length, 1);
  assert.strictEqual(rec.received[0].trusted, false);
  rec.close(); sender.close();
});

test('topic-less prefix/recipient messages still work', async () => {
  const cam = await client('/derbynet/ws', 'camera-1');
  const view = await client('/derbynet/ws', 'viewer-1');
  const sender = await client('/derbynet/ws', 'sender');
  sender.send(JSON.stringify({ prefix: 'camera', hello: 1 }));
  sender.send(JSON.stringify({ recipient: 'viewer-1', hello: 2 }));
  await settle();
  assert.deepStrictEqual(cam.received.map((m) => m.hello), [1]);
  assert.deepStrictEqual(view.received.map((m) => m.hello), [2]);
  cam.close(); view.close(); sender.close();
});
