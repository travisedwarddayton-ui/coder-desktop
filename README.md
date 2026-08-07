# coder-desktop

Self-hosted [Coder](https://coder.com/docs) control plane running in Docker on
`deathstar`, published to the tailnet as its own node.

**URL:** https://coder.tail944d3b.ts.net (tailnet only, no Funnel)
**Version deployed:** v2.36.0
**Location:** `/mnt/projects/dev/coder-desktop`

## What this actually is

Coder is not just a browser IDE. The pieces relevant here:

| Component | Where it runs | Notes |
|---|---|---|
| `coderd` control plane | `coder` container | Dashboard, HTTP API, dev URLs, workspace apps, agent registration. Only service that talks to Postgres. |
| Postgres | `database` container | All state. |
| `provisionerd` | inside `coderd` | Runs Terraform for template and workspace builds. Bundled by default; external provisioners are a scale/isolation feature not needed here. |
| Templates | Terraform, `templates/` | Define what a workspace *is*. Plus the Coder Registry of prebuilt modules. |
| Workspaces | Docker containers on this host | Provisioned by coderd through the mounted docker socket. |
| Workspace agent | inside each workspace | SSH, port forwarding, liveness, startup scripts. |
| Coder Agents / Tasks | inside `coderd` | Self-hosted AI coding agents. Agent loop runs in the control plane; the workspace holds no API keys. Model-agnostic, supports OpenAI-compatible base URLs. |

Client access: web dashboard, VS Code Remote, JetBrains Gateway, and
**Coder Desktop** (the macOS/Windows native app, which is a *client* and needs a
deployment like this one to connect to; requires coderd v2.20.0+).

## Editions

Community (what runs here) covers unlimited templates, workspaces and users in a
single org, plus Tasks/Agents and external provisioners. Premium adds RBAC,
audit logging, multi-organization and workspace proxies.

**AI Gateway requires the separate AI Governance add-on** and is not available on
this deployment. Coder Agents themselves are.

## Bring up / tear down

```sh
cd /mnt/projects/dev/coder-desktop
sudo docker compose --env-file .env up -d
sudo docker compose --env-file .env ps
sudo docker compose --env-file .env logs -f coder
sudo docker compose --env-file .env down          # stop, keep volumes
```

Volumes `coder-postgres`, `coder-home`, `coder-tailscale` hold all state.
`down -v` destroys the deployment, including the tailnet node identity.

## First run

Create the initial admin account in the browser at
https://coder.tail944d3b.ts.net — pick your own credentials, none are seeded.

Then push the workspace template:

```sh
cd /mnt/projects/dev/coder-desktop
sudo docker compose --env-file .env exec coder \
  coder login https://coder.tail944d3b.ts.net
sudo docker cp templates/docker coder-desktop-coder-1:/tmp/docker-template
sudo docker compose --env-file .env exec coder \
  coder templates push docker -d /tmp/docker-template --yes
```

## Two non-obvious things that will bite you

**1. Agent reachability.** The agent bootstrap script bakes in
`CODER_ACCESS_URL`, which here is a MagicDNS name a workspace container cannot
resolve. Left alone, workspaces build but show no terminal, IDEs or apps.
`templates/docker/main.tf` fixes this by overriding the provider url per
template:

```hcl
provider "coder" {
  url = "http://coder:7080"
}
```

and attaching workspace containers to the `coder` docker network. Humans use the
tailnet URL; agents use the in-network one. Any new template must do the same.

**2. No wildcard access URL.** MagicDNS cannot serve
`*.coder.tail944d3b.ts.net`, so `CODER_WILDCARD_ACCESS_URL` is empty. Consequence:
subdomain-based apps and dashboard port-forwarding are unavailable; apps must set
`subdomain = false` and are served path-based. Most web IDEs work path-based;
some frameworks that assume they own the host root will not. Getting wildcards
would mean putting Coder behind a real domain with a wildcard DNS record and
certificate instead of MagicDNS.

## Tailscale sidecar

The stack joins the tailnet as its own node (`coder`, 100.97.129.115) via a
`tailscale/tailscale` sidecar, rather than using the host's tailscaled. The
`deathstar` node's existing serve config (lakehouse UI on :4213 at the root of
`deathstar.tail944d3b.ts.net`) is deliberately untouched.

Serve config lives in `ts-serve/coder.json`, mounted as a **directory** so
changes are detected. Regenerate its shape with `tailscale serve status --json`.

