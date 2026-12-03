/**
 * The cluster: every Mac that runs CCA on the same Tailscale network, owned by the same person.
 *
 * Each agent listens on its Tailscale address only (never on the LAN or the internet) and
 * serves its status plus a short list of actions to its peers. Peers are found by asking
 * Tailscale which devices of the same owner are online and probing each one, so there are no
 * addresses to configure. A request is accepted only when its source address is a Tailscale
 * address of a device that belongs to the same owner as this Mac; Tailscale authenticates
 * those addresses, so no shared key is needed.
 */
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { APP_DIR, type Config } from './config.ts';
import { run } from './exec.ts';
import { log } from './log.ts';

const POLL_MS = 30_000;
/** After a start or a wake from sleep, the network needs a moment; nothing is reported as wrong until then. */
const SETTLE_MS = 90_000;
const TAILSCALE_TTL_MS = 10_000;
const PEER_TIMEOUT_MS = 10_000;
const ACTION_TIMEOUT_MS = 150_000;
const KNOWN_FILE = path.join(APP_DIR, 'cluster.json');
const TAILSCALE_BINS = ['tailscale', '/Applications/Tailscale.app/Contents/MacOS/Tailscale'];

interface TsNode {
  hostName: string;
  dnsName: string;
  ip: string;
  userId: number;
  os: string;
  online: boolean;
}

interface Tailnet {
  self: TsNode;
  /** Devices of the same owner that could run CCA (macOS or Linux), this Mac excluded. */
  peers: TsNode[];
  /** Every Tailscale address of every device of the same owner, this Mac included. */
  ownerIps: Set<string>;
}

export interface PeerView {
  /** CCA machine name once the peer has answered; its Tailscale host name until then. */
  machine: string;
  tailscaleName: string;
  ip: string;
  /** Tailscale says that the device is connected. */
  online: boolean;
  /** Its agent answered the last poll. */
  reachable: boolean;
  lastSeen: number | null;
  error: string | null;
  /** The peer's own /api/status answer, when reachable. */
  status: Record<string, unknown> | null;
  /** The peer said, when last reachable, that it is meant to be on all the time. */
  alwaysOn: boolean;
}

export interface ClusterView {
  enabled: boolean;
  /** Just started or just woke up: what looks wrong may only be the network coming back. */
  settling: boolean;
  self: { machine: string; tailscaleName: string | null; ip: string | null; listening: boolean };
  problem: string | null;
  peers: PeerView[];
}

export interface ClusterActions {
  status: () => Promise<Record<string, unknown>>;
  restartOrchestrator: () => Promise<unknown>;
  recheck: () => Promise<unknown>;
  upgrade: () => Promise<unknown>;
  signInStart: (requestedBy: string) => Promise<unknown>;
  signInCode: (code: string, requestedBy: string) => Promise<unknown>;
}

interface Known {
  machine: string;
  lastSeen: number;
  alwaysOn?: boolean;
}

export class Cluster {
  private cfg: Config;
  private actions: ClusterActions;
  private server: http.Server | null = null;
  private listenIp: string | null = null;
  private tailnet: Tailnet | null = null;
  private tailnetAt = 0;
  private problem: string | null = null;
  private peers = new Map<string, PeerView>();
  /** Peers that have answered at least once, by Tailscale DNS name. A device that never ran CCA is never listed. */
  private known: Record<string, Known> = {};
  private timer: NodeJS.Timeout | null = null;
  private polling = false;
  private settlingUntil = Date.now() + SETTLE_MS;
  private lastTickAt = Date.now();

  constructor(cfg: Config, actions: ClusterActions) {
    this.cfg = cfg;
    this.actions = actions;
    try {
      this.known = JSON.parse(fs.readFileSync(KNOWN_FILE, 'utf8')) as Record<string, Known>;
    } catch {
      this.known = {};
    }
  }

