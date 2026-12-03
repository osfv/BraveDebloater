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
const closed = once(browser, 'close');
const deadline = AbortSignal.timeout(20000);
deadline.addEventListener('abort', () => browser.kill(), { once: true });
let socket;
try {
  const lines = createInterface({ input: browser.stderr });
  let endpoint;
  for await (const line of lines) {
    const match = line.match(/DevTools listening on ws:\/\/(127\.0\.0\.1:\d+)\//);
    if (match) {
      endpoint = 'http://' + match[1];
      break;
    }
  }
  if (!endpoint) throw new Error('Brave exited without starting its local debugging endpoint.');
  const response = await fetch(endpoint + '/json/new?chrome://policy/', { method: 'PUT', signal: deadline });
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
      console.log(JSON.stringify(result.result.value));
      break;
    }
    await delay(100, undefined, { signal: deadline });
  }
} finally {
  if (socket?.readyState === WebSocket.OPEN) {
    socket.send(JSON.stringify({ id: 0, method: 'Browser.close' }));
    socket.close();
  } else {
    browser.kill();
  }
  await closed;
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
