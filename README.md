# Isolated AI harness setup

Runs opencode inside a [microsandbox](https://docs.microsandbox.dev) (msb)
microVM. The container image is still built with Docker/podman; msb provides the
runtime isolation.

## Setup

1. Install msb: `curl -fsSL https://install.microsandbox.dev | sh`
   (Linux+KVM, macOS Apple Silicon, or Windows WHP). Check with `msb doctor`.
2. Run `make` — this builds the `opencode` image and the LiteLLM gateway image,
   and installs `run_opencode` and `run_gateway` into `~/.local/bin`.
3. Start the gateway once with `run_gateway` (or `make gateway-up`).
4. Run `run_opencode` from any project directory.

The first run imports the built image into msb; later runs reuse it. After
`make` rebuilds the image, the next `run_opencode` re-imports the new image
automatically. `run_opencode` verifies that the gateway is healthy before
starting the sandbox and prints setup instructions if it is not.

## What the sandbox can access

- the physical current working directory → `/app` (read/write), and `/app` is
  the working directory
- `/home/node/ocdata` → a per-project disk-backed named volume holding
  OpenCode's database, sessions, snapshots, logs, and state
  - `XDG_DATA_HOME=/home/node/ocdata/data`
  - `XDG_STATE_HOME=/home/node/ocdata/state`
- `${XDG_CONFIG_HOME:-$HOME/.config}/opencode` → read-only config
- `/app/.venv` → sandbox-private uv venv (the host project's `.venv` is hidden)
- `/var/lib/docker` → sandbox-private Docker and containerd data disk

The volume's guest path deliberately contains no dot. msb derives the virtio-blk
device id from the guest path for `kind=disk` mounts, and rejects device ids
containing characters outside `[A-Za-z0-9_-]`.

Everything else is discarded when opencode exits. Set `UV_SYNC=true` to run
`uv sync` on start for projects with `pyproject.toml` or `uv.lock`.

The host OpenCode data and state directories (`~/.local/share/opencode`,
`~/.local/state/opencode`) are never mounted into a sandbox. OpenCode v2 keeps
all sessions in a single SQLite database in WAL mode; sharing that live database
across separate kernels (host plus sandbox, or two sandboxes) corrupts it.

## Reaching host services (opt-in)

The sandbox cannot reach the host by default. The one exception is the LiteLLM
gateway port, which `run_opencode` always allows (`11599`, or `LITELLM_PORT`).
To allow another known service, name its host TCP port in `MSB_HOST_PORTS`.
For example, a Grafana MCP server listening on host port 11204:

```sh
MSB_HOST_PORTS=11204 run_opencode
```

Inside the sandbox, address the host as `host.microsandbox.internal`, not
`127.0.0.1` (guest loopback is the sandbox itself). Point the remote MCP server
at the same path your host client uses; with Streamable HTTP that is usually
`/mcp`:

```jsonc
{
  "mcp": {
    "servers": {
      "grafana": {
        "type": "remote",
        "url": "http://host.microsandbox.internal:11204/mcp",
        "oauth": false
      }
    }
  }
}
```

Edit this in the host config: the sandbox mounts `~/.config/opencode`
read-only. Drop `oauth: false` or add `headers` if your endpoint requires
authentication.

`MSB_HOST_PORTS` accepts a comma-separated list (`11204,3000`) and only opens
those TCP ports. The rest of the host, private/LAN ranges, and metadata
endpoints stay blocked. This is the preferred option for a known service.

To reach every host port instead, opt in to the broad `host` profile:

```sh
MSB_NET="public,host" run_opencode
```

Add `private` as well when you also need LAN/private addresses:

```sh
MSB_NET="public,private,host" run_opencode
```

> **Warning:** the `host` profile breaks network isolation. The sandbox can
> reach every TCP/UDP port on the host machine, including services bound to
> host loopback. Prefer `MSB_HOST_PORTS`; enable the full profile only for the
> run that needs it, and do not export it globally unless you accept that
> exposure.

This is egress only (sandbox → host). It does not publish sandbox ports to the
host or share the host network namespace. For inbound traffic, `run_opencode`
does not pass `-p` today; use `msb modify <sandbox> -p ...` on a running sandbox
if needed.

## LiteLLM gateway

`gateway/` runs a host-side LiteLLM proxy in front of Open WebUI. It includes a
local PostgreSQL database for the LiteLLM Admin UI, virtual keys, and spend
tracking. OpenCode in the sandbox uses the proxy as its only provider:

```text
sandbox -> host.microsandbox.internal:11599 -> litellm -> openwebui -> litellm -> vllm
                                                   |
                                                postgres
```

`run_gateway` reads the OWUI upstream credentials from `pass`, exports them to
Compose, and starts the stack. No `.env` file is written, so the secrets stay
out of the checkout. Start it before the sandbox:

```sh
run_gateway
run_opencode
```

The Admin UI is at <http://127.0.0.1:11599/ui>. Sign in with username `admin`
and the master key `sk-opencode-local`; create a separate `proxy_admin` user
from there if you want a real login.

Read-only Compose commands work without `pass`:

```sh
cd gateway
docker compose logs -f litellm
docker compose ps
```

Use `run_gateway` for `up`/`create`/`run`, or export `OWUI_URL` and
`OWUI_TOKEN` yourself. `run_gateway down -v` also deletes the database volume.

`run_opencode` checks the gateway health endpoint before starting the sandbox
and exits with instructions if the gateway is not running. It always allows the
gateway port and mints a fresh LiteLLM virtual key for each run, restricted to
the configured models and inference/MCP routes. That temporary key is injected
into the sandbox as `OWUI_TOKEN` and deleted when the sandbox exits; the
`LITELLM_MASTER_KEY` stays on the host and is never passed into the sandbox.
Orphaned keys from a forced shutdown do not affect later runs and can be pruned
with a LiteLLM/Postgres cleanup policy. Set `LITELLM_PORT` (and, if changed,
`LITELLM_MASTER_KEY`) consistently on both commands.

See `gateway/README.md` for details.

## Outbound proxy (opt-in)

To route sandbox egress through a proxy running on the host, set `MSB_PROXY`.
msb supports HTTP CONNECT, SOCKS4, and SOCKS5 proxies (local sandboxes only):

```sh
MSB_PROXY=http://127.0.0.1:3128 run_opencode
MSB_PROXY=socks5://127.0.0.1:1080 run_opencode
```

Use an IP address and port, not a hostname. microsandbox opens the proxy
connection from the host side, so the proxy can listen on host loopback and does
not need a `MSB_HOST_PORTS` exception. The guest still connects to its normal
destination; traffic is routed through the proxy after the normal DNS and egress
policy checks.

- One proxy per sandbox.
- HTTP CONNECT and SOCKS4 carry TCP only; SOCKS5 also carries non-DNS UDP.
- DNS uses microsandbox's DNS forwarder, not the proxy.
- Connections to `host.microsandbox.internal` bypass the proxy, so host
  services still need `MSB_HOST_PORTS` (or the `host` profile).
- This script forwards the proxy URL only. Authenticated proxies need the
  matching msb flags (`--http-connect-username`,
  `--http-connect-password-env`, `--socks5-username`,
  `--socks5-password-env`, or `--socks4-user-id`) added to `MSB_ARGS`.

## Parallel runs

Each working directory maps to a stable `opencode-data-<directory>-<hash>`
volume.

- **Different directories:** separate volumes, so runs are independent.
- **Same directory, sequentially:** the same volume is reused and
  `opencode -c` continues the most recent session.
- **Same directory, concurrently:** the first run holds a host `flock` and uses
  the persistent volume. Later runs cannot get the lock, so they start with an
  ephemeral database and print a warning; their sessions are lost on exit. No
  extra volume is created. The runs still share `/app`, so edits, git
  operations, build caches, and lockfiles can conflict.

`run_opencode` uses `flock` to decide whether it can safely use the persistent
database. Install `util-linux` on Linux or `flock` from Homebrew on macOS. If
`flock` is missing, every run uses an ephemeral database. A crashed run releases
its lock automatically; a sandbox left running by an interrupted run is also
treated as busy.

Sandboxes launched outside `run_opencode` do not take the lock. Do not mount an
OpenCode volume manually while a `run_opencode` sandbox is active.

## Corrupt database

The entrypoint runs `PRAGMA quick_check` before OpenCode starts. If the database
is malformed, `opencode.db`, `-wal`, `-shm`, and `-journal` are moved to
`/home/node/ocdata/data/opencode/archive/` with a timestamp, a warning is
printed, and OpenCode starts with a fresh database. Sessions and credentials in
the corrupt database are only recoverable from the archived files.

## Cleanup

```sh
msb volume list
msb volume rm opencode-data-<directory>-<hash>
```

Remove a volume only when no sandbox is using it; it is the only copy of that
project's OpenCode database and sessions.

## Docker

The image bundles Docker CE and the Compose plugin from Docker's official
repository. The entrypoint starts a private daemon inside the microVM, so the
agent can run `docker` and `docker compose` normally. The host Docker socket is
never mounted. Docker images, containers, build cache, and containerd snapshots
live on an ephemeral 20G disk at `/var/lib/docker` and are wiped with the
sandbox.

## Resources and overrides

Defaults are 4 vCPUs, 8G memory, a 16G root disk, a 20G Docker/containerd data
disk, and a 16G OpenCode volume. Override with:

- `MSB_CPUS` (default `4`)
- `MSB_MEM` (default `8G`)
- `MSB_ROOT_DISK` (default `16G`)
- `MSB_DOCKER_DISK` (default `20G`; Docker/containerd data disk)
- `MSB_NET` (default `public`; add `private` for LAN/private destinations, or
  `host` to reach all host services — see above)
- `MSB_HOST_PORTS` (default empty; extra comma-separated host TCP ports to
  allow, e.g. `11204` for a Grafana MCP server — the LiteLLM gateway port is
  always added — see above)
- `LITELLM_PORT` (default `11599`; host port of the LiteLLM gateway — see
  above)
- `LITELLM_MASTER_KEY` (default `sk-opencode-local`; host-only gateway admin
  key used by `run_gateway` and by `run_opencode` to mint/delete per-run
  sandbox keys; must match the value used by `run_gateway`; never enters the
  sandbox)
- `LITELLM_HEALTH_TIMEOUT` (default `180`; seconds `run_gateway` waits for the
  gateway to become healthy)
- `MSB_PROXY` (default empty; outbound proxy URL such as
  `http://127.0.0.1:3128` — see above)
- `UV_SYNC` (default `false`; set `true` to sync Python dependencies on start)
- `OPENCODE_IMAGE` (host image, default `opencode`)
- `MSB_IMAGE` (msb image reference, default `opencode:local`)
- `OPENCODE_DISK` (OpenCode volume size at creation, default `16G`)

`OPENCODE_DISK` is fixed when the volume is created. Reusing the same project
with a different value makes `msb` reject the mount; keep the value stable or
remove the volume to start over.

## Notes

- keep a `spec.md` to track requirements for AI assistants to follow
- I use `pass` to manage passwords and have a `load-env` zsh function to
  sync environment variables on my host
- .. however you can also just export single tokens via
  `$API_TOKEN=$(pass show env/API_TOKEN)`
