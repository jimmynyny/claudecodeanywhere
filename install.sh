#!/bin/bash
# Claude Code Anywhere (CCA) installer for macOS.
#
#   git clone git@github.com:jimmynyny/claudecodeanywhere.git
#   cd claudecodeanywhere
#   ./install.sh
#
# First makes sure that the prerequisites are installed and working (Xcode Command Line Tools,
# Homebrew, Node, tmux, gh, Claude Code) and stops if one of them is not. Then walks through the
# logins that need a browser, accepts Remote Control once, writes the config, installs the
# launchd agent, and prints the Orchestrator link. Safe to rerun; every step is skipped when
# already done.
#
# Options:
#   --check            Report what is installed and configured; change nothing.
#   --root <folder>    Folder that holds your project folders (asked interactively otherwise).
#   --name <name>      Machine name shown in the Orchestrator's title (default: hostname).
#   --no-github        Skip gh login (GitHub repo creation will be unavailable).
#   --yes              Non-interactive: take defaults, skip anything that needs a person.
set -euo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$HOME/Library/Application Support/ClaudeCodeAnywhere"
CONFIG="$APP_DIR/config.json"
PORT="${CCA_PORT:-7777}"
UID_NUM="$(id -u)"
CHECK=0; YES=0; GITHUB=1; ROOT=""; NAME=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=1 ;;
    --yes|-y) YES=1 ;;
    --no-github) GITHUB=0 ;;
    --root) ROOT="$2"; shift ;;
    --name) NAME="$2"; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

bold=$(tput bold 2>/dev/null || true); dim=$(tput dim 2>/dev/null || true); reset=$(tput sgr0 2>/dev/null || true)
ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
fail() { printf '  \033[31m✘\033[0m %s\n' "$*"; }
step() { printf '\n%s%s%s\n' "$bold" "$*" "$reset"; }
ask()  { # ask "question" "default" -> echoes answer
  local q="$1" d="${2:-}" a
  if [ $YES -eq 1 ]; then echo "$d"; return; fi
  read -r -p "  $q${d:+ [$d]}: " a </dev/tty || true
  echo "${a:-$d}"
}
confirm() { # confirm "question" (default yes) -> exit status
  if [ $YES -eq 1 ]; then return 0; fi
  local a; read -r -p "  $1 [Y/n]: " a </dev/tty || true
  [[ -z "$a" || "$a" =~ ^[Yy] ]]
}
PROBLEMS=0
# Claude Code cannot read from /dev/tty on macOS: it exits with "EINVAL: invalid argument, kqueue".
# Interactive claude commands therefore get the terminal's real device (for example /dev/ttys003).
TTY_DEV=""
if [ -t 0 ]; then TTY_DEV=$(tty)
else
  t=$(ps -o tty= -p $$ 2>/dev/null | tr -d ' ' || true)
  if [ -n "$t" ] && [ -c "/dev/$t" ]; then TTY_DEV="/dev/$t"; fi
fi
claude_tty() { if [ -n "$TTY_DEV" ]; then claude "$@" <"$TTY_DEV"; else claude "$@"; fi; }

[ "$(uname -s)" = "Darwin" ] || { fail "CCA runs on macOS only."; exit 1; }
if [ $CHECK -eq 1 ]; then step "Claude Code Anywhere: checking this Mac (nothing will be changed)"; else step "Claude Code Anywhere: installing on $(hostname -s)"; fi

# macOS guards Documents, Desktop and Downloads with a permission dialog, and iCloud can remove
# the local copies of files there. An agent that starts at login with nobody watching can then
# block on its own files. Seen on a Mac without a screen on 2026-12-01.
case "$REPO/" in
  "$HOME/Documents/"*|"$HOME/Desktop/"*|"$HOME/Downloads/"*)
    warn "CCA is in $REPO. macOS can block or offload files under Documents, Desktop and Downloads,"
    echo "    and the agent then cannot start. A folder such as ~/claudecodeanywhere is safer: clone it there and run ./install.sh again." ;;
esac

