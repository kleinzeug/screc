// The page docs/live against a mock Mac (page/mac.js) that speaks its messages: what a visitor
// sees and does. The tests see the page as a visitor does, plus its connections.
import { execFile, execFileSync } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { Browser } from './cdp.mjs';
import { Relay } from './relay.mjs';

const here = dirname(new URL(import.meta.url).pathname);
const shots = process.env.LIVE_SHOTS;

export function pageSuites({ browser, scratch, chrome, open, check, until, sleep, cleanUp }) {
  const spy = `window.peers = [];
    window.RTCPeerConnection = class extends RTCPeerConnection { constructor(config, ...a) {
        // Tests stay on this Mac.
        super({ ...config, iceServers: config?.iceServers?.filter(({ urls }) => !String(urls).includes('cloudflare')) }, ...a);
        this.wanted = config; peers.push(this); } };`;

  async function visit(relay, link, { visitor, script = '', to = browser(), path = '/live/index.html' } = {}) {
    const page = await to.open('about:blank', { visitor: visitor ?? await to.visitor(), script: spy + script });
    open.add(page);
    const { close } = page;
    page.close = async () => { open.delete(page); await close(); inspect(page); };
    page.size = (width, height, phone = false, scale = 1) => page.call('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: phone });
    await page.size(1440, 900);
    await page.call('Page.navigate', { url: `http://127.0.0.1:${relay.port}${path}${link ? `#${link.split('#')[1]}` : ''}` });
    page.is = async (state, seconds = 10) => {
      // Live is what can be seen, not what has been agreed on.
      const found = await until(() => page.evaluate(`document.body?.dataset.state === '${state}'
        ${state === 'live' ? "&& document.documentElement.classList.contains('sharp')" : ''}`), seconds);
      if (!found) throw new Error(`not '${state}' but '${await page.evaluate('document.body.dataset.state')}'; ${page.problems}`);
      return true;
    };
    // Calls the controls first, as a hand on its way to one of them does.
    const { click } = page;
    page.click = async selector => {
      if (await page.evaluate("document.documentElement.classList.contains('quiet')")) {
        for (const x of [500, 560, 620]) await page.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y: 300 });
        await sleep(0.6);
      }
      await click.call(page, selector);
    };
    page.has = name => page.evaluate(`document.documentElement.classList.contains('${name}')`);
    page.sees = selector => page.evaluate(`(() => { const e = document.querySelector('${selector}');
      return !!e && e.getClientRects().length > 0 && getComputedStyle(e).visibility === 'visible'; })()`);
    page.text = selector => page.evaluate(`document.querySelector('${selector}').innerText`);
    page.do = (selector, action = 'click()') => page.evaluate(`document.querySelector('${selector}').${action}`);
    page.key = async key => {
      const text = key.length === 1 ? { text: key } : {};
      const code = key === ' ' ? 32 : key === 'ArrowLeft' ? 37 : key === 'Escape' ? 27 : key === 'Tab' ? 9 : key.toUpperCase().charCodeAt(0);
      await page.call('Input.dispatchKeyEvent', { type: 'keyDown', key, windowsVirtualKeyCode: code, ...text });
      await page.call('Input.dispatchKeyEvent', { type: 'keyUp', key, windowsVirtualKeyCode: code });
    };
    // New pictures for a while: at least ten a second. With Chrome as the sender they stop for
    // about 3 s at the start of some connections if a worker sees them (from its padding, it
    // seems). The app's own sender does not do that; the suite `joint` makes sure.
    page.moves = async (seconds = 1) => !!await until(() => page.flows(seconds), 6);
    page.flows = async seconds => {
      const count = await page.evaluate(`new Promise(resolve => { const video = document.getElementById('video'); let count = 0;
        const next = () => { count++; video.requestVideoFrameCallback(next); }; video.requestVideoFrameCallback(next);
        setTimeout(() => resolve(count), ${seconds * 1000}); })`);
      return count > 10 * seconds;
    };
    // The number in the picture of one of the players; and what it plays for a while.
    page.number = (id, isHarness = false) => page.evaluate(`import('/e2e/rewind.js').then(({ Reading }) => new Reading(document.getElementById('${id}'), ${isHarness}).number())`);
    page.follow = (id, seconds, isHarness = false) => page.evaluate(`import('/e2e/rewind.js').then(({ Reading }) =>
      ((window.readings ??= {}).${id} ??= new Reading(document.getElementById('${id}'), ${isHarness})).follow(${seconds}))`);
    page.enter = async (name = 'Zoe') => {
      await page.is('door');
      await until(() => page.sees('#name'), 5, 'no box');
      await sleep(0.3);
      await page.click('#name');
      await page.evaluate("document.getElementById('name').select()");
      if (name) await page.call('Input.insertText', { text: name });
      await page.click('#submit');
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
  function nothingWrong() {
    check('no errors, warnings or policy violations', !inspected.problems.length, [...new Set(inspected.problems)].join(' | ') || `${inspected.pages} pages`);
    check('no request left this Mac', !inspected.strangers.length, [...new Set(inspected.strangers)].join());
  }

  const devices = {
    desktop: [1440, 900], phone: [390, 844, true, 2], landscape: [844, 390, true, 2], small: [320, 568, true, 1],
  };
  // On every device, and whether it fits there.
  async function shoot(page, name, { wake = true } = {}) {
    if (!shots) return;
    await mkdir(shots, { recursive: true });
    for (const [device, size] of Object.entries(devices)) {
      await page.size(...size);
      if (wake) await page.evaluate("document.getElementById('controls').dispatchEvent(new PointerEvent('pointerdown'))");
      await sleep(0.6);
      const { result } = await page.call('Page.captureScreenshot', { format: 'png' });
      await writeFile(join(shots, `${name}-${device}.png`), Buffer.from(result.data, 'base64'));
      const outside = await page.evaluate(`[...document.querySelectorAll('#title, #text, #action, #card, #bar, #bar button, .corner > *, #menu, .notice, #veil p')]
        .filter(e => e.getClientRects().length && getComputedStyle(e).visibility === 'visible' && !document.documentElement.classList.contains('quiet'))
        .filter(e => { const r = e.getBoundingClientRect(); return r.left < 0 || r.top < 0 || r.right > innerWidth + .5 || r.bottom > innerHeight + .5; })
        .map(e => e.id || e.className || e.tagName).join()`);
      if (outside) check(`${name} fits: ${device}`, false, outside);
    }
    await page.size(1440, 900);
  }

  // Stands in for Discord, whose address is never reached. `answer`: what it sends back.
  async function playDiscord(view, answer) {
    const asked = [], { receive } = view;
    view.receive = message => {
      if (message.method !== 'Fetch.requestPaused') return receive.call(view, message);
      const url = new URL(message.params.request.url);
      asked.push(url);
      const back = `${url.searchParams.get('redirect_uri')}?${answer(url.searchParams.get('state'), asked.length)}`;
      view.call('Fetch.fulfillRequest', { requestId: message.params.requestId, responseCode: 302, responseHeaders: [{ name: 'Location', value: back }] });
    };
    await view.call('Fetch.enable', { patterns: [{ urlPattern: 'https://discord.com/*' }] });
    return { asked, answers: other => { answer = other; } };
  }

  // One relay, one mock Mac. `mac.do('allow(...)')` calls it.
  async function scene(options = {}, faults = {}) {
    const relay = Object.assign(await new Relay().start(), faults);
    open.add({ close: () => relay.stop() });
    return { relay, ...await begin(relay, options) };
  }
  async function begin(relay, options = {}) {
    const mac = await browser().open(`http://127.0.0.1:${relay.port}/e2e/mac.html`);
    open.add(mac);
    const { close } = mac;
    mac.close = async () => { open.delete(mac); await close(); };
    await until(() => mac.evaluate('!!window.Mac'), 5, 'no Mac');
    const link = await mac.evaluate(`Mac.start(${JSON.stringify(options)}).then(m => { window.mac = m; return m.link; })`);
    mac.do = call => mac.evaluate(`(async () => { const r = await mac.${call}; return typeof r === 'object' ? true : r; })()`);
    mac.in = state => mac.evaluate(`mac.in('${state}')`);
    mac.heard = type => mac.evaluate(`mac.heard.filter(m => m.t === '${type}').length`);
    mac.letIn = async () => {
      const [visitor] = await until(async () => { const all = await mac.in('waiting'); return all.length && all; }, 10, 'nobody asks');
      await mac.do(`allow('${visitor.code}')`);
      return visitor;
    };
    return { mac, link };
  }
  async function watching(options, more) {
    const it = await scene(options);
    const view = await visit(it.relay, it.link, more);
    await view.enter();
    await it.mac.letIn();
    await view.is('live');
    return { ...it, view };
  }

  const page = {
    async 'the parts by themselves'() {
      execFileSync(process.execPath, ['--test', join(here, 'units.mjs')], { stdio: ['ignore', 'pipe', 'inherit'] });
      check('files, tape and patience', true);
    },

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
      const outer = await visit(relay, link, { path: '/e2e/frame.html' });
      const framed = await until(() => outer.evaluate("document.querySelector('iframe')?.contentDocument?.body?.dataset.state === 'framed'"), 5);
      check('refuses to run in a frame', framed && !outer.requests.some(url => url.startsWith('ws')));
    },

    async 'from the red dot to the picture'() {
      const { relay, mac, link } = await scene();
      relay.delay = 700;
      const visitor = await browser().visitor();
      const view = await visit(relay, link, { visitor });
      await view.is('connecting');
      check('says connecting at once', await view.sees('#logo') && /connecting/.test(await view.text('#title')));
      await shoot(view, 'connecting');
      await view.is('door');
      relay.delay = 0;
      check('knocks without a name, nobody is bothered', await until(async () => (await mac.in('door')).length === 1, 3)
        && !(await mac.in('waiting')).length && !await mac.evaluate("mac.heard.some(m => 'name' in m)"));
      check('opens onto the blurred screen', !!await until(() => view.has('opened'), 6));
      check('and the box comes', !!await until(() => view.sees('#name'), 3) && !await view.sees('#discord'));
      await sleep(1.5);
      await shoot(view, 'door');
      await view.enter();
      check('waiting', await view.is('waiting'));
      const code = (await view.text('#code-tiles')).replace(/\s/g, '');
      const [waiting] = await mac.in('waiting');
      check('the same code and name on both ends', waiting.code === code && waiting.name === 'Zoe', JSON.stringify(waiting));
      await shoot(view, 'waiting');
      await mac.do(`allow('${code}')`);
      check('let in', await view.is('live'));
      check('plays with sound', await view.moves() && !await view.evaluate("document.getElementById('video').muted"));
      check('the canvas is put away', await until(() => view.evaluate("document.getElementById('scene').hidden"), 3));
      await shoot(view, 'live');
      check('LIVE and who else watches', await view.text('#badge-text') === 'LIVE' && await view.text('#viewers') === '1' && /Zoe/.test(await view.text('#who')));
      await view.click('#who');
      await sleep(2.2);
      const details = await view.text('dl');
      check('details are filled in', /1280 × 720, \d+ fps/.test(details) && /bit\/s/.test(details) && /ms/.test(details) && /direct/.test(details) && !details.includes('–'),
        details.replace(/\n+/g, ' '));
      await shoot(view, 'menu');
      await view.evaluate("(e => { e.value = 'Zoe B.'; e.dispatchEvent(new Event('change')); })(document.getElementById('rename'))");
      check('renamed while watching', !!await until(async () => (await mac.in('live'))[0].name === 'Zoe B.', 3));
      await view.key('Escape');
      check('Escape closes the menu', !await view.sees('#menu'));

      await mac.do('pause()');
      check('paused', !!await until(() => view.sees('#veil'), 3) && await view.text('#veil-title') === 'Paused' && await view.text('#badge-text') === 'PAUSED');
      await shoot(view, 'paused');
      await mac.do('resume()');
      check('resumed', !!await until(async () => !await view.sees('#veil'), 3) && await view.moves());

      const asked = await mac.heard('ask');
      await view.reload();
      await sleep(0.3);
      check('reload: back without asking', await view.is('live', 15) && await mac.heard('ask') === asked && (await mac.in('live')).length === 1);
      const second = await visit(relay, link, { visitor });
      await second.is('live', 15);
      check('opened again: plays there, not here', await view.is('replaced', 5));
      await shoot(view, 'replaced');
      await view.click('#action');
      check('Watch here takes it back', await view.is('live', 15) && await second.is('replaced', 5));
      await second.close();

      await view.click('#who');
      await sleep(0.3);
      await view.click('#log-out');
      check('forgotten: a stranger again', await view.is('door', 10) && await view.evaluate("document.getElementById('name').value") === '');
    },

    async 'comes into focus, and goes out of it'() {
      const { relay, mac, link } = await scene({ auto: true });
      // What it looks like in every frame after `sharp` comes or goes; `hold` stops it halfway.
      const script = `window.seen = []; window.hold = false;
        const style = id => getComputedStyle(document.getElementById(id));
        const look = (isSharp, start) => {
          const time = performance.now() - start, video = document.getElementById('video');
          if (window.hold && time > 30) { for (const a of document.getAnimations()) { a.pause(); a.currentTime = 200; } window.hold = false; window.held = true; return; }
          window.seen.push({ isSharp, time, blur: parseFloat(style('screen').filter.slice(5)) || 0, scene: document.getElementById('scene').hidden ? 0 : +style('scene').opacity,
            stage: style('stage').visibility === 'hidden' ? 0 : +style('stage').opacity, moved: style('screen').transform !== 'none', picture: !!video.srcObject });
          if (time < 800) requestAnimationFrame(() => look(isSharp, start));
        };
        let was = false;
        new MutationObserver(() => { const is = document.documentElement.classList.contains('sharp'); if (is !== was) { was = is; look(is, performance.now()); } })
          .observe(document, { attributes: true, subtree: true, attributeFilter: ['class'] });`;
      const view = await visit(relay, link, { script });
      await view.enter();
      await view.is('live');
      await sleep(1);
      const way = async isSharp => (await view.evaluate('window.seen')).filter(look => look.isSharp === isSharp);
      const near = (looks, time) => looks.reduce((a, b) => Math.abs(b.time - time) < Math.abs(a.time - time) ? b : a);
      const told = looks => [0, 100, 200, 300, 400, 500].map(time => near(looks, time)).map(l => `${Math.round(l.time)} ms: ${l.blur.toFixed()} px, ${l.scene.toFixed(2)}, ${l.stage.toFixed(2)}`).join(' | ');
      const there = await way(true);
      check('in: from soft to sharp in 0.4 s', there.length > 10 && there[0].blur > 20 && near(there, 200).blur > 4 && near(there, 200).blur < 22 && near(there, 480).blur === 0, told(there));
      check('the words are gone before the picture is clear', near(there, 190).stage === 0 && near(there, 190).scene > .2);
      check('nothing else is left of what was before', near(there, 480).scene === 0);
      await mac.do('end()');
      await view.is('ended', 3);
      await sleep(1);
      const back = await way(false);
      check('out: the last picture gets soft while it fades', back.length > 10 && back[0].blur < 4 && near(back, 200).blur > 4 && near(back, 200).scene < .9 && near(back, 390).picture, told(back));
      check('then the words', near(back, 250).stage < .1 && near(back, 750).stage === 1);
      check('nothing moves', ![...there, ...back].some(look => look.moved));
      check('and the picture is let go of', !near(back, 750).picture);
      await view.close();
      if (!shots) return;
      const next = await scene({ auto: true });
      const held = await visit(next.relay, next.link, { script });
      await held.enter('');
      await held.do('#name', "value = 'Zoe'");
      await held.evaluate('window.hold = true');
      await held.click('#submit');
      const still = async name => { await until(() => held.evaluate('window.held'), 10); await sleep(0.2);
        const { result } = await held.call('Page.captureScreenshot', { format: 'png' });
        await writeFile(join(shots, `${name}.png`), Buffer.from(result.data, 'base64')); };
      await still('halfway-in');
      await held.evaluate('document.getAnimations().forEach(a => a.play()); window.held = false; window.hold = true');
      await sleep(0.5);
      await next.mac.do('end()');
      await still('halfway-out');
    },

    async 'reconnecting, ending, the next recording'() {
      const { relay, mac, view } = await watching();
      await mac.evaluate('mac.silent = true');
      await mac.do('cut()');
      check('connection lost', await view.is('reconnecting', 20) && await view.text('#badge-text') === 'LOST');
      await shoot(view, 'reconnecting');
      await mac.evaluate('mac.silent = false; mac.disconnect(); mac.connect()');
      check('reconnects by itself', await view.is('live', 15) && await view.moves());
      await mac.do('end()');
      check('ended', await view.is('ended', 3));
      check('in the dark again', !await view.has('sharp') && await view.sees('#logo') && !await view.sees('#controls'));
      await shoot(view, 'ended');
      const events = relay.events.length;
      check('back to not live yet', await view.is('offline', 20));
      await shoot(view, 'offline');
      await sleep(5);
      check('without flooding the relay', relay.events.length - events <= 3, `${relay.events.length - events} messages`);
      await mac.evaluate('mac.silent = false; mac.visitors.clear(); mac.disconnect(); mac.connect()');
      check('the next recording: asks again by itself', !!await until(async () => (await mac.in('waiting')).length === 1, 10));
      await mac.letIn();
      check('and plays', await view.is('live', 10));
    },

    async 'waiting when sharing stops'() {
      const { relay, mac, link } = await scene();
      const view = await visit(relay, link);
      await view.enter('');
      check('a name is not needed', await view.is('waiting'));
      await mac.evaluate('mac.silent = true');
      const start = performance.now();
      check('back to not live yet by itself', await view.is('offline', 50), `${Math.round((performance.now() - start) / 1000)} s`);
      check('without a picture of their screen', !!await until(async () => !await view.has('opened') && !await view.has('carded'), 2));
    },

    async 'full, removed, denied, one recording'() {
      const { relay, mac, view, link } = await watching({ kind: 'recording' });
      await mac.evaluate('mac.isFull = true');
      const late = await visit(relay, link);
      check('full', await late.is('full'));
      await shoot(late, 'full');
      const [{ code }] = await mac.in('live');
      await mac.do(`kick('${code}')`);
      check('removed', await view.is('removed', 3));
      await shoot(view, 'removed');
      await view.reload();
      await sleep(0.3);
      check('removed: stays out', await view.is('denied'));
      await mac.evaluate('mac.isFull = false');
      check('a place is free: at the door by itself', await late.is('door', 45));
      await late.enter('Kim');
      await late.is('waiting');
      await mac.do(`deny('${(await mac.in('waiting'))[0].code}')`);
      check('denied', await late.is('denied', 5));
      await shoot(late, 'denied');
      const other = await visit(relay, link);
      await other.enter('Sam');
      await mac.letIn();
      await other.is('live');
      await mac.do('end()');
      check('recording over', await other.is('ended', 3) && /was for that recording only/.test(await other.text('#text')));
      await sleep(8);
      check('its link stays over', await other.is('ended'));
    },

    async 'no stills, odd stills'() {
      const { relay, mac, link } = await scene({ stills: false });
      const view = await visit(relay, link);
      await view.is('door');
      check('the box comes at once, on the red dot’s own background', !!await until(() => view.sees('#name'), 1.5) && !await view.has('opened'));
      await shoot(view, 'door-no-stills');
      await view.enter();
      await view.is('waiting');
      await mac.letIn();
      check('plays', await view.is('live') && await view.moves());
      await view.close();

      await mac.evaluate("mac.stills = true; mac.isStreaming = false");
      const other = await visit(relay, link);
      await other.is('door');
      const start = performance.now();
      check('announced but late: the box does not wait for ever', !!await until(() => other.sees('#name'), 4) && performance.now() - start > 1500);
      const tell = message => mac.evaluate(`mac.tell([...mac.visitors.values()].at(-1), ${JSON.stringify({ t: 'still', ...message })})`);
      const p = Buffer.alloc(1152, 200).toString('base64url');
      for (const odd of [{ n: 1, w: 0, h: 9, p }, { n: 2, w: 16, h: 9, p: 'AAAA' }, { n: 3, w: 16, h: 9 }, { n: 'x', w: 16, h: 9, p }]) await tell(odd);
      await sleep(0.6);
      check('stills that are none are ignored', !await other.has('opened'));
      await tell({ n: 4, w: 16, h: 9, p });
      check('a real one opens', !!await until(() => other.has('opened'), 2));
    },

    async 'old messages sent again'() {
      const { relay, mac, link } = await scene();
      const view = await visit(relay, link);
      await view.is('door');
      await view.enter();
      await until(async () => (await mac.in('waiting')).length === 1, 10);
      const old = await mac.evaluate('[...[...mac.visitors.values()][0].proofs]');
      // The answer is ignored, so the connection stays half open.
      await mac.evaluate('mac.silent = true');
      await mac.letIn();
      const heard = kinds => mac.evaluate(`mac.heard.filter(message => ${JSON.stringify(kinds)}.includes(message.t)).length`);
      check('answers the offer', !!await until(async () => await heard(['answer']) > 0, 10));
      const before = await heard(['hello', 'ask']);
      for (const hn of old) for (const t of ['prove', 'door', 'wait']) {
        // Those that were sent; the others only the Mac can make.
        if (await mac.evaluate(`mac.gave('${t}', '${hn}')`)) await mac.evaluate(`mac.tell([...mac.visitors.values()][0], { t: '${t}', hn: '${hn}' })`);
      }
      await mac.evaluate("mac.tell([...mac.visitors.values()][0], { t: 'full' })");
      await sleep(1.5);
      check('do not end the attempt', old.length >= 3 && await heard(['hello', 'ask']) === before && await view.evaluate('document.body.dataset.state') === 'connecting');
    },

    async 'an answer or an ask gets lost'() {
      const { relay, mac, link } = await scene();
      const up = await mac.evaluate('mac.secrets.up');
      const view = await visit(relay, link);
      await view.is('door');
      let lost = 0;
      relay.drop = event => event.tags[0][1] === up && !lost && !!++lost;
      await view.enter();
      check('asks again', !!await until(async () => (await mac.in('waiting')).length === 1, 20) && lost === 1);
      lost = 0;
      const start = performance.now();
      await mac.letIn();
      check('answers again', await view.is('live', 19) && lost === 1, `${((performance.now() - start) / 1000).toFixed(1)} s`);
      relay.drop = () => false;

      const slow = await visit(relay, link);
      await slow.is('door');
      await mac.evaluate('mac.isForgetful = true');
      await slow.enter('Kim');
      check('a proof that is too old: asks with the new one', await slow.is('waiting', 3) && (await mac.in('waiting'))[0]?.name === 'Kim');
      const asks = await mac.heard('ask');
      await slow.reload();
      await sleep(0.4);
      check('never let in, reloaded: the name again, as it was', await slow.is('door', 10) && !!await until(() => slow.sees('#name'), 5)
        && await slow.evaluate("document.getElementById('name').value") === 'Kim' && await mac.heard('ask') === asks);
      await slow.enter('Kim Berg');
      check('and with another one', await slow.is('waiting') && (await mac.in('waiting')).length === 1 && (await mac.in('waiting'))[0].name === 'Kim Berg');
      await mac.letIn();
      await slow.is('live');
      const address = await slow.evaluate('location.href'), before = await mac.heard('ask');
      await slow.call('Page.navigate', { url: 'about:blank' });
      await sleep(0.5);
      await mac.evaluate("(v => { v.isAdmitted = false; v.state = 'waiting'; })([...mac.visitors.values()].at(-1))");
      await slow.call('Page.navigate', { url: address });
      await sleep(0.4);
      check('let in once: waits on without a question', await slow.is('waiting', 10) && await mac.heard('ask') === before);
    },

    async 'no relay, no direct connection'() {
      const { relay, mac, link } = await scene();
      const { port } = relay;
      const cut = `const strip = sdp => sdp.replace(/a=candidate.*\\r\\n/g, '');
        const { get } = Object.getOwnPropertyDescriptor(RTCPeerConnection.prototype.__proto__, 'localDescription');
        Object.defineProperty(RTCPeerConnection.prototype, 'localDescription', { get() { const d = get.call(this); return d && { type: d.type, sdp: strip(d.sdp) }; } });
        const set = RTCPeerConnection.prototype.setRemoteDescription;
        RTCPeerConnection.prototype.setRemoteDescription = function (d) { return set.call(this, { type: d.type, sdp: strip(d.sdp) }); };`;
      const view = await visit(relay, link, { script: cut });
      await view.enter();
      await mac.letIn();
      const start = performance.now();
      check('no direct connection, said within 25 s', await view.is('blocked', 25), `${Math.round((performance.now() - start) / 1000)} s`);
      await shoot(view, 'blocked');
      await view.click('#action');
      check('Try again tries again', await view.is('connecting', 2));
      await view.close();

      await relay.stop();
      const page = await new Relay([`ws://127.0.0.1:${port}`]).start();   // only hands out the page
      open.add({ close: () => page.stop() });
      const alone = await visit(page, link);
      check('no relay: unreachable', await alone.is('unreachable', 12));
      await shoot(alone, 'unreachable');
      await relay.start(port);
      await mac.do('connect()');
      check('relay back: at the door by itself', await alone.is('door', 30));
      alone.problems = alone.problems.filter(text => !/WebSocket connection to 'ws:\/\/127/.test(text));
    },

    async 'a device whose clock is off'() {
      for (const minutes of [10, -10]) {
        const { relay, link } = await scene({ auto: true }, { maxAge: 60 });
        const view = await visit(relay, link, { script: `const { now } = Date; Date.now = () => now() + ${minutes} * 60000;` });
        const start = performance.now();
        await view.is('door', 15);
        await view.enter();
        check(`${minutes} minutes`, await view.is('live', 15) && relay.refused > 0,
          `${((performance.now() - start) / 1000).toFixed(1)} s, ${relay.refused} refused`);
        await cleanUp();
      }
    },

    async 'without a click, without a store, too slow'() {
      const { relay, mac, link } = await scene({ auto: true });
      const strict = await Browser.launch(chrome, scratch(), ['--autoplay-policy=document-user-activation-required']);
      open.add(strict);
      const { close } = strict;
      strict.close = async () => { open.delete(strict); await close(); };
      const view = await visit(relay, link, { to: strict });
      await view.enter();
      await view.is('live');
      check('the click to ask permits sound', !await view.evaluate("document.getElementById('video').muted"));
      // A page opened anew has no click yet. A reload would inherit it.
      const address = await view.evaluate('location.href');
      await view.call('Page.navigate', { url: 'about:blank' });
      await view.call('Page.navigate', { url: address });
      await sleep(0.5);
      await view.is('live', 15);
      check('coming back: plays silently, and the sound button says so', !!await until(() => view.evaluate("(v => v.muted && !v.paused)(document.getElementById('video')) && document.getElementById('mute').getAttribute('aria-pressed') === 'false'"), 3));
      await shoot(view, 'sound-off');
      await view.click('#mute');
      check('which turns it on', !await view.evaluate("document.getElementById('video').muted"));
      await view.close();
      await strict.close();

      const forgetful = await visit(relay, link, { script: "Object.defineProperty(window, 'indexedDB', { value: { open() { throw new DOMException('no', 'SecurityError'); } } });" });
      await forgetful.enter();
      check('without IndexedDB: plays', await forgetful.is('live') && await forgetful.moves());
      await mac.do("notice({ t: 'slow', on: true })");
      check('told that the line is too slow', !!await until(() => forgetful.sees('#slow'), 2));
      await shoot(forgetful, 'slow');
      await mac.do("notice({ t: 'slow', on: false })");
      check('and when it is not any more', !!await until(async () => !await forgetful.sees('#slow'), 2));
    },

    async 'controls'() {
      const { view } = await watching();
      const click = async (x, y) => { for (const type of ['mousePressed', 'mouseReleased']) await view.call('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 }); };
      const move = (x, y) => view.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
      await move(700, 400);
      check('leave by themselves', !!await until(() => view.has('quiet'), 6));
      await sleep(0.6);
      const isAway = `(b => b.getBoundingClientRect().top >= innerHeight)(document.getElementById('bar')) && document.getElementById('badge').getBoundingClientRect().bottom <= 0`;
      check('out over the edges', await view.evaluate(isAway));
      if (shots) await shoot(view, 'quiet', { wake: false });
      await sleep(0.6);
      await move(702, 401);
      check('a trembling hand does not call them', await view.has('quiet'));
      await move(740, 420); await move(790, 440);
      check('a moving mouse does', !await view.has('quiet'));
      await click(790, 440);
      check('a click on the picture sends them away', await view.has('quiet'));
      await sleep(0.6);
      await click(790, 440);
      check('and brings them back', !await view.has('quiet'));
      await sleep(0.6);
      await view.click('#mute');
      check('a click on a control is one on that only', !await view.has('quiet') && await view.evaluate("document.getElementById('video').muted"));
      await view.key('m');
      check('M: sound', !await view.evaluate("document.getElementById('video').muted"));
      // By touch: the browser makes a mouse event of it, too.
      await view.call('Emulation.setTouchEmulationEnabled', { enabled: true });
      const tap = async (x, y) => { await view.call('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [{ x, y }] }); await view.call('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] }); await sleep(0.4); };
      await tap(600, 300);
      check('a tap sends them away', await view.has('quiet'));
      await tap(600, 300);
      check('another brings them back', !await view.has('quiet'));
      await view.call('Emulation.setTouchEmulationEnabled', { enabled: false });

      await view.key(' ');
      check('space: pause', !!await until(() => view.has('behind'), 6) && await view.has('halted') && await view.text('#badge-text') !== 'LIVE');
      await sleep(5);
      check('paused: they stay', !await view.has('quiet'));
      await shoot(view, 'halted');
      await view.key('l');
      check('L: live', !await view.has('behind') && !await view.has('halted') && await view.text('#badge-text') === 'LIVE');
      await until(() => view.has('quiet'), 7);
      await view.key('Tab');
      check('the keyboard brings them back', !await view.has('quiet'));
      await sleep(5);
      check('and holds them while it is in there', await view.evaluate("document.getElementById('controls').contains(document.activeElement)") ? !await view.has('quiet') : false);
      check('all have names', await view.evaluate(`[...document.querySelectorAll('button, input')].every(e => e.getAttribute('aria-label') || e.innerText.trim() || e.labels?.length || !e.getClientRects().length)`));
      await view.evaluate('document.activeElement.blur()');

      // 1280 × 720 on it: 1440 × 900 hides 10 %, 1024 × 768 would hide 25 %.
      check('fills a screen of almost its shape', await view.has('cover'));
      await view.size(1024, 768); await sleep(0.3);
      check('shows all of it on another', !await view.has('cover'));
      await view.size(844, 390, true); await sleep(0.3);
      const wide = await view.has('cover');
      await view.size(390, 844, true); await sleep(0.3);
      check('a phone on its side and upright', !wide && !await view.has('cover'));
      await view.key('z');
      check('Z: fills', await view.has('cover'));
      await view.size(844, 390, true); await sleep(0.3);
      check('and that holds after turning', await view.has('cover'));
      await view.size(1440, 900);
      await view.key('f');
      check('F: full screen', !!await until(() => view.evaluate('!!document.fullscreenElement'), 2));
      await view.key('f');
      check('and back', !!await until(() => view.evaluate('!document.fullscreenElement'), 2));
    },

    async 'rewinding'() {
      const { mac, view } = await watching();
      await sleep(18);
      const evaluate = expression => view.evaluate(expression);
      const live = await view.number('video');
      const pressed = performance.now();
      await view.click('#back');
      check('back 10 s', !!await until(() => view.has('behind'), 6), `after ${Math.round(performance.now() - pressed)} ms`);
      const first = await view.number('replay');
      check('to the right picture', Math.abs(live - first - 300) < 25, `${live} to ${first}`);
      check('one of them is heard', await evaluate("document.getElementById('video').muted && !document.getElementById('replay').muted"));
      const played = await view.follow('replay', 6);
      check('plays on without jumps', !played.jumps.length && played.count > 100, JSON.stringify(played));
      check('sound and picture in step', played.beeps.length >= 4 && played.beeps.every(off => Math.abs(off) < 120), `${played.beeps} ms`);
      const badge = await view.text('#badge-text');
      check('says how far behind', /−0:1[01]/.test(badge), badge);
      await shoot(view, 'rewound');
      const before = await view.number('replay');
      await view.key('ArrowLeft');
      await sleep(0.8);
      const further = await view.number('replay');
      check('back once more, as far as there is something', further < before - 150, `${before} to ${further}`);

      await view.click('#pause');
      await sleep(0.3);
      const stop = await view.number('replay');
      await sleep(3);
      check('pause holds it', await view.number('replay') === stop);
      await view.click('#pause');
      await sleep(1);
      const on = await view.number('replay');
      check('and goes on from there', on > stop + 8 && on < stop + 50, `${stop}, then ${on}`);

      await view.click('#live');
      await sleep(0.6);
      const [now, sent] = [await view.number('video'), await mac.evaluate('Math.floor((Date.now() - mac.started) / 1000 * 30)')];
      check('Live is live', !await view.has('behind') && sent - now < 20 && !await evaluate("document.getElementById('video').muted"), `${sent - now} pictures late`);
      const at = await view.number('video');
      await view.click('#pause');
      await until(() => view.has('behind'), 6, 'no still');
      const held = await view.number('replay');
      check('pausing live stays at that picture', held - at >= 0 && held - at < 20, `${at}, held ${held}`);
      await sleep(4);
      await view.click('#pause');
      await sleep(1);
      const next = await view.number('replay');
      check('play goes on from there, not live', next > held + 10 && next < held + 50, `${held}, then ${next}`);
      await view.click('#live');

      // Another size of the picture in the middle of it.
      await mac.do('resize(960, 600)');
      await until(() => evaluate("document.getElementById('video').videoWidth === 960"), 5, 'no new size');
      await sleep(3);
      await view.click('#back');
      await until(() => view.has('behind'), 6, 'nothing after the new size');
      const across = await view.follow('replay', 9);
      check('plays across a change of the picture’s size', across.jumps.length <= 1 && across.count > 170 && await evaluate("document.getElementById('replay').videoWidth === 960"), JSON.stringify(across));
      await mac.do('pause()');
      check('the Mac pauses: what is on the tape goes on', await view.follow('replay', 1).then(seen => seen.count > 15) && !await view.sees('#veil'));
    },

    async 'rewinding when pictures are lost'() {
      // Taken from the tape only: the live picture has its own ways to deal with that.
      const { relay, mac, link } = await scene({ auto: true }, { patch: { 'tape.js': ["if (kind === 'video') mine", "if (kind === 'video' && ++self.seen % 100 > 96) continue; if (kind === 'video') mine"] } });
      relay.patch['tape.js'][1] = "self.seen ??= 0; " + relay.patch['tape.js'][1];
      const view = await visit(relay, link);
      await view.enter();
      await view.is('live');
      // The mock has no keyframe every few seconds as the app has. A new size makes one.
      for (let n = 0; n < 5; n++) { await sleep(2.5); await mac.do(`resize(${n % 2 ? 1280 : 1264}, 720)`); }
      await sleep(1);
      await view.click('#back');
      check('starts', !!await until(() => view.has('behind'), 6));
      const seen = await view.follow('replay', 7);
      check('goes on over the holes', seen.last - seen.first > 120 && !await view.evaluate("document.getElementById('replay').error"), JSON.stringify(seen));
    },

    async 'without what rewinding needs'() {
      const { view } = await watching({}, { script: 'delete window.RTCRtpScriptTransform;' });
      check('no button for it', !await view.sees('#back') && await view.sees('#pause'));
      await view.click('#pause');
      await sleep(0.3);
      const held = await view.number('video');
      await sleep(1);
      check('pause', await view.number('video') === held && await view.text('#badge-text') === 'PAUSED');
      await shoot(view, 'no-rewind');
      await view.click('#live');
      check('live', await view.moves() && await view.text('#badge-text') === 'LIVE');
    },

    async 'a shaky connection'() {
      const { view } = await watching({}, { script: `window.stuck = window.freezes = window.missing = 0; const { getStats } = RTCPeerConnection.prototype;
        const { requestVideoFrameCallback } = HTMLVideoElement.prototype;
        HTMLVideoElement.prototype.requestVideoFrameCallback = function (f) { return requestVideoFrameCallback.call(this, (now, picture) => {
          if (this.id === 'video' && stuck > 0 && picture.receiveTime) { stuck--; picture = { ...picture, rtpTimestamp: picture.rtpTimestamp, width: picture.width, height: picture.height, receiveTime: picture.receiveTime + 300 }; }
          f(now, picture); }); };
        RTCPeerConnection.prototype.getStats = async function () { const all = new Map(await getStats.call(this));
          for (const [id, s] of all) if (s.type === 'inbound-rtp' && s.kind === 'video') all.set(id, { ...s, freezeCount: (s.freezeCount ?? 0) + freezes, nackCount: (s.nackCount ?? 0) + missing });
          return all; };` });
      const target = kind => view.evaluate(`peers.at(-1).getReceivers().find(r => r.track.kind === '${kind}').jitterBufferTarget`);
      await sleep(3);
      check('no buffer, whatever an older app says', await target('audio') === 0 && !await view.sees('#quality'));
      await view.evaluate('freezes += 3, missing += 3');
      await sleep(4);
      check('few pictures, and some sent again, but none late: none', await target('audio') === 0);
      await view.evaluate('stuck = 1');
      await sleep(3);
      check('stuck once: none', await target('audio') === 0);
      await view.evaluate('stuck = 1');
      check('twice: 3 s', !!await until(async () => await target('audio') === 3000, 5));
      const seen = await view.evaluate(`(async () => { const all = []; let last;
        for (const end = performance.now() + 90000; performance.now() < end; await new Promise(r => setTimeout(r, 500))) {
          const now = {}; for (const s of (await peers.at(-1).getStats()).values()) if (s.type === 'inbound-rtp') now[s.kind] = s;
          if (last) all.push([now.audio.estimatedPlayoutTimestamp - now.video.estimatedPlayoutTimestamp,
            1000 * (now.audio.jitterBufferDelay - last.jitterBufferDelay) / (now.audio.jitterBufferEmittedCount - last.jitterBufferEmittedCount)]);
          last = now.audio; if (all.at(-1)?.[1] > 2800) break; } return all; })()`);
      const worst = Math.max(...seen.map(row => Math.abs(row[0])));
      check('is reached, sound and picture never apart', seen.at(-1)[1] > 2700 && worst < 300, `after ${seen.length / 2} s, ${Math.round(seen.at(-1)[1])} ms, at worst ${Math.round(worst)} ms apart`);
    },

    async 'Discord'() {
      const { relay, mac, link } = await scene({}, { patch: { 'discord.js': ["clientId = ''", "clientId = '123'"] } });
      const visitor = await browser().visitor();
      const view = await visit(relay, link, { visitor });
      const { asked, answers } = await playDiscord(view, (state, n) => `code=good-${n}&state=${state}`);
      await view.is('door');
      await until(() => view.sees('#discord'), 5, 'no button');
      const tops = await view.evaluate("['discord', 'or', 'name', 'submit'].map(id => document.getElementById(id).getBoundingClientRect().top)");
      check('Discord first, below it the name', tops.every((top, n) => !n || top > tops[n - 1]), tops.map(Math.round).join());
      await sleep(1);
      await shoot(view, 'discord');
      await view.click('#discord');
      check('comes back and asks by itself', await view.is('waiting', 10));
      const [url] = asked, query = url.searchParams;
      check('asks Discord for no more than who it is', url.origin + url.pathname === 'https://discord.com/oauth2/authorize' && query.get('scope') === 'identify' && query.get('response_type') === 'code');
      check('nothing of the link travels along', !url.href.includes(link.split('#')[1].slice(0, 12)) && !url.hash);
      const challenge = await mac.evaluate(`(async () => toBase64URL(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode([...mac.visitors.values()][0].verifier)))))()`);
      check('the Mac works out the same verifier', !!challenge && query.get('code_challenge') === challenge && query.get('code_challenge_method') === 'S256');
      check('code and state are gone from the address, the link is back', await view.evaluate('location.search') === '' && await view.evaluate('location.hash.length') > 40);
      check('the name comes from the Mac; no code to compare', /Zoe Winter/.test(await view.text('#card-text')) && !await view.sees('#code'));
      await shoot(view, 'waiting-discord');
      await mac.letIn();
      await view.is('live');
      await view.click('#who');
      check('in the menu: checked, Log out', await view.sees('#verified') && await view.text('#log-out') === 'Log out' && !await view.sees('#rename'));
      await shoot(view, 'menu-discord');

      await mac.evaluate('mac.visitors.clear(); 1');
      await view.reload();
      await sleep(0.5);
      check('the next time: logs in without a click', await view.is('waiting', 15) && asked.length === 2 && asked[1].searchParams.get('prompt') === 'none');
      await mac.evaluate('mac.visitors.clear(); 1');
      answers(state => `error=interaction_required&state=${state}`);
      await view.reload();
      await sleep(0.5);
      check('Discord wants a click after all: the box, no loop', await view.is('door', 10) && !!await until(() => view.sees('.wrong #card-text, #card.wrong #card-text'), 5) && asked.length === 3);
      await shoot(view, 'discord-failed');
      answers(state => `code=bad&state=${state}`);
      await view.click('#discord');
      await sleep(1);
      check('the Mac could not confirm it: says so', !!await until(async () => await view.sees('#card.wrong #name') && await mac.evaluate("mac.sent.includes('login')"), 10));
      await view.enter('Kim');
      check('a typed name works still', await view.is('waiting'));
      const problems = view.problems.length;
      await view.call('Page.navigate', { url: `http://127.0.0.1:${relay.port}/live/?code=x&state=unknown` });
      check('a way back nobody has asked for leads nowhere', await view.is('invalid') && view.problems.length === problems);
      view.requests = view.requests.filter(request => !request.startsWith('https://discord.com/oauth2/authorize'));
    },

    async 'without WebGL, with less motion'() {
      const { relay, mac, link } = await scene({ look: 'white' });
      const view = await visit(relay, link, { script: `const { getContext } = HTMLCanvasElement.prototype;
        HTMLCanvasElement.prototype.getContext = function (kind, ...a) { return kind.startsWith('webgl') ? null : getContext.call(this, kind, ...a); };` });
      await view.is('door');
      check('no WebGL: stills all the same', !!await until(() => view.sees('#plain'), 6));
      await sleep(1);
      await shoot(view, 'door-no-webgl');
      await view.enter();
      await mac.letIn();
      check('and the picture', await view.is('live') && await view.moves() && !await view.sees('#plain'));
      await shoot(view, 'live-white');
      await view.close();

      const calm = await visit(relay, link);
      await calm.call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: 'reduce' }] });
      await calm.reload();
      await sleep(0.3);
      await calm.is('door');
      await until(() => calm.sees('#name'), 6, 'no box');
      await sleep(1.6);
      await shoot(calm, 'door-white');
      const drawn = await calm.evaluate(`(async () => { let count = 0; const { drawArrays } = WebGLRenderingContext.prototype;
        WebGLRenderingContext.prototype.drawArrays = function (...a) { count++; return drawArrays.apply(this, a); }; await new Promise(r => setTimeout(r, 900)); return count; })()`);
      await mac.evaluate('mac.isStreaming = false');
      await sleep(1.6);
      const still = await calm.evaluate(`(async () => { let count = 0; const { drawArrays } = WebGLRenderingContext.prototype;
        WebGLRenderingContext.prototype.drawArrays = function (...a) { count++; return drawArrays.apply(this, a); }; await new Promise(r => setTimeout(r, 900)); return count; })()`);
      check('less motion: draws only for a new still', still === 0, `${still}, ${drawn} with stills`);
      await calm.enter();
      await mac.letIn();
      check('and plays', await calm.is('live') && await calm.moves());
    },

    async 'nothing went wrong on any page'() { nothingWrong(); },
  };

  const webkit = {
    async 'rewinding in Safari’s engine'() {
      const tool = join(scratch(), 'webkit');
      execFileSync('/usr/bin/xcrun', ['swiftc', '-O', '-o', tool, join(here, 'webkit.swift')], { stdio: 'inherit' });
      const { relay, mac, link } = await scene({ auto: true });
      const picture = join(shots ?? scratch(), 'webkit.png');
      if (shots) await mkdir(shots, { recursive: true });
      const output = await new Promise(resolve => execFile(tool, [`http://127.0.0.1:${relay.port}/live/index.html#${link.split('#')[1]}`,
        join(here, 'page/webkit.js'), picture], (error, stdout, stderr) => resolve(stdout || JSON.stringify({ error: String(error) + stderr }))));
      const seen = JSON.parse(output.trim().split('\n').at(-1));
      if (seen.error) { check('runs', false, seen.error + ' ' + JSON.stringify(await mac.evaluate('mac.sent'))); return; }
      check('opens onto the stills, then plays', seen.opened && seen.live > 0);
      check('back 10 s, to the right picture', Math.abs(seen.live - seen.first - 300) < 40, `${seen.live} to ${seen.first}, after ${seen.wait} ms`);
      check('plays on without jumps', !seen.played.jumps.length && seen.played.count > 100, JSON.stringify(seen.played));
      // Its web audio hears nothing of such a player, so how far apart they are is measured in
      // Chrome only: the file is the same.
      check('with a sound track that is on', !!seen.sound && seen.isHeard);
      check('pause and play from there', seen.next > seen.held + 8 && seen.next < seen.held + 50, `${seen.held}, then ${seen.next}`);
      check('live again', seen.back - seen.next > 60, `${seen.back}`);
      check('no errors', !seen.errors.length, seen.errors.join());
    },
  };

  return { visit, shoot, playDiscord, nothingWrong, page, webkit };
}
