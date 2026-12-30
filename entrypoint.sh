#!/bin/bash
set -euo pipefail

export HERMES_HOME="${HERMES_HOME:-/data}"
export PORT="${PORT:-8080}"
export PATH="/opt/hermes/.venv/bin:/data/.local/bin:${PATH}"
export PYTHONPATH="/opt/hermes-railway:/opt/hermes-webui:/opt/hermes:${PYTHONPATH:-}"

# Always run Python from the image's venv. Bare python3 can resolve to the base
# image's /usr/local/bin/python3, which doesn't have uvicorn and friends.
HERMES_PY="/opt/hermes/.venv/bin/python"

# Point the hermes user's $HOME at the persistent /data volume. Railway only
# allows one volume per service, so anything that lands outside /data is wiped
# on redeploy. Without this, the agent's chat workspace defaults to
# $HOME/workspace = /home/hermes/workspace, and subprocess tools (git, ssh,
# gh, npm, Playwright auth state) cache under /home/hermes — both ephemeral.
export HOME="${HERMES_HOME}/home"

ADMIN_PASSWORD_FILE="${HERMES_HOME}/admin.password"

mkdir -p \
  "${HERMES_HOME}/.hermes" \
  "${HERMES_HOME}/.hermes/webui" \
  "${HERMES_HOME}/cron" \
  "${HERMES_HOME}/home" \
  "${HERMES_HOME}/home/workspace" \
  "${HERMES_HOME}/workspace" \
  "${HERMES_HOME}/workspace/triage/inbox" \
  "${HERMES_HOME}/workspace/triage/task_requests/consumed" \
  "${HERMES_HOME}/workspace/triage/resolved" \
  "${HERMES_HOME}/hooks" \
  "${HERMES_HOME}/logs" \
  "${HERMES_HOME}/memories" \
  "${HERMES_HOME}/plans" \
  "${HERMES_HOME}/sessions" \
  "${HERMES_HOME}/skills" \
  "${HERMES_HOME}/skins"

# Seed workspace files on first boot. Never overwrite existing files —
# the operator's live data (clients.yaml, profiles.yaml) takes priority.
SEEDS_DIR="/opt/hermes-railway/profiles/default/seeds"
if [ -d "${SEEDS_DIR}" ]; then
  # clients.yaml
  if [ ! -f "${HERMES_HOME}/workspace/clients.yaml" ] && [ -f "${SEEDS_DIR}/clients.yaml" ]; then
    cp "${SEEDS_DIR}/clients.yaml" "${HERMES_HOME}/workspace/clients.yaml"
    echo "Seeded: workspace/clients.yaml"
  fi
  # profiles.yaml
  if [ ! -f "${HERMES_HOME}/workspace/profiles.yaml" ] && [ -f "${SEEDS_DIR}/profiles.yaml" ]; then
    cp "${SEEDS_DIR}/profiles.yaml" "${HERMES_HOME}/workspace/profiles.yaml"
    echo "Seeded: workspace/profiles.yaml"
  fi
  # .task-format.md
  if [ ! -f "${HERMES_HOME}/workspace/triage/.task-format.md" ] && [ -f "${SEEDS_DIR}/triage/.task-format.md" ]; then
    cp "${SEEDS_DIR}/triage/.task-format.md" "${HERMES_HOME}/workspace/triage/.task-format.md"
    echo "Seeded: workspace/triage/.task-format.md"
  fi
fi

if [ "$(id -u)" = "0" ]; then
  # Update /etc/passwd so anything that reads home from passwd (gosu, getent,
  # Python's pwd module) agrees with $HOME. Harmless if already set.
  usermod -d "${HOME}" hermes 2>/dev/null || true
  chown -R hermes:hermes "${HERMES_HOME}" 2>/dev/null || true
fi

# Do NOT pre-seed .env or config.yaml — hermes-webui's first-run wizard creates
# them when the user picks a provider and enters an API key. Pre-seeding from
# /opt/hermes/cli-config.yaml.example sets model.default and makes the WebUI
# think provider_configured=true, which skips the wizard entirely.