# ---------------------------------------------------------------- Homebrew
step "1. Command Line Tools and Homebrew"
BREW_BIN=""
for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x "$b" ] && BREW_BIN="$b" && break; done
# git, and everything that Homebrew builds or links, comes from Apple's Command Line Tools (or Xcode).
clt_ok() { local d; d=$(xcode-select -p 2>/dev/null) && [ -x "$d/usr/bin/git" ]; }
if clt_ok; then ok "Command Line Tools at $(xcode-select -p)"
elif [ $CHECK -eq 1 ]; then fail "Xcode Command Line Tools are not installed (xcode-select --install)"; PROBLEMS=$((PROBLEMS+1))
elif [ -z "$BREW_BIN" ]; then echo "  Xcode Command Line Tools are not installed; the Homebrew installer below installs them."
elif [ $YES -eq 1 ]; then fail "Xcode Command Line Tools are not installed. Run: xcode-select --install   then run ./install.sh again."; exit 1
else
  echo "  Xcode Command Line Tools are not installed. A dialog from Apple will open: click Install and wait for it to finish."
  xcode-select --install >/dev/null 2>&1 || true
  printf '  waiting for the Command Line Tools (up to 30 minutes)'
  for i in $(seq 1 360); do clt_ok && break; printf '.'; sleep 5; done; echo
  clt_ok || { fail "Command Line Tools are still not installed. Finish that install, then run ./install.sh again."; exit 1; }
  ok "Command Line Tools installed at $(xcode-select -p)"
fi
if [ -n "$BREW_BIN" ]; then
  eval "$("$BREW_BIN" shellenv)"
  ok "Homebrew at $BREW_BIN"
elif [ $CHECK -eq 1 ]; then
  fail "Homebrew is not installed"; PROBLEMS=$((PROBLEMS+1))
else
  echo "  Homebrew is not installed. Its installer will ask for your password (it needs sudo once)."
  confirm "Install Homebrew now?" || { fail "Homebrew is required."; exit 1; }
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" </dev/tty
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x "$b" ] && BREW_BIN="$b" && break; done
  [ -n "$BREW_BIN" ] || { fail "Homebrew did not install."; exit 1; }
  eval "$("$BREW_BIN" shellenv)"
  ok "Homebrew installed"
  clt_ok || { fail "Homebrew installed, but the Xcode Command Line Tools are still missing. Run: xcode-select --install   then run ./install.sh again."; exit 1; }
fi
if [ -n "$BREW_BIN" ] && ! brew --version >/dev/null 2>&1; then
  fail "Homebrew is installed at $BREW_BIN but 'brew --version' fails. Repair it (brew doctor) before installing CCA."
  PROBLEMS=$((PROBLEMS+1)); [ $CHECK -eq 1 ] || exit 1
fi

# ---------------------------------------------------------------- packages
step "2. Node, tmux, gh, Claude Code"
need_formula() { # name command
  if command -v "$2" >/dev/null 2>&1; then ok "$1 ($(command -v "$2"))"; return; fi
  if [ $CHECK -eq 1 ]; then fail "$1 is not installed"; PROBLEMS=$((PROBLEMS+1)); return; fi
  echo "  installing $1…"; brew install "$1" >/dev/null; ok "$1 installed"
}
need_formula node node
need_formula tmux tmux
if [ $GITHUB -eq 1 ]; then need_formula gh gh; fi
# "Working" means that the binary starts and reports a version, not only that it is on the PATH.
CLAUDE_MIN="2.1.289"   # the oldest version CCA has been verified against
claude_version() { local v; v=$(claude --version 2>/dev/null | head -1) || return 1; [[ "$v" =~ ^([0-9]+\.[0-9]+\.[0-9]+) ]] && echo "${BASH_REMATCH[1]}"; }
if ! command -v claude >/dev/null 2>&1; then
  if [ $CHECK -eq 1 ]; then fail "Claude Code is not installed"; PROBLEMS=$((PROBLEMS+1))
  else echo "  installing Claude Code…"; brew install --cask claude-code@latest >/dev/null; hash -r; fi
fi
if command -v claude >/dev/null 2>&1; then
  if CLAUDE_V=$(claude_version); then
    ok "Claude Code $CLAUDE_V works ($(command -v claude))"
    if [ "$(printf '%s\n' "$CLAUDE_MIN" "$CLAUDE_V" | sort -V | head -1)" != "$CLAUDE_MIN" ]; then
      warn "Claude Code $CLAUDE_V is older than $CLAUDE_MIN, the oldest version CCA was verified with; update it (claude update, or brew upgrade --cask claude-code@latest)"
    fi
  else
    fail "Claude Code is installed at $(command -v claude) but 'claude --version' fails. Reinstall it: brew reinstall --cask claude-code@latest"
    PROBLEMS=$((PROBLEMS+1))
  fi
elif [ $CHECK -eq 0 ]; then
  fail "Claude Code did not install: 'claude' is not on the PATH. Try: brew install --cask claude-code@latest"; PROBLEMS=$((PROBLEMS+1))
