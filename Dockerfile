FROM ghcr.io/astral-sh/uv:0.11.6-python3.13-trixie

ARG HERMES_REF=v1.0.6
ARG HERMES_WEBUI_REF=v0.52.544

ENV PYTHONUNBUFFERED=1 \
  PYTHONNOUSERSITE=1 \
  UV_PYTHON_INSTALL_DIR=/opt/uv-python \
  PLAYWRIGHT_BROWSERS_PATH=/opt/hermes/.playwright \
  HERMES_HOME=/data \
  PATH="/opt/hermes/.venv/bin:/data/.local/bin:${PATH}" \
  PYTHONPATH="/opt/hermes-railway:/opt/hermes:/opt/hermes-webui"

RUN apt-get update && \
  apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    docker-cli \
    ffmpeg \
    gcc \
    git \
    gosu \
    libffi-dev \
    openssh-client \
    procps \
    python3 \
    python3-dev \
    ripgrep \
    tini && \
  rm -rf /var/lib/apt/lists/*

RUN curl -fsSL https://deb.nodesource.com/setup_26.x -o /tmp/nodesource_setup.sh && \
    bash /tmp/nodesource_setup.sh && \
    rm -f /tmp/nodesource_setup.sh && \
    apt-get install -y --no-install-recommends nodejs && \
    node -v && npm -v && \
    rm -rf /var/lib/apt/lists/*

RUN useradd --system --uid 10000 --create-home --home-dir /home/hermes --shell /bin/bash hermes

WORKDIR /opt/hermes

RUN git init . && \
  git remote add origin https://github.com/NousResearch/hermes-agent.git && \
  (git fetch --depth 1 origin "refs/tags/${HERMES_REF}:refs/tags/${HERMES_REF}" || git fetch --depth 1 origin "${HERMES_REF}") && \
  git checkout --detach FETCH_HEAD

ENV npm_config_install_links=false

# From v1.0 the workspace installs with pnpm ONLY: package.json carries a
# `preinstall` guard that reads the pin from pm/lock.json and exits unless the
# user agent is exactly `pnpm/<pin>` (npm fails with that message, not EBADENGINE).
# PNPM_VERSION is that pin, so the two move together with HERMES_REF.
ARG PNPM_VERSION=12.15.0

# pnpm comes from npm, NOT corepack: Node 26 no longer ships corepack (verified on
# this deployment, Node 26.15.1). The global install runs from /tmp so the repo's
# cwd preinstall guard cannot fire.
#
# Playwright is NOT a root dependency at v1.0.6 — it arrives via @playwright/test
# inside the workspace packages, so `pnpm exec playwright` at the root dies with
# "Command playwright not found" (the exact first failure of this build). It must
# be resolved through a package that owns it; @hermes/root-tests is used here and
# verified locally: `pnpm --filter @hermes/root-tests exec playwright --version`
# -> 1.65.0, and the browser install downloads chromium-headless-shell cleanly.
RUN cd /tmp && npm install -g pnpm@${PNPM_VERSION} && cd /opt/hermes && \
  pnpm install --frozen-lockfile && \
  pnpm --filter @hermes/root-tests exec playwright install --with-deps chromium --only-shell && \
  pnpm store prune

# Build the venv on Python 3.14. Upstream now supports ONLY 3.14, so every core
# dependency is gated `; python_version >= '3.14'`; on a 3.13 venv NONE of them
# install (`uv pip compile --python-version 3.13` resolves to zero packages),
# silently dropping openai, ruamel.yaml, jinja2, rich and ~30 more. 3.14 is also
# the interpreter Hermes's own PM builds its managed-dependency env with, so the
# runtime deps agree. The sitecustomize ABI guard is hardened in lockstep: it
# now keeps THIS venv's site-packages on sys.path even when the managed env's
# tag matches, so the /data env (which has no PyYAML) can no longer shadow
# `import yaml` at startup. The explicit snowballstemmer install that used to
# follow this line is gone — on 3.14 it arrives via the gated dependency set
# like every other core package.
RUN uv venv --python 3.14 && \
  uv pip install --no-cache-dir -e ".[all,messaging]"

RUN chmod -R a+rX /opt/hermes
# /opt/uv-python only exists when uv downloads a managed Python; skip the chmod
# when the base image's interpreter is used instead.
RUN if [ -d /opt/uv-python ]; then chmod -R a+rX /opt/uv-python; fi

# Hermes WebUI: pure Python (stdlib + pyyaml) + vanilla JS, served from /opt/hermes-webui
WORKDIR /opt/hermes-webui

RUN git init . && \
  git remote add origin https://github.com/nesquena/hermes-webui.git && \
  (git fetch --depth 1 origin "refs/tags/${HERMES_WEBUI_REF}:refs/tags/${HERMES_WEBUI_REF}" || git fetch --depth 1 origin "${HERMES_WEBUI_REF}") && \
  git checkout --detach FETCH_HEAD && \
  uv pip install --python /opt/hermes/.venv/bin/python --no-cache-dir -r requirements.txt && \
  chmod -R a+rX /opt/hermes-webui

# Wrapper extras: small Starlette app that exposes /tui (in-browser xterm with
# OAuth shortcut buttons for `hermes auth add` device-code flows plus a free-
# form `/bin/bash` pane) and reverse-proxies everything else to hermes-webui on
# loopback (HERMES_WEBUI_HOST / HERMES_WEBUI_PORT; default 127.0.0.1:9120).
# starlette/uvicorn/httpx may already be transitive Hermes
# deps, but install explicitly to pin.
RUN uv pip install --python /opt/hermes/.venv/bin/python --no-cache-dir \
  ptyprocess httpx websockets starlette uvicorn

# Bake the Webapp bundle (verified required 2026-12-27). `apps/desktop/dist-webapp`
# is gitignored and lands in /opt, so it is container-local: without this step a
# redeploy leaves the gateway reporting "The Webapp is not built" and nothing
# rebuilds it automatically (the listener serves a bundle the moment it appears,
# but never builds one). 45 MB of static assets is the price of the Webapp
# surviving a deploy. HERMES_HOME is redirected so the build cannot write into
# the real /data volume at image-build time.
RUN HERMES_HOME=/tmp/hermes-build /opt/hermes/.venv/bin/hermes webapp --build-only && \
  test -f /opt/hermes/apps/desktop/dist-webapp/index.html && \
  chmod -R a+rX /opt/hermes/apps/desktop/dist-webapp && \
  rm -rf /tmp/hermes-build

WORKDIR /opt/hermes-railway

COPY admin ./admin
COPY skills ./skills
COPY profiles ./profiles
COPY plugins ./plugins
COPY entrypoint.sh ./entrypoint.sh

# Runtime patch layer. Baked into the image (not left to the container's writable
# overlay, which is wiped on every redeploy) so it survives deploys. It is
# auto-imported because /opt/hermes-railway is first on PYTHONPATH.
#
# The manifest assert (2026-12-26): overlay/MANIFEST.sha256 declares the one
# fingerprint this layer is allowed to ship. A rebuilt image used to install
# whatever `overlay/` happened to contain — on 2026-12-26 the repo copy was two
# days behind the volume copy and was missing the PATH sanity guard entirely,
# with nothing reporting it. Failing HERE, at build time, turns that silent
# revert into a failed deploy: the running container is untouched and the old
# image keeps serving. Never move this check into entrypoint.sh — a mismatch at
# boot is an outage on restart, not a rejected build.
#
# When you intentionally change the patch layer: update sitecustomize.py AND
# regenerate the manifest in the same commit
#   sha256sum sitecustomize.py > MANIFEST.sha256   # then prefix the two spaces
COPY overlay /tmp/overlay
RUN cd /tmp/overlay \
 && sha256sum -c MANIFEST.sha256 \
 && cp sitecustomize.py /opt/hermes-railway/sitecustomize.py \
 && rm -rf /tmp/overlay

# Owned by `hermes` so `git fetch`/`hermes update` from the Web TUI do not trip
# "detected dubious ownership" (repos owned by root, commands run as hermes).
RUN chmod +x /opt/hermes-railway/entrypoint.sh && \
  mkdir -p /data && \
  chmod +x /opt/hermes-railway/profiles/default/scripts/merge-local.sh 2>/dev/null || true && \
  chown -R hermes:hermes \
    /opt/hermes \
    /opt/hermes-webui \
    /data \
    /opt/hermes-railway && \
  git config --system --add safe.directory /opt/hermes && \
  git config --system --add safe.directory /opt/hermes-webui

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=10s --start-period=90s --retries=3 \
  CMD curl -f "http://localhost:${PORT:-8080}/health" || exit 1

ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/opt/hermes-railway/entrypoint.sh"]