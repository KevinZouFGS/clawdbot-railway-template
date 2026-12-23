# Build openclaw from source to avoid npm packaging gaps (some dist files are not shipped).
# Node 24: OpenClaw >= 2026.9.3 requires node >=24.16 <25 (package.json engines), and since
# 2026.12 it prints a SECURITY WARNING on every CLI call below its floor (node-version.mjs
# NODE_SECURITY_RELEASE_FLOORS): 24.24.0 for v2026.12.18. Upstream moved to trixie, this
# template stays on bookworm.
FROM node:24.24.0-bookworm@sha256:94e2ee3f505eff24c7ce2b866a6df9285f9652c42c9beefd1070ec3effc13e1f AS openclaw-build

# Dependencies needed for openclaw build
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    git \
    ca-certificates \
    curl \
    python3 \
    make \
    g++ \
  && rm -rf /var/lib/apt/lists/*

# Install Bun (openclaw build uses it)
RUN curl -fsSL https://bun.sh/install | bash
ENV PATH="/root/.bun/bin:${PATH}"

RUN corepack enable

WORKDIR /openclaw

# Pin to a known-good ref (tag/branch). Override in Railway template settings if needed.
# Using a released tag avoids build breakage when `main` temporarily references unpublished packages.
ARG OPENCLAW_GIT_REF=v2026.12.18
RUN git clone --depth 1 --branch "${OPENCLAW_GIT_REF}" https://github.com/openclaw/openclaw.git .

# Patch: relax version requirements for packages that may reference unpublished versions.
# Apply to all extension package.json files to handle workspace protocol (workspace:*).
RUN set -eux; \
  find ./extensions -name 'package.json' -type f | while read -r f; do \
    sed -i -E 's/"openclaw"[[:space:]]*:[[:space:]]*">=[^"]+"/"openclaw": "*"/g' "$f"; \
    sed -i -E 's/"openclaw"[[:space:]]*:[[:space:]]*"workspace:[^"]+"/"openclaw": "*"/g' "$f"; \
  done

RUN pnpm install --no-frozen-lockfile
ENV OPENCLAW_PREFER_PNPM=1
# ONE layer, as upstream's Dockerfile does: since 2026.9 the UI build retires the previous
# dist/control-ui by renaming it, and overlayfs refuses to rename a directory created in an
# earlier layer (EXDEV). The daffc4e build (2026-10-20) failed exactly there. `pnpm build`
# already includes ui:build in 10.5; the explicit ui steps keep older refs building.
RUN pnpm build && pnpm ui:install && pnpm ui:build
# The wrapper (below) and the template's server.js start `node /openclaw/dist/entry.js`.
# Fail the BUILD, not the deploy, if the build stops emitting it (the launcher accepts
# dist/entry.(m)js) or it is not the pinned release: a failed build leaves the running
# deployment untouched.
RUN test -f dist/entry.js && node dist/entry.js --version | tee /dev/stderr | grep -q "${OPENCLAW_GIT_REF#v}"


# Runtime image (same Node as the build: dist/ and every native module must match it).
FROM node:24.24.0-bookworm@sha256:94e2ee3f505eff24c7ce2b866a6df9285f9652c42c9beefd1070ec3effc13e1f
ENV NODE_ENV=production

RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates \
    tini \
    python3 \
    python3-venv \
    vim \
    git \
    tmux \
    libjemalloc2 \
    libgomp1 \
    libsqlite3-0 \
    libsqlite3-dev \
    acl \
    lsof \
    psmisc \
  && rm -rf /var/lib/apt/lists/*

# tmux keeps operator sessions across a dropped connection; libjemalloc2 is the gateway's
# allocator (/data/workspace/gateway-malloc.sh). A native module that must be rebuilt
# (better-sqlite3) uses the base image's gcc, make and python3.

# Install Claude Code CLI
RUN curl -fsSL https://claude.ai/install.sh | bash \
  && echo 'export PATH="$HOME/.local/bin:$PATH"' >> /root/.bashrc
ENV PATH="/root/.claude/bin:/root/.local/bin:${PATH}"

# `openclaw update` expects pnpm. Provide it in the runtime image.
RUN corepack enable && corepack prepare pnpm@10.23.0 --activate

# Persist user-installed tools by default by targeting the Railway volume.
# - npm global installs -> /data/npm
# - pnpm global installs -> /data/pnpm (binaries) + /data/pnpm-store (store)
ENV NPM_CONFIG_PREFIX=/data/npm
ENV NPM_CONFIG_CACHE=/data/npm-cache
ENV PNPM_HOME=/data/pnpm
ENV PNPM_STORE_DIR=/data/pnpm-store
ENV PATH="/data/npm/bin:/data/pnpm:${PATH}"

WORKDIR /app

# Wrapper deps
COPY package.json ./
RUN npm install --omit=dev && npm cache clean --force

# Copy built openclaw
COPY --from=openclaw-build /openclaw /openclaw

# Provide an openclaw executable
RUN printf '%s\n' '#!/usr/bin/env bash' 'exec node /openclaw/dist/entry.js "$@"' > /usr/local/bin/openclaw \
  && chmod +x /usr/local/bin/openclaw

COPY src ./src

# The wrapper listens on $PORT.
# IMPORTANT: Do not set a default PORT here.
# Railway injects PORT at runtime and routes traffic to that port.
# If we force a different port, deployments can come up but the domain will route elsewhere.
EXPOSE 8080

# Set SSH landing directory to the persistent volume.
WORKDIR /data

# Ensure PID 1 reaps zombies and forwards signals.
ENTRYPOINT ["tini", "--"]
CMD ["node", "/app/src/server.js"]