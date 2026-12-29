// A Nostr relay for tests, as far as screc uses one, with faults that can be switched on.
// Its web server also hands out the viewer page with this relay's address in it.
// Listens on 127.0.0.1 only. No packages needed.
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { extname, join, normalize } from 'node:path';

const root = new URL('../../', import.meta.url).pathname;
const folders = { live: join(root, 'docs/live'), e2e: join(root, 'tools/live-e2e/page') };
const types = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.svg': 'image/svg+xml' };

export class Relay {
  // Faults, all off.
  delay = 0;             // milliseconds before an event is passed on
  copies = 1;            // how often each event is passed on
  drop = () => false;    // (event) => whether to lose it
  maxAge = Infinity;     // refuse events whose clock is off by more seconds than this
  patch = {};            // file of docs/live to what is changed in it: [from, to]
  skew = 0;              // its own clock is off by this many seconds, also in its web server
  // What was seen.
  events = [];
  refused = 0;
  stored = new Map();    // addressable events, the latest of each key and name
  agents = new Set();    // User-Agent of everyone who connected

  #sockets = new Set();
  #server;

  // `urls` is what the page is told; by default this relay alone.
  constructor(urls) { this.urls = urls; }

  async start(port = 0) {
    this.#server = createServer((request, response) => this.#serve(request, response));
    this.#server.on('upgrade', (request, socket) => this.#connect(request, socket));
    await new Promise(resolve => this.#server.listen(port, '127.0.0.1', resolve));
    this.port = this.#server.address().port;
    this.url = `ws://127.0.0.1:${this.port}`;
    this.urls ??= [this.url];
    return this;
  }

  // Can be started again on the same port.
  async stop() {
    for (const client of this.#sockets) client.socket.destroy();
    this.#sockets.clear();
    await new Promise(resolve => this.#server.close(resolve));
  }

  get clients() { return this.#sockets.size; }

  // Sends an event to whoever listens for its topic, new or not.
  deliver(event) {
    const topic = event.tags[0][1];
    for (const client of this.#sockets)
      for (const [name, topics] of client.subscriptions)
        if (topics.has(topic)) client.send(['EVENT', name, event]);
  }

  async #serve(request, response) {
    if (this.skew) response.setHeader('Date', new Date(Date.now() + this.skew * 1000).toUTCString());
    const [, folder, ...rest] = normalize(new URL(request.url, 'http://x').pathname).split('/');
    const path = rest.join('/') || 'index.html';
    try {
      if (!folders[folder]) throw new Error('not here');
      let body = await readFile(join(folders[folder], path));
      if (folder === 'live' && path === 'relays.js') {
        body = `export const relays = ${JSON.stringify(this.urls.map(url => ({ url, current: true })))};
export const relaysFor = () => relays.map(relay => relay.url);\n`;
      }
      if (folder === 'live' && this.patch[path]) body = body.toString().replace(...this.patch[path]);
      // Both pages name their relays in the policy.
      if (path === 'index.html') body = body.toString().replace(/__RELAYS__|wss:\/\/[^;"]+/, this.urls.join(' '));
      response.writeHead(200, { 'Content-Type': types[extname(path)] ?? 'application/octet-stream', 'Cache-Control': 'no-store' });
      response.end(request.method === 'HEAD' ? undefined : body);
    } catch {
      // As GitHub Pages does.
      const lost = await readFile(join(root, 'docs/404.html'));
      response.writeHead(404, { 'Content-Type': 'text/html' }).end(request.method === 'HEAD' ? undefined : lost);
    }
  }

  #connect(request, socket) {
    this.agents.add(request.headers['user-agent']);
    const accept = createHash('sha1')
      .update(request.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
      + `Sec-WebSocket-Accept: ${accept}\r\n\r\n`);
    const client = {
      socket, subscriptions: new Map(),
      send: message => socket.writable && socket.write(frame(1, Buffer.from(JSON.stringify(message)))),
    };
    this.#sockets.add(client);
    let buffer = Buffer.alloc(0), text = [];
    socket.on('error', () => {});
    socket.on('close', () => this.#sockets.delete(client));
    socket.on('data', data => {
      buffer = Buffer.concat([buffer, data]);
      for (let part; (part = parse(buffer)); buffer = buffer.subarray(part.length)) {
        if (part.opcode === 8) { socket.end(frame(8, part.payload)); return; }
        if (part.opcode === 9) socket.write(frame(10, part.payload));
        if (part.opcode > 2) continue;
        text.push(part.payload);
        if (part.final) {
          const message = Buffer.concat(text).toString();
          text = [];
          this.#receive(client, JSON.parse(message));
        }
      }
    });
  }

  #receive(client, [type, ...parts]) {
    if (type === 'REQ') {
      client.subscriptions.set(parts[0], new Set(parts[1]['#x'] ?? parts[1]['#d']));
      for (const event of this.stored.values())
        if (parts[1]['#d']?.includes(event.tags[0][1])) client.send(['EVENT', parts[0], event]);
      client.send(['EOSE', parts[0]]);
    } else if (type === 'CLOSE') {
      client.subscriptions.delete(parts[0]);
    } else if (type === 'EVENT') {
      const event = parts[0];
      if (Math.abs(Date.now() / 1000 + this.skew - event.created_at) > this.maxAge) {
        this.refused++;
        client.send(['OK', event.id, false, 'invalid: created_at too early']);
        return;
      }
      client.send(['OK', event.id, true, '']);
      this.events.push(event);
      const address = `${event.pubkey} ${event.tags[0][1]}`;
      if (event.kind === 30078 && !(this.stored.get(address)?.created_at > event.created_at)) this.stored.set(address, event);
      if (this.drop(event)) return;
      for (let copy = 0; copy < this.copies; copy++) setTimeout(() => this.deliver(event), this.delay * (copy + 1));
    }
  }
}

function parse(buffer) {
  if (buffer.length < 2) return null;
  let length = buffer[1] & 127, start = 2;
  if (length === 126) {
    if (buffer.length < 4) return null;
    [length, start] = [buffer.readUInt16BE(2), 4];
  } else if (length === 127) {
    if (buffer.length < 10) return null;
    [length, start] = [Number(buffer.readBigUInt64BE(2)), 10];
  }
  const mask = buffer[1] & 128 ? buffer.subarray(start, start += 4) : null;
  if (buffer.length < start + length) return null;
  const payload = Buffer.from(buffer.subarray(start, start + length));
  if (mask) for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
  return { final: !!(buffer[0] & 128), opcode: buffer[0] & 15, payload, length: start + length };
}

function frame(opcode, payload) {
  const length = payload.length;
  const header = length < 126 ? Buffer.from([128 | opcode, length])
    : length < 65536 ? Buffer.from([128 | opcode, 126, length >> 8, length & 255])
    : Buffer.concat([Buffer.from([128 | opcode, 127]), Buffer.from(BigInt(length).toString(16).padStart(16, '0'), 'hex')]);
  return Buffer.concat([header, payload]);
}