  start(): void {
    if (!this.cfg.cluster.enabled) return;
    void this.poll();
    this.timer = setInterval(() => {
      // A long gap between ticks means that the Mac was asleep: look again at once and give it time.
      const now = Date.now();
      if (now - this.lastTickAt > POLL_MS * 2.5) {
        this.settlingUntil = now + SETTLE_MS;
        log('info', 'cluster: this Mac woke up; checking the other Macs again');
      }
      this.lastTickAt = now;
      void this.poll();
    }, POLL_MS);
    // While settling, look every few seconds so that the menu fills in quickly.
    setInterval(() => {
      if (this.settling()) void this.poll();
    }, 6_000).unref();
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
    this.server?.close();
  }

  /** True for a short time after a start or a wake, until every connected peer has answered. */
  settling(): boolean {
    return Date.now() < this.settlingUntil;
  }

  view(): ClusterView {
    const peers = [...this.peers.values()].sort((a, b) => a.machine.localeCompare(b.machine));
    return {
      enabled: this.cfg.cluster.enabled,
      settling: this.settling(),
      self: { machine: this.cfg.machineName, tailscaleName: this.tailnet?.self.dnsName ?? null, ip: this.listenIp, listening: this.server !== null },
      problem: this.cfg.cluster.enabled ? this.problem : 'The cluster is switched off in the config (cluster.enabled).',
      peers,
    };
  }

  /** Ask a peer to do something. `name` is its CCA machine name or its Tailscale name. */
  async forward(name: string, method: string, peerPath: string, body?: unknown): Promise<unknown> {
    const want = name.toLowerCase();
    const peer = [...this.peers.values()].find((p) => p.machine.toLowerCase() === want || p.tailscaleName.toLowerCase() === want || p.tailscaleName.toLowerCase().split('.')[0] === want);
    if (!peer) throw new ClusterError(404, `No Mac named "${name}" in the cluster. Known: ${[...this.peers.values()].map((p) => p.machine).join(', ') || 'none'}`);
    if (!peer.online) throw new ClusterError(503, `${peer.machine} is not connected to Tailscale right now (asleep, off, or signed out of Tailscale).`);
    return this.request(peer.ip, method, peerPath, ACTION_TIMEOUT_MS, body);
  }

  /** Upgrade every reachable peer. The caller upgrades this Mac afterwards, since that restarts this agent. */
  async upgradePeers(): Promise<Array<{ machine: string; ok: boolean; result: unknown }>> {
    return Promise.all(
      [...this.peers.values()].map(async (p) => {
        if (!p.online) return { machine: p.machine, ok: false, result: 'not connected to Tailscale right now; upgrade it when it is back' };
        try {
          return { machine: p.machine, ok: true, result: await this.request(p.ip, 'POST', '/peer/upgrade', ACTION_TIMEOUT_MS * 3) };
        } catch (e) {
          return { machine: p.machine, ok: false, result: e instanceof Error ? e.message : String(e) };
        }
      }),
    );
  }

  private async poll(): Promise<void> {
    if (this.polling) return;
    this.polling = true;
    try {
      const tn = await this.readTailnet(true);
      if (!tn) return;
      this.ensureListening(tn.self.ip);

      const seen = new Set<string>();
      await Promise.all(
        tn.peers.map(async (node) => {
          const known = this.known[node.dnsName];
          // Probe every connected device once per poll; keep showing a known one while it is away.
          if (!node.online && !known) return;
          seen.add(node.dnsName);
          const prev = this.peers.get(node.dnsName);
          const view: PeerView = {
            machine: known?.machine ?? node.hostName,
            tailscaleName: node.dnsName,
            ip: node.ip,
            online: node.online,
            reachable: false,
            lastSeen: known?.lastSeen ?? null,
            error: null,
            status: null,
            alwaysOn: known?.alwaysOn === true,
          };
          if (node.online) {
            try {
              const status = (await this.request(node.ip, 'GET', '/peer/status', PEER_TIMEOUT_MS)) as Record<string, unknown>;
              view.reachable = true;
              view.status = status;
              view.machine = typeof status.machine === 'string' ? status.machine : view.machine;
              view.lastSeen = Date.now();
              if (!known || known.machine !== view.machine) log('info', `cluster: ${view.machine} answered at ${node.ip} (${node.dnsName})`);
              view.alwaysOn = status.alwaysOn === true;
              this.known[node.dnsName] = { machine: view.machine, lastSeen: view.lastSeen, alwaysOn: view.alwaysOn };
            } catch (e) {
              view.error = e instanceof Error ? e.message : String(e);
              if (!known) return; // a device that never ran CCA: not part of the cluster
              if (prev?.reachable) log('warn', `cluster: ${view.machine} stopped answering`, view.error);
            }
          }
          this.peers.set(node.dnsName, view);
        }),
      );
      for (const key of this.peers.keys()) if (!seen.has(key)) this.peers.delete(key);
      // Settled early: Tailscale is up and every peer that is connected has answered.
      if (this.settling() && [...this.peers.values()].every((p) => !p.online || p.reachable)) this.settlingUntil = 0;
      try {
        fs.writeFileSync(KNOWN_FILE, JSON.stringify(this.known, null, 2) + '\n');
      } catch (e) {
        log('warn', 'cluster: could not save the list of known Macs', e);
      }
    } catch (e) {
      log('error', 'cluster poll failed', e);
    } finally {
      this.polling = false;
    }
  }

