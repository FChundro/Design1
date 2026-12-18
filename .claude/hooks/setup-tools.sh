#!/bin/bash
# Installs and starts the optional tools used in Claude Code on the web sessions:
# OmniRoute (AI router), Headroom (context-compression proxy) and claude-mem
# (persistent memory plugin). Launched in the background by session-start.sh;
# every step is idempotent and a failure in one tool does not stop the others.
# Log: ~/.cache/claude-session-tools.log
set -uo pipefail

# The session-start hook can fire more than once (startup, resume, compact);
# two runs at once race on the same npm and pip installs and corrupt them.
# flock -o keeps the lock in the flock process only, so the daemons started
# below do not inherit it and block later runs. A second run exits quietly.
if [ -z "${SETUP_TOOLS_LOCKED:-}" ]; then
  mkdir -p "$HOME/.cache"
  SETUP_TOOLS_LOCKED=1 exec flock -n -o -E 0 "$HOME/.cache/claude-session-tools.lock" bash "$0" "$@"
fi

# The image's /usr/local/bin ships an older Node; these tools need Node 22.
export PATH="/opt/node22/bin:$HOME/.npm-global/bin:$HOME/.local/bin:$HOME/.bun/bin:$PATH"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
pip_install() {
  python3 -m pip install --quiet --disable-pip-version-check --root-user-action=ignore "$@"
}
running() { curl -fs -o /dev/null --max-time 3 "$1"; }
start_bg() {
  local name="$1"; shift
  nohup setsid "$@" < /dev/null > "$HOME/.cache/$name.log" 2>&1 &
}

setup_omniroute() {
  command -v omniroute >/dev/null || npm install -g omniroute || return 1
  local health=http://127.0.0.1:20128/api/health up=1
  if ! running "$health"; then
    # Loopback only: OmniRoute otherwise listens on 0.0.0.0 without an API key.
    OMNIROUTE_SERVER_HOST=127.0.0.1 start_bg omniroute omniroute --no-color
  fi
  # /api/health answers only once the app is up (about 7s after a start).
  for _ in $(seq 30); do running "$health" && { up=0; break; }; sleep 2; done
  [ "$up" = 0 ] || return 1
  # A fresh OmniRoute has no providers, so it cannot route anything. Connect
  # Gemini when the environment provides a key; the key is read from the
  # variable, never passed on the command line.
  if [ -n "${GEMINI_API_KEY:-}" ]; then
    if ! omniroute providers list --no-color 2>/dev/null | grep -qw gemini; then
      omniroute providers add gemini --credential-env GEMINI_API_KEY --yes
    fi
  fi
}

setup_headroom() {
  if ! python3 -m pip show headroom-ai >/dev/null 2>&1; then
    # Debian-packaged PyJWT, cryptography and PyYAML cannot be upgraded in place
    # by pip (no RECORD file), which aborts the headroom install; the Debian
    # cryptography also crashes when loaded with headroom's deps.
    pip_install --ignore-installed PyJWT cryptography PyYAML
    pip_install "headroom-ai[all]" || return 1
  fi
  command -v headroom >/dev/null || return 1
  if ! running http://127.0.0.1:8787/health; then
    # Headroom uploads anonymous session summaries by default; keep them local.
    HEADROOM_BEACON=off start_bg headroom-proxy headroom proxy --budget 10 --budget-period daily
    for _ in $(seq 20); do running http://127.0.0.1:8787/health && return 0; sleep 2; done
    return 1
  fi
}

setup_claude_mem() {
  local market="$HOME/.claude/plugins/marketplaces/thedotmack"
  if [ ! -d "$market/node_modules" ]; then
    npx -y claude-mem install --provider claude --ide claude-code --no-auto-start
  fi
  # The npm installer omits .claude-plugin/marketplace.json, so Claude Code fails
  # to load the plugin ("cache-miss"); refresh the marketplace from GitHub, then
  # repair restores the runtime dependencies the refresh removes.
  if [ ! -f "$market/.claude-plugin/marketplace.json" ]; then
    claude plugin marketplace update thedotmack
    npx -y claude-mem repair
  fi
  rm -f "$HOME/.claude-mem/last-install-error.json"
  if ! running http://127.0.0.1:37700/; then
    npx -y claude-mem start
  fi
  # The worker can lose a startup race at boot and leave a diagnostic
  # CAPTURE_BROKEN marker; clear it once the worker is reachable.
  for _ in $(seq 15); do running http://127.0.0.1:37700/ && break; sleep 2; done
  running http://127.0.0.1:37700/ || return 1
  rm -f "$HOME/.claude-mem/CAPTURE_BROKEN"
}

