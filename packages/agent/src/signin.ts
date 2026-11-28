/**
 * Sign this Mac in to Claude without anyone sitting at it.
 *
 * `claude auth login` prints a sign-in link and waits for a code. The link can be opened in any
 * browser, on any device; the page then shows a code, and typing that code here completes the
 * login on this Mac. The command runs in a pane of CCA's tmux server, which belongs to the
 * desktop session, so the login is saved in this Mac's login keychain.
 *
 * Guard: this path can be started from another Mac, so the account must not change. The agent
 * remembers the email of the last good login; a sign-in that ends with a different account is
 * logged out again at once and reported as an error.
 */
import fs from 'node:fs';
import path from 'node:path';
import { APP_DIR } from './config.ts';
import { run } from './exec.ts';
import * as cc from './claudeCode.ts';
import * as tmux from './tmux.ts';
import { log } from './log.ts';

const SESSION = 'cca-signin';
const LINK_TIMEOUT_MS = 30_000;
const CODE_TIMEOUT_MS = 45_000;
const ABANDON_MS = 15 * 60_000;
const ACCOUNT_FILE = path.join(APP_DIR, 'account.json');
const LINK_RE = /https:\/\/\S+\/oauth\/authorize\?\S+/;

export class SignInError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
let abandonTimer: NodeJS.Timeout | null = null;

/** The account this Mac was last signed in to, or null if the agent has never seen it signed in. */
export function knownAccount(): string | null {
  try {
    const j = JSON.parse(fs.readFileSync(ACCOUNT_FILE, 'utf8')) as { email?: unknown };
    return typeof j.email === 'string' && j.email ? j.email : null;
  } catch {
    return null;
  }
}

/** Called by the supervisor each time it sees a good login. */
export function rememberAccount(email: string | null): void {
  if (!email || knownAccount() === email) return;
  try {
    fs.writeFileSync(ACCOUNT_FILE, JSON.stringify({ email, seenAt: new Date().toISOString() }, null, 2) + '\n');
  } catch (e) {
    log('warn', 'could not record the signed-in account', e);
  }
}

async function cleanup(): Promise<void> {
  if (abandonTimer) clearTimeout(abandonTimer);
  abandonTimer = null;
  await tmux.killSession(SESSION);
}

/** Start a sign-in and return the link to open in a browser. Replaces any sign-in already waiting. */
export async function start(requestedBy: string): Promise<{ machineAccount: string; url: string; note: string }> {
  const account = knownAccount();
  if (!account) {
    throw new SignInError(409, 'This Mac has never been signed in to Claude while CCA was watching, so CCA does not know which account it must be. Sign in at the Mac once (its menu bar icon has the action).');
  }
  await cleanup();
  await tmux.ensureServer();
  await tmux.newSession(SESSION, APP_DIR);
  const target = await tmux.target(SESSION);
  // BROWSER keeps the command from opening a tab on this Mac, where nobody is looking.
  const configDir = process.env.CLAUDE_CONFIG_DIR ? `CLAUDE_CONFIG_DIR='${process.env.CLAUDE_CONFIG_DIR.replaceAll("'", "'\\''")}' ` : '';
  await tmux.sendLiteral(target, `env ${configDir}BROWSER=/usr/bin/true claude auth login; echo "CCA-SIGNIN-EXIT=$?"`);
  await tmux.sendKeys(target, ['Enter']);

  const deadline = Date.now() + LINK_TIMEOUT_MS;
  while (Date.now() < deadline) {
    await sleep(700);
    const pane = await tmux.capturePane(target, 80);
    const m = LINK_RE.exec(pane);
    if (m && /Paste code here/i.test(pane)) {
      log('info', `sign-in started (requested by ${requestedBy}); waiting for the code`);
      abandonTimer = setTimeout(() => {
        log('info', 'sign-in abandoned: no code arrived in time');
        void cleanup();
      }, ABANDON_MS);
      abandonTimer.unref();
      return {
        machineAccount: account,
        url: m[0],
        note: `Open the link in any browser, sign in as ${account}, and send back the code that the page shows. The link stops working after 15 minutes.`,
      };
    }
    if (/CCA-SIGNIN-EXIT=\d+/.test(pane)) break;
  }
  const tail = (await tmux.capturePane(target, 40)).split('\n').filter((l) => l.trim() && !l.includes('claude auth login')).slice(-3).join(' | ');
  await cleanup();
  throw new SignInError(502, `claude auth login did not print a sign-in link: ${tail || 'no output'}`);
}

/** Finish the sign-in with the code from the browser. */
export async function submit(codeIn: string, requestedBy: string): Promise<{ signedIn: true; email: string }> {
  const code = codeIn.trim();
  if (!/^[\w#.~-]{8,512}$/.test(code)) throw new SignInError(400, 'That does not look like a sign-in code. Copy the whole code from the page.');
  if (!(await tmux.hasSession(SESSION))) throw new SignInError(409, 'No sign-in is waiting on this Mac (it may have timed out). Start it again.');
  const target = await tmux.target(SESSION);
  await tmux.sendLiteral(target, code);
  await tmux.sendKeys(target, ['Enter']);

  const deadline = Date.now() + CODE_TIMEOUT_MS;
  let exit: number | null = null;
  let pane = '';
  while (Date.now() < deadline && exit === null) {
    await sleep(800);
    pane = await tmux.capturePane(target, 80);
    const m = /CCA-SIGNIN-EXIT=(\d+)/.exec(pane);
    if (m) exit = Number(m[1]);
  }
  await cleanup();

  const invalid = /Invalid code[^\n]*/i.exec(pane);
  if (invalid) throw new SignInError(400, `Claude did not accept the code: ${invalid[0].trim()} Start the sign-in again to get a new link.`);
  const auth = await cc.authStatus();
  if (!auth.loggedIn) throw new SignInError(502, exit === null ? 'The sign-in did not finish in time. Start it again.' : `The sign-in did not complete (claude auth login exited with ${exit}). Start it again.`);

  const expected = knownAccount();
  if (expected && auth.email && auth.email.toLowerCase() !== expected.toLowerCase()) {
    await run('claude', ['auth', 'logout'], { timeoutMs: 20_000 });
    log('error', `sign-in (requested by ${requestedBy}) ended with a different account and was undone`, { expected, got: auth.email });
    throw new SignInError(403, `That signed this Mac in as ${auth.email}, but it belongs to ${expected}. It was signed out again. Sign in as ${expected}.`);
  }
  log('info', `sign-in completed (requested by ${requestedBy})`, auth.email ?? '');
  return { signedIn: true, email: auth.email ?? expected ?? '' };
}
