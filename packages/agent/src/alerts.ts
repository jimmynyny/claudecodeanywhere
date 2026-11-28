/**
 * Phone alerts when a Mac in the cluster needs attention.
 *
 * A menu bar icon is no help on a Mac with no screen, and a Mac that is signed out of Claude
 * cannot tell anyone. So the healthy Macs watch the others, and one of them sends a push.
 *
 * The agent cannot send a push by itself: only a Claude Code session with Remote Control can.
 * To send one, the agent starts a short session whose whole task is to call the push tool, and
 * stops it a few minutes later.
 */
import fs from 'node:fs';
import path from 'node:path';
import { APP_DIR, type Config } from './config.ts';
import type { PeerView } from './cluster.ts';
import type { ServerManager } from './servers.ts';
import { log } from './log.ts';

export const ALERT_DIR = path.join(APP_DIR, 'alerts');
const SENT_FILE = path.join(APP_DIR, 'alerts.json');
const REPEAT_MS = 12 * 60 * 60_000;
const SESSION_LIFETIME_MS = 5 * 60_000;
/**
 * Claude Code skips a push while it considers the terminal active, and a session that has just
 * received its prompt counts as active. Verified on 2.1.322: a push straight away is skipped
 * ("Not sent because you're active in this terminal"); after a 75-second pause it is sent.
 */
const PAUSE_SECONDS = 75;

/** How long a condition must last before it is worth a push. */
const HOLD_MS = { unhealthy: 3 * 60_000, agentDown: 5 * 60_000, offline: 10 * 60_000 };

export interface Condition {
  key: string;
  machine: string;
  text: string;
  holdMs: number;
}

type Status = Record<string, unknown>;

/** What is wrong with a Mac according to its own status, or null when it is usable from the phone. */
export function describe(status: Status): string | null {
  const login = (status.login ?? {}) as { loggedIn?: boolean };
  const warnings = Array.isArray(status.warnings) ? (status.warnings as string[]) : [];
  if (login.loggedIn === false) return 'is signed out of Claude. Ask any Orchestrator to "sign it in", or use the CCA menu on another Mac';
  if (warnings.some((w) => w.includes('Remote Control has not been enabled'))) return 'needs Remote Control enabled; that has to be done at the Mac';
  if (!status.orchestrator && Number(status.agentUptimeSec ?? 0) > 180) return 'has no Orchestrator running. Ask another Orchestrator to restart it';
  return null;
}

function healthy(status: Status | null): boolean {
  return !!status && (status.login as { loggedIn?: boolean } | undefined)?.loggedIn === true && status.alerts === true;
}

/** Everything that is wrong in the cluster right now, as this Mac sees it. */
export function conditions(self: { machine: string; status: Status }, peers: PeerView[]): Condition[] {
  const out: Condition[] = [];
  for (const p of peers) {
    if (p.reachable && p.status) {
      const what = describe(p.status);
      if (what) out.push({ key: `${p.machine}:unhealthy`, machine: p.machine, text: what, holdMs: HOLD_MS.unhealthy });
    } else if (p.online) {
      out.push({ key: `${p.machine}:agent`, machine: p.machine, text: 'is connected, but its CCA agent is not answering', holdMs: HOLD_MS.agentDown });
    } else if (p.alwaysOn) {
      out.push({ key: `${p.machine}:offline`, machine: p.machine, text: 'is offline: switched off, asleep, or waiting at its login screen', holdMs: HOLD_MS.offline });
    }
  }
  // This Mac's own trouble is reported by a peer when there is one; alone, it reports itself if it still can.
  if (!peers.some((p) => p.reachable && healthy(p.status))) {
    const what = describe(self.status);
    if (what && healthy(self.status)) out.push({ key: `${self.machine}:unhealthy`, machine: self.machine, text: what, holdMs: HOLD_MS.agentDown });
  }
  return out;
}

/** One healthy Mac sends each alert: the one whose name sorts first. */
export function isSender(self: { machine: string; status: Status }, peers: PeerView[]): boolean {
  if (!healthy(self.status)) return false;
  const names = [self.machine, ...peers.filter((p) => p.reachable && healthy(p.status)).map((p) => p.machine)];
  return names.sort((a, b) => a.localeCompare(b))[0] === self.machine;
}

