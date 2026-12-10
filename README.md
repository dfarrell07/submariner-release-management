# Submariner Release Management

Submariner release orchestration via Konflux. See the [current work map](plans/current-work.md) for planning and release handoffs.

## Usage

```bash
# Login to cluster
oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/

# Show available commands
make

# Configure downstream for new Y-stream version
make configure-downstream VERSION=0.24

# Create component release (requires cluster login)
make create-component-release VERSION=0.22.1              # Stage (default)
make create-component-release VERSION=0.22.1 TYPE=prod    # Production

# Create FBC releases (requires cluster login)
make create-fbc-releases VERSION=0.22.1              # Stage (default)
make create-fbc-releases VERSION=0.22.1 TYPE=prod    # Production

# Setup Konflux CI/CD for component on new release branch
make konflux-component-setup REPO=operator VERSION=0.24
make konflux-component-setup REPO=submariner COMPONENT=submariner-gateway VERSION=0.24

# Setup Konflux CI/CD for bundle on new release branch
make konflux-bundle-setup VERSION=0.24

# Update bundle component image SHAs from Konflux snapshots
make bundle-image-update                              # Auto-detect from branch
make bundle-image-update VERSION=0.21.2               # Version bump
make bundle-image-update VERSION=0.21.2 SNAPSHOT=submariner-0-21-xxxxx

# One-time setup for RPM lockfiles. Registers this machine with the team's shared
# Red Hat credentials (sealed in secrets/entitlements.asc) and logs in to
# registry.redhat.io. Asks for the team password once and can remember it.
make setup-entitlements
make check-entitlements                          # Verify only, changes nothing
# Key holder only: create or rotate the sealed credentials, then commit the file.
make seal-entitlements                           # NEW_PASSWORD=1 to also change the team password

# Update RPM lockfiles (requires entitlements, registry auth)
make rpm-lockfile-update                         # Auto-detect branch
make rpm-lockfile-update BRANCH=0.21             # Specify branch
make rpm-lockfile-update COMPONENT=gateway       # Filter by component

# Validate locally (no cluster access needed)
make test

# Validate one release YAML, with cluster checks and CVE verification (requires cluster login)
make validate-file-remote FILE=releases/0.22/stage/submariner-0-22-1-stage-20260319-01.yaml

# Apply release; runs the validation above first (requires cluster login)
make apply FILE=releases/0.20/stage/submariner-0-20-2-stage-20250930-01.yaml

# Watch release (requires cluster login)
make watch NAME=submariner-0-20-2-stage-20250930-01

# Add release notes to stage release (requires acli authentication)
# Collecting unpublished CVE trackers requires cluster access to read the stage snapshot and registry access via skopeo to inspect its component images.
make add-release-notes VERSION=0.22.1                          # Auto-find latest stage YAML
make add-release-notes VERSION=0.22.1 STAGE_YAML=...           # Use specific YAML
make review-release-notes VERSION=0.22.1                       # Prepare active-agent review bundles

# Get FBC catalog URLs for QE sharing (requires cluster login or skopeo)
make get-fbc-urls VERSION=0.24.0                          # All OCP versions
make get-fbc-urls VERSION=0.24.0 OCP=4.21                 # Single OCP version
make get-fbc-urls VERSION=0.24.0 OCP=4.21 RAW_URL=true    # quay URL only
make get-fbc-urls VERSION=0.24.0 PROD_INDEX=true           # Prod operator index URLs

# Verify CVE fixes via Clair reports (requires oc login, auto-runs in add-release-notes)
make verify-cve-fixes STAGE_YAML=releases/0.22/stage/submariner-0-22-1-stage-20260319-01.yaml
```

### Jira login

Release notes, the release tracker and autorelease use `acli`. Log in once:

1. Create an API token **without scopes** at <https://id.atlassian.com/manage-profile/security/api-tokens>.
2. Log in with your email, then paste the token at the prompt and press Enter. `--token` reads standard input,
   and this keeps the token off the screen, out of shell history and out of files.

   ```bash
   (set +x; printf 'Jira API token: ' >&2; read -rs t; echo >&2; printf '%s\n' "$t") | acli jira auth login --site redhat.atlassian.net --email you@redhat.com --token
   ```

3. Check it with `acli jira auth status`.

## macOS

Scripts need Homebrew bash and GNU tools. `make` puts them on `PATH`, and so does a script run directly
([`scripts/lib/platform.sh`](scripts/lib/platform.sh)). This needs macOS 12.3 or newer.

