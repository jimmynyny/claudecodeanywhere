import fs from 'node:fs';
import { AGENT_VERSION, type Config } from './config.ts';
import { run } from './exec.ts';
import * as cc from './claudeCode.ts';
import type { Supervisor } from './supervisor.ts';
import { lastListPanes } from './tmux.ts';
import * as tmux from './tmux.ts';
import * as github from './github.ts';

/** The keychain probe spawns a tmux pane, so cache it. `ok` null means that no probe has answered yet. */
let keychainProbe: { at: number; ok: boolean | null; output: string } | null = null;
let probing: Promise<void> | null = null;
const PROBE_TTL_MS = 5 * 60_000;
/** A probe that gave no answer is tried again soon, and it never replaces an earlier real answer. */
const UNKNOWN_TTL_MS = 30_000;

export async function tmuxKeychain(force = false): Promise<{ ok: boolean | null; output: string; checkedAt: number }> {
  const ttl = keychainProbe?.ok === null ? UNKNOWN_TTL_MS : PROBE_TTL_MS;
  if (!force && keychainProbe && Date.now() - keychainProbe.at < ttl) return { ...keychainProbe, checkedAt: keychainProbe.at };
  // Several status requests arrive together (menu bar, peers, alerts); they share one probe.
  probing ??= (async () => {
    try {
      let r = await tmux.probeKeychain();
      if (r.ok === false && (await tmux.sessionCount()) === 0) {
        // Nothing is on the CCA server, so replace it with one started by this process (GUI session).
        await tmux.killServer();
        await tmux.ensureServer();
        r = await tmux.probeKeychain();
      }
      if (r.ok === null && keychainProbe && keychainProbe.ok !== null) {
        keychainProbe = { ...keychainProbe, at: Date.now() - PROBE_TTL_MS + UNKNOWN_TTL_MS }; // keep the real answer, retry soon
      } else {
        keychainProbe = { at: Date.now(), ...r };
      }
    } finally {
      probing = null;
    }
  })();
  await probing;
  return { ...keychainProbe!, checkedAt: keychainProbe!.at };
}

export interface Health {
  machine: string;
  agentVersion: string;
  agentUptimeSec: number;
  claudeVersion: string | null;
  login: cc.AuthStatus;
  ghOk: boolean;
  gh: github.GhStatus;
  tmuxOk: boolean;
  tmuxPanes: typeof lastListPanes;
  rootDir: string;
  rootExists: boolean;
  sleepMinutesOnAC: number | null;
  /** Whether the agent's own process can use the login keychain. */
  keychainOk: boolean;
  /** Whether a pane spawned by CCA's tmux server can use it: this is what sessions actually get. null: not known yet. */
  tmuxKeychainOk: boolean | null;
  tmuxKeychainDetail: string;
  codesigningIdentities: number | null;
  warnings: string[];
  supervisorProblems: ReturnType<Supervisor['problems']>;
  /** This Mac is expected to be on all the time, so the others raise an alert when it goes offline. */
  alwaysOn: boolean;
  /** This version can send phone alerts about other Macs. */
  alerts: boolean;
}

/** A Mac with a battery is a laptop, and a laptop that is offline is normal. */
let hasBattery: boolean | null = null;
async function batteryPresent(): Promise<boolean> {
  if (hasBattery === null) hasBattery = /InternalBattery/.test((await run('pmset', ['-g', 'batt'])).stdout);
  return hasBattery;
}

export async function health(cfg: Config, supervisor: Supervisor): Promise<Health> {
  const [version, login, gh, tmuxV, pm, kc, ids] = await Promise.all([
    cc.claudeVersion(),
    cc.authStatus(),
    run('gh', ['auth', 'status']),
    run('tmux', ['-V']),
    run('pmset', ['-g', 'custom']),
    run('security', ['show-keychain-info', `${process.env.HOME}/Library/Keychains/login.keychain-db`]),
    run('security', ['find-identity', '-v', '-p', 'codesigning']),
  ]);
  const keychainOk = kc.code === 0;
  const tk = await tmuxKeychain();
  const ghs = await github.ghStatus();
  const idm = /(\d+) valid identities found/.exec(ids.stdout);
  const codesigningIdentities = idm ? Number(idm[1]) : null;

  let sleepMinutesOnAC: number | null = null;
  const ac = pm.stdout.split('AC Power:')[1];
  if (ac) {
    const m = /^\s*sleep\s+(\d+)/m.exec(ac);
    if (m) sleepMinutesOnAC = Number(m[1]);
  }
  const rootExists = fs.existsSync(cfg.rootDir);

  const warnings: string[] = [];
  if (!login.loggedIn) warnings.push('Claude Code is not logged in on this Mac. Someone must run `claude auth login` in a terminal there; Remote Control cannot start until then.');
  if (ghs.problem) warnings.push(`GitHub is unavailable: ${ghs.problem}`);
  if (tmuxV.code !== 0) warnings.push('tmux is not installed; the agent cannot start servers.');
  if (!rootExists) warnings.push(`Root folder ${cfg.rootDir} does not exist.`);
  if (sleepMinutesOnAC !== null && sleepMinutesOnAC > 0) warnings.push(`This Mac is set to sleep after ${sleepMinutesOnAC} minutes on AC power; sessions will go offline when it does.`);
  if (!keychainOk) warnings.push('The login keychain is not reachable from the agent, so Xcode signing would fail in sessions. The agent must run from the GUI login session (install.sh does this); reinstall it with scripts/install-agent.sh.');
  else if (tk.ok === false) warnings.push(`Sessions on the CCA tmux server cannot use the login keychain (${tk.output || 'no detail'}), so Xcode signing would fail in them. The server was probably started by hand from SSH. Everything else works. The fix restarts that server and therefore stops every CCA session on this Mac, so do it only when signing is needed and the sessions are idle: run \`tmux -L cca kill-server\`, and the agent recreates the server in the desktop session.`);
  for (const p of supervisor.problems()) warnings.push(`${p.key} failed to start ${p.failures}x: ${p.lastError}`);

  return {
    machine: cfg.machineName,
    agentVersion: AGENT_VERSION,
    agentUptimeSec: Math.round(process.uptime()),
    claudeVersion: version,
    login,
    ghOk: !ghs.problem,
    gh: ghs,
    tmuxOk: tmuxV.code === 0,
    tmuxPanes: { ...lastListPanes },
    rootDir: cfg.rootDir,
    rootExists,
    sleepMinutesOnAC,
    keychainOk,
    tmuxKeychainOk: tk.ok,
    tmuxKeychainDetail: tk.output,
    codesigningIdentities,
    warnings,
    supervisorProblems: supervisor.problems(),
    alwaysOn: cfg.cluster.alwaysOn ?? !(await batteryPresent()),
    alerts: cfg.alerts.enabled,
  };
}
