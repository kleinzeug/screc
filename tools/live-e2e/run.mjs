// End-to-end tests of live streaming: LiveHarness as the Mac, headless Chrome as the
// viewer, a mock relay between them. Everything stays on 127.0.0.1.
//
//   node tools/live-e2e/run.mjs --suite core [--only <words in a test's name>]
//   node tools/live-e2e/run.mjs --suite public-smoke     one join through real relays
//   LIVE_SHOTS=<folder> node tools/live-e2e/run.mjs --suite page
//                                                        docs/live in all its states, with screenshots, against
//                                                        a mock Mac (page/mac.js); needs no LiveHarness
//   node tools/live-e2e/run.mjs --suite webkit           rewinding in Safari's engine, the same mock Mac
//   node tools/live-e2e/run.mjs --suite joint            docs/live with LiveHarness as the Mac
//   --part 1/3 runs a third of a suite, so that several can run side by side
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
import { pageSuites } from './page.mjs';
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
  // Lets in whoever asks, for the tests that are about something else.
  admits = false;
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
      if (event.event === 'status') { host.status = event; host.history.push(event); if (host.admits) host.admitAll(); }
      const index = host.#replies.findIndex(reply => reply.name === event.event);
      if (index >= 0) host.#replies.splice(index, 1)[0].resolve(event);
    });
    open.add(host);
    host.permanent = (await host.reply('started')).permanent;
    return host;
  }

  send(command) { this.process.stdin.write(command + '\n'); }
  admitAll() { for (const code of this.status.waiting) this.send(`allow ${code}`); }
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

