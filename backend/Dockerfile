# Stage 1: Build assets
FROM node:26.13.1-bookworm-slim AS assets

LABEL maintainer="Zane Riley <zaneriley@gmail.com>"

WORKDIR /app/assets

ARG UID=1000
ARG GID=1000

# Install build dependencies and clean up apt cache
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential \
  && rm -rf /var/lib/apt/lists/* /usr/share/doc /usr/share/man \
  && apt-get clean \
  # Update node user and group IDs and set ownership
  && groupmod -g "${GID}" node && usermod -u "${UID}" -g "${GID}" node \
  && mkdir -p /node_modules && chown node:node -R /node_modules /app

# Install JS dependencies into /node_modules, outside /app, so the compose
# bind mount (.:/app) can't hide them. Node, esbuild and Tailwind resolve
# packages by walking up from /app/assets, which reaches /node_modules.
COPY --chown=node:node assets/package.json assets/package-lock.json /

USER node

WORKDIR /
RUN npm ci --no-audit --no-fund && npm cache clean --force
WORKDIR /app/assets

ARG NODE_ENV="production"
ENV NODE_ENV="${NODE_ENV}" \
    PATH="${PATH}:/node_modules/.bin" \
    USER="node"

# Copy application code
COPY --chown=node:node . ..

# Conditionally build assets based on NODE_ENV
RUN if [ "${NODE_ENV}" != "development" ]; then \
  /app/run npm:build:js && /app/run npm:build:css; else mkdir -p /app/priv/static; fi

###############################################################################

# Stage 2: Development environment
FROM elixir:1.20.5-otp-29-slim AS dev
LABEL maintainer="Zane Riley <zaneriley@gmail.com>"

WORKDIR /app

ARG UID=1000
ARG GID=1000

# Configure apt and install essential packages
RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    ca-certificates \
    build-essential \
    curl \
    inotify-tools \
    git \
  && rm -rf /var/lib/apt/lists/* /usr/share/doc /usr/share/man \
  && apt-get clean \
  && groupadd -g "${GID}" elixir \
  && useradd --create-home --no-log-init -u "${UID}" -g "${GID}" elixir \
  && mkdir -p /mix && chown elixir:elixir -R /mix /app

USER elixir

# Install Rust toolchain for the client core crate (infra/famichat_mls_core) checks.
ENV RUSTUP_HOME="/home/elixir/.rustup" \
    CARGO_HOME="/home/elixir/.cargo" \
    PATH="/home/elixir/.cargo/bin:${PATH}"

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
  | sh -s -- -y --profile minimal --default-toolchain 1.100.1 \
  && rustup component add rustfmt clippy rust-analyzer \
  && rustup target add wasm32-unknown-unknown wasm32-wasip1 \
  && cargo install --locked --version 0.22.2 cargo-deny \
  && cargo install --locked --version 0.10.1 cargo-machete

# Install Hex and Rebar
RUN mix local.hex --force && mix local.rebar --force

ARG MIX_ENV="prod"
ENV MIX_ENV="${MIX_ENV}" \
    DOCKER_BUILD=1 \
    USER="elixir"

# Copy mix files and fetch dependencies based on MIX_ENV
COPY --chown=elixir:elixir mix.* ./
RUN if [ "${MIX_ENV}" = "dev" ]; then \
  mix deps.get --verbose; else mix deps.get --only "${MIX_ENV}"; fi

# Copy config files and compile dependencies  
COPY --chown=elixir:elixir config config/
RUN mix deps.compile

# Copy built assets from Stage 1
COPY --chown=elixir:elixir --from=assets /app/priv/static /public
COPY --chown=elixir:elixir . .

# Conditionally digest assets, create a release, and clean up based on MIX_ENV
RUN if [ "${MIX_ENV}" != "dev" ]; then \
  mkdir -p /app/priv/static \
  && cp -r /public/* /app/priv/static/ \
  && mix phx.digest && mix release; fi

USER root
COPY bin/docker-entrypoint-web /app/bin/
RUN chmod 755 /app/bin/docker-entrypoint-web && chown elixir:elixir /app/bin/docker-entrypoint-web
USER elixir

ENTRYPOINT ["/app/bin/docker-entrypoint-web"]

EXPOSE 8001

CMD ["iex", "-S", "mix", "phx.server"]

###############################################################################

# Stage 3: Production environment
FROM elixir:1.20.5-otp-29-slim AS prod
LABEL maintainer="Zane Riley <zaneriley@gmail.com>"

WORKDIR /app

ARG UID=1000
ARG GID=1000

# Configure apt and install essential packages
RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
  && rm -rf /var/lib/apt/lists/* /usr/share/doc /usr/share/man \
  && apt-get clean \
  # Create elixir user and group and set ownership
  && groupadd -g "${GID}" elixir \
  && useradd --create-home --no-log-init -u "${UID}" -g "${GID}" elixir \
  && chown elixir:elixir -R /app

USER elixir

ENV USER=elixir

# Copy built assets and release from Stage 2
COPY --chown=elixir:elixir --from=dev /public /public
COPY --chown=elixir:elixir --from=dev /mix/_build/prod/rel/famichat ./
USER root
COPY bin/docker-entrypoint-web /app/bin/
RUN chmod 755 /app/bin/docker-entrypoint-web && chown elixir:elixir /app/bin/docker-entrypoint-web
USER elixir

COPY --chown=elixir:elixir --from=dev /app/priv /app/priv
RUN mkdir -p /app/priv/static && chown elixir:elixir /app/priv/static

ENTRYPOINT ["/app/bin/docker-entrypoint-web"]

EXPOSE 8001

CMD ["bin/famichat", "start"]