  private async readTailnet(force = false): Promise<Tailnet | null> {
    if (!force && this.tailnet && Date.now() - this.tailnetAt < TAILSCALE_TTL_MS) return this.tailnet;
    let out: string | null = null;
    for (const bin of TAILSCALE_BINS) {
      // The app's own binary starts the GUI unless it is told to act as the command line tool.
      // Macs without the `tailscale` command on the PATH (the default install) only have that binary.
      const r = await run(bin, ['status', '--json'], { timeoutMs: 10_000, env: { TAILSCALE_BE_CLI: '1' } });
      if (r.code === 0 && r.stdout.trim().startsWith('{')) {
        out = r.stdout;
        break;
      }
    }
    const fail = (why: string): null => {
      if (this.problem !== why) log('warn', `cluster: ${why}`);
      this.problem = why;
      this.tailnet = null;
      return null;
    };
    if (!out) return fail('This Mac could not read its Tailscale status (is Tailscale installed and connected?), so it cannot see the other Macs.');
    type Raw = { HostName?: string; DNSName?: string; TailscaleIPs?: string[]; UserID?: number; OS?: string; Online?: boolean };
    const j = JSON.parse(out) as { BackendState?: string; Self?: Raw; Peer?: Record<string, Raw> };
    const node = (r: Raw): TsNode | null => {
      const ip = (r.TailscaleIPs ?? []).find((a) => /^\d+\.\d+\.\d+\.\d+$/.test(a));
      if (!ip || !r.DNSName) return null;
      return { hostName: r.HostName ?? r.DNSName, dnsName: r.DNSName.replace(/\.$/, ''), ip, userId: r.UserID ?? -1, os: r.OS ?? '', online: r.Online === true };
    };
    const self = j.Self ? node(j.Self) : null;
    if (j.BackendState !== 'Running' || !self) return fail('Tailscale is not connected on this Mac, so it cannot see the other Macs.');
    const sameOwner = Object.values(j.Peer ?? {}).filter((p) => p.UserID === self.userId);
    const ownerIps = new Set<string>(j.Self?.TailscaleIPs ?? []);
    for (const p of sameOwner) for (const a of p.TailscaleIPs ?? []) ownerIps.add(a);
    const peers = sameOwner.map(node).filter((n): n is TsNode => n !== null && (n.os === 'macOS' || n.os === 'linux'));
    this.problem = null;
    this.tailnet = { self, peers, ownerIps };
    this.tailnetAt = Date.now();
    return this.tailnet;
  }

  private ensureListening(ip: string): void {
    if (this.server && this.listenIp === ip) return;
    this.server?.close();
    this.server = null;
    const server = http.createServer((req, res) => void this.handle(req, res));
    server.on('error', (e: NodeJS.ErrnoException) => {
      const why = e.code === 'EADDRINUSE' ? `port ${this.cfg.cluster.port} is already in use on ${ip}` : e.message;
      log('error', `cluster: cannot listen on ${ip}:${this.cfg.cluster.port}: ${why}`);
      this.problem = `This Mac cannot answer the other Macs: ${why}.`;
      if (this.server === server) this.server = null;
    });
    server.listen(this.cfg.cluster.port, ip, () => log('info', `cluster: listening for peers on http://${ip}:${this.cfg.cluster.port}`));
    this.server = server;
    this.listenIp = ip;
  }

