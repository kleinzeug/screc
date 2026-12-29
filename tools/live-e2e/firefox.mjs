// The real page in Firefox: joins, plays, pauses, ends. Firefox speaks another protocol than
// Chrome, so this is kept apart and short.
//
//   LIVE_FIREFOX=<Firefox.app>/Contents/MacOS/firefox node tools/live-e2e/firefox.mjs
//
// Needs the debug build of LiveHarness, see run.mjs.
import { spawn } from 'node:child_process';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { Relay } from './relay.mjs';

const root = new URL('../../', import.meta.url).pathname;
const harness = process.env.LIVE_HARNESS ?? join(root, 'build-tests/Build/Products/Debug/LiveHarness');
const sleep = seconds => new Promise(resolve => setTimeout(resolve, seconds * 1000));
const scratch = await mkdtemp(join(process.env.LIVE_SCRATCH ?? tmpdir(), 'live-firefox-'));
const processes = [];
let failures = 0;
const check = (name, passed, detail = '') => {
  console.log(`${passed ? 'ok  ' : 'FAIL'} ${name}${detail === '' ? '' : ` — ${detail}`}`);
  if (!passed) failures++;
};
async function until(condition, seconds) {
  for (const end = performance.now() + seconds * 1000; performance.now() < end; await sleep(0.1)) {
    const value = await condition();
    if (value) return value;
  }
  return null;
}

const relay = await new Relay().start();
try {
  const host = spawn(harness, ['host', join(scratch, 'host'), '--relays', relay.url], { stdio: ['pipe', 'pipe', 'inherit'] });
  processes.push(host);
  let link;
  createInterface({ input: host.stdout }).on('line', line => { try { link ??= JSON.parse(line).recording; } catch { /* a note */ } });
  await sleep(1);
  host.stdin.write('link\n');
  await until(() => link, 10);

  const profile = join(scratch, 'profile');
  await mkdir(profile);
  await writeFile(join(profile, 'user.js'), Object.entries({
    'media.peerconnection.ice.loopback': true, 'media.peerconnection.ice.obfuscate_host_addresses': false,
    'media.autoplay.default': 0, 'media.volume_scale': '0.0',
    // Anything but this Mac goes to a proxy that is not there.
    'network.proxy.type': 1, 'network.proxy.http': '127.0.0.1', 'network.proxy.http_port': 9,
    'network.proxy.ssl': '127.0.0.1', 'network.proxy.ssl_port': 9, 'network.proxy.no_proxies_on': '127.0.0.1',
    'app.update.enabled': false, 'datareporting.policy.dataSubmissionEnabled': false,
    'browser.shell.checkDefaultBrowser': false, 'network.captive-portal-service.enabled': false,
  }).map(([key, value]) => `user_pref(${JSON.stringify(key)}, ${JSON.stringify(value)});\n`).join(''));
  const firefox = spawn(process.env.LIVE_FIREFOX, ['--headless', '--no-remote', '--profile', profile, '--remote-debugging-port', '0'], { stdio: ['ignore', 'ignore', 'pipe'] });
  processes.push(firefox);
  let address;
  createInterface({ input: firefox.stderr }).on('line', line => { address ??= line.match(/ws:\/\/127\.0\.0\.1:\d+/)?.[0]; });
  if (!await until(() => address, 30)) throw new Error('Firefox does not start');

  const socket = new WebSocket(`${address}/session`), calls = new Map(), problems = [];
  await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    calls.get(message.id)?.(message);
    if (message.method === 'log.entryAdded' && message.params.level === 'error') problems.push(message.params.text);
  };
  let id = 0;
  const call = (method, params = {}) => new Promise(resolve => { calls.set(++id, resolve); socket.send(JSON.stringify({ id, method, params })); });
  await call('session.new', { capabilities: {} });
  await call('session.subscribe', { events: ['log.entryAdded'] });
  const { context } = (await call('browsingContext.create', { type: 'tab' })).result;
  const evaluate = async expression => {
    const { result } = await call('script.evaluate', { expression: `Promise.resolve(${expression}).then(x => JSON.stringify(x))`, target: { context }, awaitPromise: true });
    return result?.result?.value === undefined ? undefined : JSON.parse(result.result.value);
  };
  const is = (state, seconds = 15) => until(async () => await evaluate('document.body?.dataset.state') === state, seconds);

  await call('browsingContext.navigate', { context, url: `http://127.0.0.1:${relay.port}/live/index.html#${link.split('#')[1]}`, wait: 'complete' });
  check('ready', await is('ready'), await evaluate('navigator.userAgent.match(/Firefox.*/)[0]'));
  await evaluate("document.querySelector('#form button').click()");
  check('plays', await is('live'), await evaluate('document.body.dataset.state'));
  // Reads the number in each picture, as the other tests do.
  await evaluate(`import('/e2e/probe.js').then(({ observe }) => {
    window.viewer = { started: 0, frames: [], beeps: [], firstPicture: null };
    observe(viewer, document.getElementById('video')); viewer.watch(); return true; })`);
  await sleep(1);
  const before = await evaluate('viewer.last()');
  await sleep(2);
  const moved = await evaluate('viewer.last()') - before;
  check('and moves', moved > 50 && moved < 70, `${moved} frames in 2 s`);
  const video = "document.getElementById('video')";
  check('with sound, at the right size', await evaluate(`!${video}.muted && ${video}.videoWidth === 1280 && ${video}.srcObject.getAudioTracks().length === 1`));
  await evaluate("document.getElementById('info').click()");
  await sleep(2.5);
  const details = await evaluate("document.querySelector('dl').innerText");
  check('details', /1280/.test(details) && !details.includes('–'), details?.replace(/\s+/g, ' '));
  check('offers Quality', await evaluate("!document.getElementById('mode').hidden"));
  host.stdin.write('pause\n');
  check('paused', await until(() => evaluate("!document.getElementById('veil').hidden"), 3));
  host.stdin.write('resume\n');
  check('resumed', await until(() => evaluate("document.getElementById('veil').hidden"), 3));
  await call('browsingContext.reload', { context, wait: 'complete' });
  check('reload: back by itself', await is('live'));
  host.stdin.write('end\n');
  check('ended', await is('ended', 5));
  check('no errors on the page', !problems.length, problems.join(' | '));
  socket.close();
  host.stdin.write('quit\n');
  await sleep(1);
} catch (error) {
  check('run', false, error.message);
} finally {
  for (const process of processes) if (process.exitCode === null) process.kill();
  await sleep(1.5);
  for (const process of processes) if (process.exitCode === null && process.signalCode === null) process.kill('SIGKILL');
  await relay.stop();
  await rm(scratch, { recursive: true, force: true, maxRetries: 5, retryDelay: 300 });
}
process.exit(failures ? 1 : 0);