fi
if command -v node >/dev/null 2>&1; then
  NODE_V=$(node -p 'process.versions.node')
  if node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>22||(a===22&&b>=18)?0:1)'; then ok "Node $NODE_V runs TypeScript natively (22.18+ needed)"
  else fail "Node $NODE_V is too old; CCA needs 22.18 or newer (brew upgrade node)"; PROBLEMS=$((PROBLEMS+1)); fi
fi

# Nothing below can work without the tools above, so an install stops here if one is missing or broken.
if [ $CHECK -eq 0 ] && [ $PROBLEMS -gt 0 ]; then
  echo; fail "Stopped before changing anything else: $PROBLEMS prerequisite problem(s) above. Fix them, then run ./install.sh again."
  exit 1
fi

# ---------------------------------------------------------------- repo deps
step "3. Agent dependencies"
if [ -d "$REPO/node_modules/@modelcontextprotocol/sdk" ]; then ok "node_modules present"
elif [ $CHECK -eq 1 ]; then fail "run npm install in $REPO"; PROBLEMS=$((PROBLEMS+1))
else (cd "$REPO" && npm install --omit=dev --no-fund --no-audit >/dev/null) && ok "npm install done"; fi

# ---------------------------------------------------------------- Claude login
step "4. Claude Code login (claude.ai Pro or Max; Remote Control does not work with API keys)"
claude_logged_in() { claude auth status --json 2>/dev/null | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);process.stdout.write(j.loggedIn?("yes "+(j.email||"")+" "+(j.subscriptionType||"")):"no")}catch{process.stdout.write("no")}})'; }
LOGIN=$(claude_logged_in 2>/dev/null || echo no)
if [[ "$LOGIN" == yes* ]]; then ok "logged in as ${LOGIN#yes }"
elif [ $CHECK -eq 1 ] || [ $YES -eq 1 ]; then fail "Claude Code is not logged in; run: claude auth login"; PROBLEMS=$((PROBLEMS+1))
else
  echo "  A browser will open to sign in to claude.ai."
  claude_tty auth login || true
  LOGIN=$(claude_logged_in 2>/dev/null || echo no)
  if [[ "$LOGIN" == yes* ]]; then ok "logged in as ${LOGIN#yes }"
  else
    fail "still not logged in. Run 'claude auth login' in this terminal, then run ./install.sh again."
    echo "    The Orchestrator cannot start, and Remote Control cannot be accepted (step 10), until Claude Code is logged in."
    PROBLEMS=$((PROBLEMS+1))
  fi
fi

# ---------------------------------------------------------------- GitHub login
if [ $GITHUB -eq 1 ]; then
  step "5. GitHub CLI login (for creating repos)"
  if gh auth status >/dev/null 2>&1; then ok "gh is logged in as $(gh api user --jq .login 2>/dev/null || echo '?')"
  elif [ $CHECK -eq 1 ] || [ $YES -eq 1 ]; then warn "gh is not logged in; run: gh auth login -h github.com -p ssh -w  (or pass --no-github)"
  else
    echo "  A browser will open to authorize gh. Choosing SSH lets gh set up a key for pushes."
    gh auth login -h github.com -p ssh -w </dev/tty || true
    if gh auth status >/dev/null 2>&1; then ok "gh logged in"; else warn "gh still not logged in; GitHub repo creation will fail until it is"; fi
  fi
else
  step "5. GitHub CLI login: skipped (--no-github)"
fi

# ---------------------------------------------------------------- Remote Control consent
# Claude Code asks once per Mac before it serves sessions remotely. There is no reliable way to
# read whether that happened, so the check is functional: the agent reports it when a server
# cannot start (step 10), and this function walks through the acceptance when needed.
rc_accept_interactive() {
  echo "  Claude Code asks once per Mac before it will serve sessions remotely."
  echo "  A server will start now: answer ${bold}y${reset} if asked 'Enable Remote Control?', wait for 'Connected',"
  echo "  then press ${bold}Ctrl-C${reset} to come back here."
  confirm "Ready?" || true
  TMPD=$(mktemp -d /tmp/cca-rc-check.XXXX)
  (cd "$TMPD" && claude_tty remote-control --name "CCA setup check" --spawn=session) || true
  rm -rf "$TMPD"
}
step "6. Remote Control one-time acceptance"
echo "  checked after the agent starts (step 10)"

