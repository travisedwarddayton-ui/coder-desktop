terraform {
  required_providers {
    coder  = { source = "coder/coder" }
    docker = { source = "kreuzwerker/docker" }
  }
}

# THE IMPORTANT BIT.
#
# The agent bootstrap script normally bakes in CODER_ACCESS_URL, which here is
# https://coder.tail944d3b.ts.net -- a MagicDNS name a workspace container
# cannot resolve. The agent would fail to call home and the workspace would
# build but show no terminal, IDEs or apps.
#
# Overriding the provider url per-template points the agent at the in-network
# address instead. Humans still use the tailnet URL; agents use this one.
provider "coder" {
  url = "http://coder:7080"
}

provider "docker" {}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

# coderd injects a default GitHub external auth app (device flow). Its provider
# id is "github" -- confirmed against the running v2.36.0 binary, which carries
# no "primary-github" identifier.
#
# The developer authorises this once from the workspace page. The token is held
# by coderd and injected as an env var below, so it never lands on the
# workspace disk and is not shared between developers.
# coderd injects a default GitHub external auth app (device flow), provider id
# "github", confirmed against the running v2.36.0 binary.
#
# Including this block costs nothing here, because the authorisation is NOT
# optional on this deployment either way. Verified the hard way: with this
# block deleted and every textual trace of it removed, coderd still recorded
# [{"id": "github"}] on the template version and still refused workspace
# creation with 403 "External authentication is required". The requirement
# comes from the injected default provider, not from template content, and
# `optional = true` does not survive the template import.
#
# So every developer completes the GitHub device flow once before their first
# workspace. Given that, we may as well take the token: coderd holds it and
# the agent injects it below, so it never lands on the workspace disk and is
# never shared between developers.
data "coder_external_auth" "github" {
  id = "github"
}

# Sizing is a workspace parameter rather than a template constant so one
# template serves every developer. Both are mutable: changing them and
# restarting the workspace resizes it without a rebuild.
data "coder_parameter" "cpu" {
  name         = "cpu"
  display_name = "CPU cores"
  description  = "Scheduling weight relative to other workspaces. Not a hard cap: an idle box still lets a workspace burst."
  type         = "number"
  default      = "2"
  icon         = "/icon/memory.svg"
  mutable      = true
  order        = 1
  validation {
    min = 1
    max = 8
  }
}

data "coder_parameter" "memory" {
  name         = "memory"
  display_name = "Memory (GiB)"
  description  = "Hard ceiling. The workspace is OOM-killed at this limit instead of taking the host down with it."
  type         = "number"
  default      = "4"
  icon         = "/icon/memory.svg"
  mutable      = true
  order        = 2
  validation {
    min = 2
    max = 16
  }
}