# One-shot rescue for users upgrading from earlier image versions that pre-seeded
# config.yaml: that pattern caused hermes-webui to persist onboarding_completed=true
# in /data/.hermes/webui/settings.json. Without resetting it, the wizard stays
# hidden even after we drop the seeding. Skip the reset when the user has a
# legitimate setup — either an .env (API-key providers) OR an OAuth credential
# in auth.json paired with model.provider in config.yaml (Codex/Nous flows).
WEBUI_SETTINGS="${HERMES_HOME}/.hermes/webui/settings.json"
if [ -f "${WEBUI_SETTINGS}" ] && [ ! -f "${HERMES_HOME}/.env" ]; then
  "${HERMES_PY}" - <<PY || true
import json, pathlib
import yaml

p = pathlib.Path("${WEBUI_SETTINGS}")
try:
    s = json.loads(p.read_text())
except Exception:
    raise SystemExit(0)
if not s.get("onboarding_completed"):
    raise SystemExit(0)

# OAuth-configured? Skip the reset.
auth_p = pathlib.Path("${HERMES_HOME}/auth.json")
cfg_p = pathlib.Path("${HERMES_HOME}/config.yaml")
oauth_ok = False
try:
    if auth_p.exists() and cfg_p.exists():
        auth = json.loads(auth_p.read_text()) or {}
        providers = (auth.get("providers") or {}) if isinstance(auth.get("providers"), dict) else {}
        cfg = yaml.safe_load(cfg_p.read_text()) or {}
        mc = cfg.get("model") or {}
        prov = (mc.get("provider") or "").strip()
        if prov and prov in providers:
            oauth_ok = True
except Exception:
    pass

if oauth_ok:
    print("[entrypoint] keeping onboarding_completed=true (OAuth provider configured)")
    raise SystemExit(0)

s["onboarding_completed"] = False
p.write_text(json.dumps(s, indent=2))
print("[entrypoint] reset onboarding_completed (no .env, no OAuth)")
PY
fi

if [ ! -f "${HERMES_HOME}/SOUL.md" ] && [ -f "/opt/hermes/docker/SOUL.md" ]; then
  cp /opt/hermes/docker/SOUL.md "${HERMES_HOME}/SOUL.md"
fi

# Self-heal: hermes-webui caches its model catalog at this path for 24 hours.
# If config.yaml changed externally (e.g. user ran `hermes model` after first
# boot), the cache stays stale and /api/models returns active_provider=None
# until the cache TTL expires. Wipe at boot so the catalog rebuilds fresh
# against the current config.yaml + auth.json.
rm -f "${HERMES_HOME}/.hermes/webui/models_cache.json" 2>/dev/null || true

# Self-heal: when auth.json has an OAuth credential but config.yaml lacks
# model.provider (or is missing entirely), the agent fails to determine
# credentials. The Hermes CLI's `hermes model` picker doesn't always set
# model.provider when an OAuth-already-authenticated provider is selected,
# AND `hermes auth add <provider>` doesn't write config.yaml at all.
# This normalizes the state at boot so users don't hit
# "No LLM provider configured" after running either flow.
if [ -f "${HERMES_HOME}/auth.json" ]; then
  "${HERMES_PY}" - <<PY || true
import json, sys, pathlib
import yaml
auth_p = pathlib.Path("${HERMES_HOME}/auth.json")
cfg_p = pathlib.Path("${HERMES_HOME}/config.yaml")

PROVIDER_BASE = {
    "openai-codex": "https://chatgpt.com/backend-api/codex",
    "nous": "https://inference-api.nousresearch.com/v1",
}
PROVIDER_DEFAULT_MODEL = {
    "openai-codex": "gpt-5.5",
    "nous": "Hermes-3-Llama-3.1-70B-FP8",
}

try:
    auth = json.loads(auth_p.read_text())
except Exception:
    sys.exit(0)

providers = (auth or {}).get("providers", {})
authed = [p for p in providers.keys() if p in PROVIDER_BASE]
if not authed:
    sys.exit(0)

