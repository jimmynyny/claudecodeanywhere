/**
 * Watchers: turn events from an outside command into a prompt for the session that should act.
 *
 * A watcher is a long-running command, configured per Mac, that prints one JSON object per
 * line whenever something happens (for example a reply in an issue tracker). Each event names a
 * project. The agent finds the CCA session that works in that project's folder on this Mac and
 * types a short message into it, which also wakes an idle session.
 *
 * Nothing is configured by default. The commands and message texts live in each Mac's
 * config.json, not in this repository.
 */
import { spawn, type ChildProcess } from 'node:child_process';
import path from 'node:path';
import type { Config, WatcherConfig } from './config.ts';
import { PATH } from './exec.ts';
import type { ServerManager, ServerView } from './servers.ts';
import * as tmux from './tmux.ts';
import { log } from './log.ts';

const DELIVER_EVERY_MS = 20_000;
const GIVE_UP_MS = 30 * 60_000;
const MAX_MESSAGE = 600;

type Event = Record<string, unknown>;

interface Pending {
  watcher: WatcherConfig;
  event: Event;
  at: number;
}

/** Folder names and project names are compared in this form: lower case, other characters as "-". */
export function slug(s: string): string {
  return s.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
}

/** Fill {field} placeholders from the event; the result is one line. */
export function render(template: string, event: Event): string {
  const text = template.replace(/\{(\w+)\}/g, (_, k: string) => {
    const v = event[k];
    return v === undefined || v === null ? '' : String(v);
  });
  const oneLine = text.replace(/\s+/g, ' ').trim();
  return oneLine.length > MAX_MESSAGE ? oneLine.slice(0, MAX_MESSAGE - 1) + '…' : oneLine;
}

/**
 * The session that should get an event: among the CCA sessions in the project's folder, the one
 * that the event names, otherwise the one that has been running longest.
 */
export function pick(sessions: ServerView[], project: string, sessionName: string | null): ServerView | null {
  const inProject = sessions.filter((s) => s.tmuxSession && s.sessions.length > 0 && slug(path.basename(s.folder)) === slug(project));
  if (inProject.length === 0) return null;
  if (sessionName) {
    const want = slug(sessionName);
    const named = inProject.find((s) => slug(s.name).includes(want) || s.sessions.some((x) => slug(x.name).includes(want)));
    if (named) return named;
  }
  return inProject.sort((a, b) => (a.sessions[0]!.startedAt ?? 0) - (b.sessions[0]!.startedAt ?? 0))[0]!;
}

export class Watchers {
  private cfg: Config;
  private servers: ServerManager;
  private children: ChildProcess[] = [];
  private pending: Pending[] = [];
  private timer: NodeJS.Timeout | null = null;
  private stopped = false;
  private delivering = false;
  delivered = 0;
  dropped = 0;

  constructor(cfg: Config, servers: ServerManager) {
    this.cfg = cfg;
    this.servers = servers;
  }

  start(): void {
    for (const w of this.cfg.watchers) this.run(w, 0);
    if (this.cfg.watchers.length) this.timer = setInterval(() => void this.deliver(), DELIVER_EVERY_MS);
  }

  stop(): void {
    this.stopped = true;
    if (this.timer) clearInterval(this.timer);
    for (const c of this.children) c.kill();
  }

  status(): { watchers: string[]; pending: number; delivered: number; dropped: number } {
    return { watchers: this.cfg.watchers.map((w) => w.name), pending: this.pending.length, delivered: this.delivered, dropped: this.dropped };
  }

  private run(w: WatcherConfig, failures: number): void {
    if (this.stopped) return;
    const startedAt = Date.now();
    const child = spawn('/bin/sh', ['-c', w.command], { stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, PATH } });
    this.children.push(child);
    log('info', `watcher ${w.name}: started`);
    let buf = '';
    child.stdout!.on('data', (d: Buffer) => {
      buf += d.toString('utf8');
      let i: number;
      while ((i = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, i).trim();
        buf = buf.slice(i + 1);
        if (line) this.accept(w, line);
      }
    });
    let err = '';
    child.stderr!.on('data', (d: Buffer) => (err = (err + d.toString('utf8')).slice(-400)));
    child.on('exit', (code) => {
      this.children = this.children.filter((c) => c !== child);
      if (this.stopped) return;
      // A watcher that ran for a while and then stopped starts again soon; one that fails at once backs off.
      const n = Date.now() - startedAt > 5 * 60_000 ? 0 : failures + 1;
      const wait = Math.min(15_000 * 2 ** n, 15 * 60_000);
      log('warn', `watcher ${w.name}: exited with ${code}; starting again in ${Math.round(wait / 1000)}s`, err.trim() || undefined);
      setTimeout(() => this.run(w, n), wait).unref();
    });
  }

  private accept(w: WatcherConfig, line: string): void {
    let event: Event;
    try {
      const v = JSON.parse(line) as unknown;
      if (!v || typeof v !== 'object') return;
      event = v as Event;
    } catch {
      return; // not an event line
    }
    if (typeof event[w.projectField] !== 'string') return;
    this.pending.push({ watcher: w, event, at: Date.now() });
    void this.deliver();
  }

  /** Try to hand every waiting event to its session. Events for a busy session wait; others are dropped. */
  async deliver(): Promise<void> {
    if (this.delivering || this.pending.length === 0) return;
    this.delivering = true;
    try {
      const snap = await this.servers.snapshot();
      const keep: Pending[] = [];
      for (const p of this.pending) {
        const project = String(p.event[p.watcher.projectField]);
        const named = p.watcher.sessionField ? p.event[p.watcher.sessionField] : null;
        const target = pick(snap.handoffSessions, project, typeof named === 'string' ? named : null);
        if (!target) {
          // No session runs this project here. Another Mac may have one; otherwise the event waits at its source.
          this.dropped++;
          continue;
        }
        const s = target.sessions[0]!;
        // Typing into a session that shows a permission question would answer the question, so wait.
        if (s.status !== 'idle' || s.waitingFor) {
          if (Date.now() - p.at < GIVE_UP_MS) keep.push(p);
          else {
            this.dropped++;
            log('info', `watcher ${p.watcher.name}: "${target.name}" stayed busy for 30 minutes; event for ${project} not forwarded`);
          }
          continue;
        }
        const socket = target.tmuxSocket ?? tmux.DEFAULT_SOCKET;
        try {
          const pane = await tmux.target(target.tmuxSession!, socket);
          await tmux.sendLiteral(pane, render(p.watcher.message, p.event), socket);
          await new Promise((r) => setTimeout(r, 400));
          await tmux.sendKeys(pane, ['Enter'], socket);
          this.delivered++;
          log('info', `watcher ${p.watcher.name}: event for ${project} forwarded to "${target.name}"`);
        } catch (e) {
          this.dropped++;
          log('warn', `watcher ${p.watcher.name}: could not type into "${target.name}"`, e);
        }
      }
      this.pending = keep;
    } catch (e) {
      log('error', 'watchers: delivery failed', e);
    } finally {
      this.delivering = false;
    }
  }
}
