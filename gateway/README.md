# LiteLLM gateway

A thin LiteLLM proxy between the microsandbox and Open WebUI. It exposes the
same model IDs OpenCode already uses, so it can be a drop-in upstream. A local
PostgreSQL instance backs the LiteLLM Admin UI, virtual keys, and spend
tracking.

```text
msb (opencode) -> litellm:11599 -> openwebui -> litellm -> vllm
                       |
                    postgres
```

| Model ID       | Input            | Context / output     |
| -------------- | ---------------- | -------------------- |
| `vllm/generic` | text, image, video | upstream defaults  |
| `vllm/coding`  | text, image      | 900000 / 32000       |

## Configure

The LiteLLM master key defaults to `sk-opencode-local` in `compose.yaml`.
It stays on the host: `run_opencode` uses it to mint a fresh, restricted
virtual key for each sandbox run and to delete that key when the run exits.
Override it with `LITELLM_MASTER_KEY` on both commands if you change it. There
is no `.env` file: `run_gateway` reads the OWUI upstream credentials from
`pass` when it needs to create a container and passes them to Compose through
the environment:

```sh
pass show env/OWUI_URL
pass show env/OWUI_TOKEN
```

If they are already exported in your shell, `run_gateway` uses those instead.

The compose file defaults `OWUI_URL`/`OWUI_TOKEN` to empty so read-only
commands work without secrets. A container that starts without them exits with
a clear error instead of running a broken proxy.

If OWUI runs on the host machine, `OWUI_URL` must use `host.docker.internal`
instead of `127.0.0.1` or `localhost`; those point at the container itself.
Keep the path exactly as it is in the host value OpenCode uses today.

`LITELLM_PORT` (default `11599`) is the host loopback port. It is deliberately
outside the usual service ports and below the Linux ephemeral range.

`POSTGRES_PASSWORD` (default `litellm`) is the local database password.
`LITELLM_SALT_KEY` (default `sk-opencode-salt-local`) encrypts provider
credentials stored in the database. Keep the salt stable: changing it makes
stored credentials unreadable.

## Start

`make` installs `run_gateway` next to `run_opencode` and builds the gateway
image; from a checkout call `./run_gateway`. With no arguments it runs
`docker compose up -d --build` and waits for the health endpoint to become
ready (up to `LITELLM_HEALTH_TIMEOUT`, default 180 seconds):

```sh
run_gateway          # or: make gateway-up
run_gateway logs -f litellm
run_gateway down
```

The first start also creates the database and applies LiteLLM's schema
migrations, so give it a minute. Once it is healthy, `run_opencode` can start
the sandbox; if the gateway is not running it exits with setup instructions.

Read-only commands do not need `pass` and can be run directly:

```sh
cd gateway
docker compose logs -f litellm
docker compose ps
```

For `up`, `create`, or `run`, use `run_gateway` (or export `OWUI_URL` and
`OWUI_TOKEN` yourself). `run_gateway down -v` deletes the database volume as
well, discarding keys, models, and spend history.

Check it:

```sh
curl -s http://127.0.0.1:11599/health/liveliness
curl -s http://127.0.0.1:11599/v1/models \
  -H "Authorization: Bearer sk-opencode-local"
```

## Admin UI

Open <http://127.0.0.1:11599/ui> and sign in with username `admin` and the
master key `sk-opencode-local`. From there you can create virtual keys, inspect
spend, and manage models.

The env-credential login is meant for bootstrapping. To use a real account,
sign in, open **Internal Users**, invite a user with the `proxy_admin` role,
and set its password. You can then set `disable_env_credential_login: true`
under `general_settings` in `config.yaml` to reject the `admin`/master-key
login.

Models from `config.yaml` are visible in the UI. To add models through the UI
instead, set `STORE_MODEL_IN_DB: "True"` in the litellm service environment.

## Dynamically register an MCP server

With `store_model_in_db: true` and `supported_db_objects: ["mcp"]` set in
`config.yaml`, MCP servers can be added, updated, and removed at runtime through
the management API. Changes are persisted in Postgres and loaded immediately —
no gateway restart is needed.

Register a Streamable HTTP MCP server:

```sh
curl -s -X POST http://127.0.0.1:11599/v1/mcp/server \
  -H "Authorization: Bearer sk-opencode-local" \
  -H "Content-Type: application/json" \
  -d '{
    "server_name": "grafana",
    "alias": "grafana",
    "url": "http://host.docker.internal:11204/mcp",
    "transport": "http",
    "description": "Grafana MCP server",
    "allow_all_keys": true
  }'
```

Notes:

- The management API defaults to `sse` when `transport` is omitted; always set
  `"transport": "http"` for Streamable HTTP servers.
- The `url` is resolved from inside the LiteLLM container. Use
  `host.docker.internal` for services running on the host.
- For authenticated servers, add `"auth_type": "bearer_token"` (or `api_key`,
  etc.) and `"credentials": {"auth_value": "<token>"}`.
- `allow_all_keys: true` exposes the server to all virtual keys; otherwise grant
  it explicitly per key/team.
- Server names must use underscores rather than hyphens.
- The response contains the stable `server_id` used to update or delete it.

List, update, and delete registered servers:

```sh
curl -s http://127.0.0.1:11599/v1/mcp/server \
  -H "Authorization: Bearer sk-opencode-local"

curl -s -X PUT http://127.0.0.1:11599/v1/mcp/server \
  -H "Authorization: Bearer sk-opencode-local" \
  -H "Content-Type: application/json" \
  -d '{"server_id": "<server_id>", "allow_all_keys": false}'

curl -s -X DELETE http://127.0.0.1:11599/v1/mcp/server/<server_id> \
  -H "Authorization: Bearer sk-opencode-local"
```

MCP clients connect through the gateway at
`http://host.microsandbox.internal:11599/mcp` (all permitted servers) or
`/grafana/mcp` (one server). Inside a sandbox, use its temporary key (the value
of `OWUI_TOKEN`) as `x-litellm-api-key: Bearer $OWUI_TOKEN`; host-side admin
calls use the master key.

## Use from the sandbox

`run_opencode` allows the gateway's host port automatically:

```sh
run_opencode
```

`opencode_template.jsonc` defines the `litellm` provider with
`{env:OWUI_URL}` and `{env:OWUI_TOKEN}`, and default model
`litellm/vllm/coding`. `run_opencode` populates `OWUI_URL` with the gateway URL
(`http://host.microsandbox.internal:11599/v1`) and mints a fresh virtual key
for `OWUI_TOKEN` on every run. The key allows only the models in
`gateway/config.yaml` and LiteLLM's inference/MCP routes (`llm_api_routes`),
so the sandbox cannot manage keys, models, or MCP servers. It is named
`opencode-sandbox-*` and deleted on normal exit. Existing configs that still
define the `owui` provider work the same way because they read the same
variables.

## Notes

- The container listens on `4000`; only host loopback port `11599` is published.
- Postgres is not published to the host. Its data lives in the `litellm-db`
  volume mounted at `/var/lib/postgresql` (Postgres 18+ layout).
- `LITELLM_MASTER_KEY` defaults to `sk-opencode-local` for this local setup.
  It is admin-level and stays on the host; if you change it, set it for both
  `run_gateway` and `run_opencode`. The sandbox receives only a per-run virtual
  key, which is deleted when the sandbox exits. If the machine is shut down
  abruptly, leftover `opencode-sandbox-*` keys can be removed later through the
  Admin UI/API or a database cleanup policy.
- To route straight to vLLM and skip OWUI, change `api_base`/`api_key` in
  `config.yaml` to the vLLM values.