Do **not** set `hostname:` on the tailscale service. It writes
`<own-ip> coder` into that container's `/etc/hosts`, shadowing the `coder`
service and making the proxy return 502. `TS_HOSTNAME` names the tailnet node.

## Access control

Two layers, in this order.

**Layer 1, the tailnet.** A developer must be invited to the tailnet *and* be a
member of `group:devs`, which is granted `coder:443` and nothing else. Tailnet
membership alone is not sufficient: `autogroup:member` only grants access to a
user's own devices, so before this grant existed an invited developer could not
reach the control plane at all.

**Layer 2, the Coder account.** Reaching the login page gets you a login page.
Shell into a workspace is `coder ssh <workspace>`, which rides Coder's own
WireGuard tunnel and authenticates with the **Coder session token** -- not SSH
keys and not tailnet identity. There is no sshd and no SSH port to firewall, so
the strength of this layer is the deployment's auth configuration.

The live policy is versioned here as `tailnet-acl.hujson`, with the pre-Coder
policy kept as `tailnet-acl.pre-coder.hujson` for rollback. Apply with:

```sh
curl -s -u "$(pass tailscale/api-key):" -X POST \
  -H 'Content-Type: application/hujson' \
  --data-binary @tailnet-acl.hujson \
  https://api.tailscale.com/api/v2/tailnet/-/acl/validate   # validate first
```

then repeat against `.../acl` (without `/validate`) to apply. Always validate
first; the policy's own `tests` block runs on save and rejects a policy that
would strip owner access.

The coder node is deliberately **not tagged**, matching the existing policy's
rule B. Tagging removes a device's user owner, which would drop it out of
`autogroup:self` and cut owner access, and would force a re-registration that
risks the MagicDNS name and its TLS certificate. It is addressed by host alias
(`coder` -> 100.97.129.115), exactly like `deathstar`. If the node is ever
deleted and re-added, that IP changes and the grant fails **closed**.

Workspaces need no grant: they are docker containers, not tailnet nodes.

### Layer 2 as configured: GitHub only

`CODER_DISABLE_PASSWORD_AUTH=true`. `/api/v2/users/authmethods` reports
`password.enabled=false`, `github.enabled=true`. The GitHub device flow is live,
verified: the callback 307s to `/login/device` and the device endpoint returns
200.

Coder's built-in GitHub app mandates device flow. Under the default signup
policy **only the admin may sign up**, so this is not open to any GitHub
account. `CODER_OAUTH2_GITHUB_ALLOW_EVERYONE` is pinned to `false` explicitly.

**To add developers**, set `CODER_OAUTH2_GITHUB_ALLOWED_ORGS` and
`CODER_OAUTH2_GITHUB_ALLOW_SIGNUPS`. Never `ALLOW_EVERYONE`. Remember they also
need adding to `group:devs` in the tailnet policy, or they will not reach the
login page at all.

**Consider your own GitHub OAuth app.** Coder's docs: "For production
environments, we strongly recommend that you configure your own GitHub OAuth app
to ensure that your data is not shared with Coder (the company)." Set
`CODER_OAUTH2_GITHUB_CLIENT_ID` / `_CLIENT_SECRET` and turn off
`CODER_OAUTH2_GITHUB_DEFAULT_PROVIDER_ENABLE`.

**Lockout fallback.** Password auth is disabled with no account yet created, so
if the GitHub flow ever fails there is a direct-to-database escape hatch:

```sh
sudo docker compose --env-file .env exec coder coder server create-admin-user
```

## Restart behaviour

All three services are `restart: unless-stopped`, `docker.service` is enabled at
boot, and docker restores container state from `/var/lib/docker` (the compose
files are not needed at boot time). Verified by SIGKILLing coderd from the host
namespace: it came back unattended, `RestartCount` went to 1, the tailnet
endpoint returned, and the tailnet node kept its IP (100.97.129.115) because
state lives in the `coder-tailscale` volume with `TS_AUTH_ONCE=true`.

**The one gotcha:** `unless-stopped` means exactly that. If you `docker compose
down`, `docker stop` or `docker kill` the stack, docker marks it stopped and it
will **not** come back after a reboot until you `up -d` again. Note that
`docker kill` counts as a manual stop for this purpose, so it is not a valid way
to test crash recovery -- kill the process from the host namespace instead:

```sh
sudo kill -9 "$(sudo docker inspect coder-desktop-coder-1 --format '{{.State.Pid}}')"
```