# ---------------------------------------------------------------- config
step "7. Configuration ($CONFIG)"
if [ -f "$CONFIG" ]; then
  ok "config exists; leaving it alone"
  echo "    $(node -e 'const c=require(process.argv[1]);console.log("root: "+c.rootDir+"   machine: "+c.machineName+"   handoff mode: "+c.handoffPermissionMode)' "$CONFIG" 2>/dev/null)"
elif [ $CHECK -eq 1 ]; then
  warn "no config yet; the installer will create one"
else
  DEFAULT_ROOT="$HOME/Dropbox/Documents/__SCRIPTS"; [ -d "$DEFAULT_ROOT" ] || DEFAULT_ROOT="$HOME/Projects"
  [ -n "$ROOT" ] || ROOT=$(ask "Folder that holds (or will hold) your project folders" "$DEFAULT_ROOT")
  ROOT="${ROOT/#\~/$HOME}"
  [ -n "$NAME" ] || NAME=$(ask "Machine name for the Orchestrator's title" "$(hostname -s)")
  USER_NAME=$(ask "Your first name (how the Orchestrator refers to you)" "$(id -F 2>/dev/null | cut -d' ' -f1)")
  mkdir -p "$ROOT" "$APP_DIR"
  node -e '
    const fs=require("fs"); const [cfg,root,name,port,user]=process.argv.slice(1);
    fs.writeFileSync(cfg, JSON.stringify({
      rootDir: root, userName: user, machineName: name, port: Number(port), githubOwner: null,
      defaultSpawn: "same-dir", defaultPermissionMode: null, handoffPermissionMode: "auto",
      pinned: [], orchestrator: { enabled: true, permissionMode: null }, preventSleep: false, menuBar: true, cluster: { enabled: true, port: 7778, alwaysOn: null }, alerts: { enabled: true }, watchers: []
    }, null, 2) + "\n");' "$CONFIG" "$ROOT" "$NAME" "$PORT" "$USER_NAME"
  ok "config written: root $ROOT, machine $NAME"
fi

# ---------------------------------------------------------------- sleep
step "8. Sleep"
AC_SLEEP=$(pmset -g custom 2>/dev/null | awk '/AC Power/{f=1} f && $1=="sleep"{print $2; exit}')
if [ "${AC_SLEEP:-0}" = "0" ]; then ok "never sleeps on AC power"
elif [ $CHECK -eq 1 ] || [ $YES -eq 1 ]; then warn "sleeps after $AC_SLEEP min on AC; sessions go offline when it does (sudo pmset -c sleep 0)"
else
  echo "  This Mac sleeps after $AC_SLEEP minutes on AC power; sessions go offline when it does."
  if confirm "Set it to never sleep on AC (needs your password)?"; then sudo pmset -c sleep 0 </dev/tty && ok "AC sleep disabled"; else warn "left as is"; fi
fi

# ---------------------------------------------------------------- agent
step "9. Agent (launchd job, starts at login)"
if [ $CHECK -eq 1 ]; then
  if launchctl print "gui/$(id -u)/com.claudecodeanywhere.agent" >/dev/null 2>&1; then ok "launchd job loaded"; else fail "launchd job not installed"; PROBLEMS=$((PROBLEMS+1)); fi
else
  CCA_PORT="$PORT" "$REPO/scripts/install-agent.sh" | sed 's/^/  /'
fi

# The agent builds the menu bar icon itself each time it starts, so this step only reports.
step "9b. Menu bar icon (status, sign in again, restart)"
MB_LABEL="com.claudecodeanywhere.menubar"
if [ $CHECK -eq 1 ]; then
  if launchctl print "gui/$UID_NUM/$MB_LABEL" >/dev/null 2>&1; then ok "menu bar icon is running"; else warn "menu bar icon is not running (the agent installs it when it starts; see agent.log)"; fi
else
  for i in $(seq 1 60); do launchctl print "gui/$UID_NUM/$MB_LABEL" >/dev/null 2>&1 && break; sleep 1; done
  if launchctl print "gui/$UID_NUM/$MB_LABEL" >/dev/null 2>&1; then ok "menu bar icon is running; look for the CCA icon at the top right of the screen"
  else warn "the menu bar icon did not start within a minute. Run scripts/install-menubar.sh to see why. CCA works without it."; fi
fi