if cfg_p.exists():
    try:
        cfg = yaml.safe_load(cfg_p.read_text()) or {}
    except Exception:
        cfg = {}
else:
    cfg = {}

model_cfg = cfg.get("model")
if not isinstance(model_cfg, dict):
    model_cfg = {}
if model_cfg.get("provider"):
    sys.exit(0)

chosen = authed[0]
model_cfg["provider"] = chosen
if not model_cfg.get("base_url"):
    model_cfg["base_url"] = PROVIDER_BASE[chosen]
if not model_cfg.get("default") and chosen in PROVIDER_DEFAULT_MODEL:
    model_cfg["default"] = PROVIDER_DEFAULT_MODEL[chosen]
cfg["model"] = model_cfg
yaml.safe_dump(cfg, cfg_p.open("w"), sort_keys=False)
print(f"[entrypoint] wrote config.yaml: model.provider={chosen}, default={model_cfg.get('default')!r}")
PY
fi

# Self-heal: backfill stale `model: <other-provider>/<name>` and missing
# model_provider on existing webui sessions, so users don't hit "No LLM
# provider configured" when reopening sessions created before they configured
# the active provider.
SESSIONS_DIR="${HERMES_HOME}/.hermes/webui/sessions"
if [ -d "${SESSIONS_DIR}" ] && [ -f "${HERMES_HOME}/config.yaml" ]; then
  "${HERMES_PY}" - <<PY || true
import json, glob, os, pathlib
import yaml
cfg = yaml.safe_load(pathlib.Path("${HERMES_HOME}/config.yaml").read_text()) or {}
model_cfg = cfg.get("model") or {}
default_model = (model_cfg.get("default") or "").strip()
default_provider = (model_cfg.get("provider") or "").strip()
if not (default_model and default_provider):
    raise SystemExit(0)

patched = 0
for p in glob.glob("${SESSIONS_DIR}/*.json"):
    try:
        s = json.loads(open(p).read())
    except Exception:
        continue
    if not isinstance(s, dict):
        continue
    m = s.get("model") or ""
    needs_fix = (
        not s.get("model_provider")
        or ("/" in m and not m.startswith(default_provider + "/"))
    )
    if needs_fix:
        s["model"] = default_model
        s["model_provider"] = default_provider
        json.dump(s, open(p, "w"))
        patched += 1

idx_p = pathlib.Path("${SESSIONS_DIR}/_index.json")
if idx_p.exists():
    try:
        idx = json.loads(idx_p.read_text())
        idx_patched = 0
        for e in idx:
            if not isinstance(e, dict):
                continue
            m = e.get("model") or ""
            if not e.get("model_provider") or ("/" in m and not m.startswith(default_provider + "/")):
                e["model"] = default_model
                e["model_provider"] = default_provider
                idx_patched += 1
        idx_p.write_text(json.dumps(idx))
        print(f"[entrypoint] backfilled {patched} sessions, {idx_patched} index entries")
    except Exception:
        pass
PY
fi