A systemd unit calling `docker compose up -d` would make boot start
unconditional. Not added, because installing one needs `systemctl
daemon-reload`, which revokes `--gpus` from already-running containers -- and
`hhem-gate` currently holds a GPU. Do it only in a window where that container
can be restarted.

## Local LLM

The host runs vLLM serving `qwen3-30b` on `:8000`. From inside the coderd
container it is reachable at **`http://host.docker.internal:8000/v1`** (verified
with a real chat completion). Use that as the base URL when adding an
OpenAI-compatible provider for Coder Agents.

Do not use the bridge gateway IP (`172.18.0.1`) directly; it moves if the
network is recreated. The `extra_hosts` entry on the coder service is what makes
the hostname resolve.

Reachable is not the same as configured. Since v2.34 provider config is stored
in the database and set through the dashboard, not seeded from environment
variables, so nothing is wired up until the admin account exists.

### Making it the default for /agents

Coder Agents takes its model from deployment-wide config, so one provider plus
one starred model covers every user and every workspace, current and future.
There is no per-workspace step and no template change.

Verified against this deployment (v2.36.0):

| Field | Value |
|---|---|
| Provider type | `openai-compat` |
| Provider base URL | `http://host.docker.internal:8000/v1` |
| API key | any placeholder; vLLM runs without `--api-key` and accepts any bearer |
| Model identifier | `qwen3-30b` |
| Context limit | `24576` (vLLM reports `max_model_len=24576`) |

Tool calling was confirmed working against this vLLM from inside the coderd
container, which matters because Coder Agents is a real agent loop, not a chat
completion wrapper.

Dashboard path: **Admin settings > AI > Providers**, then **Admin settings > AI
> Models**, then the star icon to make it the default. Or run:

```sh
CODER_SESSION_TOKEN=... ./scripts/configure-local-llm.sh
```

The script is idempotent and fails closed. Because `CODER_DISABLE_PASSWORD_AUTH`
is true, the token can only come from the browser at `/cli-auth`; there is no
non-interactive way to mint one.

State backing this: providers live in `ai_providers`, models in
`chat_model_configs` (one partial unique index enforces a single
`is_default`). The APIs are `/api/v2/ai/providers` and
`/api/experimental/chats/models`.

Two things still gate a working `/agents` beyond the model:

- **At least one template must exist.** Agents picks a template by its
  description and provisions the workspace itself. This deployment currently has
  zero templates, so pushing `templates/docker` is a prerequisite, not a
  nicety.
- **Each user needs the `Coder Agents User` role**, granted per organization
  under Admin settings > Organizations > Members > Roles.

Unlicensed, `/api/v2/entitlements` reports `aibridge`, `managed_agent_limit` and
`task_batch_actions` as `not_entitled`. The AI Gateway endpoints answer 403
accordingly, while `/api/v2/ai/providers` and `/api/experimental/chats` answer
401, which is auth rather than entitlement. Agents itself therefore appears to
be Community, but that is inference from the gate behaviour, not a documented
guarantee: the settling test is one real prompt.

## Workspace template

`templates/docker` is the general developer template. One template serves
everyone; sizing is a workspace parameter, so there is no reason to fork it per
developer. Push it as described under "First run".

What a developer gets: their own container, their own home volume, code-server
in the browser, and `gh` already authenticated as them.

### What actually isolates them

Per-developer container and volume are the easy half. The three that matter:

**Memory is a hard ceiling** (`memory` == `memory_swap`, default 4 GiB, max 16).
A workspace that runs away is OOM-killed on its own account. Without this the
host gets tight, earlyoom picks the *heaviest* process, and that is vLLM or a
GPU job rather than the workspace that caused the problem. `memory_swap` is
pinned equal to `memory` because a memory limit on its own is escapable through
swap and this host runs zram.

**CPU is a weight, not a cap** (`cpu_shares`). Contention degrades, it does not
freeze, so a share is the right tool. If a hard cap is ever needed it is a
`cpus` argument on the container.

**Workspaces are on their own network.** `coder-workspaces` carries workspaces
plus coderd, so `http://coder:7080` resolves for the agent. The control plane
Postgres stays on `coder` alone and is unreachable from any workspace. The
stock template put workspaces on the same network as the database.

Two smaller ones, both fixed here and worth knowing because the stock template
gets them wrong:

- code-server binds `127.0.0.1:13337` explicitly. It runs `--auth none`, so a
  0.0.0.0 bind would let any container on the workspace network open another
  developer's IDE.