// The usual scene: one relay, a host that lets everybody in, its link for this recording.
async function scene(options = [], faults = {}) {
  const relay = Object.assign(await new Relay().start(), faults);
  open.add({ close: () => relay.stop() });
  const host = await Host.start(['--relays', relay.url, ...options]);
  host.admits = true;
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
    host.admits = false;
    const page = await watch(relay, host.permanent, 'name=Zoe');
    await until(() => host.status.waiting.length === 1, 5, 'nobody waits');
    await until(() => page.evaluate("window.viewer?.state === 'wait'"), 3, 'page is not told to wait');
    const code = await page.evaluate('viewer.code');
    check('permanent link: waits, with the same code on both ends', host.status.waiting[0] === code, code);
    check('no address before approval', await page.evaluate('viewer.offers') === 0);
    host.send(`allow ${code}`);
    await ready(page);
    check('let in under the chosen name', host.status.names?.[0] === 'Zoe');
    await page.reload();
    await sleep(0.3);
    check('a reload does not ask again', await ready(page) > 0 && !await page.evaluate("viewer.states.includes('door')"));
    const late = await watch(relay, link, 'as=2');
    await until(() => host.status.waiting.length === 1, 5, 'nobody waits');
    check('recording link: has to ask, too', await late.evaluate('viewer.offers') === 0);
    host.admits = true;
    host.admitAll();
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

  async 'at the door: counted, and shown a blurred preview'() {
    const { relay, host, link } = await scene();
    host.admits = false;
    const page = await watch(relay, link, 'as=1&knock');
    await until(() => host.status.door === 1, 5, 'nobody at the door');
    const stills = () => page.evaluate('viewer.stills');
    await until(async () => (await stills()).length > 0, 4, 'no still');
    check('told what comes', await page.evaluate('viewer.doors[0].stills') === true);
    await sleep(10);
    const seen = await stills(), gaps = seen.slice(1).map((still, i) => still.at - seen[i].at);
    check('about one in 3 s, numbers rise', seen.length >= 3 && seen.length <= 5 && Math.min(...gaps) > 2700
      && seen.every((still, i) => !i || still.n > seen[i - 1].n), gaps.map(Math.round).join(' '));
    const pixels = Buffer.from(seen[0].p, 'base64url');
    check('32 x 18 pixels of the picture', pixels.length === 1152 && seen[0].w * 9 === seen[0].h * 16
      && new Set(pixels).size > 10, `${seen[0].w} x ${seen[0].h}, ${new Set(pixels).size} different bytes`);
    check('nobody is asked, nothing is encoded, no address given away', !host.history.some(status => status.waiting.length || status.encoding)
      && await page.evaluate('viewer.offers') === 0);
    host.send('pause');
    await sleep(1);
    const before = (await stills()).length;
    await sleep(5);
    check('none during a pause', (await stills()).length === before);
    host.send('resume');
    check('and again afterwards', await until(async () => (await stills()).length > before, 5));

    // Together one a second at most, however many there are.
    const others = [];
    for (const as of [2, 3, 4, 5]) others.push(await watch(relay, link, `as=${as}&knock`));
    await until(() => host.status.door === 5, 5, 'not all at the door');
    await sleep(12);
    const times = (await Promise.all([page, ...others].map(page => page.evaluate('viewer.stills.map(s => performance.timeOrigin + s.at)'))))
      .flat().sort((a, b) => a - b).slice(-6);
    check('five at the door: still one a second', times.length === 6 && times[5] - times[0] > 4500 && times[5] - times[0] < 8000,
      `${Math.round(times[5] - times[0])} ms for five more`);
    host.admits = true;
    await others[0].evaluate('viewer.ask()');
    const asked = performance.now();
    check('who asks gets in at once all the same', await until(() => others[0].evaluate('viewer.firstPicture'), 3) > 0, `${Math.round(performance.now() - asked)} ms`);
    host.send('stop-sharing');
    await sleep(6);
    check('nothing is looked at once nobody is there', (await host.ask('metrics')).taps === 0);
  },

  async 'no preview if it is switched off'() {
    const { relay, host, link } = await scene(['--no-stills']);
    const page = await watch(relay, link, 'knock');
    await until(() => host.status.door === 1, 5, 'nobody at the door');
    await sleep(3);
    check('told so, none comes, nothing captured', await page.evaluate('viewer.doors[0].stills === false && !viewer.stills.length')
      && (await host.ask('metrics')).taps === 0);
  },

  async 'a picture that stands still is shown once'() {
    const { relay, link } = await scene(['--frames', 30]);
    await sleep(1.5);
    const page = await watch(relay, link, 'knock');
    await until(() => page.evaluate('window.viewer?.stills.length'), 4, 'no still');
    await sleep(7);
    check('one still in 7 s', await page.evaluate('viewer.stills.length') === 1);
    await page.reload();
    check('and one after a reload', await until(() => page.evaluate('window.viewer?.stills.length'), 6) === 1);
  },

  async 'verified accounts'() {
    const { relay, host, link } = await scene();
    host.admits = false;
    const page = await watch(relay, link, 'as=1&discord=wrong');
    check('a login that fails: told to ask again', await until(() => page.evaluate("window.viewer?.state === 'login'"), 5));
    check('and nobody is asked about it', !host.history.some(status => status.waiting.length));
    await page.evaluate("viewer.login = 'test-1-Ada'; viewer.ask()");
    await until(() => host.status.waiting.length === 1, 6, 'nobody waits');
    check('waits under the verified name, and is told it', host.status.waiting_names[0] === 'Ada' && host.status.accounts[0] === '1'
      && await until(() => page.evaluate("viewer.verified === 'Ada'"), 2));
    host.send(`allow ${host.status.waiting[0]} always`);
    await ready(page);
    const waited = host.history.length;
    const other = await watch(relay, host.permanent, 'as=2&discord=test-1-Ada-second');
    await ready(other);
    check('always allowed: another browser gets in without asking', !host.history.slice(waited).some(status => status.waiting.length));
    host.send(`kick ${await other.evaluate('viewer.code')}`);
    check('kicked: with all their browsers', await until(async () => await notice(page, 'kicked') && await notice(other, 'kicked'), 3));
    const third = await watch(relay, link, 'as=3&discord=test-1-Ada-third');
    check('and does not come back with a third', await until(() => third.evaluate("window.viewer?.state === 'denied'"), 5));
  },

  async 'a keyframe at least every ten seconds'() {
    const { relay, link } = await scene();
    const page = await watch(relay, link);
    await ready(page);
    const count = async () => (await page.evaluate('viewer.stats()')).video.keyframes;
    let last = await count(), at = performance.now(), found = 0;
    const gaps = [], start = at;
    while (performance.now() - start < 32000) {
      const now = await count();
      if (now > last) { gaps.push((performance.now() - at) / 1000); at = performance.now(); last = now; found++; }
      await sleep(0.1);
    }
    check('never longer than 10 s apart', found >= 3 && Math.max(...gaps) <= 10, gaps.map(gap => gap.toFixed(1)).join(' '));
  },

  async 'relays that misbehave'() {
    const [bad, relay] = [await new Relay().start(), await new Relay().start()];
    const urls = [bad.url, relay.url];
    relay.urls = bad.urls = urls;
    Object.assign(relay, { copies: 3, delay: 150 });
    open.add({ close: () => relay.stop() });
    await bad.stop();
    // The first long message is to be the offer.
    const host = await Host.start(['--relays', urls.join(), '--no-stills']);
    host.admits = true;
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
    host.admits = true;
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
    host.admits = true;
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
    const options = { liveStreamingEnabled: 'YES', liveRelays: relay.url, liveTestLogins: 'YES' };
    let app = await App.launch(process.env.LIVE_APP, options);
    const onlyRelay = () => app.sockets().every(socket => socket.includes(`->127.0.0.1:${relay.port} `));
    await app.ask('forget');
    const permanent = await app.ask('permanent');
    await sleep(1);
    check('switched on, idle: no connection', app.sockets().length === 0, app.sockets().join());

    // Opened before the recording.
    const page = await watch(relay, permanent, 'as=friend&discord=test-1-Zoe');
    await until(() => relay.clients === 1, 5);
    await app.ask('record');
    await app.until(state => state.waiting.length === 1, 8, 'nobody waits');
    await sleep(1);
    check('recording, unwatched: the relay and nothing else', app.sockets().length === 1 && onlyRelay() && !app.state.encoding, app.sockets().join());
    await app.ask(`allow-always ${app.state.waiting[0]}`);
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
    const back = await watch(relay, permanent, 'as=friend&discord=test-1-Zoe');
    const first = await ready(back);
    check('started by an agent: who is always allowed gets in without asking', first < 5000 && !(await back.evaluate("viewer.states.includes('wait')")), `${Math.round(first)} ms`);
    const guest = await watch(relay, await app.ask('link'), 'as=guest');
    await app.until(state => state.waiting.length === 1, 8, 'the recording link lets in whoever has it');
    await app.ask(`allow ${app.state.waiting[0]}`);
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
    const other = await watch(relay, permanent, 'as=other&discord=test-2-Kim');
    await app.ask('record');
    await app.until(state => state.waiting.length === 1, 8, 'nobody waits');
    await app.ask(`allow-always ${app.state.waiting[0]}`);
    await ready(other);
    await app.until(state => state.allowed.join() === 'Kim,Zoe', 3, 'not remembered');
    await app.ask(`kick-and-stop ${await other.evaluate('viewer.code')}`);
    await app.until(state => state.phase === 'idle' && !state.session, 15, 'not idle');
    check('kicked in the last moment: forgotten all the same', app.state.allowed.join() === 'Zoe', app.state.allowed.join());
    await app.ask('record');
    await app.until(state => state.phase === 'recording' && state.relays === 1, 8, 'no recording');
    await other.reload();
    check('and has to ask in the next recording', await app.until(state => state.waiting.length === 1, 8, 'does not ask'));
    await app.close();

    app = await App.launch(process.env.LIVE_APP, options);
    check('after a restart: same link, same accounts', await app.ask('permanent') === permanent && app.state.allowed.join() === 'Zoe', app.state.allowed.join());
    await app.ask('reset');
    check('reset: another link', await app.ask('permanent') !== permanent);
    await app.ask('forget');
  },

  async 'broadcast: straight in, paused, reset'() {
    const relay = await new Relay().start();
    open.add({ close: () => relay.stop() });
    const app = await App.launch(process.env.LIVE_APP, { liveStreamingEnabled: 'YES', liveRelays: relay.url });
    await app.ask('record');
    await app.until(state => state.phase === 'recording' && state.relays === 1, 8, 'no recording');
    const link = await app.ask('link');
    // The app's test picture is noise, of which the encoder leaves out most frames.
    const count = page => page.evaluate("document.getElementById('video').getVideoPlaybackQuality().totalVideoFrames");
    const shows = async page => { const before = await count(page); await sleep(2); return await count(page) - before > 4; };
    const view = await visit(relay, link), other = await visit(relay, link);
    check('the one-time link plays without a name or a question', await view.is('live', 15) && await shows(view) && !app.state.waiting.length);
    check('for everybody who has it', await other.is('live', 15) && await shows(other) && app.state.viewers.length === 2);
    const isPaused = page => page.evaluate("!document.getElementById('veil').hidden");
    const code = (await view.evaluate("document.getElementById('d-code').textContent")).replace(' ', '');
    await app.ask(`pause-viewer ${code}`);
    check('one sees the pause screen, the other the recording', !!await until(() => isPaused(view), 3) && !await isPaused(other) && await shows(other));
    await app.ask(`resume-viewer ${code}`);
    check('and goes on', !!await until(async () => !await isPaused(view), 3) && await shows(view));
    await app.ask('pause-broadcast');
    check('all paused', !!await until(async () => await isPaused(view) && await isPaused(other), 3) && app.state.phase === 'recording' && !app.state.paused);
    const late = await visit(relay, link);
    check('whoever comes now is told so', !!await until(async () => /Paused/.test(await late.text('#title')), 15));
    await shoot(late, 'late-paused');
    await shoot(view, 'veil-paused');
    await app.ask('resume-broadcast');
    check('all go on', !!await until(async () => !await isPaused(view) && !await isPaused(other), 3) && await shows(view) && await shows(late));
    const next = await app.ask('reset-broadcast');
    check('reset: everybody is out', await view.is('removed', 3) && await other.is('removed', 3) && next !== link);
    await view.reload();
    await sleep(3);
    check('the old link is worthless', !app.state.viewers.length);
    const again = await visit(relay, next);
    check('the new one works', await again.is('live', 15) && await shows(again));
    await app.close();
  },
};