# ---------------------------------------------------------------- Remote Control check + result
# Wait for the Orchestrator to come up, or for the agent to say why it cannot.
wait_for_orchestrator() { # prints: up | rc-needed | no-login | other | down
  local i s r
  for i in $(seq 1 "${1:-45}"); do
    s=$(curl -sf --max-time 5 "http://127.0.0.1:$PORT/api/status" 2>/dev/null || true)
    if [ -n "$s" ]; then
      r=$(node -e 'const s=JSON.parse(process.argv[1]); if (s.orchestrator && s.orchestrator.link) console.log("up"); else if (s.warnings.some(w=>/Remote Control has not been enabled/.test(w))) console.log("rc-needed"); else if (s.login && s.login.loggedIn === false) console.log("no-login"); else console.log("")' "$s" 2>/dev/null || true)
      [ -n "$r" ] && { echo "$r"; return; }
    fi
    sleep 1
  done
  [ -n "$s" ] && echo other || echo down
}
if [ $CHECK -eq 0 ]; then
  step "10. Remote Control acceptance (functional check)"
  RC_MANUAL="run 'claude remote-control' once in a terminal, answer y, press Ctrl-C when it says Connected, then: launchctl kickstart -k gui/$UID_NUM/com.claudecodeanywhere.agent"
  R=$(wait_for_orchestrator 45)
  if [ "$R" = "rc-needed" ]; then
    if [ $YES -eq 1 ]; then fail "Remote Control not yet accepted: $RC_MANUAL"; PROBLEMS=$((PROBLEMS+1))
    else
      rc_accept_interactive
      launchctl kickstart -k "gui/$UID_NUM/com.claudecodeanywhere.agent"
      R=$(wait_for_orchestrator 60)
      if [ "$R" = "up" ]; then ok "Remote Control accepted; Orchestrator is up"
      elif [ "$R" = "rc-needed" ]; then fail "Remote Control is still not accepted: $RC_MANUAL"; PROBLEMS=$((PROBLEMS+1))
      else warn "the Orchestrator has not appeared yet; check ~/Library/Logs/ClaudeCodeAnywhere/agent.log"; fi
    fi
  elif [ "$R" = "up" ]; then ok "Remote Control works; Orchestrator is up"
  elif [ "$R" = "no-login" ]; then
    fail "not checked: Claude Code is not logged in (step 4), so the Orchestrator cannot start."
    echo "    Run 'claude auth login', then run ./install.sh again. A new Mac will also need the one-time"
    echo "    Remote Control acceptance, and the installer walks through it on that second run."
    [[ "$LOGIN" == yes* ]] && PROBLEMS=$((PROBLEMS+1))
  elif [ "$R" = "down" ]; then fail "not checked: the agent is not answering on port $PORT"
  else
    warn "the Orchestrator did not come up within 45 seconds, and the agent has not reported why yet."
    echo "    Check: curl -s http://127.0.0.1:$PORT/api/status   and   ~/Library/Logs/ClaudeCodeAnywhere/agent.err.log"
    echo "    If the status warns that Remote Control has not been enabled: $RC_MANUAL"
  fi
fi

step "Result"
STATUS=$(curl -sf --max-time 5 "http://127.0.0.1:$PORT/api/status" 2>/dev/null || true)
if [ -z "$STATUS" ]; then
  fail "the agent is not answering on port $PORT (see ~/Library/Logs/ClaudeCodeAnywhere/agent.err.log)"; PROBLEMS=$((PROBLEMS+1))
else
  node -e '
    const s=JSON.parse(process.argv[1]);
    const ok=(m)=>console.log("  \x1b[32m✔\x1b[0m "+m), warn=(m)=>console.log("  \x1b[33m!\x1b[0m "+m);
    ok("agent "+s.agentVersion+" on "+s.machine+", Claude Code "+(s.claudeVersion||"?"));
    for (const w of s.warnings) warn(w);
    if (s.orchestrator && s.orchestrator.link) { ok("Orchestrator: "+s.orchestrator.name); console.log("\n  Open it from any device:\n  "+s.orchestrator.link+"\n"); }
    else if (s.warnings.length || (s.login && s.login.loggedIn === false)) console.log("\n  The Orchestrator has not started. Fix the items marked above; the agent retries on its own and the Orchestrator\n  then appears in your claude.ai session list as \"CCA Orchestrator ("+s.machine+")\".\n");
    else console.log("\n  The Orchestrator is starting; it appears in your claude.ai session list within a minute as \"CCA Orchestrator ("+s.machine+")\".\n");
  ' "$STATUS"
fi
if [ $PROBLEMS -gt 0 ]; then echo "  $PROBLEMS problem(s) above need attention."; exit 1; fi
exit 0
