# syntax=docker/dockerfile:1.7
#
# SignuDoc production image.
#
#   docker build -t signudoc .
#   docker run -p 3000:3000 -v signudoc-data:/app/.data \
#     -e DATABASE_URL=postgres://... -e APP_URL=https://sign.example.com \
#     -e BETTER_AUTH_SECRET=... -e RESEND_API_KEY=... signudoc
#
# The image holds only the Node.js binary, the Next.js standalone server and
# the database migrations. It has no npm, yarn, corepack, compiler or package
# manager, and runs as an unprivileged user. Pending migrations are applied
# when the container starts (MIGRATE_ON_START=0 turns that off).
#
# See "Run it with Docker" in docs/self-hosting.md.

ARG NODE_VERSION=24
ARG ALPINE_VERSION=3.24

# ---------------------------------------------------------------------------
# Node.js toolchain, used to build and as the source of the runtime binary.
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-alpine${ALPINE_VERSION} AS node

# ---------------------------------------------------------------------------
# Dependencies, cached until package.json or package-lock.json change.
# ---------------------------------------------------------------------------
FROM node AS deps
WORKDIR /src
COPY package.json package-lock.json .npmrc ./
# @ifkafin/blob comes from GitHub Packages, which needs a token that can read
# packages. It is a build secret, so it stays out of every layer:
#   docker build --secret id=node_auth_token,env=NODE_AUTH_TOKEN .
RUN --mount=type=cache,target=/root/.npm \
    --mount=type=secret,id=node_auth_token \
    NODE_AUTH_TOKEN="$(cat /run/secrets/node_auth_token 2>/dev/null)" \
    npm ci --no-audit --no-fund

# ---------------------------------------------------------------------------
# Build the Next.js standalone server.
# ---------------------------------------------------------------------------
FROM node AS build
WORKDIR /src
ENV NEXT_TELEMETRY_DISABLED=1
COPY --from=deps /src/node_modules ./node_modules
COPY . .
# Build with output: "standalone" without changing the project's own
# next.config.ts: it is wrapped by a config that adds that one setting, so
# Vercel and `npm run start` are unaffected.
RUN mv next.config.ts next.config.base.ts \
    && printf '%s\n' \
         'import type { NextConfig } from "next";' \
         'import base from "./next.config.base.ts";' \
         'const config: NextConfig = { ...base, output: "standalone" };' \
         'export default config;' \
         > next.config.ts \
    && npm run build \
    && test -f .next/standalone/server.js
# Trim the standalone server. Removed: local data and env files the build may
# have copied; sharp and libvips (~19 MB), used only for Next.js image
# optimisation, which next.config.ts turns off (images.unoptimized); and
# docs, source maps and type declarations. Licence files are kept.
RUN rm -rf .next/standalone/.data .next/standalone/.env* \
           .next/standalone/node_modules/sharp \
           .next/standalone/node_modules/@img \
    && find .next/standalone/node_modules -type f \
         \( -name "*.md" -o -name "*.map" -o -name "*.d.ts" -o -name "*.d.mts" \
            -o -name "*.d.cts" \) -delete

# ---------------------------------------------------------------------------
# Runtime: plain Alpine plus the Node.js binary and the two C++ runtime
# libraries it links against. Nothing else from the build is carried over.
# ---------------------------------------------------------------------------
FROM alpine:${ALPINE_VERSION} AS runtime

ARG VERSION=dev
ARG REVISION=unknown
LABEL org.opencontainers.image.title="SignuDoc" \
      org.opencontainers.image.description="Self-hosted electronic signatures." \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.source="https://github.com/Ifkafin/SignuDoc" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}"

COPY --from=node /usr/lib/libstdc++.so.6* /usr/lib/libgcc_s.so.1 /usr/lib/
COPY --from=node /usr/local/bin/node /usr/local/bin/node

RUN addgroup -S -g 1001 signudoc \
    && adduser -S -D -H -u 1001 -G signudoc -s /sbin/nologin signudoc \
    && mkdir -p /app/.data /app/.next/cache \
    && chown signudoc:signudoc /app/.data /app/.next/cache \
    && node --version

WORKDIR /app
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    HOSTNAME=0.0.0.0 \
    PORT=3000 \
    STORAGE_LOCAL_DIR=/app/.data/storage \
    MIGRATE_ON_START=1

# App files stay owned by root, so the server cannot change its own code.
# Only /app/.data (documents) and /app/.next/cache are writable.
COPY --from=build /src/.next/standalone ./
COPY --from=build /src/.next/static ./.next/static
COPY --from=build /src/public ./public
COPY --from=build /src/LICENSE /src/THIRD_PARTY_NOTICES.md ./
# Read at runtime to draw finished PDFs (src/lib/services/pdf-fonts.ts).
# Next.js traces these too; copying them makes sure they are there.
COPY --from=build /src/src/assets/fonts/*.ttf ./src/assets/fonts/
COPY --from=build /src/node_modules/harfbuzzjs/dist/harfbuzz-subset.wasm ./node_modules/harfbuzzjs/dist/
# Migrations; pg comes from the traced node_modules above.
COPY --from=build /src/db/migrate.mjs /src/db/database-url.mjs ./db/
COPY --from=build /src/db/migrations ./db/migrations
# Entrypoint: apply pending migrations (MIGRATE_ON_START=0 skips them),
# then exec the server as PID 1 so it receives SIGTERM from `docker stop`.
COPY --chmod=0755 <<'EOF' /usr/local/bin/signudoc
#!/bin/sh
set -eu
if [ "${MIGRATE_ON_START:-1}" = "1" ]; then
  node db/migrate.mjs
fi
exec node server.js "$@"
EOF

USER signudoc
EXPOSE 3000
VOLUME ["/app/.data"]
STOPSIGNAL SIGTERM

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:'+(process.env.PORT||3000)+'/api/auth/ok').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"]

ENTRYPOINT ["/usr/local/bin/signudoc"]