resource "coder_agent" "main" {
  arch = "amd64"
  os   = "linux"

  # Injected into the developer's shells by the agent. gh and git both read
  # these, so no credential ever touches the workspace filesystem.
  env = {
    GH_TOKEN     = data.coder_external_auth.github.access_token
    GITHUB_TOKEN = data.coder_external_auth.github.access_token
  }

  startup_script = <<-EOT
    set -e

    # code-server: browser IDE, served path-based (no wildcard DNS available).
    curl -fsSL https://code-server.dev/install.sh | sh -s -- --method=standalone --prefix=/tmp/code-server

    # Extensions, installed before code-server starts so they are present on
    # first open. code-server resolves from Open VSX, not the Microsoft
    # marketplace; all of these were confirmed to exist there.
    #
    # Continue is the AI extension, pointed at the local vLLM below. The
    # python/jupyter set is what makes a .ipynb actually runnable: without
    # ms-toolsai.jupyter there is no notebook kernel picker at all, and
    # without ms-python.python nothing knows which interpreter to offer it.
    for ext in Continue.continue \
               ms-python.python \
               ms-python.debugpy \
               ms-toolsai.jupyter \
               ms-toolsai.jupyter-renderers; do
      /tmp/code-server/bin/code-server --install-extension "$ext" || \
        echo "extension $ext failed to install; IDE still usable" >&2
    done

    # A Python environment notebooks can actually attach to.
    #
    # Ubuntu marks the system interpreter EXTERNALLY-MANAGED (PEP 668), so
    # `pip install ipykernel` into it is refused, and a notebook with no
    # ipykernel anywhere has no kernel to start. A venv fixes both. It lives on
    # the home volume, so it survives restarts and the download is paid once.
    if [ ! -x "$HOME/.venvs/dev/bin/python" ]; then
      python3 -m venv "$HOME/.venvs/dev"
      "$HOME/.venvs/dev/bin/pip" install -q --upgrade pip
      "$HOME/.venvs/dev/bin/pip" install -q ipykernel
      "$HOME/.venvs/dev/bin/python" -m ipykernel install --user \
        --name dev --display-name "Python (workspace venv)"
    fi

    # Belt and braces. The kernel picker also offers the system interpreter as
    # "Python 3.14.4", and picking it fails with "requires the ipykernel
    # package" no matter what the venv contains. Rather than rely on the
    # developer choosing correctly, give the system interpreter a kernel too.
    # --break-system-packages is what PEP 668 requires here; as a non-root user
    # it installs into ~/.local, which is on the home volume, so it persists
    # and is not a system-wide change.
    python3 -c "import ipykernel" 2>/dev/null || \
      python3 -m pip install -q --break-system-packages ipykernel

    # Point the Python extension at that venv so the notebook kernel is
    # preselected rather than something the developer has to hunt for.
    # Written once: a developer's own settings are not clobbered on restart.
    mkdir -p "$HOME/.local/share/code-server/User"
    if [ ! -f "$HOME/.local/share/code-server/User/settings.json" ]; then
      cat > "$HOME/.local/share/code-server/User/settings.json" <<'JSONEOF'
    {
      "python.defaultInterpreterPath": "/home/coder/.venvs/dev/bin/python",
      "python.venvPath": "/home/coder/.venvs",
      "python.venvFolders": ["dev"],
      "python.terminal.activateEnvironment": true,
      "jupyter.askForKernelRestart": false
    }
    JSONEOF
    fi

    # http://llm:8000 is the socat forwarder on the workspace network, the only
    # route out of a workspace to this host. contextLength stays under vLLM's
    # max_model_len of 24576, and maxTokens under what is left after it.
    #
    # Deliberately no autocomplete role: qwen3-30b is Qwen3-30B-A3B-Instruct,
    # which is not a fill-in-the-middle model. Wiring it to tab completion
    # produces confident nonsense mid-line. A FIM model such as Qwen2.5-Coder
    # served alongside it is what that role wants.
    mkdir -p "$HOME/.continue"
    cat > "$HOME/.continue/config.yaml" <<'YAMLEOF'
    name: deathstar-local
    version: 0.0.1
    schema: v1
    models:
      - name: Qwen3 30B (local)
        provider: openai
        model: qwen3-30b
        apiBase: http://llm:8000/v1
        apiKey: local-vllm-no-auth
        roles:
          - chat
          - edit
          - apply
        defaultCompletionOptions:
          maxTokens: 4096
          contextLength: 20000
    YAMLEOF

    # Bind explicitly to loopback. With --auth none, a 0.0.0.0 bind would let
    # any other container on the workspace network open this developer's IDE.
    /tmp/code-server/bin/code-server --auth none --bind-addr 127.0.0.1:13337 >/tmp/code-server.log 2>&1 &

    # Self-service toolchains, so nobody has to ask an admin for a language.
    #
    # The base image ships python, git, make and gcc and nothing else: no node,
    # go, rustc or java. mise installs any of them, at any version, into $HOME.
    # No sudo, and it lives on the home volume, so unlike `sudo apt install` it
    # survives the workspace restart that recreates this container from the
    # image. A developer runs `mise use -g node@22` and is done.
    if [ ! -x "$HOME/.local/bin/mise" ]; then
      curl -fsSL https://mise.run | sh || echo "mise install failed" >&2
    fi
    grep -q 'mise activate' "$HOME/.bashrc" 2>/dev/null || \
      echo 'eval "$(~/.local/bin/mise activate bash)"' >> "$HOME/.bashrc"

    # Activate the workspace venv in interactive shells, so a plain
    # `pip install` works instead of hitting the PEP 668 refusal that the
    # system interpreter gives. A project venv activated afterwards still wins.
    grep -q '.venvs/dev/bin/activate' "$HOME/.bashrc" 2>/dev/null || \
      echo '[ -f "$HOME/.venvs/dev/bin/activate" ] && . "$HOME/.venvs/dev/bin/activate"' >> "$HOME/.bashrc"

    # gh, for the agent and the developer alike: `gh issue list`, `gh pr view`.
    # Guarded so a workspace still starts if the box is offline or apt is slow.
    if ! command -v gh >/dev/null 2>&1; then
      sudo apt-get update -qq && sudo apt-get install -y -qq gh || \
        echo "gh install failed; workspace still usable" >&2
    fi
    command -v gh >/dev/null 2>&1 && gh auth setup-git || true
  EOT

  metadata {
    display_name = "CPU Usage"
    key          = "cpu"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "RAM Usage"
    key          = "ram"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Home Disk"
    key          = "disk"
    script       = "coder stat disk --path $HOME"
    interval     = 60
    timeout      = 1
  }
}

