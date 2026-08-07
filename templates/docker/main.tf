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

    # THE RULE FOR THIS SCRIPT: everything installs under $HOME.
    #
    # /home/coder is the only volume. The container is recreated from the image
    # on every start, so anything written to /tmp, /usr or /opt is gone after a
    # stop/start and gets re-downloaded on the next one. Every step below is
    # guarded on its own artifact, so a cold start is complete and a warm
    # restart is nearly instant and needs no network.
    #
    # Files this script generates for the developer (editor settings, Continue
    # config, the init hook) are written only when absent. A developer's edits
    # survive restarts; deleting a file restores the template's version.
    export PATH="$HOME/.local/share/mise/shims:$HOME/.local/bin:$PATH"

    # --- mise: language runtimes and CLI tools, all under $HOME --------------
    # The base image ships python, git, make and gcc and nothing else: no node,
    # go, rustc or java. mise installs any of them at any version without sudo,
    # and unlike `sudo apt install` the result survives a restart.
    # A developer runs `mise use -g node@22` and is done.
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

    # --- gh ------------------------------------------------------------------
    # Through mise, not apt. apt puts it in the container, so it was reinstalled
    # on every start and lost on every stop. mise puts it under $HOME, and gives
    # a newer version than the distro package.
    command -v gh >/dev/null 2>&1 || \
      "$HOME/.local/bin/mise" use -g gh@latest || \
      echo "gh install failed; workspace still usable" >&2
    command -v gh >/dev/null 2>&1 && gh auth setup-git || true

    # --- code-server ---------------------------------------------------------
    # Installed to $HOME/.local, not /tmp, so a restart reuses it instead of
    # re-downloading. Delete $HOME/.local/bin/code-server to force an upgrade.
    if [ ! -x "$HOME/.local/bin/code-server" ]; then
      curl -fsSL https://code-server.dev/install.sh | \
        sh -s -- --method=standalone --prefix="$HOME/.local"
    fi

    # Extensions live in $HOME too, so this is a first-boot cost only. The
    # marker file is what makes a warm restart skip five network round trips.
    # code-server resolves from Open VSX, not the Microsoft marketplace; all of
    # these were confirmed to exist there.
    #
    # Continue is the AI extension, pointed at the local vLLM below. The
    # python/jupyter set is what makes a .ipynb actually runnable: without
    # ms-toolsai.jupyter there is no notebook kernel picker at all, and
    # without ms-python.python nothing knows which interpreter to offer it.
    if [ ! -f "$HOME/.local/share/code-server/.extensions-provisioned" ]; then
      for ext in Continue.continue \
                 ms-python.python \
                 ms-python.debugpy \
                 ms-toolsai.jupyter \
                 ms-toolsai.jupyter-renderers; do
        "$HOME/.local/bin/code-server" --install-extension "$ext" || \
          echo "extension $ext failed to install; IDE still usable" >&2
      done
      mkdir -p "$HOME/.local/share/code-server"
      touch "$HOME/.local/share/code-server/.extensions-provisioned"
    fi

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
    if [ ! -f "$HOME/.continue/config.yaml" ]; then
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
    fi

    # --- the developer's own setup, replayed every start ---------------------
    # Anything installed with sudo lands in the container, not the volume, so it
    # is gone after a stop/start. Rather than tell people not to use apt, give
    # them a script that is replayed on every start. It lives in $HOME, so it
    # persists, and it turns a hand-made environment into a reproducible one.
    if [ ! -f "$HOME/.workspace-init.sh" ]; then
      cat > "$HOME/.workspace-init.sh" <<'INITEOF'
    #!/usr/bin/env bash
    # Runs on every workspace start, as you, with passwordless sudo available.
    #
    # Put anything here that lives OUTSIDE /home/coder and would otherwise be
    # lost when the workspace restarts. For example:
    #
    #   sudo apt-get update -qq && sudo apt-get install -y -qq postgresql-client
    #
    # You do NOT need this for anything under $HOME. mise tools, venvs, pipx
    # installs, editor extensions and your dotfiles already survive restarts.
    #
    # Keep it idempotent: it runs again every single start.
    INITEOF
      chmod +x "$HOME/.workspace-init.sh"
    fi
    "$HOME/.workspace-init.sh" || \
      echo "~/.workspace-init.sh failed; workspace still usable" >&2

    # Started last, so the IDE only appears once the environment behind it is
    # ready. Bound explicitly to loopback: with --auth none, a 0.0.0.0 bind
    # would let any other container on the workspace network open this
    # developer's IDE.
    "$HOME/.local/bin/code-server" --auth none --bind-addr 127.0.0.1:13337 \
      >"$HOME/.code-server.log" 2>&1 &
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

  # Without this, deleting a workspace tries to delete the base image, which is
  # shared with every other workspace on this host. Found by deleting a
  # throwaway workspace while dev-travis was running:
  #
  #   Error: Unable to remove Docker image: conflict: unable to delete
  #   codercom/enterprise-base:ubuntu (must be forced) - container ... is using
  #   its referenced image
  #
  # The delete build fails and the workspace is left half-removed. Worse, with
  # no other workspace running it would succeed, and every remaining developer
  # would re-pull 1.56 GB on their next start.
  keep_locally = true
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
