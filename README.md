# Famichat

Famichat is a self-hosted messaging app for families and small communities.
People join by invitation, sign in with passkeys and exchange messages,
photos and files in the browser. Phoenix LiveView renders the app in
English and Japanese.

## Alpha status

**Use a trusted test group.** New chat messages and files are encrypted
on the device. Phoenix rejects new plaintext messages. Older database
rows and backups can still contain readable messages. The server sees
membership and delivery metadata. The operator supplies the browser code.

When an enrolled device is active, approve a new browser from that device
using **Link another device** in conversation details. Linking provides
access to future messages only. The browser trusts the first key it sees
for a contact. Use **Check identity** to compare keys independently.

Local keys, history and queued files have no application-level encryption
at rest. The next test is to link two independent devices, exchange
messages and verify delivery after reload.

- [Current features, limits and device checks](docs/NOW.md)
- [Messaging tests](docs/runbooks/canonical-messaging-flow.md)
- [Deployment and trust model](docs/decisions/013-server-is-an-mls-delivery-service.md)

## Prerequisites

Use a Linux host with at least 1 vCPU and 1 GB of RAM.
Run the app and PostgreSQL 18 with Docker Compose. The production stack
listens on `127.0.0.1:8001` by default. Route your HTTPS origin to that
address. Use the same origin when configuring passkeys.

## Deploy

1. Clone the repository and navigate to the backend directory:

   ```bash
   git clone https://github.com/zaneriley/famichat.git
   cd famichat/backend
   ```

2. Copy the production environment template and secure the file:

   ```bash
   cp .env.production.example .env.production
   chmod 0600 .env.production
   ```

3. Generate each secret separately. Paste each value into the matching
   variable in `.env.production`.

   ```bash
   openssl rand -base64 64   # SECRET_KEY_BASE
   openssl rand -base64 32   # UNIQUE_CONVERSATION_KEY_SALT
   openssl rand -base64 32   # FAMICHAT_VAULT_KEY
   openssl rand -base64 32   # POSTGRES_PASSWORD
   ```

4. Use your hostname for the host and relying party ID. Include the scheme
   in the origin. Replace the example hostname throughout.

   ```dotenv
   URL_HOST=chat.yourfamily.net
   WEBAUTHN_ORIGIN=https://chat.yourfamily.net
   WEBAUTHN_RP_ID=chat.yourfamily.net
   ```

5. Start the Docker Compose stack in the background:

   ```bash
   docker compose --env-file .env.production \
     -f docker-compose.production.yml up -d
   ```

6. Verify the server and database are healthy:

   ```bash
   curl -fsS http://localhost:8001/up/databases
   ```

7. Open `https://chat.yourfamily.net/setup` in your browser. Create the
   community admin and register the first passkey.
