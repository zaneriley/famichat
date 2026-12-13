# FamiChat backend

Phoenix LiveView renders the browser app. JavaScript hooks use the Rust
client compiled to WebAssembly to handle group encryption. PostgreSQL
stores the conversation log. See the [messaging guide](messaging.md)
for the send path and the [telemetry guide](telemetry.md) for diagnostics.

## Work with a local stack

Clone the repository and enter the backend directory.

```bash
git clone https://github.com/zaneriley/famichat.git
cd famichat/backend
```

Use Docker Compose. Copy `.env.example` to `.env` if you need a new
development configuration. Use local secrets and keep the development
database separate from production. Review the ports and mount paths in
`docker-compose.yml` before starting the services.

```bash
docker compose up -d --build postgres web
./run mix ecto.create
./run mix ecto.migrate
./run qa:messaging:preflight
```

## Verify a change

Run these checks from the same directory. The live probes require
Node, curl and jq on the host.

```bash
./run mix famichat.requirements
./run docs:boundary-check
./run elixir:test:canonical-flow
./run qa:messaging:fast
```

See `docs/NOW.md` at the repository root for the alpha limits and
physical device tests. The root README covers production deployment.