setup_dsh() {
  # DeepSeek Harness CLI; it reads DEEPSEEK_API_KEY from the environment.
  # Only prereleases are published, which a bare install never matches, so
  # install by tag. It requires Node 24, so run it with Node 24 when present.
  local pkg="$HOME/.npm-global/lib/node_modules/@deepseek-ai/dsh"
  [ -d "$pkg" ] || npm install -g @deepseek-ai/dsh@latest || return 1
  if [ -x /opt/node24/bin/node ]; then
    rm -f "$HOME/.npm-global/bin/dsh"
    printf '#!/bin/sh\nexec /opt/node24/bin/node %s/lib/bin.js "$@"\n' "$pkg" > "$HOME/.npm-global/bin/dsh"
    chmod +x "$HOME/.npm-global/bin/dsh"
  fi
  dsh --version >/dev/null
}

setup_claude_webkit() {
  # Make the claude-webkit skills available in every session. Its CLAUDE.md is
  # deliberately not installed: it would start the landing-page interview.
  local dir="$HOME/claude-webkit"
  [ -d "$dir/.git" ] || git clone --depth 1 https://github.com/Hainrixz/claude-webkit.git "$dir"
  mkdir -p "$HOME/.claude/skills"
  for skill in "$dir"/.claude/skills/*/; do
    ln -sfn "${skill%/}" "$HOME/.claude/skills/$(basename "$skill")"
  done
}

setup_ui_ux_pro_max() {
  # claude-webkit ships an older ui-ux-pro-max; replace it with this pinned
  # release and its companion design skills. Runs after setup_claude_webkit.
  local dir="$HOME/ui-ux-pro-max-skill"
  local rev=a38d04c3d5c298c851dbe5e6ee1965ee3de42cb5 # v2.15.0
  if [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" != "$rev" ]; then
    rm -rf "$dir"
    git init -q "$dir"
    git -C "$dir" fetch -q --depth 1 https://github.com/nextlevelbuilder/ui-ux-pro-max-skill.git "$rev" || return 1
    git -C "$dir" checkout -q FETCH_HEAD
  fi
  mkdir -p "$HOME/.claude/skills"
  for skill in ui-ux-pro-max banner-design brand design design-system slides ui-styling; do
    rm -rf "$HOME/.claude/skills/$skill"
    ln -s "$dir/.claude/skills/$skill" "$HOME/.claude/skills/$skill"
  done
}

setup_gstack() {
  local dir="$HOME/.claude/skills/gstack"
  [ -d "$dir/.git" ] || git clone --single-branch --depth 1 https://github.com/garrytan/gstack.git "$dir"
  [ -x "$dir/browse/dist/browse" ] || (cd "$dir" && ./setup < /dev/null)
  # gstack downloads its own headless Chromium from cdn.playwright.dev, which the
  # network policy may block. If it is missing, alias the image's preinstalled
  # headless shell under the build number gstack's Playwright looks for.
  local want have
  want=$(cd "$dir" && bunx playwright install --dry-run chromium-headless-shell 2>/dev/null \
    | grep -oE 'chromium_headless_shell-[0-9]+' | head -1)
  have=$(ls -d /opt/pw-browsers/chromium_headless_shell-* 2>/dev/null | head -1)
  if [ -n "$want" ] && [ -n "$have" ] && [ ! -e "/opt/pw-browsers/$want" ]; then
    local target="/opt/pw-browsers/$want/chrome-headless-shell-linux64"
    mkdir -p "$target"
    for f in "$have"/chrome-linux/*; do ln -sfn "$f" "$target/"; done
    ln -sfn "$have/chrome-linux/headless_shell" "$target/chrome-headless-shell"
    touch "/opt/pw-browsers/$want/INSTALLATION_COMPLETE" "/opt/pw-browsers/$want/DEPENDENCIES_VALIDATED"
  fi
  # The gstack README's install step adds this section to the user CLAUDE.md.
  if ! grep -q '^## gstack' "$HOME/.claude/CLAUDE.md" 2>/dev/null; then
    cat >> "$HOME/.claude/CLAUDE.md" << 'EOF'

## gstack
Use the /browse skill from gstack for all web browsing. Never use mcp__claude-in-chrome__* tools.
Available gstack skills: /office-hours, /plan-ceo-review, /plan-eng-review, /plan-design-review, /design-consultation, /design-shotgun, /design-html, /review, /deslop-shared-libs, /test-audit, /ship, /land-and-deploy, /canary, /benchmark, /browse, /connect-chrome, /qa, /qa-only, /design-review, /scrape, /setup-browser-cookies, /setup-deploy, /setup-gbrain, /retro, /investigate, /document-release, /document-generate, /codex, /cso, /autoplan, /plan-devex-review, /devex-review, /careful, /freeze, /guard, /unfreeze, /gstack-upgrade, /learn.
EOF
  fi
}

mkdir -p "$HOME/.cache"
for tool in omniroute headroom claude_mem dsh claude_webkit ui_ux_pro_max gstack; do
  log "setting up $tool"
  if "setup_$tool"; then log "$tool ready"; else log "WARNING: $tool setup failed"; fi
done