# Sync bundled profiles into /data/ on every boot.
# Profile authors update config.yaml, AGENTS.md, and SOUL.md in the repo;
# the entrypoint copies them to the persistent volume. Only non-secret files
# are synced — .env and credentials stay in Railway environment variables.
# The "default" profile syncs to HERMES_HOME itself (e.g. /data/config.yaml);
# named profiles sync to HERMES_HOME/profiles/<name>/.
if [ -d "/opt/hermes-railway/profiles" ]; then
  for profile_dir in /opt/hermes-railway/profiles/*/; do
    [ -d "${profile_dir}" ] || continue
    profile_name="$(basename "${profile_dir}")"
    [ "${profile_name}" = ".gitignore" ] && continue
    # `cp -Ru` (update): never overwrite a live file that is newer than the shipped
    # copy. /data/profiles/<name>/{SOUL,AGENTS,config}.md are edited in place and are the
    # source of truth; the repo copy is only a seed for a fresh volume.
    if [ "${profile_name}" = "default" ]; then
      cp -Ru "${profile_dir}"/* "${HERMES_HOME}/"
      echo "Synced profile: default (→ HERMES_HOME)"
    else
      mkdir -p "${HERMES_HOME}/profiles/${profile_name}"
      cp -Ru "${profile_dir}"/* "${HERMES_HOME}/profiles/${profile_name}/"
      echo "Synced profile: ${profile_name}"
    fi
  done
fi

if [ -d "/opt/hermes-railway/skills" ]; then
  for skill_dir in /opt/hermes-railway/skills/*/; do
    [ -d "${skill_dir}" ] || continue
    skill_name="$(basename "${skill_dir}")"
    mkdir -p "${HERMES_HOME}/skills/${skill_name}"
    # Non-destructive merge: update shipped skills only when the shipped copy is
    # newer. Never delete operator-authored skills living in the same category
    # directory — the old `rm -rf` here wiped them on every redeploy.
    cp -Ru "${skill_dir}"/* "${HERMES_HOME}/skills/${skill_name}/" 2>/dev/null || true
    echo "Synced Railway skill: ${skill_name} (merge)"
  done
fi

# Sync plugins — memory providers, tools, integrations.
# Plugins live at the Hermes root level (/data/plugins/) and are
# shared across all profiles. Partner-specific plugins go in
# /data/local/plugins/ — never overwritten.
if [ -d "/opt/hermes-railway/plugins" ]; then
  for plugin_dir in /opt/hermes-railway/plugins/*/; do
    [ -d "${plugin_dir}" ] || continue
    plugin_name="$(basename "${plugin_dir}")"
    mkdir -p "${HERMES_HOME}/plugins/${plugin_name}"
    cp -R "${plugin_dir}"/* "${HERMES_HOME}/plugins/${plugin_name}/"
    echo "Synced plugin: ${plugin_name}"
  done
fi

# Apply partner's /data/local/ overrides on top of distribution files.
# /data/local/ is NEVER in the git repo — partner-owned, survives redeploys.
if [ -f "${HERMES_HOME}/scripts/merge-local.sh" ]; then
  bash "${HERMES_HOME}/scripts/merge-local.sh"
fi

if [ -z "${ADMIN_PASSWORD:-}" ]; then
  if [ -f "${ADMIN_PASSWORD_FILE}" ]; then
    ADMIN_PASSWORD="$(tr -d '\n' < "${ADMIN_PASSWORD_FILE}")"
  else
    ADMIN_PASSWORD="$(python - <<'PY'
import secrets
print(secrets.token_urlsafe(24))
PY
)"
    printf '%s\n' "${ADMIN_PASSWORD}" > "${ADMIN_PASSWORD_FILE}"
    chmod 600 "${ADMIN_PASSWORD_FILE}" 2>/dev/null || true
  fi
  echo ""
  echo "Hermes WebUI password was generated automatically."
  echo "Password: ${ADMIN_PASSWORD}"
  echo ""
fi
export ADMIN_PASSWORD

# hermes-webui listens on loopback (default 127.0.0.1:9120) so upstream
# `hermes dashboard` (default 9119) can bind when run manually from `/tui`.
# Our Starlette wrapper still serves the public listener on $PORT.
export HERMES_WEBUI_PASSWORD="${ADMIN_PASSWORD}"
export HERMES_WEBUI_HOST="${HERMES_WEBUI_HOST:-127.0.0.1}"
export HERMES_WEBUI_PORT="${HERMES_WEBUI_PORT:-9120}"
# Upstream Hermes CLI: `hermes dashboard` reads these defaults (Docker/docs also use them).
# Keep loopback in Railway builds — exposure is via Uvicorn on $PORT plus /hermes-dashboard proxy.
export HERMES_DASHBOARD_HOST="${HERMES_DASHBOARD_HOST:-127.0.0.1}"
export HERMES_DASHBOARD_PORT="${HERMES_DASHBOARD_PORT:-9119}"
export HERMES_WEBUI_STATE_DIR="${HERMES_HOME}/.hermes/webui"
# Point hermes-webui at our Hermes Agent install so agent features work
export HERMES_WEBUI_AGENT_DIR="/opt/hermes"

# Optional native SSO (OIDC) for hermes-webui — e.g. a "Sign in with Google"
# button on /login. Values live on the PERSISTENT volume, never in git: an OIDC
# client secret committed here would be a leak. When the file is present it
# supplies HERMES_WEBUI_OIDC_{ISSUER,CLIENT_ID,CLIENT_SECRET,REDIRECT_URI,
# ALLOW_CLAIM,ALLOW_VALUES}; hermes-webui reads those env vars with priority over
# config.yaml. Absent = OIDC stays disabled and /login stays password-only.
#
# NOTE: only write the file once EVERY value (client secret included) is set —
# hermes-webui treats issuer+client_id+allow_claim+allow_values as "enabled", so
# a partial file would show the button and then fail at the token exchange.
OIDC_ENV_FILE="${HERMES_HOME}/.hermes/webui/oidc.env"
if [ -f "${OIDC_ENV_FILE}" ]; then
  set -a
  # shellcheck disable=SC1090
  . "${OIDC_ENV_FILE}"
  set +a
  echo "[entrypoint] Loaded WebUI OIDC configuration from ${OIDC_ENV_FILE}"
fi

# Optional: auto-start the messaging gateway daemon (Telegram/Discord/Slack/email).
# Default off — users typically configure channel tokens via the WebUI Settings
# panel first, then redeploy with START_GATEWAY=true.
if [ "${START_GATEWAY:-false}" = "true" ]; then
  GATEWAY_LOG="${HERMES_HOME}/logs/gateway.log"
  GATEWAY_PID_FILE="${HERMES_HOME}/gateway.pid"
  echo "Starting Hermes messaging gateway in background..."
  printf '\n--- Starting Hermes gateway %s ---\n' "$(date)" >> "${GATEWAY_LOG}"
  if [ "$(id -u)" = "0" ]; then
    setsid gosu hermes /opt/hermes/.venv/bin/hermes gateway run --replace \
      >> "${GATEWAY_LOG}" 2>&1 < /dev/null &
  else
    setsid /opt/hermes/.venv/bin/hermes gateway run --replace \
      >> "${GATEWAY_LOG}" 2>&1 < /dev/null &
  fi
  echo $! > "${GATEWAY_PID_FILE}"
  echo "Gateway PID: $(cat "${GATEWAY_PID_FILE}") (logs at ${GATEWAY_LOG})"

  # Arm the gateway supervisor HERE, not only from the gateway itself.
  # sitecustomize spawns it when a gateway reaches startup, which means a gateway
  # that dies BEFORE startup never arms its own rescuer: the launch above is a
  # single attempt with no retry, so one transient failure (observed 2026-12-29:
  # "install state is not writable" on the freshly rebuilt install tree) leaves
  # every messaging profile dark and cron stopped while the container still
  # reports healthy. The supervisor self-guards on a lockfile, so a later
  # sitecustomize spawn is a harmless no-op.
  #
  # Clear a lock directory left behind by the PREVIOUS container first. The lock
  # is mkdir-based and its removal rides an EXIT trap a SIGKILL never runs, so at
  # boot it is only ~a minute old — the supervisor's `find -mmin +2` staleness test
  # calls it fresh and the freshly armed instance exits 0 with no log line, leaving
  # the gateway unguarded while the entrypoint reports it armed. Safe by
  # construction: no supervisor can be alive while the entrypoint is running.
  rm -rf "${HERMES_HOME}/.gateway_supervisor.lock"
  if [ -f "${HERMES_HOME}/scripts/gateway-supervisor.sh" ]; then
    # Same identity as the gateway itself: as root the supervisor would respawn
    # the gateway as root and leave root-owned files across the volume.
    if [ "$(id -u)" = "0" ]; then
      setsid gosu hermes /bin/bash "${HERMES_HOME}/scripts/gateway-supervisor.sh" \
        > /dev/null 2>&1 < /dev/null &
    else
      setsid /bin/bash "${HERMES_HOME}/scripts/gateway-supervisor.sh" \
        > /dev/null 2>&1 < /dev/null &
    fi
    echo "[entrypoint] gateway supervisor armed at boot (${HERMES_HOME}/scripts/gateway-supervisor.sh)"
  else
    echo "[entrypoint] WARNING: gateway-supervisor.sh not found — a failed gateway launch will NOT self-heal"
  fi
fi

WEBUI_LOG="${HERMES_HOME}/logs/webui.log"
WEBUI_PID_FILE="${HERMES_HOME}/.hermes/webui/server.pid"
mkdir -p "$(dirname "${WEBUI_PID_FILE}")"

# Respawn watchdog: keeps hermes-webui alive. Lets /tui's OAuth flow kill it
# after a successful auth/model command so the user gets a fresh process (with
# refreshed catalog/session cache) without needing a full container restart.
# Don't use setsid — it detaches the child so `wait $!` can't track it,
# turning the loop into a tight respawn that breaks within a few iterations.
start_webui_watchdog() {
  local AS_USER=$1
  set +e
  while true; do
    printf '\n--- Starting Hermes WebUI on %s:%s %s ---\n' "${HERMES_WEBUI_HOST}" "${HERMES_WEBUI_PORT}" "$(date)" >> "${WEBUI_LOG}"
    if [ -n "${AS_USER}" ]; then
      gosu "${AS_USER}" "${HERMES_PY}" /opt/hermes-webui/server.py >> "${WEBUI_LOG}" 2>&1 < /dev/null &
    else
      "${HERMES_PY}" /opt/hermes-webui/server.py >> "${WEBUI_LOG}" 2>&1 < /dev/null &
    fi
    local PID=$!
    echo "${PID}" > "${WEBUI_PID_FILE}"
    echo "Hermes WebUI PID: ${PID}  (logs at ${WEBUI_LOG})"
    wait "${PID}"
    local RC=$?
    echo "[entrypoint] Hermes WebUI (pid ${PID}) exited with code ${RC}; respawning in 2s" >> "${WEBUI_LOG}"
    rm -f "${WEBUI_PID_FILE}"
    # Wipe the catalog cache before respawning so the new process picks up
    # any config.yaml / auth.json changes that triggered the restart.
    rm -f "${HERMES_HOME}/.hermes/webui/models_cache.json" 2>/dev/null || true
    sleep 2
  done
}

# The community WebUI holds 127.0.0.1:9120 (HERMES_WEBUI_PORT), which is exactly the
# port the official first-party Webapp binds (`webapp.port` default 9120). Swapping
# the front-end therefore needs this process gone — and it must be gone for GOOD:
# the watchdog below respawns it within 2 s of any kill, so `pkill` alone can never
# free the port. Set HERMES_WEBUI_ENABLED=0 as a service variable to retire it; the
# default (1) keeps today's behaviour exactly.
WEBUI_ENABLED="${HERMES_WEBUI_ENABLED:-1}"

if [ "$(id -u)" = "0" ]; then
  chown -R hermes:hermes "${HERMES_HOME}" /opt/hermes-railway 2>/dev/null || true
  if [ "${WEBUI_ENABLED}" = "1" ]; then
    start_webui_watchdog hermes &
  else
    echo "[entrypoint] HERMES_WEBUI_ENABLED=0 — community WebUI NOT started; port ${HERMES_WEBUI_PORT} left free"
  fi
  exec gosu hermes "${HERMES_PY}" -m uvicorn admin.app:app --host 0.0.0.0 --port "${PORT}"
fi

if [ "${WEBUI_ENABLED}" = "1" ]; then
  start_webui_watchdog "" &
else
  echo "[entrypoint] HERMES_WEBUI_ENABLED=0 — community WebUI NOT started; port ${HERMES_WEBUI_PORT} left free"
fi
exec "${HERMES_PY}" -m uvicorn admin.app:app --host 0.0.0.0 --port "${PORT}"