- No `host.docker.internal` mapping. The stock template needs it because the
  agent calls back to an access URL on the host; here the coder provider url is
  already in-network, so the mapping bought nothing and would have handed every
  workspace a route to every service on this box, vLLM and the lakehouse
  included. If an agent ever fails to connect, that is the first thing to
  restore.

Not solved: the home volume has no disk quota, so it shares `/var/lib/docker`
with everything else. A developer can still fill the disk.

### GitHub inside the workspace

`data "coder_external_auth" "github"` uses coderd's injected default GitHub app
(provider id `github`, verified against the v2.36.0 binary, which carries no
`primary-github` identifier). coderd holds the token and the agent injects it as
`GH_TOKEN` / `GITHUB_TOKEN`. Nothing is written to the workspace disk and
nothing is shared between developers. `gh auth setup-git` runs at startup so
plain `git` uses it too.

**Because this block is present, every developer completes the GitHub device
flow once before their first workspace.** Until they do, workspace creation
fails with

```
403 External authentication is required to create a workspace with this template.
```

That is the documented consequence of requiring an external auth provider, and
it is the price of `gh` working without anyone pasting a token. Drop the data
source and the two env vars if you would rather developers run `gh auth login`
themselves.

The flow, if a developer is stuck: `GET /api/v2/external-auth/github/device`
returns a `user_code`, which they enter at <https://github.com/login/device>.
The dashboard offers the same thing on the workspace creation page.

**Correction, recorded because it was written here as fact for an hour.** An
earlier version of this README claimed the requirement came from coderd's
injected default provider rather than from the template, "verified" by deleting
the block and pushing twice with no change in behaviour. That was wrong, and the
cause was the `docker cp` trap below: those pushes shipped the original file.
The requirement does come from the template. Whether `optional = true` survives
the import is now simply untested; treat it as unknown rather than disproven.

### The docker cp trap that caused it

```sh
docker cp templates/docker coder-desktop-coder-1:/tmp/docker-template
```

is only correct the first time. Once `/tmp/docker-template` exists, `docker cp`
copies the source *into* it, giving `/tmp/docker-template/docker/main.tf` while
`coder templates push -d /tmp/docker-template` keeps reading the stale
`/tmp/docker-template/main.tf`. Every push after the first silently republishes
the first version, and the failure mode is the worst kind: pushes succeed, new
versions appear, and nothing changes. Always clear the destination first:

```sh
docker exec coder-desktop-coder-1 rm -rf /tmp/docker-template
docker cp templates/docker coder-desktop-coder-1:/tmp/docker-template
docker exec coder-desktop-coder-1 grep -c '<a string you just added>' /tmp/docker-template/main.tf
```

### The local LLM in code-server

The template installs **Continue** from Open VSX and writes
`~/.continue/config.yaml` pointing at the local vLLM, so a developer opening
code-server has working AI chat with no setup.

Workspaces have no route to this host by design, which also cut them off from
vLLM. Rather than restore the blanket `host.docker.internal` mapping, the
`llm-proxy` service in `docker-compose.yaml` forwards exactly one TCP port and
nothing else. Workspaces reach it as `http://llm:8000/v1`; they still cannot
reach the lakehouse, PFG, Winin or anything else on the box.

`contextLength: 20000` and `maxTokens: 4096` mirror the Coder Agents settings
and stay inside vLLM's `max_model_len` of 24576.

### Python and notebooks

`codercom/enterprise-base:ubuntu` ships `python3` 3.14.4, `pip`, `pipx` and
`venv`, and nothing else: no node, no go, no rustc, no java. A `.ipynb` in a
stock workspace cannot run, for two independent reasons, and both had to be
fixed:

1. **No notebook extensions.** code-server resolves from Open VSX, and only
   Continue was installed. Without `ms-toolsai.jupyter` there is no kernel
   picker at all; without `ms-python.python` nothing knows which interpreter to
   offer. The template now installs `ms-python.python`, `ms-python.debugpy`,
   `ms-toolsai.jupyter` and `ms-toolsai.jupyter-renderers`, all confirmed
   present on Open VSX. They pull in their own dependencies (`vscode-python-envs`,
   `jupyter-keymap`, cell-tags, slideshow).
2. **No kernel to attach to.** Ubuntu marks the system interpreter
   `EXTERNALLY-MANAGED` (PEP 668), so `pip install ipykernel` into it is
   refused outright. The template creates `~/.venvs/dev`, installs `ipykernel`
   there and registers it as **Python (workspace venv)**, then points
   `python.defaultInterpreterPath` at it so the notebook kernel is preselected.

