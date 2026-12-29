// End-to-end tests of live streaming: LiveHarness as the Mac, headless Chrome as the
// viewer, a mock relay between them. Everything stays on 127.0.0.1.
//
//   node tools/live-e2e/run.mjs --suite core [--only <words in a test's name>]
//   node tools/live-e2e/run.mjs --suite public-smoke     one join through real relays
//   LIVE_SHOTS=<folder> node tools/live-e2e/run.mjs --suite page
//                                                        docs/live in all its states, with screenshots
//   LIVE_APP="$(tools/live-e2e/testapp.sh <scratch>)" node tools/live-e2e/run.mjs --suite app
//                                                        the real app, sandboxed
//
// Needs a debug build of LiveHarness and Chrome:
//   xcodebuild -project screc.xcodeproj -scheme LiveHarness -configuration Debug -derivedDataPath build-tests build
// LIVE_HARNESS, LIVE_CHROME and LIVE_SCRATCH override where things are.
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { createSocket } from 'node:dgram';
import { createServer } from 'node:http';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { Browser } from './cdp.mjs';
import { Relay } from './relay.mjs';

const argument = name => process.argv[process.argv.indexOf(`--${name}`) + 1 || Infinity];
const root = new URL('../../', import.meta.url).pathname;
const harness = process.env.LIVE_HARNESS ?? join(root, 'build-tests/Build/Products/Debug/LiveHarness');
const chrome = process.env.LIVE_CHROME ?? ['Google Chrome Canary', 'Google Chrome']
  .map(name => `/Applications/${name}.app/Contents/MacOS/${name}`).find(existsSync);

const sleep = seconds => new Promise(resolve => setTimeout(resolve, seconds * 1000));
const median = values => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)];
let failures = 0;
function check(name, passed, detail = '') {
  console.log(`${passed ? 'ok  ' : 'FAIL'} ${name}${detail === '' ? '' : ` — ${detail}`}`);
  if (!passed) failures++;
}
async function until(condition, seconds, what) {
  const start = performance.now();
  for (;;) {
    const value = await condition();
    if (value) return value;
    if (performance.now() - start > seconds * 1000) {
      if (what) throw new Error(`timed out: ${what}`);
      return null;
    }
    await sleep(0.05);
  }
}

class Host {
  status = { viewers: [], waiting: [], tiers: [], relays: 0 };
  history = [];
  #replies = [];

  static async start(options = []) {
    const host = new Host();
    host.folder = await mkdtemp(join(scratch, 'host-'));
    host.process = spawn(harness, ['host', host.folder, ...options.map(String)], { stdio: ['pipe', 'pipe', 'inherit'] });
    host.gone = new Promise(resolve => host.process.once('exit', code => { host.exit = code; resolve(); }));
    createInterface({ input: host.process.stdout }).on('line', line => {
      let event;
      try { event = JSON.parse(line); } catch { return console.log(`     ${line}`); }
      if (!event?.event) return console.log(`     ${line}`);
      if (event.event === 'status') { host.status = event; host.history.push(event); }
      const index = host.#replies.findIndex(reply => reply.name === event.event);
      if (index >= 0) host.#replies.splice(index, 1)[0].resolve(event);
    });
    open.add(host);
    host.permanent = (await host.reply('started')).permanent;
    return host;
  }