resource "coder_app" "code-server" {
  agent_id     = coder_agent.main.id
  slug         = "code-server"
  display_name = "code-server"
  url          = "http://localhost:13337/"
  icon         = "/icon/code.svg"
  subdomain    = false # must be false: no wildcard access URL on MagicDNS
  share        = "owner"

  healthcheck {
    url       = "http://localhost:13337/healthz"
    interval  = 5
    threshold = 6
  }
}

# One volume per workspace, so developers cannot read each other's files.
# Note this is not disk-quota'd: it shares /var/lib/docker with everything else
# on the host. See README for the reclaim story.
resource "docker_volume" "home" {
  name = "coder-${data.coder_workspace.me.id}-home"
  lifecycle {
    ignore_changes = all
  }
}

resource "docker_image" "main" {
  name = "codercom/enterprise-base:ubuntu"
}

resource "docker_container" "workspace" {
  count = data.coder_workspace.me.start_count
  image = docker_image.main.name
  name  = "coder-${data.coder_workspace_owner.me.name}-${lower(data.coder_workspace.me.name)}"

  hostname = data.coder_workspace.me.name

  # No localhost->host.docker.internal rewrite and no host-gateway mapping.
  # The stock template needs both because the agent calls back to an access URL
  # on the host; here the coder provider url above is already in-network
  # (http://coder:7080), so the rewrite was a no-op and the host mapping was
  # pure attack surface -- it would have given every developer's workspace a
  # route to every service on this box, vLLM and the lakehouse included.
  # If an agent ever fails to connect, this comment is the first place to look.
  entrypoint = ["sh", "-c", coder_agent.main.init_script]
  env        = ["CODER_AGENT_TOKEN=${coder_agent.main.token}"]

  # Isolation, layer 1: resources.
  # A hard memory ceiling matters more than it looks on this host. earlyoom
  # SIGKILLs the heaviest process when the box gets tight, and the heaviest
  # process is usually vLLM or a GPU job, not the workspace that caused it.
  # memory_swap is pinned equal to memory because a memory limit alone is
  # escapable through swap, and this host runs zram.
  memory      = tonumber(data.coder_parameter.memory.value) * 1024
  memory_swap = tonumber(data.coder_parameter.memory.value) * 1024
  cpu_shares  = tonumber(data.coder_parameter.cpu.value) * 1024

  # Isolation, layer 2: network.
  # Workspaces sit on coder-workspaces, NOT on the coder network. coderd joins
  # both, so http://coder:7080 still resolves, while the control plane Postgres
  # stays on coder alone and is unreachable from any workspace.
  networks_advanced {
    name = "coder-workspaces"
  }

  volumes {
    container_path = "/home/coder"
    volume_name    = docker_volume.home.name
    read_only      = false
  }
}