The venv lives on the home volume, so it survives restarts and the download is
paid once per workspace, not per start. The settings file is written only if
absent, so a developer's own settings are never clobbered.

A venv alone is not enough, and this is the failure that actually reached a
developer. The kernel picker still lists the system interpreter as
**Python 3.14.4**, and choosing it fails with "requires the ipykernel package"
regardless of what the venv contains. Preselecting an interpreter is a hint, not
a constraint. So the system interpreter gets a kernel too, via
`pip install --break-system-packages ipykernel`, which as a non-root user lands
in `~/.local` on the home volume and is therefore persistent rather than a
system-wide change. `python.venvPath` is also set so the venv is discovered
rather than merely named.

Verified by starting **both** registered kernels through `jupyter_client` inside
the workspace and executing `print(6*7)`: `dev` returned `42`, and `python3`
returned `/usr/bin/python3` and `42`. Whichever the developer picks now works.
ipykernel emits a warning about running over TCP without encryption; that
traffic is loopback inside the workspace container, so it is noise here.

For anything beyond Python, add it in the template startup script or bake a
custom image. Baking is the better answer once this list grows: extensions,
code-server, `gh` and `ipykernel` are all downloaded at every workspace start
that lacks a warm home volume.

### Self-service tooling: what a developer can install without asking

Nothing here requires admin approval, and nothing did before. Verified in a
workspace as the `coder` user: passwordless `sudo`, `pypi.org` 200,
`registry.npmjs.org` 200. The constraint was never permission.

The constraint is **persistence**. Only `/home/coder` is a volume. Every
workspace start recreates the container from the image, so `sudo apt install`
evaporates while anything under `$HOME` survives. A developer who apt-installs a
toolchain loses it, and it looks like the machine reverted.

So the template biases everything toward `$HOME`:

- **mise** installs to `~/.local/bin` and manages language runtimes at any
  version without sudo. `mise use -g node@22` is the whole workflow. Verified:
  node v22.23.2 and npm 10.9.8 installed by a non-root user and available in a
  fresh shell.
- **`~/.venvs/dev` is auto-activated** in interactive shells, so a plain
  `pip install requests` works instead of hitting the PEP 668 refusal. Verified
  in an interactive shell: `python` resolves to the venv and the install
  succeeds. A project venv activated afterwards still wins.
- **`pipx`** for CLI tools, also `$HOME`.

Both `.bashrc` edits are guarded greps, so restarts do not duplicate lines and a
developer's own edits survive.

What still needs you: system packages that everyone needs, since those belong in
the image or the startup script rather than in each developer's muscle memory.
When that list stops changing, bake an image. Today's startup script downloads
code-server, five extensions, `gh`, `ipykernel` and mise on every cold start,
and that is the real argument for baking, not the tooling policy.

### Restart persistence: the contract

**Everything the startup script installs lands under `$HOME`.** `/home/coder` is
the only volume; the container is recreated from the image on every start, so
anything written to `/tmp`, `/usr` or `/opt` is gone after a stop/start and
re-downloaded on the next one. Each step is guarded on its own artifact, so a
cold start is complete and a warm restart is nearly instant.

What moved to make that true:

- **code-server** installs to `$HOME/.local`, not `/tmp`. Delete
  `$HOME/.local/bin/code-server` to force an upgrade.
