// Drives a headless Chrome over its debugging protocol. No packages needed.
import { spawn } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { join } from 'node:path';

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

export class Browser {
  static async launch(executable, folder, extra = []) {
    const browser = new Browser();
    browser.profile = await mkdtemp(join(folder, 'chrome-'));
    browser.process = spawn(executable, [
      '--headless=new', '--remote-debugging-port=0', `--user-data-dir=${browser.profile}`,
      '--no-first-run', '--no-default-browser-check', '--disable-sync', '--disable-component-update',
      '--disable-background-networking',
      // Never asks for the user's keychain, and never makes a sound.
      '--use-mock-keychain', '--password-store=basic', '--mute-audio',
      '--autoplay-policy=no-user-gesture-required',
      '--disable-background-timer-throttling', '--disable-renderer-backgrounding',
      '--disable-backgrounding-occluded-windows',
      // The host is bound to 127.0.0.1.
      '--allow-loopback-in-peer-connection', '--disable-features=WebRtcHideLocalIpsWithMdns',
      ...extra, 'about:blank',
    ], { stdio: 'ignore' });
    const gone = new Promise(resolve => browser.process.once('exit', resolve));
    browser.close = async () => {
      browser.process.kill();
      await Promise.race([gone, sleep(5000)]);
      if (browser.process.exitCode === null && browser.process.signalCode === null) browser.process.kill('SIGKILL');
      await rm(browser.profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
    };
    for (let tries = 0; !browser.control; tries++) {
      if (tries > 100) throw new Error('Chrome does not start');
      await sleep(100);
      const [port, path] = await readFile(join(browser.profile, 'DevToolsActivePort'), 'utf8')
        .then(text => text.split('\n'), () => []);
      browser.port = Number(port);
      if (port && path) browser.control = await Page.attach(`ws://127.0.0.1:${port}${path}`);
    }
    return browser;
  }

  // A visitor with storage of their own, for `open`.
  async visitor() { return (await this.control.call('Target.createBrowserContext')).result.browserContextId; }

  // `script` runs before those of the page.
  async open(url, { visitor, script } = {}) {
    // A window of its own: pages in the background get no video frames.
    const { result } = await this.control.call('Target.createTarget',
      { url: 'about:blank', newWindow: true, ...(visitor && { browserContextId: visitor }) });
    const target = { id: result.targetId, webSocketDebuggerUrl: `ws://127.0.0.1:${this.port}/devtools/page/${result.targetId}` };
    const page = await Page.attach(target.webSocketDebuggerUrl);
    page.close = async () => {
      await fetch(`http://127.0.0.1:${this.port}/json/close/${target.id}`).catch(() => {});
      page.socket.close();
    };
    await page.call('Runtime.enable');
    await page.call('Log.enable');
    await page.call('Page.enable');
    await page.call('Network.enable');
    if (script) await page.call('Page.addScriptToEvaluateOnNewDocument', { source: script });
    await page.call('Page.navigate', { url });
    return page;
  }
}

class Page {
  problems = [];
  requests = [];
  #calls = new Map();
  #id = 0;

  static async attach(url) {
    const page = new Page();
    page.socket = new WebSocket(url);
    await new Promise((resolve, reject) => { page.socket.onopen = resolve; page.socket.onerror = reject; });
    page.socket.onmessage = message => page.receive(JSON.parse(message.data));
    return page;
  }

  receive(message) {
    if (message.id) {
      this.#calls.get(message.id)?.(message);
      this.#calls.delete(message.id);
    } else if (message.method === 'Runtime.exceptionThrown') {
      this.problems.push(message.params.exceptionDetails.exception?.description ?? 'exception');
    } else if (message.method === 'Log.entryAdded' && message.params.entry.level === 'error') {
      this.problems.push(`${message.params.entry.text} ${message.params.entry.url ?? ''}`);
    } else if (message.method === 'Runtime.consoleAPICalled' && ['error', 'warning'].includes(message.params.type)) {
      this.problems.push(message.params.args.map(argument => argument.value ?? argument.description).join(' '));
    } else if (message.method === 'Network.requestWillBeSent') {
      this.requests.push(message.params.request.url);
    } else if (message.method === 'Network.webSocketCreated') {
      this.requests.push(message.params.url);
    }
  }

  call(method, params = {}) {
    return new Promise(resolve => {
      this.#calls.set(++this.#id, resolve);
      this.socket.send(JSON.stringify({ id: this.#id, method, params }));
    });
  }

  async evaluate(expression) {
    const { result } = await this.call('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (result?.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description ?? 'failed in the page');
    return result?.result?.value;
  }

  // A real click, which counts as one for sound.
  async click(selector) {
    const [x, y] = await this.evaluate(`(() => { const r = document.querySelector('${selector}').getBoundingClientRect();
      return [r.x + r.width / 2, r.y + r.height / 2]; })()`);
    // Wakes a bar that has stepped aside.
    await this.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
    await sleep(50);
    for (const type of ['mousePressed', 'mouseReleased'])
      await this.call('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 });
  }

  async screenshot({ width, height, scale = 1, dark = false, phone = false }) {
    await this.call('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: phone });
    await this.call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: dark ? 'dark' : 'light' }] });
    await sleep(350);
    const { result } = await this.call('Page.captureScreenshot', { format: 'png' });
    return Buffer.from(result.data, 'base64');
  }

  reload() { return this.call('Page.reload'); }
}