```bash
brew install bash coreutils findutils gnu-sed grep gnupg jq yq yamllint
```

`make test` also needs `shellcheck`, `node` (for `npx`) and `gitlint`. It and `make add-fbc-ocp-version`
need a `python3` that can import `yaml` (PyYAML). Homebrew's Python refuses `pip install`, so use a
virtual environment and put it first on `PATH`:

```bash
python3 -m venv ~/.venvs/srm && ~/.venvs/srm/bin/pip install pyyaml
export PATH="$HOME/.venvs/srm/bin:$PATH"
```

### RPM lockfiles on macOS

`setup-entitlements` and `rpm-lockfile-update` need `subscription-manager`, so they re-run themselves in a Linux VM
([Lima](https://lima-vm.io) 2.0+). Needs `brew install lima gh`, `gh auth login`, git `user.name`/`user.email`, and the
Submariner repos in `SUBMARINER_BASE` (default `~/go/src/submariner-io`).

```bash
make linux-vm-setup      # once; first boot takes minutes
make linux-vm-check
make setup-entitlements  # once
make rpm-lockfile-update BRANCH=0.25
```

The VM mounts this repo and `SUBMARINER_BASE` at the host paths. Prompts, logs and the saved team password are in the VM
(`limactl shell submariner-release`). `make linux-vm-check` also checks that a container can write to the mounted repos.
Jira tracker updates and `AUTORELEASE_PUSH_LOG` are not available there.

If downloads fail with HTTP 403 or `make check-entitlements` prints "Entitlement grants no RHEL repository access",
the registration may be stale: run `make setup-entitlements FORCE=1`.

To change `SUBMARINER_BASE`, run `limactl shell submariner-release sudo subscription-manager unregister`,
`limactl delete -f submariner-release`, then `make linux-vm-setup`.

`rpm-lockfile-update` also refreshes digest-pinned base images, which needs `skopeo` and `jq`. A VM created before they
were required needs `limactl shell submariner-release sudo dnf install -y skopeo jq`. Registry auth is the login from
`make setup-entitlements`.

## Claude Skills

```bash
/plugin marketplace add submariner-release https://github.com/stolostron/submariner-release-management
/plugin install release-management@submariner-release
```

| Command                                        | Purpose                                        |
|------------------------------------------------|------------------------------------------------|
| `/release-management:learn-release`            | Learn 20-step release workflow                 |
| `/release-management:release-ls`               | Check release status                           |
| `/release-management:configure-downstream`     | Create Konflux app for new version             |
| `/release-management:add-fbc-ocp-version`      | Add FBC support for new OCP version            |
| `/release-management:add-team-member`          | Add user to Submariner Konflux RBAC            |
| `/release-management:konflux-ci-fix`           | Fix Konflux CI Enterprise Contract issues      |
| `/release-management:konflux-component-setup`  | Automate Konflux component setup on new branch |
| `/release-management:bundle-image-update`      | Update bundle image SHAs from snapshots        |
| `/release-management:add-release-notes`        | Add release notes from Jira, per-issue review  |
| `/release-management:rpm-lockfile-update`      | Update RPM lockfiles across repos              |
| `/release-management:konflux-bundle-setup`     | Automate Konflux bundle setup on new branch    |
| `/release-management:create-component-release` | Create component release (stage or prod)       |
| `/release-management:create-fbc-release`       | Create FBC releases for all OCP versions       |
| `/release-management:get-fbc-urls`             | Get FBC catalog URLs for QE sharing            |

See [.claude/SKILLS.md](.claude/SKILLS.md).

## Codex Skills

Codex discovers repository skills through the relative `.agents/skills` symlink
to `skills/`; no separate installation or skill copy is needed. Type `$` to select
a skill, for example `$release-management:autorelease 0.25.1` or
`$release-management:release-ls 0.25.1`. Use the displayed name if your client omits
the plugin prefix. The skill files and release scripts are shared with Claude.

Start Codex at this checkout (or open a new session after updating it).
Follow [AGENTS.md](AGENTS.md) for explicit argument binding in legacy examples.
The link enables discovery; it does not change release-script behavior.
In particular, normal `autorelease` execution writes to Jira and can push branches,
create PRs, and enable PR auto-merge. It requires explicit authorization for those
actions. Use `--dry-run` to preview.