- **gh** comes from mise, not apt. apt reinstalled it every start and lost it
  every stop; mise puts it under `$HOME` and gives a newer version (2.97.0
  against the distro's 2.46.0).
- **Extensions** are gated behind
  `$HOME/.local/share/code-server/.extensions-provisioned`, so a warm restart
  skips five network round trips.
- **Generated files are written only when absent**: editor settings, the
  Continue config, and the init hook. A developer's edits survive; deleting a
  file restores the template's version.
- **`~/.workspace-init.sh`** is seeded on first boot and replayed on every
  start. It is the answer for anything that genuinely must live outside
  `$HOME`, such as `sudo apt-get install postgresql-client`. It turns a
  hand-made environment into a reproducible one instead of asking people not to
  use apt.

### Verified on a throwaway workspace

Built `dev-scratch` from nothing, changed it as a developer would, restarted it,
and checked what survived. `dev-travis` was not touched.

| | |
|---|---|
| Cold start, nothing cached | **36s** to agent ready, with code-server, mise, gh 2.97.0, the venv auto-activated, 10 extensions, both kernels, the init hook and the Continue config all present with no manual help |
| Warm restart | **5s** |
| Survived the restart | `pandas` 3.0.5, `node` v22.23.2 via mise, `gh`, `~/NOTES.md`, `~/proj/a.py`, the active venv, a hand-edited Continue config, and `jq` reinstalled by the init hook |

The init hook line is the one worth noting: `jq` was installed with `sudo apt`
into the container, which does not persist, and it was back after the restart
because the hook replayed it.

### keep_locally, and why the first delete failed

Deleting the throwaway workspace failed:

```
Error: Unable to remove Docker image: conflict: unable to delete
codercom/enterprise-base:ubuntu (must be forced) - container ... is using
its referenced image
```

Terraform was trying to delete the **shared** base image. `keep_locally = true`
on `docker_image.main` fixes it, and it matters more than the failed delete
suggests: with no other workspace running, the destroy would have *succeeded*
and every remaining developer would re-pull 1.56 GB on their next start.

The catch: `keep_locally` has to be in the Terraform **state** at destroy time,
not merely in the template. A workspace created before this fix still fails to
delete. Start it once on the current version to refresh its state, or delete it
with `{"transition": "delete", "orphan": true}`, which is what cleaned up
`dev-scratch`. `dev-travis` is in this category until its next restart.

### Continue role note

The `autocomplete` role is deliberately absent. `qwen3-30b` is
Qwen3-30B-A3B-Instruct, which is not a fill-in-the-middle model; pointing tab
completion at it produces confident nonsense mid-line. That role wants a FIM
model such as Qwen2.5-Coder served alongside it.

This is also the answer to giving the coding agent GitHub access. Coder Agents
has no configurable toolset in this build, so the way to extend it is to put
tools in the workspace and let it use the shell: `gh issue list` needs no tool
schema and costs no context.

### Verified on the first build

`dev-travis`, built 2026-08-07 from this template, checked from inside the
running container rather than inferred from the config:

| Claim | Result |
|---|---|
| Build and agent | `workspace_build` succeeded, agent `ready` |
| Agent reaches coderd without the host-gateway mapping | `curl http://coder:7080/healthz` returns 200 |
| Control plane Postgres unreachable | `database` does not resolve (NXDOMAIN) |
| Host services unreachable | `host.docker.internal` not mapped |
| Memory ceiling applied | `Memory=4294967296`, `MemorySwap=4294967296` |
| CPU weight applied | `CpuShares=2048` |
| Network membership | `coder-workspaces` only |
| code-server bound to loopback | `LISTEN 127.0.0.1:13337` |
| gh present | `gh 2.46.0` |

One trap worth recording: the workspace shell's `sh` is dash, which has no
`/dev/tcp`, so a connectivity probe written as `sh -c '</dev/tcp/host/port'`
reports **everything** as unreachable and reads like a broken deployment. Use
`curl`, `getent`, or an explicit `bash -c`.

### Applying changes

The network split changes `docker-compose.yaml`, so it needs one

```sh
sudo docker compose --env-file .env up -d
```

which recreates coderd. State lives in Postgres and the named volumes, and
restart behaviour is verified (see below), so this is safe. Terraform validates
clean (`terraform validate` against v1.15.5, the version bundled in coderd).

## Secrets

`.env` (mode 600, gitignored) holds `TS_AUTHKEY` and `POSTGRES_PASSWORD`.

The auth key is reusable + preauthorized, minted from the Tailscale API key in
`pass tailscale/api-key`, and **expires 2026-11-05**. Because the node's state
lives in the `coder-tailscale` volume and `TS_AUTH_ONCE=true`, expiry does not
knock the running node off the tailnet; it only matters if the volume is lost and
the node must re-register. To mint a replacement:

```sh
curl -s -u "$(pass tailscale/api-key):" -X POST \
  https://api.tailscale.com/api/v2/tailnet/-/keys \
  -H 'Content-Type: application/json' \
  -d '{"capabilities":{"devices":{"create":{"reusable":true,"ephemeral":false,"preauthorized":true,"tags":[]}}},"expirySeconds":7776000,"description":"coder-desktop tailscale sidecar"}'
```

## Host-specific values

| Value | Why |
|---|---|
| `group_add: "125"` | gid of the `docker` group on this host. Verify with `getent group docker`; coderd cannot provision workspaces if it is wrong. |
| `127.0.0.1:7080` | coderd published to loopback only. The tailnet is the front door; nothing is on 0.0.0.0. |
| network name `coder` | Explicit, unprefixed, so templates can attach workspaces to it by literal name. |