  send(command) { this.process.stdin.write(command + '\n'); }
  reply(name) { return new Promise(resolve => this.#replies.push({ name, resolve })); }
  ask(command, name = command) {
    const reply = this.reply(name);
    this.send(command);
    return reply;
  }
  async link() { return (await this.ask('link')).recording; }
  viewers(count, seconds = 10) {
    return until(() => this.status.viewers.length === count, seconds, `${count} viewers, have ${this.status.viewers.length}`);
  }
  async close() {
    open.delete(this);
    this.send('quit');
    await Promise.race([this.gone, sleep(5)]);
    if (this.exit === undefined) { this.process.kill('SIGKILL'); check('host quits', false); }
    else if (this.exit !== 0) check('host exits cleanly', false, `code ${this.exit}`);
    await rm(this.folder, { recursive: true, force: true });
  }
}

// The app itself, a sandboxed copy with its own bundle ID. It asks `server` for commands.
class App {
  state = {};
  #commands = [];
  #answers = [];

  static async launch(path, options = {}, controlled = true) {
    const app = new App();
    if (!/app\.screc\.livetest/.test(execFileSync('/usr/bin/defaults', ['read', `${path}/Contents/Info`, 'CFBundleIdentifier'])))
      throw new Error('not a test app');
    if (!/app-sandbox/.test(spawnSync('/usr/bin/codesign', ['-d', '--entitlements', '-', path]).stdout)) throw new Error('not sandboxed');
    app.server = createServer((request, response) => {
      let body = '';
      request.on('data', data => { body += data; });
      request.on('end', () => {
        const { state, answer } = JSON.parse(body);
        app.state = state;
        if (answer !== null) app.#answers.shift()?.(answer);
        response.end(app.#commands.shift() ?? '');
      });
    });
    await new Promise(resolve => app.server.listen(0, '127.0.0.1', resolve));
    app.port = app.server.address().port;
    const all = {
      hasCompletedOnboarding: 'YES', debugMode: 'YES', notifyOnFinish: 'NO', micEnabled: 'YES', countdownEnabled: 'NO',
      discardShortRecordings: 'NO', agentInterfaceEnabled: 'NO', liveStreamingEnabled: 'NO', liveBind: '127.0.0.1',
      ...(controlled && { liveTestServer: `http://127.0.0.1:${app.port}` }), ...options,
    };
    const binary = `${path}/Contents/MacOS/screc`;
    const running = () => spawnSync('/usr/bin/pgrep', ['-f', `^${binary}`]).stdout.toString().split('\n').filter(Boolean).map(Number);
    if (running().length) throw new Error('a test app is still running');
    execFileSync('/usr/bin/open', ['-n', '-g', path, '--args', ...Object.entries(all).flatMap(([key, value]) => [`-${key}`, String(value)])]);
    app.pid = await until(() => running()[0], 10, 'the app does not start');
    open.add(app);
    if (controlled) await until(() => app.state.phase, 10, 'the app does not report');
    return app;
  }

  // Every network connection of the app, without the one these tests use.
  sockets() {
    const text = spawnSync('/usr/sbin/lsof', ['-nP', '-i', '-a', '-p', String(this.pid)]).stdout.toString();
    return text.split('\n').slice(1).filter(Boolean).filter(line => !line.includes(`->127.0.0.1:${this.port} `))
      .map(line => line.trim().split(/\s+/).slice(7).join(' '));
  }
  isRecording() {
    return /\.footage/.test(spawnSync('/usr/sbin/lsof', ['-p', String(this.pid)]).stdout.toString());
  }
  // The app takes one command per round, so the answer belongs to the oldest question.
  ask(command) {
    this.#commands.push(command);
    return new Promise(resolve => this.#answers.push(resolve));
  }
  until(condition, seconds, what) { return until(() => condition(this.state), seconds, `${what}: ${JSON.stringify(this.state)}`); }
  async close() {
    open.delete(this);
    try { process.kill(this.pid); } catch { check('the app was still running', false); }
    await until(() => { try { process.kill(this.pid, 0); return false; } catch { return true; } }, 5) ?? process.kill(this.pid, 'SIGKILL');
    this.server.closeAllConnections();
    this.server.close();
  }
}

const open = new Set();
let scratch, browser;

async function watch(relay, link, query = '') {
  const page = await browser.open(`http://127.0.0.1:${relay.port}/e2e/index.html?${query}#${link.split('#')[1]}`);
  open.add(page);
  const close = page.close;
  page.close = async () => { open.delete(page); await close(); };
  return page;
}
const ready = (page, seconds = 10) =>
  until(() => page.evaluate('window.viewer?.firstPicture ?? 0'), seconds, 'no picture').catch(async error => {
    const seen = await page.evaluate("window.viewer && JSON.stringify({ states: viewer.states, notices: viewer.notices, offers: viewer.offers, hidden: document.hidden, paused: document.getElementById('video').paused })");
    const stats = await page.evaluate('window.viewer?.pc && viewer.stats()');
    throw new Error(`${error.message} ${seen} ${JSON.stringify(stats)} ${page.problems}`);
  });
const advances = async (page, seconds = 1) => {
  const before = await page.evaluate('viewer.last()');
  await sleep(seconds);
  return await page.evaluate('viewer.last()') - before;
};
const notice = (page, type) => page.evaluate(`(window.viewer?.notices ?? []).filter(n => n.t === '${type}').length`);

// The usual scene: one relay, a host, its link for this recording.
async function scene(options = [], faults = {}) {
  const relay = Object.assign(await new Relay().start(), faults);
  open.add({ close: () => relay.stop() });
  const host = await Host.start(['--relays', relay.url, ...options]);
  return { relay, host, link: await host.link() };
}

const core = {
  async 'a viewer sees and hears the recording'() {
    const { relay, host, link } = await scene();
    const page = await watch(relay, link);
    const first = await ready(page);
    check('picture within 3 s of opening the page', first < 3000, `${Math.round(first)} ms`);
    // At first it catches up with what came while it connected; how much depends on the browser.
    const start = await advances(page, 2), frames = await advances(page, 2);
    check('frame numbers advance', start > 50 && frames > 55 && frames < 65, `${frames} in 2 s, ${start} in the 2 s before`);
    const tones = await page.evaluate('viewer.tones()');
    const pitches = tones.map(tone => tone.hertz).sort((a, b) => a - b);
    check('both tones at the right pitch', Math.abs(pitches[0] - 440) < 5 && Math.abs(pitches[1] - 1000) < 5,
      pitches.map(hertz => `${hertz.toFixed(1)} Hz`).join(', '));
    check('microphone at half level', Math.abs(tones[0].level - tones[1].level - 6) < 1 && tones[0].hertz < 500,
      `${(tones[0].level - tones[1].level).toFixed(1)} dB below`);
    const stats = await page.evaluate('viewer.stats()');
    check('size, no loss, no freeze', stats.video.width === 1280 && stats.video.height === 720 && !stats.video.lost && !stats.video.freezes,
      JSON.stringify(stats.video));
    check('nothing went wrong on the page', !page.problems.length, page.problems.join(' | '));
    check('the app does not name itself to relays', ![...relay.agents].some(agent => /harness|screc|CFNetwork|Darwin/i.test(agent)),
      [...relay.agents][0]);
  },

  async 'picture and sound are in step'() {
    const { relay, host, link } = await scene(['--beeps']);
    const page = await watch(relay, link);
    await ready(page);
    await page.evaluate('viewer.listen()');
    await sleep(12);
    const sent = await host.ask('times');
    const shown = await page.evaluate('({ frames: viewer.frames, beeps: viewer.beeps })');
    const captured = new Map(sent.frames);
    const pictures = shown.frames.filter(([n]) => captured.has(n)).map(([n, at]) => ({ at, delay: at - captured.get(n) * 1000 }));
    // Each beep against the pictures shown around the same moment.
    const offsets = shown.beeps.map(at => {
      const near = pictures.filter(picture => Math.abs(picture.at - at) < 500).map(picture => picture.delay);
      const all = sent.beeps.map(beep => at - beep * 1000 - median(near));
      return all.reduce((best, value) => Math.abs(value) < Math.abs(best) ? value : best, Infinity);
    });
    const worst = Math.max(...offsets.map(Math.abs));
    const delays = pictures.map(picture => picture.delay);
    // The plan allows 150.
    check('|sound − picture| < 100 ms, from the first second', offsets.length >= 8 && worst < 100,
      `sound ${Math.round(median(offsets))} ms behind, each ${offsets.map(Math.round).join(' ')}; `
      + `picture ${Math.round(median(delays.slice(-60)) - median(delays.slice(0, 30)))} ms later at the end than at first`);
    const { audio, video } = await page.evaluate('viewer.stats()');
    console.log(`note the browser itself reckons ${Math.round(audio.playout - video.playout)} ms between the two tracks`);
  },

  async 'pause, resume and late viewers on a still picture'() {
    const { relay, host, link } = await scene(['--frames', 60]);
    await sleep(2.5);
    const page = await watch(relay, link, 'as=1');
    const first = await ready(page);
    check('first viewer of a still picture', first < 3000 && await page.evaluate('viewer.last()') === 59, `${Math.round(first)} ms`);
    const second = await watch(relay, link, 'as=2');
    const other = await ready(second);
    check('second viewer of a still picture', other < 3000 && await second.evaluate('viewer.last()') === 59, `${Math.round(other)} ms`);
    await second.close();
    await host.viewers(1);

    host.send('pause');
    await until(() => notice(page, 'paused'), 2, 'paused');
    await sleep(0.5);
    const before = await page.evaluate('viewer.stats()'), shown = await page.evaluate('viewer.frames.length');
    await sleep(2);
    const after = await page.evaluate('viewer.stats()');
    check('nothing is sent during a pause', after.video.packets === before.video.packets && after.audio.packets === before.audio.packets);
    const third = await watch(relay, link, 'as=3');
    await until(() => notice(third, 'paused'), 6, 'joining during a pause');
    check('joining during a pause: told so, and no picture', await third.evaluate('viewer.frames.length') === 0);

    const keyframes = after.video.keyframes;
    host.send('resume');
    const back = performance.now();
    await until(async () => await page.evaluate('viewer.frames.length') > shown, 3, 'no picture after resuming');
    check('picture returns after resuming', (await page.evaluate('viewer.stats()')).video.keyframes === keyframes + 1,
      `${Math.round(performance.now() - back)} ms, a keyframe`);
    check('the one who joined during the pause sees it, too', await ready(third, 3) && await third.evaluate('viewer.last()') === 59);
  },

  async 'reloading leaves one viewer'() {
    const { relay, host, link } = await scene();
    const page = await watch(relay, link);
    await ready(page);
    const code = await page.evaluate('viewer.code');
    for (let time = 0; time < 3; time++) {
      await page.reload();
      await sleep(0.3);
      await ready(page);
    }
    await sleep(1);
    check('one viewer after three reloads', host.status.viewers.length === 1, host.status.viewers.join());
    check('still the same visitor', await page.evaluate('viewer.code') === code && host.status.viewers[0] === code, code);
    check('never counted twice', Math.max(...host.history.map(status => status.viewers.length)) === 1);
  },

  async 'three viewers'() {
    const { relay, host, link } = await scene();
    const pages = [];
    for (const as of [1, 2, 3]) pages.push(await watch(relay, link, `as=${as}`));
    for (const page of pages) await ready(page);
    await host.viewers(3);
    const frames = await Promise.all(pages.map(page => advances(page, 2)));
    check('all three keep moving', frames.every(count => count > 50), `${frames.join(', ')} frames in 2 s`);
    check('one tap for all', (await host.ask('metrics')).taps === 1);
    check('they know how many they are', await pages[0].evaluate("viewer.notices.filter(n => n.t === 'viewers').at(-1).n") === 3);
  },

  async 'approval, kicking and the limit'() {
    const { relay, host, link } = await scene(['--viewers', 1]);
    const page = await watch(relay, host.permanent, 'name=Zoe');
    await until(() => host.status.waiting.length === 1, 5, 'nobody waits');
    await until(() => page.evaluate("window.viewer?.state === 'wait'"), 3, 'page is not told to wait');
    const code = await page.evaluate('viewer.code');
    check('permanent link: waits, with the same code on both ends', host.status.waiting[0] === code, code);
    check('no address before approval', await page.evaluate('viewer.offers') === 0);
    host.send(`allow ${code}`);
    await ready(page);
    check('let in under the chosen name', host.status.names?.[0] === 'Zoe');
    const late = await watch(relay, link, 'as=2');
    check('stream full', await until(() => late.evaluate("window.viewer?.state === 'full'"), 5));
    host.send(`kick ${code}`);
    check('kicked, and told so', await until(() => notice(page, 'kicked'), 3));
    await host.viewers(0);
    await page.reload();
    check('kicked: stays out', await until(() => page.evaluate("window.viewer?.state === 'denied'"), 5));
    const free = await watch(relay, link, 'as=3');
    await ready(free);
    host.send('stop-sharing');
    check('stop sharing: told that it ended', await until(() => notice(free, 'ended'), 3));
    await host.viewers(0);
    const outside = await watch(relay, link, 'as=4');
    await sleep(2);
    check('stop sharing: the link is dead', await outside.evaluate('viewer.states.length') === 0);
    const renewed = await host.link();
    check('a new link differs and works', renewed !== link && await ready(await watch(relay, renewed, 'as=5')));
  },

  async 'relays that misbehave'() {
    const [bad, relay] = [await new Relay().start(), await new Relay().start()];
    const urls = [bad.url, relay.url];
    relay.urls = bad.urls = urls;
    Object.assign(relay, { copies: 3, delay: 150 });
    open.add({ close: () => relay.stop() });
    await bad.stop();
    const host = await Host.start(['--relays', urls.join()]);
    const page = await watch(relay, await host.link());
    const first = await ready(page);
    check('one relay down, the other slow and repeating itself', first < 3000, `${Math.round(first)} ms`);
    await sleep(1);
    check('one offer, one viewer', await page.evaluate('viewer.offers') === 1 && host.status.viewers.length === 1);

    for (const event of [...relay.events]) relay.deliver(event);
    await sleep(1);
    check('everything replayed: nothing happens', host.status.viewers.length === 1 && await advances(page) > 20);
    // Signed anew, as a relay could, so that the event ids are new as well.
    const { createEvent, createKey } = await import(join(root, 'docs/live/nostr.js'));
    const key = createKey();
    for (const event of [...relay.events]) relay.deliver(await createEvent(event.tags[0][1], event.content, key));
    await sleep(1);
    check('replayed under new ids: nothing happens', host.status.viewers.length === 1 && await advances(page) > 20);
    const recorded = [...relay.events];
    await page.close();
    await host.viewers(0);
    for (const event of recorded) relay.deliver(event);
    await sleep(1);
    check('replayed after they left: nobody comes back', host.status.viewers.length === 0);

    await bad.start(Number(new URL(bad.url).port));
    open.add({ close: () => bad.stop() });
    check('the lost relay is found again', await until(() => host.status.relays === 2, 40));
    await relay.stop();
    await relay.start(relay.port);
    check('and so is one that restarts', await until(() => host.status.relays === 1, 5) && await until(() => host.status.relays === 2, 10));
    relay.copies = 1;
    let lost = 0;
    relay.drop = bad.drop = event => event.content.length > 2000 && lost++ < 2;  // the first offer, on both
    const patient = await watch(relay, await host.link(), 'as=2');
    await until(() => lost >= 2, 5, 'no offer sent');
    await sleep(3);
    await patient.evaluate('viewer.hello()');
    check('a lost offer is repeated on the next hello', await ready(patient, 4) > 0);
  },

  async 'a Mac whose clock is off'() {
    for (const clock of [600, -600]) {
      const { relay, host, link } = await scene(['--clock', clock], { maxAge: 60 });
      const page = await watch(relay, link);
      const first = await ready(page);
      check(`clock ${clock / 60} min off`, relay.refused > 0, `${Math.round(first)} ms, ${relay.refused} refused`);
      await cleanUp();
    }
  },

  // It refuses what is right and says the wrong time. The others must not suffer from that.
  async 'a relay whose clock is off'() {
    const [wrong, relay] = [await new Relay().start(), await new Relay().start()];
    Object.assign(wrong, { skew: 600, maxAge: 60 });
    relay.maxAge = 60;
    relay.urls = [relay.url];
    for (const one of [wrong, relay]) open.add({ close: () => one.stop() });
    const host = await Host.start(['--relays', [wrong.url, relay.url].join()]);
    const link = await host.link();
    for (const as of [1, 2, 3]) await ready(await watch(relay, link, `as=${as}`));
    check('refused there, never by the other one', wrong.refused > 0 && relay.refused === 0, `${wrong.refused} and ${relay.refused}`);
    check('and what is corrected gets through there, too', wrong.events.length > 0, `${wrong.events.length} events`);
  },

  // Anybody with the link can do this, during a later recording.
  async 'old hellos sent again'() {
    const { createEvent, createKey } = await import(join(root, 'docs/live/nostr.js'));
    const relay = await new Relay().start(), key = createKey();
    open.add({ close: () => relay.stop() });
    const options = ['--relays', relay.url, '--keys', join(scratch, 'replay-keys')];
    const enter = async () => {
      const host = await Host.start(options);
      const page = await watch(relay, host.permanent, 'as=replay&name=Zoe');
      await until(() => host.status.waiting.length === 1, 5, 'nobody waits');
      return { host, page };
    };
    const before = await enter();
    before.host.send(`allow ${before.host.status.waiting[0]}`);
    await ready(before.page);
    for (let i = 0; i < 5; i++) { await before.page.reload(); await sleep(0.3); await ready(before.page); }
    await before.page.close();
    await before.host.close();
    // A hello is short; answers and offers are not.
    const hellos = relay.events.filter(event => event.content.length < 1500);
    const again = async events => {
      for (const event of events) relay.deliver(await createEvent(event.tags[0][1], event.content, key));
      await sleep(1.5);
    };

    const { host, page } = await enter();
    await again(hellos.filter((_, i) => i % 2 === 0));
    host.send(`allow ${host.status.waiting[0]}`);
    check('while waiting: the offer reaches the page that is open', await ready(page) > 0);
    await again(hellos.filter((_, i) => i % 2 === 1));
    check('while watching: nothing happens', await advances(page) > 20 && !await notice(page, 'replaced')
      && host.history.every(status => status.waiting.length + status.viewers.length <= 1), `${hellos.length} messages`);
    await page.reload();
    await sleep(0.3);
    check('and a reload still works', await ready(page) > 0 && host.status.viewers.length === 1);
  },

  async 'a forged certificate does not connect'() {
    const { relay, host, link } = await scene();
    const page = await watch(relay, link, 'forge');
    await until(() => page.evaluate("window.viewer?.states.includes('connecting')"), 5, 'no offer');
    await sleep(8);
    check('wrong fingerprint: never connected', await page.evaluate('viewer.frames.length') === 0
      && !host.history.some(status => status.viewers.length), (await page.evaluate('viewer.states')).join());
    check('nothing was captured for it', !host.history.some(status => status.encoding));
  },

  // Media could flow as soon as the encryption is agreed, before the Mac counts a viewer.
  async 'no picture for anybody who is not shown'() {
    const { relay, host, link } = await scene();
    const page = await watch(relay, link, 'nochannel');
    await until(() => page.evaluate("window.viewer?.states.includes('connected')"), 10, 'not connected');
    await sleep(4);
    const packets = (await page.evaluate('viewer.stats()')).video?.packets ?? 0;
    check('connected without the data channel: no media, nothing captured', packets === 0
      && !host.history.some(status => status.encoding), `${packets} packets, ${host.status.viewers.length} shown`);
  },

  async 'a flood of names'() {
    const { relay, host, link } = await scene();
    const page = await watch(relay, link);
    await ready(page);
    const before = host.history.length;
    await page.evaluate("(async () => { for (let i = 0; i < 3000; i++) { viewer.say({ t: 'name', name: 'n' + i }); if (i % 100 === 0) await new Promise(r => setTimeout(r, 50)); } })()");
    await sleep(3);
    const reports = host.history.length - before;
    check('3000 new names: a handful of updates', reports < 12, `${reports} updates`);
    await page.evaluate("viewer.say({ t: 'name', name: 'the last' })");
    check('and the last name counts', await until(() => host.status.names[0] === 'the last', 4));
    check('still watching', await advances(page) > 20);
  },

  async 'servers that do not answer'() {
    // Takes packets and says nothing. An address without a route would fail at once.
    const silent = createSocket('udp4');
    let packets = 0;
    silent.on('message', () => packets++);
    await new Promise(resolve => silent.bind(0, '127.0.0.1', resolve));
    open.add({ close: () => silent.close() });
    const address = `127.0.0.1:${silent.address().port}`;
    const { relay, link } = await scene(['--stun', address, '--turn', address]);
    const first = await ready(await watch(relay, link));
    check('connects directly within 6 s', first < 6000 && packets > 0, `${Math.round(first)} ms, ${packets} packets unanswered`);
  },

  async 'a slow connection'() {
    const { relay, host, link } = await scene();
    const page = await watch(relay, link);
    await ready(page);
    const follow = async (seconds, done) => {
      const start = performance.now();
      let reached = null, lowest = Infinity;
      while (performance.now() - start < seconds * 1000) {
        lowest = Math.min(lowest, host.status.bitrate);
        if (done(host.status.bitrate)) reached ??= (performance.now() - start) / 1000;
        await sleep(0.05);
      }
      return { reached, lowest };
    };
    await follow(12, () => false);
    console.log(`note before: ${host.status.bitrate / 1000} kbit/s, steps ${host.history.map(s => Math.round(s.bitrate / 1000)).filter((b, i, all) => b !== all[i - 1]).join(' ')}`);
    const full = host.status.bitrate;
    const before = (await page.evaluate('viewer.stats()')).video;
    check('limit is in force', (await host.ask('limit 1500 0', 'limit')).done);
    const down = await follow(15, bitrate => bitrate <= 1_600_000);
    const during = (await page.evaluate('viewer.stats()')).video;
    check('4 → 1.5 Mbit/s: target ≤ 1.6 Mbit/s within 2 s', down.reached !== null && down.reached <= 2,
      `from ${full / 1000} kbit/s after ${down.reached?.toFixed(1)} s, lowest ${Math.round(down.lowest / 1000)} kbit/s, `
      + `${during.freezes - before.freezes} freezes, ${during.lost - before.lost} packets lost, ${during.nacks - before.nacks} asked for again`);
    check('it still moves meanwhile', await advances(page, 2) > 30);
    host.send('limit 0 0');
    const up = await follow(25, bitrate => bitrate >= 3_800_000);
    const after = (await page.evaluate('viewer.stats()')).video;
    check('back: target ≥ 3.8 Mbit/s within 20 s', up.reached !== null && up.reached <= 20,
      `after ${up.reached?.toFixed(1)} s, ${after.freezes - during.freezes} freezes`);
    await host.ask('limit 0 5', 'limit');
    const start = (await page.evaluate('viewer.stats()')).video;
    const moved = await advances(page, 8);
    const end = (await page.evaluate('viewer.stats()')).video;
    check('5 % loss, retransmissions included: still moving', moved > 200,
      `${moved} of 240 frames, ${end.nacks - start.nacks} asked for again, ${end.lost - start.lost} lost, ${end.freezes - start.freezes} freezes`);
  },

  async 'nothing runs once everyone has left'() {
    const { relay, host, link } = await scene();
    const idle = await host.ask('metrics');
    check('nobody there yet: no tap, no encoder', idle.taps === 0 && !host.status.encoding);
    const page = await watch(relay, link);
    await ready(page);
    check('watched: tap and encoder', (await host.ask('metrics')).taps === 1 && host.status.encoding);
    await page.close();
    await host.viewers(0);
    await sleep(6);
    check('6 s after the last one left: no tap, no encoder', (await host.ask('metrics')).taps === 0 && !host.status.encoding);
  },

  async 'twenty viewers come and go'() {
    const { relay, host, link } = await scene();
    const once = async as => {
      const page = await watch(relay, link, `as=${as}`);
      await ready(page);
      await page.close();
      await host.viewers(0);
    };
    const rest = async () => {
      await sleep(7);
      return host.ask('metrics');
    };
    const results = [];
    for (let round = 0; round < 3; round++) {
      for (let i = 0; i < (round ? 10 : 5); i++) await once(`${round}-${i}`);
      results.push(await rest());
    }
    const [first, middle, last] = results;
    const megabytes = bytes => (bytes / 1048576).toFixed(1);
    check('threads flat', last.threads <= first.threads + 2, results.map(r => r.threads).join(' → '));
    check('memory flat', last.heap - middle.heap < 1048576 && last.footprint - first.footprint < 20 * 1048576,
      `heap ${results.map(r => megabytes(r.heap)).join(' → ')} MB, blocks ${results.map(r => r.blocks).join(' → ')}, `
      + `footprint ${results.map(r => megabytes(r.footprint)).join(' → ')} MB (after 5, 15 and 25 viewers)`);
    check('no tap left over', last.taps === 0);
  },
};

const publicSmoke = {
  // Two relays: hint, hello, offer and answer are at most 8 messages. The peers stay on
  // 127.0.0.1 without STUN, so that the offer contains no real address.
  async 'one join through real relays'() {
    const urls = ['wss://relay.primal.net', 'wss://nos.lol'];
    const web = await new Relay(urls).start();
    open.add({ close: () => web.stop() });
    const host = await Host.start(['--relays', urls.join()]);
    await until(() => host.status.relays > 0, 10, 'no relay reachable');
    await until(() => host.status.relays === urls.length, 3);
    const page = await watch(web, await host.link());
    const first = await ready(page, 15);
    check('picture through real relays', first > 0, `${Math.round(first)} ms, ${host.status.relays} of ${urls.length} relays`);
    check('frame numbers advance', await advances(page, 2) > 50);
  },
};

const appSuite = {
  async 'switched off: no connection of any kind'() {
    for (const agents of [false, true]) {
      const app = await App.launch(process.env.LIVE_APP, {
        liveTestRecord: 'YES', agentInterfaceEnabled: agents ? 'YES' : 'NO', agentPort: 47936,
      }, false);
      const seen = new Set();
      await sleep(1.2);
      const idle = app.sockets();
      await until(() => app.isRecording(), 6, 'no recording');
      for (let i = 0; i < 25; i++) { app.sockets().forEach(socket => seen.add(socket)); await sleep(0.1); }
      const all = [...new Set([...idle, ...seen])];
      if (agents) check('agent interface on: its port on 127.0.0.1 and nothing else', all.join() === 'TCP 127.0.0.1:47936 (LISTEN)', all.join());
      else check('agent interface off: nothing, idle and recording', all.length === 0, all.join());
      await app.close();
    }
  },

  async 'a recording is streamed, whoever starts it'() {
    const relay = await new Relay().start();
    open.add({ close: () => relay.stop() });
    const options = { liveStreamingEnabled: 'YES', liveRelays: relay.url };
    let app = await App.launch(process.env.LIVE_APP, options);
    const onlyRelay = () => app.sockets().every(socket => socket.includes(`->127.0.0.1:${relay.port} `));
    await app.ask('forget');
    const permanent = await app.ask('permanent');
    await sleep(1);
    check('switched on, idle: no connection', app.sockets().length === 0, app.sockets().join());

    // Opened before the recording.
    const page = await watch(relay, permanent, 'as=friend&name=Zoe');
    await until(() => relay.clients === 1, 5);
    await app.ask('record');
    await app.until(state => state.waiting.length === 1, 8, 'nobody waits');
    await sleep(1);
    check('recording, unwatched: the relay and nothing else', app.sockets().length === 1 && onlyRelay() && !app.state.encoding, app.sockets().join());
    await app.ask(`allow ${app.state.waiting[0]}`);
    await ready(page);
    check('allowed: sees the recording', await advances(page, 2) > 50, `sockets: ${app.sockets().join(' ')}`);
    const tones = (await page.evaluate('viewer.tones()')).map(tone => Math.round(tone.hertz)).sort((a, b) => a - b);
    check('hears both tracks', Math.abs(tones[0] - 440) < 5 && Math.abs(tones[1] - 1000) < 5, tones.join());
    await app.ask('pause');
    check('paused', await until(() => notice(page, 'paused'), 3) === 1);
    await app.ask('resume');
    check('resumed', await until(() => notice(page, 'resumed'), 3) === 1 && await advances(page, 1) > 20);
    await app.ask('stop');
    const stopped = performance.now();
    check('stopping ends it for viewers at once', await until(() => notice(page, 'ended'), 3) === 1, `${Math.round(performance.now() - stopped)} ms`);
    await app.until(state => state.phase === 'idle' && !state.session, 15, 'not idle');
    await sleep(1);
    check('afterwards: no connection', app.sockets().length === 0, app.sockets().join());
    await page.close();

    // The next one, started by an agent.
    await app.ask('record-as-agent');
    await app.until(state => state.phase === 'recording' && state.relays === 1, 8, 'no recording');
    const back = await watch(relay, permanent, 'as=friend&name=Zoe');
    const first = await ready(back);
    check('started by an agent: who was approved gets in without asking', first < 5000 && !(await back.evaluate("viewer.states.includes('wait')")), `${Math.round(first)} ms`);
    const guest = await watch(relay, await app.ask('link'), 'as=guest');
    await ready(guest);
    await app.ask('off');
    check('switched off during a recording: everyone is out', await until(async () => await notice(guest, 'ended') && await notice(back, 'ended'), 3));
    await sleep(1);
    check('and the recording goes on, without a connection', app.state.phase === 'recording' && app.sockets().length === 0, app.sockets().join());
    await app.ask('on');
    await app.until(state => state.relays === 1, 5, 'not back');
    await back.reload();
    await sleep(0.5);
    check('switched on again: streams on', await ready(back) > 0);
    // The session is over before it could report anything.
    await app.ask('stop');
    await app.until(state => state.phase === 'idle' && !state.session, 15, 'not idle');
    const other = await watch(relay, permanent, 'as=other&name=Kim');
    await app.ask('record');
    await app.until(state => state.waiting.length === 1, 8, 'nobody waits');
    await app.ask(`allow ${app.state.waiting[0]}`);
    await ready(other);
    await app.until(state => state.remembered.join() === 'Kim,Zoe', 3, 'not remembered');
    await app.ask(`kick-and-stop ${await other.evaluate('viewer.code')}`);
    await app.until(state => state.phase === 'idle' && !state.session, 15, 'not idle');
    check('kicked in the last moment: forgotten all the same', app.state.remembered.join() === 'Zoe', app.state.remembered.join());
    await app.ask('record');
    await app.until(state => state.phase === 'recording' && state.relays === 1, 8, 'no recording');
    await other.reload();
    check('and has to ask in the next recording', await app.until(state => state.waiting.length === 1, 8, 'does not ask'));
    await app.close();

    app = await App.launch(process.env.LIVE_APP, options);
    check('after a restart: same link, same visitors', await app.ask('permanent') === permanent && app.state.remembered.join() === 'Zoe', app.state.remembered.join());
    await app.ask('reset');
    check('reset: another link', await app.ask('permanent') !== permanent);
    await app.ask('forget');
  },
};

// The real page, docs/live. The tests see it as a visitor does, plus its connections.
const spy = `window.peers = [];
  window.RTCPeerConnection = class extends RTCPeerConnection { constructor(...a) { super(...a); peers.push(this); } };`;

async function visit(relay, link, { visitor, script = '', to = browser } = {}) {
  const page = await to.open(`http://127.0.0.1:${relay.port}/live/index.html${link ? `#${link.split('#')[1]}` : ''}`,
    { visitor: visitor ?? await to.visitor(), script: spy + script });
  open.add(page);
  const close = page.close;
  page.close = async () => { open.delete(page); await close(); inspect(page); };
  page.is = (state, seconds = 10) => until(() => page.evaluate(`document.body?.dataset.state === '${state}'`), seconds)
    .then(async found => { if (!found) throw new Error(`not '${state}' but '${await page.evaluate('document.body.dataset.state')}'; ${page.problems}`); return true; });
  page.sees = selector => page.evaluate(`(() => { const e = document.querySelector('${selector}'); return !!e && e.getClientRects().length > 0; })()`);
  page.text = selector => page.evaluate(`document.querySelector('${selector}').innerText`);
  page.measure = () => page.evaluate(`import('/e2e/probe.js').then(({ observe }) => {
    window.viewer = { started: performance.now(), frames: [], beeps: [], firstPicture: null, get pc() { return peers.at(-1); } };
    observe(viewer, document.getElementById('video')); viewer.watch(); return true; })`);
  page.moves = async (seconds = 1.5) => { if (!await page.evaluate('!!window.viewer')) await page.measure(); await sleep(0.5); return await advances(page, seconds) > 10 * seconds; };
  page.enter = async (name = 'Zoe') => {
    await page.is('ready');
    await page.click('#name');
    await page.call('Input.insertText', { text: name });
    await page.click('#form button');
  };
  return page;
}

// Everything any page did, checked at the end.
const inspected = { problems: [], strangers: [], pages: 0 };
function inspect(page) {
  inspected.pages++;
  inspected.problems.push(...page.problems);
  inspected.strangers.push(...page.requests.filter(url => !/^(https?|wss?):\/\/127\.0\.0\.1:/.test(url) && !/^(data|blob|about):/.test(url)));
}

async function shoot(page, name) {
  const folder = process.env.LIVE_SHOTS;
  if (!folder) return;
  await mkdir(folder, { recursive: true });
  for (const [device, size] of [['phone', { width: 390, height: 844, scale: 2, phone: true }], ['desktop', { width: 1440, height: 900 }]])
    for (const dark of [false, true]) {
      await page.evaluate("document.getElementById('player')?.dispatchEvent(new Event('pointermove'))");
      await writeFile(join(folder, `${name}-${device}-${dark ? 'dark' : 'light'}.png`), await page.screenshot({ ...size, dark }));
      // Also on the narrowest phone.
      if (size.phone) await page.screenshot({ ...size, width: 320, height: 568 });
      const wide = await page.evaluate(`document.documentElement.scrollWidth > innerWidth
        || (bar => !!bar && bar.scrollWidth > bar.clientWidth)(document.getElementById('bar'))`);
      if (wide) check(`${name} fits the ${device}`, false);
    }
}

const page = {
  async 'links that do not work'() {
    const { relay, link } = await scene();
    for (const [name, address] of [['invalid', null], ['invalid', link.slice(0, -5)], ['outdated', link.replace(/#./, '#I')]]) {
      const view = await visit(relay, address);
      check(`${name}: ${address ? 'cut or changed link' : 'no link at all'}`, await view.is(name));
      await shoot(view, name);
      await view.close();
    }
    const old = await visit(relay, link, { script: 'delete window.RTCPeerConnection;' });
    check('browser not supported', await old.is('unsupported'));
    await shoot(old, 'unsupported');
    const outer = await visit(relay, link, { script: "if (top === window) addEventListener('load', () => { if (!location.search) location.href = '/e2e/frame.html' + location.hash; });" });
    const framed = await until(() => outer.evaluate("document.querySelector('iframe')?.contentDocument?.body?.dataset.state"), 5);
    check('refuses to run in a frame', framed === 'framed' && !outer.requests.some(url => url.startsWith('ws')), framed);
    await shoot(outer, 'framed');
  },

  async 'permanent link: from not live yet to the end'() {
    const relay = await new Relay().start();
    open.add({ close: () => relay.stop() });
    const options = ['--relays', relay.url, '--keys', join(scratch, 'keys')];
    let host = await Host.start(options);
    const link = host.permanent;
    await host.close();

    const visitor = await browser.visitor();
    const view = await visit(relay, link, { visitor });
    await view.is('ready');
    await shoot(view, 'ready');
    await view.enter();
    await view.is('connecting');
    await shoot(view, 'connecting');
    check('nobody records: not live yet', await view.is('offline', 12));
    await shoot(view, 'offline');

    host = await Host.start(options);
    check('starts recording: asks to be let in by itself', await view.is('waiting', 6));
    const code = (await view.text('#code-tiles')).replace(/\s/g, '');
    check('the same code on both ends', host.status.waiting[0] === code, code);
    await shoot(view, 'waiting');
    host.send(`allow ${code}`);
    await view.is('live');
    check('let in: plays with sound, under the chosen name',
      await view.moves() && !await view.evaluate("document.getElementById('video').muted") && host.status.names[0] === 'Zoe');
    await shoot(view, 'playing');
    await view.click('#info');
    await sleep(2.2);
    const details = await view.text('dl');
    check('details are filled in', /1280 × 720, \d+ fps/.test(details) && /bit\/s/.test(details) && /ms/.test(details) && /direct/.test(details) && !details.includes('–'),
      details.replace(/\n+/g, ' '));
    await shoot(view, 'details');
    await view.evaluate("(e => { e.value = 'Zoe B.'; e.dispatchEvent(new Event('change')); })(document.getElementById('rename'))");
    check('renamed while watching', await until(() => host.status.names[0] === 'Zoe B.', 3));
    await view.click('#info');

    host.send('pause');
    check('paused', await until(() => view.sees('#veil'), 3) && await view.text('#veil-title') === 'Paused');
    await shoot(view, 'paused');
    host.send('resume');
    check('resumed', await until(async () => !await view.sees('#veil'), 3) && await view.moves());

    await view.reload();
    await view.is('live', 15);
    check('reload: back without asking, the same visitor, one viewer', await view.text('#code-tiles') !== null
      && host.status.viewers.length === 1 && host.status.viewers[0] === code && !host.status.waiting.length, host.status.viewers.join());
    await view.evaluate("(e => { e.value = 'Zoe C.'; e.dispatchEvent(new Event('change')); })(document.getElementById('rename'))");
    await until(() => host.status.names[0] === 'Zoe C.', 3, 'not renamed');
    const second = await visit(relay, link, { visitor });
    await second.is('live', 15);
    check('opened again: plays there, not here', await view.is('replaced', 5) && host.status.viewers.length === 1);
    await shoot(view, 'replaced');
    await view.click('#action');
    check('under the new name', await view.is('live', 15) && host.status.names[0] === 'Zoe C.', host.status.names.join());
    check('Watch here takes it back', await view.is('live', 15) && await second.is('replaced', 5));
    await second.close();

    process.kill(host.process.pid, 'SIGSTOP');
    let away;
    try {
      away = await view.is('reconnecting', 20);
      await shoot(view, 'reconnecting');
    } finally { process.kill(host.process.pid, 'SIGCONT'); }
    check('connection lost: reconnects by itself', away && await view.is('live', 25) && await view.moves());

    const asks = relay.events.length;
    host.send('stop-sharing');
    check('stop sharing: ended', await view.is('ended', 3));
    await shoot(view, 'ended');
    check('and by itself back to not live yet', await view.is('offline', 10));
    await sleep(9);
    check('where it stays, without flooding the relay', await view.is('offline') && relay.events.length - asks <= 3, `${relay.events.length - asks} messages`);
    await host.close();

    host = await Host.start(options);
    check('the next recording: comes back by itself', await until(() => host.status.waiting.length || host.status.viewers.length, 10));
    await view.close();
  },

  async 'waiting when sharing stops'() {
    const { relay, host } = await scene();
    const view = await visit(relay, host.permanent);
    await view.enter('');
    await view.is('waiting');
    host.send('stop-sharing');
    const start = performance.now();
    check('back to not live yet by itself', await view.is('offline', 45), `${Math.round((performance.now() - start) / 1000)} s`);
  },

  async 'full, removed, denied, one recording'() {
    const { relay, host, link } = await scene(['--viewers', 1]);
    const view = await visit(relay, link);
    await view.enter();
    await view.is('live');
    const late = await visit(relay, link);
    await late.enter('Kim');
    check('full', await late.is('full'));
    await shoot(late, 'full');
    const code = host.status.viewers[0];
    host.send(`kick ${code}`);
    check('removed', await view.is('removed', 3));
    await shoot(view, 'removed');
    await view.reload();
    check('removed: stays out', await view.is('denied'));
    check('a place is free: asks by itself, as is the rule once somebody was removed', await late.is('waiting', 45));
    host.send(`allow ${host.status.waiting[0]}`);
    check('and is let in', await late.is('live'));
    const other = await visit(relay, host.permanent);
    await other.enter('Sam');
    await until(() => host.status.waiting.length === 1, 10, 'nobody waits');
    const theirs = host.status.waiting[0];
    host.send(`deny ${theirs}`);
    check('denied', await other.is('denied', 5));
    await shoot(other, 'denied');
    host.send('end');
    check('recording over', await late.is('ended', 3));
    await shoot(late, 'ended-recording');
    await sleep(8);
    check('its link stays over', await late.is('ended'));
    const same = await browser.visitor();
    const [one, two] = [await visit(relay, link, { visitor: same }), await visit(relay, host.permanent, { visitor: same })];
    await one.is('ready'); await two.is('ready');
    const codes = await Promise.all([one, two].map(view => view.evaluate("document.getElementById('d-code').textContent")));
    check('one visitor is somebody else on another link', codes[0] !== codes[1], codes.join());
  },

  async 'a lost answer'() {
    const { relay, host, link } = await scene();
    const view = await visit(relay, link);
    await view.is('ready');
    // Of the page's messages the second is its answer.
    let topic = null, count = 0;
    relay.drop = event => {
      topic ??= event.tags[0][1];
      return event.tags[0][1] === topic && ++count === 2;
    };
    await view.enter();
    const start = performance.now();
    check('is sent again in time', await view.is('live', 19), `${((performance.now() - start) / 1000).toFixed(1)} s, ${count} messages`);
    check('one viewer', host.status.viewers.length === 1);
  },

  async 'no relay, no direct connection'() {
    const { relay, host, link } = await scene();
    const { port } = relay;
    const cut = `const strip = sdp => sdp.replace(/a=candidate.*\\r\\n/g, '');
      const { get } = Object.getOwnPropertyDescriptor(RTCPeerConnection.prototype.__proto__, 'localDescription');
      Object.defineProperty(RTCPeerConnection.prototype, 'localDescription', { get() { const d = get.call(this); return d && { type: d.type, sdp: strip(d.sdp) }; } });
      const set = RTCPeerConnection.prototype.setRemoteDescription;
      RTCPeerConnection.prototype.setRemoteDescription = function (d) { return set.call(this, { type: d.type, sdp: strip(d.sdp) }); };`;
    const view = await visit(relay, link, { script: cut });
    await view.enter();
    const start = performance.now();
    check('no direct connection, said within 25 s', await view.is('blocked', 25), `${Math.round((performance.now() - start) / 1000)} s`);
    await shoot(view, 'blocked');
    await view.click('#action');
    check('Try again tries again', await view.is('connecting', 2));
    await view.close();

    const alone = await visit(relay, link);
    await alone.is('ready');
    await relay.stop();
    await alone.enter();
    check('no relay: unreachable', await alone.is('unreachable', 12));
    await shoot(alone, 'unreachable');
    await relay.start(port);
    check('relay back: gets in by itself', await alone.is('live', 30));
    alone.problems = alone.problems.filter(text => !/WebSocket connection to 'ws:\/\/127/.test(text));
  },

  async 'a device whose clock is off'() {
    for (const minutes of [10, -10]) {
      const { relay, link } = await scene([], { maxAge: 60 });
      const view = await visit(relay, link, { script: `const { now } = Date; Date.now = () => now() + ${minutes} * 60000;` });
      await view.enter();
      const start = performance.now();
      check(`${minutes} minutes`, await view.is('live', 15) && relay.refused > 0,
        `${((performance.now() - start) / 1000).toFixed(1)} s, ${relay.refused} refused`);
      await cleanUp();
    }
  },

  async 'without a click, without a store, too slow'() {
    const { relay, host, link } = await scene();
    const strict = await Browser.launch(chrome, scratch, ['--autoplay-policy=document-user-activation-required']);
    open.add(strict);
    const close = strict.close;
    strict.close = async () => { open.delete(strict); await close(); };
    const view = await visit(relay, link, { to: strict });
    await view.enter();
    await view.is('live');
    check('the Watch click permits sound', !await view.evaluate("document.getElementById('video').muted") && !await view.sees('#unmute'));
    // A page opened anew has no click yet. A reload would inherit it.
    const address = await view.evaluate('location.href');
    await view.call('Page.navigate', { url: 'about:blank' });
    await view.call('Page.navigate', { url: address });
    await view.is('live', 15);
    check('coming back: plays silently and offers sound', await until(() => view.sees('#unmute'), 3) && await view.evaluate("(v => v.muted && !v.paused)(document.getElementById('video'))"));
    await shoot(view, 'sound-off');
    await view.call('Emulation.clearDeviceMetricsOverride');
    await view.click('#unmute');
    check('Turn sound on', !await view.evaluate("document.getElementById('video').muted") && !await view.sees('#unmute'));
    await view.close();
    await strict.close();

    const forgetful = await visit(relay, link, { script: "Object.defineProperty(window, 'indexedDB', { value: { open() { throw new DOMException('no', 'SecurityError'); } } });" });
    await forgetful.enter();
    check('without IndexedDB: plays', await forgetful.is('live') && await forgetful.moves());
    await forgetful.close();

    // Being left behind takes somebody faster: a single viewer sets the pace.
    const fast = await visit(relay, link);
    await fast.enter();
    await fast.is('live');
    const slow = await visit(relay, link, { script: `window.isSlow = true; const { send } = RTCDataChannel.prototype;
      RTCDataChannel.prototype.send = function (text) { send.call(this, isSlow ? text.replace('"congested":false', '"congested":true') : text); };` });
    await slow.enter('Kim');
    await slow.is('live');
    check('far slower than the others: told so', await until(() => slow.sees('#slow'), 45));
    await shoot(slow, 'slow');
    check('the others do not notice', !await fast.sees('#slow') && await fast.moves());
    // Connecting again starts afresh. The page gets the news as if the line had failed.
    await slow.evaluate("isSlow = false, Object.defineProperty(peers.at(-1), 'connectionState', { value: 'failed' }), peers.at(-1).onconnectionstatechange()");
    await until(() => slow.evaluate('peers.length === 2'), 10);
    check('after reconnecting it is not said any more', await slow.is('live') && !await slow.sees('#slow') && await slow.moves());
    await slow.evaluate('delete window.viewer; window.isSlow = true');
    await until(() => slow.sees('#slow'), 45, 'not slow again');
    await slow.evaluate('window.isSlow = false');
    check('fast again: moves', await until(async () => !await slow.sees('#slow'), 45) && await slow.moves());
  },

  async 'one viewer, far too slow'() {
    const { relay, host, link } = await scene();
    const view = await visit(relay, link);
    await view.enter();
    await view.is('live');
    await sleep(8);
    await host.ask('limit 200 0', 'limit');
    const start = performance.now();
    check('told so', await until(() => view.sees('#slow'), 20), `after ${((performance.now() - start) / 1000).toFixed(1)} s`);
    await shoot(view, 'slow-alone');
    let gaps = 0;
    for (let i = 0; i < 60; i++) { if (!await view.sees('#slow')) gaps++; await sleep(0.5); }
    check('for as long as it lasts, not on and off', gaps === 0 && await view.is('live'), `${gaps} of 60`);
    await host.ask('limit 0 0', 'limit');
    const freed = performance.now();
    check('fast again: not said any more, moves', await until(async () => !await view.sees('#slow'), 40) && await view.moves(),
      `after ${((performance.now() - freed) / 1000).toFixed(0)} s`);
  },

  // Slow, but carrying the lowest bitrate. What stands still here does so at the source.
  async 'a still picture or a pause is not a slow connection'() {
    for (const options of [['--frames', 300], []]) {
      const { relay, host, link } = await scene(options);
      const view = await visit(relay, link);
      await view.enter();
      await view.is('live');
      await sleep(3);
      await host.ask('limit 700 0', 'limit');
      let seen = 0;
      const look = async seconds => { for (let i = 0; i < seconds * 2; i++) { if (await view.sees('#slow')) seen++; await sleep(0.5); } };
      await look(20);
      for (let i = 0; i < 2; i++) {
        host.send('pause');
        await look(6);
        host.send('resume');
        await look(8);
      }
      check(options.length ? 'still picture, paused twice' : 'moving picture, paused twice', seen === 0 && await view.is('live'),
        `${seen} times, target ${Math.round(host.status.bitrate / 1000)} kbit/s, tier ${host.status.tiers[0]}`);
      await cleanUp();
    }
  },

  async 'Realtime and Quality'() {
    const { relay, host, link } = await scene(['--beeps']);
    const view = await visit(relay, link);
    await view.enter();
    await view.is('live');
    await view.measure();
    await view.evaluate('viewer.listen()');
    await sleep(3);
    check('Realtime asks for no buffer', await view.evaluate('peers.at(-1).getReceivers().every(r => r.jitterBufferTarget === 0)'));
    // Twice a second: what the browser reckons lies between the two, and the sound's buffer.
    const follow = (seconds, enough = 'false') => view.evaluate(`(async () => {
      const seen = []; let last;
      for (const end = performance.now() + ${seconds * 1000}; performance.now() < end; await new Promise(r => setTimeout(r, 500))) {
        const now = {};
        for (const s of (await viewer.pc.getStats()).values()) if (s.type === 'inbound-rtp') now[s.kind] = s;
        const { audio: a, video: v } = now;
        if (last) seen.push([a.estimatedPlayoutTimestamp - v.estimatedPlayoutTimestamp,
          1000 * (a.jitterBufferDelay - last.jitterBufferDelay) / (a.jitterBufferEmittedCount - last.jitterBufferEmittedCount),
          v.freezeCount]);
        last = a;
        const buffer = seen.at(-1)?.[1];
        if (${enough}) break;
      }
      return seen; })()`);
    // The same measured from the beeps heard and the pictures shown.
    const offsets = async () => {
      const sent = await host.ask('times'), captured = new Map(sent.frames);
      const shown = await view.evaluate('({ frames: viewer.frames.splice(0), beeps: viewer.beeps.splice(0) })');
      const pictures = shown.frames.filter(([n]) => captured.has(n)).map(([n, at]) => ({ at, delay: at - captured.get(n) * 1000 }));
      return shown.beeps.flatMap(at => {
        const near = pictures.filter(picture => Math.abs(picture.at - at) < 500).map(picture => picture.delay);
        if (!near.length) return [];
        return [sent.beeps.map(beep => at - beep * 1000 - median(near)).reduce((best, value) => Math.abs(value) < Math.abs(best) ? value : best, Infinity)];
      });
    };
    const report = async (name, seen) => {
      const heard = await offsets();
      const [worst, measured] = [seen.map(row => row[0]), heard].map(values => Math.max(...values.map(Math.abs)));
      check(`${name}: |sound − picture| < 300 ms throughout`, worst < 300 && measured < 300 && heard.length > 5,
        `worst ${Math.round(worst)} ms by the browser's reckoning, ${Math.round(measured)} ms measured on ${heard.length} beeps`);
    };
    await offsets();
    await view.click('#quality');
    const up = await follow(100, 'buffer > 2850');
    const reached = up.findIndex(row => row[1] > 2700);
    check('Quality buffers 3 s', reached >= 0, `after ${reached < 0 ? '–' : (reached + 2) / 2} s, at the end ${Math.round(up.at(-1)[1])} ms, ${up.at(-1)[2]} freezes`);
    await report('to Quality', up);
    await view.click('#info');
    await sleep(2);
    check('the details say so', / s/.test(await view.text('#d-delay')), await view.text('#d-delay'));
    await shoot(view, 'quality');
    await offsets();
    await view.click('#realtime');
    const down = await follow(60, 'buffer < 100');
    const back = down.findIndex(row => row[1] < 200);
    check('and back to Realtime', back >= 0, `after ${back < 0 ? '–' : (back + 2) / 2} s, at the end ${Math.round(down.at(-1)[1])} ms`);
    await report('to Realtime', down);
  },

  async 'the Mac suggests Quality, the viewer decides'() {
    const { relay, host, link } = await scene(['--quality']);
    const mode = view => view.evaluate("document.querySelector('#mode [aria-pressed=true]').id");
    const buffers = view => view.evaluate('peers.at(-1).getReceivers().find(r => r.track.kind === "audio").jitterBufferTarget');
    const view = await visit(relay, link);
    await view.enter();
    await view.is('live');
    check('starts in Quality', await until(async () => await mode(view) === 'quality' && await buffers(view) === 3000, 3));
    await view.click('#realtime');
    check('the viewer chooses Realtime', await until(async () => await mode(view) === 'realtime' && await buffers(view) !== 3000, 3));
    await view.reload();
    await view.is('live', 15);
    await sleep(1.5);
    check('and that lasts', await mode(view) === 'realtime' && await buffers(view) === 0, await mode(view));

    // As with an app from before this notice, and a page from before it: the test viewer
    // ignores what it does not know.
    const old = await visit(relay, link, { script: `const { set } = Object.getOwnPropertyDescriptor(RTCDataChannel.prototype, 'onmessage');
      Object.defineProperty(RTCDataChannel.prototype, 'onmessage', { set(f) { set.call(this, e => { if (!e.data.includes('"quality"')) f(e); }); } });` });
    await old.enter('Kim');
    await old.is('live');
    await sleep(1);
    check('an app that does not say: Realtime, plays', await mode(old) === 'realtime' && await old.moves());
    const other = await watch(relay, link);
    await ready(other);
    check('a page that does not listen: plays', await notice(other, 'quality') === 1 && await advances(other) > 20);
  },

  async 'Quality without sound'() {
    const { relay, link } = await scene(['--silent']);
    const view = await visit(relay, link);
    await view.enter();
    await view.is('live');
    check('plays', await view.moves());
    await view.click('#quality');
    await view.click('#info');
    check('buffers 3 s, too', await until(async () => /^(2\.[89]|3\.\d) s/.test(await view.text('#d-delay')), 20), await view.text('#d-delay'));
    check('and still moves', await view.moves());
    await view.click('#realtime');
    check('and back', await until(async () => / ms/.test(await view.text('#d-delay')), 30), await view.text('#d-delay'));
  },

  async 'nothing went wrong on any page'() {
    check('no errors, warnings or policy violations', !inspected.problems.length, [...new Set(inspected.problems)].join(' | ') || `${inspected.pages} pages`);
    check('no request left this Mac', !inspected.strangers.length, [...new Set(inspected.strangers)].join());
  },
};

async function abort() {
  await cleanUp();
  await browser?.close();
  await rm(scratch, { recursive: true, force: true });
  process.exit(1);
}

async function cleanUp() {
  // Pages first, then hosts and relays.
  for (const thing of [...open].reverse()) { open.delete(thing); await thing.close(); }
}

const suites = { core, app: appSuite, page, 'public-smoke': publicSmoke };
const suite = suites[argument('suite') ?? 'core'];
if (!suite || !existsSync(harness) || !chrome) {
  console.error('needs --suite core, page, app or public-smoke, a built LiveHarness and Chrome');
  process.exit(64);
}
scratch = await mkdtemp(join(process.env.LIVE_SCRATCH ?? tmpdir(), 'live-e2e-'));
browser = await Browser.launch(chrome, scratch);
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, abort);
process.on('uncaughtException', async error => { console.error(error); await abort(); });
try {
  for (const [name, test] of Object.entries(suite)) {
    if (argument('only') && !name.includes(argument('only'))) continue;
    console.log(`\n# ${name}`);
    try { await test(); } catch (error) { check(name, false, error.message); }
    await cleanUp();
  }
} finally {
  await cleanUp();
  await browser.close();
  await rm(scratch, { recursive: true, force: true });
}
console.log(failures ? `\n${failures} failed` : '\nall passed');
process.exit(failures ? 1 : 0);