  private async handle(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    const from = (req.socket.remoteAddress ?? '').replace(/^::ffff:/, '');
    const send = (status: number, payload: unknown) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(payload));
    };
    try {
      let tn = await this.readTailnet();
      if (tn && !tn.ownerIps.has(from)) tn = await this.readTailnet(true); // a device that joined a moment ago
      if (!tn) {
        // Not the caller's fault: this Mac cannot ask Tailscale who the caller is.
        return send(503, { error: `${this.cfg.machineName} cannot read its own Tailscale status, so it cannot check who is asking` });
      }
      if (!tn.ownerIps.has(from)) {
        log('warn', `cluster: refused ${req.method} ${req.url} from ${from || 'unknown'} (not one of this owner's Tailscale devices)`);
        return send(403, { error: 'not a device of this Tailscale owner' });
      }
      const body = await readBody(req);
      const route = `${req.method} ${(req.url ?? '').split('?')[0]}`;
      if (route === 'GET /peer/status') return send(200, await this.actions.status());
      if (route === 'POST /peer/recheck') {
        log('info', `cluster: recheck requested by ${from}`);
        return send(200, await this.actions.recheck());
      }
      if (route === 'POST /peer/orchestrator/restart') {
        log('info', `cluster: Orchestrator restart requested by ${from}`);
        return send(200, await this.actions.restartOrchestrator());
      }
      if (route === 'POST /peer/signin/start') return send(200, await this.actions.signInStart(`peer ${from}`));
      if (route === 'POST /peer/signin/code') return send(200, await this.actions.signInCode(typeof body.code === 'string' ? body.code : '', `peer ${from}`));
      if (route === 'POST /peer/upgrade') {
        log('info', `cluster: upgrade requested by ${from}`);
        return send(200, await this.actions.upgrade());
      }
      send(404, { error: `no route for ${route}` });
    } catch (e) {
      const status = typeof (e as { status?: unknown }).status === 'number' ? (e as { status: number }).status : 500;
      send(status, { error: e instanceof Error ? e.message : String(e) });
    }
  }

  private async request(ip: string, method: string, peerPath: string, timeoutMs: number, body?: unknown): Promise<unknown> {
    let res: Response;
    try {
      res = await fetch(`http://${ip}:${this.cfg.cluster.port}${peerPath}`, {
        method,
        signal: AbortSignal.timeout(timeoutMs),
        headers: body === undefined ? undefined : { 'content-type': 'application/json' },
        body: body === undefined ? undefined : JSON.stringify(body),
      });
    } catch (e) {
      const cause = (e as { cause?: { code?: string } }).cause?.code;
      const name = (e as Error).name;
      if (cause === 'ECONNREFUSED') throw new ClusterError(502, 'its CCA agent is not answering (not running, or an older CCA without cluster support)');
      if (name === 'TimeoutError' || name === 'AbortError') throw new ClusterError(504, 'no answer in time');
      throw new ClusterError(502, cause ?? (e as Error).message);
    }
    const text = await res.text();
    let answer: unknown = null;
    try {
      answer = JSON.parse(text);
    } catch {
      // not JSON: something other than a CCA agent is on that port
    }
    if (!res.ok || answer === null || typeof answer !== 'object') {
      const msg = answer && typeof answer === 'object' && typeof (answer as { error?: unknown }).error === 'string' ? (answer as { error: string }).error : `unexpected answer (HTTP ${res.status})`;
      throw new ClusterError(res.ok ? 502 : res.status, msg);
    }
    return answer;
  }
}

function readBody(req: http.IncomingMessage): Promise<Record<string, unknown>> {
  return new Promise((resolve) => {
    const chunks: Buffer[] = [];
    let size = 0;
    req.on('data', (c: Buffer) => {
      size += c.length;
      if (size <= 16_384) chunks.push(c);
    });
    req.on('end', () => {
      try {
        const v = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}') as unknown;
        resolve(v && typeof v === 'object' ? (v as Record<string, unknown>) : {});
      } catch {
        resolve({});
      }
    });
    req.on('error', () => resolve({}));
  });
}

export class ClusterError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}