export class Alerts {
  private cfg: Config;
  private servers: ServerManager;
  private since = new Map<string, number>();
  private lastTick = 0;
  private sent: Record<string, number> = {};

  constructor(cfg: Config, servers: ServerManager) {
    this.cfg = cfg;
    this.servers = servers;
    try {
      this.sent = JSON.parse(fs.readFileSync(SENT_FILE, 'utf8')) as Record<string, number>;
    } catch {
      this.sent = {};
    }
  }

  /** Called once a minute with a fresh view of the cluster. */
  async tick(selfStatus: Status, peers: PeerView[], now = Date.now()): Promise<void> {
    // After a gap (this Mac slept), what was seen before is stale: start the clocks again.
    if (this.lastTick && now - this.lastTick > 3 * 60_000) this.since.clear();
    this.lastTick = now;
    await this.sweep(now);
    if (!this.cfg.alerts.enabled) return;
    const self = { machine: this.cfg.machineName, status: selfStatus };
    const current = conditions(self, peers);
    const keys = new Set(current.map((c) => c.key));
    for (const key of [...this.since.keys()]) if (!keys.has(key)) this.since.delete(key);
    let dirty = false;
    for (const key of Object.keys(this.sent)) {
      if (!keys.has(key)) {
        delete this.sent[key]; // cleared: the next occurrence alerts again
        dirty = true;
      }
    }
    for (const c of current) {
      if (!this.since.has(c.key)) this.since.set(c.key, now);
      const lasted = now - this.since.get(c.key)!;
      const last = this.sent[c.key] ?? 0;
      if (lasted < c.holdMs || now - last < REPEAT_MS || !isSender(self, peers)) continue;
      this.sent[c.key] = now;
      dirty = true;
      await this.send(`${c.machine} ${c.text}.`).catch((e) => log('error', `alert for ${c.machine} was not sent`, e));
    }
    if (dirty) {
      try {
        fs.writeFileSync(SENT_FILE, JSON.stringify(this.sent, null, 2) + '\n');
      } catch (e) {
        log('warn', 'could not save the alert record', e);
      }
    }
  }

  /** Stop alert sessions that outlived their purpose (their stop timer is lost when the agent restarts). */
  private async sweep(now: number): Promise<void> {
    try {
      const snap = await this.servers.snapshot();
      for (const v of snap.handoffSessions) {
        if (v.folder !== ALERT_DIR || !v.tmuxSession) continue;
        const started = v.sessions[0]?.startedAt ?? 0;
        if (now - started > SESSION_LIFETIME_MS + 60_000) {
          await this.servers.stopSession(v.tmuxSession);
          log('info', 'stopped a leftover alert session', { tmuxSession: v.tmuxSession });
        }
      }
    } catch (e) {
      log('warn', 'could not sweep alert sessions', e);
    }
  }

  /** Send one push to the phone by starting a short session that calls the push tool. */
  async send(text: string): Promise<{ sent: string; session: string }> {
    fs.mkdirSync(ALERT_DIR, { recursive: true });
    const message = `CCA: ${text}`.slice(0, 190);
    const prompt = [
      'You are a one-shot notifier for Claude Code Anywhere. Do exactly this and nothing else:',
      `1. Run the shell command \`sleep ${PAUSE_SECONDS}\` with the Bash tool and wait for it to finish. (A push sent sooner is skipped, because the terminal still counts as active.)`,
      '2. Call the PushNotification tool once (load it first with ToolSearch, query "select:PushNotification", if it is not loaded) with status "proactive" and exactly this message:',
      message,
      '3. Reply with one line: "sent" and the message, or the reason it could not be sent.',
      'Do not run any other command or tool, do not read or change files, and do not continue after that line.',
    ].join('\n');
    const view = await this.servers.startSession(ALERT_DIR, { prompt, name: `Alert: ${text}`.slice(0, 70), fullName: true });
    log('info', 'alert sent to the phone through a short session', { message, tmuxSession: view.tmuxSession });
    setTimeout(() => {
      this.servers.stopSession(view.tmuxSession).catch((e) => log('warn', 'could not stop the alert session', e));
    }, SESSION_LIFETIME_MS).unref();
    return { sent: message, session: view.name };
  }
}