// Twice, for a short and a longer while, on a line that loses a little, as Wi-Fi does.
// Nothing may be buffered because of it.
async function pausing(options, off, on) {
  const { relay, host, link } = await scene(options);
  const view = await visit(relay, link);
  await view.is('live', 15);
  const read = () => view.evaluate(`(async () => { const receivers = peers.at(-1).getReceivers(), all = [...(await peers.at(-1).getStats()).values()];
    const of = kind => all.find(s => s.type === 'inbound-rtp' && s.kind === kind), v = of('video'), a = of('audio');
    return { targets: receivers.map(r => r.jitterBufferTarget), freezes: v.freezeCount, jitter: v.jitter, nacks: v.nackCount, lost: v.packetsLost, rtt: all.find(s => s.type === 'candidate-pair' && s.nominated)?.currentRoundTripTime,
      apart: a.estimatedPlayoutTimestamp - v.estimatedPlayoutTimestamp, vd: v.jitterBufferDelay, vn: v.jitterBufferEmittedCount, ad: a.jitterBufferDelay, an: a.jitterBufferEmittedCount }; })()`);
  const look = async (name, times) => {
    let last = await read(), worst = 0, now, picture, sound;
    for (let n = 0; n < times; n++) {
      await sleep(1.5);
      now = await read();
      picture = Math.round(1000 * (now.vd - last.vd) / (now.vn - last.vn)); sound = Math.round(1000 * (now.ad - last.ad) / (now.an - last.an));
      console.log(`     ${name} ${JSON.stringify({ picture, sound, targets: now.targets, freezes: now.freezes, jitter: +now.jitter.toFixed(3), nacks: now.nacks, lost: now.lost, rtt: now.rtt, apart: Math.round(now.apart) })}`);
      last = now;
    }
    return { picture, sound, targets: now.targets };
  };
  await host.ask('limit 0 1', 'limit');
  await sleep(4);
  const before = await look('before', 1);
  for (const time of [3, 12]) {
    host.send(off);
    await sleep(time);
    host.send(on);
    await sleep(0.5);
    const after = await look(`after ${time} s`, 5);
    check(`${time} s: nothing is buffered`, after.picture < before.picture + 150 && after.sound < before.sound + 150 && !after.targets.some(target => target > 0), JSON.stringify({ before, after }));
  }
}

