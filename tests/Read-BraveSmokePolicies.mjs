// Read the same JSON that brave://policy exports from a fresh, headless profile.
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { access, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';

const executable = process.argv[2];
await access(executable);
const profile = await mkdtemp(join(tmpdir(), 'brave-policy-smoke-'));
const browser = spawn(executable, [
  '--headless', '--no-first-run', '--disable-sync', '--disable-background-networking', '--use-mock-keychain',
  '--remote-debugging-address=127.0.0.1', '--remote-debugging-port=0',
  `--user-data-dir=${profile}`, 'about:blank',
], { stdio: ['ignore', 'ignore', 'pipe'], windowsHide: true });
const exited = new Promise(resolve => {
  browser.once('exit', resolve);
  browser.once('error', resolve);
});
const deadline = AbortSignal.timeout(20000);
const lines = createInterface({ input: browser.stderr });
const timedOut = once(deadline, 'abort').then(() => {
  lines.close();
  browser.stderr.destroy();
  browser.kill('SIGKILL');
  browser.unref();
});
let browserSocket;
let socket;
let policies;
try {
  let endpoint;
  for await (const line of lines) {
    const match = line.match(/DevTools listening on (ws:\/\/127\.0\.0\.1:\d+\/devtools\/browser\/\S+)/);
    if (match) {
      endpoint = new URL(match[1]);
      break;
    }
  }
  if (!endpoint) {
    deadline.throwIfAborted();
    throw new Error('Brave exited without starting its local debugging endpoint.');
  }
  browserSocket = new WebSocket(endpoint);
  await once(browserSocket, 'open', { signal: deadline });
  const response = await fetch(`http://${endpoint.host}/json/new?chrome://policy/`, { method: 'PUT', signal: deadline });
  if (!response.ok) throw new Error(`Could not open brave://policy (${response.status}).`);
  socket = new WebSocket((await response.json()).webSocketDebuggerUrl);
  await once(socket, 'open', { signal: deadline });

  // The target may still be about:blank while the policy page loads.
  const expression = `(async () => {
    if (location.host !== 'policy' || document.readyState !== 'complete') return null;
    const {BrowserProxy} = await import('./browser_proxy.js');
    const {GetPoliciesReason} = await import('./policy.mojom-webui.js');
    const {policyGroups} = JSON.parse(await BrowserProxy.getPolicies(GetPoliciesReason.kExport));
    const {SearchSuggestEnabled, BraveWalletDisabled} = policyGroups.chrome.policies;
    return {SearchSuggestEnabled: SearchSuggestEnabled ?? null, BraveWalletDisabled: BraveWalletDisabled ?? null};
  })()`;
  for (let id = 1; ; id++) {
    const reply = once(socket, 'message', { signal: deadline });
    socket.send(JSON.stringify({ id, method: 'Runtime.evaluate', params: { expression, awaitPromise: true, returnByValue: true } }));
    const [event] = await reply;
    const { result, error } = JSON.parse(event.data);
    if (error || result?.exceptionDetails) throw new Error(JSON.stringify(error ?? result.exceptionDetails));
    if (result?.result?.value) {
      policies = result.result.value;
      break;
    }
    await delay(100, undefined, { signal: deadline });
  }
} finally {
  socket?.close();
  if (browserSocket?.readyState === WebSocket.OPEN) {
    browserSocket.send(JSON.stringify({ id: 1, method: 'Browser.close' }));
  } else {
    browser.kill();
  }
  await Promise.race([exited, timedOut]);
  // A Brave helper can inherit stderr beyond the browser process's lifetime.
  browser.stderr.destroy();
  browserSocket?.close();
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
deadline.throwIfAborted();
console.log(JSON.stringify(policies));
