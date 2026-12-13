# syntax=docker/dockerfile:1
#
# Budgie app: the Bun server (API, Google sign-in, migrations, the PowerSync bridge)
# and the prebuilt web client, in one image.
#
#   docker build -t budget-app --build-arg APP_VERSION=2.0.0+local .
#
# The server runs its migrations on start, then listens on :8000.
# Production settings come from the environment: see deploy/vps/.env.example.

ARG BUN_IMAGE=oven/bun:1.3.9-slim

# 1. Build the web client into dist/client.
FROM ${BUN_IMAGE} AS client
WORKDIR /app
COPY package.json bun.lock ./
RUN bun install --frozen-lockfile
COPY tsconfig.json ./
COPY scripts/build.ts scripts/
COPY public public
COPY src src
RUN bun run build

# 2. Runtime dependencies only (@powersync/web is among them: the server serves its workers and WebAssembly).
FROM ${BUN_IMAGE} AS deps
WORKDIR /app
COPY package.json bun.lock ./
RUN bun install --frozen-lockfile --production

# 3. The image that runs.
FROM ${BUN_IMAGE}
ARG APP_VERSION=""
WORKDIR /app
ENV NODE_ENV=production \
    APP_ENV=production \
    APP_VERSION=${APP_VERSION} \
    HOST=0.0.0.0 \
    PORT=8000 \
    BACKUP_DIR=/app/data/backups
COPY --from=deps /app/node_modules node_modules
COPY package.json tsconfig.json ./
COPY public public
COPY src/server src/server
COPY src/shared src/shared
COPY --from=client /app/dist/client dist/client
# Copies of the data each restore replaces; mount a volume here to keep them.
RUN mkdir -p /app/data/backups && chown -R bun:bun /app/data
USER bun
EXPOSE 8000
HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=3 \
  CMD ["bun", "-e", "fetch('http://127.0.0.1:8000/api/health').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
STOPSIGNAL SIGTERM
CMD ["bun", "src/server/index.ts"]