// The real page with LiveHarness as the Mac, for what depends on both.
const joint = {
  async 'an address from the router is offered, and nothing waits for a router'() {
    const { relay, link } = await scene(['--router-says', '203.0.113.5:4000']);
    const view = await visit(relay, link);
    await view.is('live', 15);
    const offered = await view.evaluate("peers.at(-1).remoteDescription.sdp.split('\\r\\n').filter(l => l.startsWith('a=candidate')).join('\\n')");
    check('the browser takes it', / 203\.0\.113\.5 4000 typ srflx/.test(offered) && await view.moves(), offered.split('\n').length + ' addresses');
    await cleanUp();
    // Whatever the real one here says.
    const real = await scene(['--router']);
    const began = performance.now();
    const second = await visit(real.relay, real.link);
    await second.is('live', 15);
    check('plays soon with a router that may not answer', performance.now() - began < 6000, `${Math.round(performance.now() - began)} ms`);
  },

  async 'paused and resumed, broadcast: as quick as before'() { await pausing([], 'hold', 'release'); },

  async 'paused and resumed, recording: as quick as before'() { await pausing([], 'pause', 'resume'); },

  async 'paused and resumed, broadcast with little movement: as quick as before'() { await pausing(['--rhythm', '20:60'], 'hold', 'release'); },

  async 'a line that keeps failing: plays later'() {
    const { relay, host, link } = await scene();
    const view = await visit(relay, link);
    await view.is('live', 15);
    await sleep(3);
    const target = () => view.evaluate("peers.at(-1).getReceivers().find(r => r.track.kind === 'audio').jitterBufferTarget");
    check('at first at once', await target() === 0);
    for (let n = 0; n < 4; n++) {
      await host.ask('limit 1 0', 'limit');
      await sleep(0.6);
      await host.ask('limit 0 0', 'limit');
      await sleep(2.5);
    }
    check('then 3 s', !!await until(async () => await target() === 3000, 4));
  },

  // Between the bursts the Mac sends a picture a second. Chrome calls that a freeze.
  async 'a screen that moves and stands still is no shaky connection'() {
    const { relay, link } = await scene(['--rhythm', '60:60']);
    const view = await visit(relay, link);
    await view.is('live', 15);
    const read = () => view.evaluate(`(async () => { const all = [...(await peers.at(-1).getStats()).values()], of = kind => all.find(s => s.type === 'inbound-rtp' && s.kind === kind);
      const v = of('video'), a = of('audio'), target = peers.at(-1).getReceivers().find(r => r.track.kind === 'audio').jitterBufferTarget;
      return { freezes: v.freezeCount, jitter: v.jitter, lost: v.packetsLost, nacks: v.nackCount, target, vd: v.jitterBufferDelay, vn: v.jitterBufferEmittedCount, ad: a.jitterBufferDelay, an: a.jitterBufferEmittedCount }; })()`);
    check('asks for its own address', await view.evaluate("peers.at(-1).wanted.iceServers.some(s => s.urls === 'stun:stun.cloudflare.com:3478')"));
    let last = await read(), now, picture, sound;
    for (let n = 0; n < 6; n++) {
      await sleep(4);
      now = await read();
      picture = Math.round(1000 * (now.vd - last.vd) / (now.vn - last.vn)); sound = Math.round(1000 * (now.ad - last.ad) / (now.an - last.an));
      console.log(`     ${JSON.stringify({ freezes: now.freezes, jitter: now.jitter, lost: now.lost, nacks: now.nacks, target: now.target, picture, sound })}`);
      last = now;
    }
    check('Chrome counts freezes', now.freezes >= 2, `${now.freezes}`);
    check('but nothing is buffered for it', now.target === 0 && picture < 300 && sound < 300, `picture ${picture} ms, sound ${sound} ms`);
  },

  async 'a name instead of the link'() {
    const { relay, host } = await scene();
    host.admits = false;
    const view = await visit(relay, '', { path: '/live/Zoe-Winter' });
    check('nobody has it', await view.is('unnamed', 12));
    const claimed = await host.ask('name zoe-winter', 'name');
    check('free, then claimed', claimed.before === 'available' && claimed.taken_by === 1 && claimed.after === 'mine', JSON.stringify(claimed));
    await view.reload();
    check('leads to the Mac, the address stays', await view.is('door', 12)
      && await view.evaluate('location.pathname + location.hash') === '/live/zoe-winter');
    await view.enter();
    await view.is('waiting');
    host.send(`allow ${(await view.text('#code-tiles')).replace(/\s/g, '')}`);
    check('and plays', await view.is('live') && await view.moves());

    // Somebody else, who also says to have been first.
    const other = await Host.start(['--relays', relay.url]);
    const rival = await other.ask('name zoe-winter', 'name');
    check('taken, for anybody else', rival.before === 'taken', JSON.stringify(rival));
    await view.reload();
    check('the one this browser knows is preferred', await view.is('live', 15) && host.status.viewers.length === 1);
    await sleep(1.1);
    const off = await host.ask('name zoe-winter off', 'name');
    check('given up', off.taken_by === 1 && off.after === 'taken', JSON.stringify(off));
    await view.reload();
    check('another owner: warns', await view.is('changed', 12));
    await view.click('#action');
    check('goes on when told to', await view.is('door', 12) && !!await until(() => other.status.door === 1, 5));
    for (const path of ['live/no.such', 'nothing']) {
      const answer = await fetch(`http://127.0.0.1:${relay.port}/${path}`);
      check(`${path}: an ordinary 404`, answer.status === 404);
    }
  },

  async 'let in, renamed, reloaded, removed'() {
    const { relay, host } = await scene();
    host.admits = false;
    const view = await visit(relay, host.permanent);
    await view.enter();
    await view.is('waiting');
    const code = (await view.text('#code-tiles')).replace(/\s/g, '');
    check('the same code on both ends', host.status.waiting[0] === code, code);
    host.send(`allow ${code}`);
    await view.is('live');
    check('plays under the chosen name', await view.moves() && host.status.names[0] === 'Zoe');
    await view.evaluate("(e => { e.value = 'Zoe B.'; e.dispatchEvent(new Event('change')); })(document.getElementById('rename'))");
    check('renamed while watching', !!await until(() => host.status.names[0] === 'Zoe B.', 3));
    await view.reload();
    check('reload: back without asking', await view.is('live', 15) && host.status.viewers.length === 1 && !host.status.waiting.length);
    host.send(`kick ${code}`);
    check('removed', await view.is('removed', 3));
  },

  // Frames also pass through the worker that keeps them for rewinding, from the first one on.
  async 'pictures flow from the start, and after every new connection'() {
    const { relay, link } = await scene();
    const view = await visit(relay, link, { script: `window.shown = [];
      addEventListener('DOMContentLoaded', () => { const video = document.getElementById('video');
        const next = now => { shown.push(now); video.requestVideoFrameCallback(next); }; video?.requestVideoFrameCallback(next); });` });
    const gap = async () => {
      await sleep(4);
      return view.evaluate('Math.round(Math.max(...shown.slice(1).map((time, n) => time - shown[n]), performance.now() - shown.at(-1)))');
    };
    await view.enter();
    await view.is('live');
    const gaps = [await gap()];
    for (let n = 0; n < 3; n++) {
      await view.reload();
      await sleep(0.4);
      await view.is('live', 15);
      gaps.push(await gap());
    }
    for (let n = 0; n < 3; n++) {
      const count = await view.evaluate(`shown = [], Object.defineProperty(peers.at(-1), 'connectionState', { value: 'failed' }), peers.at(-1).onconnectionstatechange(), peers.length`);
      await until(() => view.evaluate(`peers.length > ${count} && shown.length > 1 && document.body.dataset.state === 'live'`), 15, 'not back');
      gaps.push(await gap());
    }
    check('never longer than 0.7 s without a new one', Math.max(...gaps) < 700, `${gaps.join(', ')} ms`);
  },

  // What the app encodes, not Chrome: other headers, numbers and keyframes.
  async 'rewinding what the app sends'() {
    const { relay, host } = await scene(['--beeps']);
    host.admits = false;
    const view = await visit(relay, host.permanent);  // the other one does not ask
    await view.is('door');
    check('its stills open the page', !!await until(() => view.has('opened'), 6));
    await view.enter();
    await view.is('waiting');
    await view.reload();
    await sleep(0.4);
    check('reloaded while waiting: the name again, on the stills', await view.is('door', 10) && !!await until(() => view.has('opened'), 6));
    await view.enter('Zoe W.');
    check('the Mac has them once, with the new name', await view.is('waiting') && !!await until(() => host.status.waiting.length === 1 && host.status.waiting_names?.[0] === 'Zoe W.', 3), JSON.stringify(host.status.waiting_names));
    host.send(`allow ${host.status.waiting[0]}`);
    await view.is('live');
    await sleep(24);
    const captured = async () => { const { frames, beeps } = await host.ask('times'); return { at: new Map(frames), beeps }; };
    const live = await view.number('video', true);
    await view.click('#back');
    check('back', !!await until(() => view.has('behind'), 6));
    const first = await view.number('replay', true), { at } = await captured();
    const back = at.get(live) - at.get(first);
    check('10 s, to the right picture', Math.abs(back - 9.4) < 1, `${back?.toFixed(2)} s`);
    const seen = await view.follow('replay', 12, true), sent = await captured();
    const steps = seen.numbers.slice(1).map((number, n) => sent.at.get(number) - sent.at.get(seen.numbers[n]));
    check('plays on across keyframes, without a hole', steps.every(step => step > 0 && step < 0.35) && steps.length > 200,
      `${seen.numbers.length} pictures, longest step ${Math.round(1000 * Math.max(...steps))} ms`);
    const apart = seen.heard.map(([number, since]) => sent.at.get(number) + since / 1000)
      .map(time => Math.min(...sent.beeps.map(beep => Math.abs(time - beep)))).map(value => Math.round(1000 * value));
    check('sound and picture in step', apart.length > 8 && Math.max(...apart) < 150, `${apart} ms`);
    await view.click('#pause');
    await sleep(0.3);
    const held = await view.number('replay', true);
    await sleep(3);
    check('pause holds it', await view.number('replay', true) === held);
    await view.click('#pause');
    await sleep(1);
    const on = (await captured()).at, next = on.get(await view.number('replay', true)) - on.get(held);
    check('and play goes on from there', next > 0.3 && next < 1.6, `${next.toFixed(2)} s on`);
    await view.click('#live');
    await sleep(0.6);
    check('live again', !await view.has('behind') && await view.moves());
  },

  // Until the app has a verifier of its own, that of the harness.
  async 'a login'() {
    const { relay, host, link } = await scene();
    host.admits = false;
    relay.patch = { 'discord.js': ["clientId = ''", "clientId = '123'"] };
    const view = await visit(relay, link);
    const { answers } = await playDiscord(view, state => `code=wrong&state=${state}`);
    await view.is('door');
    await until(() => view.sees('#discord'), 5, 'no button');
    await sleep(0.6);
    await view.click('#discord');
    await sleep(1);
    check('refused by the Mac: says so', !!await until(() => view.sees('#card.wrong #name'), 12) && !host.status.waiting.length);
    answers(state => `code=test-1-Ada-x&state=${state}`);
    await sleep(3);
    await view.click('#discord');
    await sleep(1);
    check('confirmed: waits under that name', await view.is('waiting', 12) && /Ada/.test(await view.text('#card-text')) && host.status.waiting_names[0] === 'Ada');
    host.send(`allow ${host.status.waiting[0]}`);
    check('plays', await view.is('live') && await view.moves() && await view.sees('#verified'));
    view.requests = view.requests.filter(request => !request.startsWith('https://discord.com/oauth2/authorize'));
  },

  async 'left behind the others'() {
    const { relay, link } = await scene();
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

  async 'nothing went wrong on any page'() { nothingWrong(); },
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

const { visit, shoot, playDiscord, nothingWrong, page, webkit } = pageSuites({ browser: () => browser, scratch: () => scratch, chrome, open, check, until, sleep, cleanUp });
const suites = { core, app: appSuite, page, webkit, joint, 'public-smoke': publicSmoke };
const suite = suites[argument('suite') ?? 'core'];
const isMocked = suite === page || suite === webkit;
if (!suite || !(isMocked || existsSync(harness)) || !chrome) {
  console.error('needs --suite core, page, webkit, joint, app or public-smoke, Chrome and, but for page and webkit, a built LiveHarness');
  process.exit(64);
}
scratch = await mkdtemp(join(process.env.LIVE_SCRATCH ?? tmpdir(), 'live-e2e-'));
browser = await Browser.launch(chrome, scratch);
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, abort);
process.on('uncaughtException', async error => { console.error(error); await abort(); });
try {
  const [part, parts] = (argument('part') ?? '1/1').split('/').map(Number);
  const tests = Object.entries(suite);
  for (const [index, [name, test]] of tests.entries()) {
    if (argument('only') && !name.includes(argument('only'))) continue;
    // The last one looks back at what the others did, in every part.
    if (index % parts !== part - 1 && index !== tests.length - 1) continue;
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
