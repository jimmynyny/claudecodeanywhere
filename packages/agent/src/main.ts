import { spawn, execFile, type ChildProcess } from 'node:child_process';
import path from 'node:path';
import { loadConfig, CONFIG_PATH, AGENT_VERSION, REPO_ROOT } from './config.ts';
import { ServerManager } from './servers.ts';
import { Projects } from './projects.ts';
import { Jobs } from './jobs.ts';
import { Supervisor } from './supervisor.ts';
import { createApi, fullStatus, recheck, restartOrchestrator, signInCode } from './api.ts';
import * as signin from './signin.ts';
import { Alerts } from './alerts.ts';
import { Watchers } from './watchers.ts';
import { Cluster } from './cluster.ts';
import { upgrade } from './upgrade.ts';
import * as orchestrator from './orchestrator.ts';
import * as tmux from './tmux.ts';
import { log } from './log.ts';

const cfg = loadConfig();
log('info', `Claude Code Anywhere agent ${AGENT_VERSION} starting`, { config: CONFIG_PATH, root: cfg.rootDir, port: cfg.port, machine: cfg.machineName });

orchestrator.ensureFiles(cfg);

// CCA's tmux server must be started by this process so its panes inherit the GUI login session
// (login keychain for code signing). Start it before anything else can.
const tmuxState = await tmux.ensureServer();
log('info', `CCA tmux server ${tmuxState} (socket ${tmux.CCA_SOCKET})`);

const servers = new ServerManager(cfg);
const projects = new Projects(cfg, servers);
const jobs = new Jobs();
const supervisor = new Supervisor(cfg, servers, projects);
const core = { cfg, servers, projects, jobs, supervisor };
const cluster = new Cluster(cfg, {
  status: () => fullStatus(core),
  recheck: () => recheck(core),
  restartOrchestrator: () => restartOrchestrator(core),
  upgrade: () => upgrade({ restart: true }),
  signInStart: (by) => signin.start(by),
  signInCode: (code, by) => signInCode(core, code, by),
});
const alerts = new Alerts(cfg, servers);
const watchers = new Watchers(cfg, servers);
const api = createApi({ ...core, cluster, alerts, watchers });
let alertTimer: NodeJS.Timeout | null = null;

api.on('error', (e: NodeJS.ErrnoException) => {
  if (e.code === 'EADDRINUSE') log('error', `port ${cfg.port} is already in use; is another agent running?`);
  else log('error', 'http server error', e);
  process.exit(1);
});

api.listen(cfg.port, '127.0.0.1', () => {
  log('info', `listening on http://127.0.0.1:${cfg.port}`);
  supervisor.start();
  cluster.start();
  watchers.start();
  alertTimer = setInterval(() => {
    void fullStatus(core)
      .then((status) => (cluster.settling() ? undefined : alerts.tick(status, cluster.view().peers)))
      .catch((e) => log('error', 'alert check failed', e));
  }, 60_000);
});

// The menu bar icon is built from source on this Mac. Doing it here means that an upgrade
// (git pull, agent restart) also installs or rebuilds it; the script does nothing when it is current.
if (cfg.menuBar) {
  execFile(path.join(REPO_ROOT, 'scripts', 'install-menubar.sh'), ['--if-changed'], { timeout: 5 * 60_000 }, (err, stdout, stderr) => {
    const out = (stdout + stderr).trim().split('\n').filter(Boolean).join(' | ');
    if (err) log('warn', 'menu bar app was not installed', out || err.message);
    else if (out) log('info', `menu bar app: ${out}`);
  });
}

let caffeinate: ChildProcess | null = null;
if (cfg.preventSleep) {
  caffeinate = spawn('caffeinate', ['-s'], { stdio: 'ignore' });
  log('info', 'caffeinate -s running to prevent sleep');
}

function shutdown(signal: string): void {
  log('info', `received ${signal}; agent exiting (tmux servers keep running)`);
  supervisor.stop();
  cluster.stop();
  watchers.stop();
  if (alertTimer) clearInterval(alertTimer);
  caffeinate?.kill();
  api.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 2000).unref();
}
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
process.on('unhandledRejection', (e) => log('error', 'unhandled rejection', e));
