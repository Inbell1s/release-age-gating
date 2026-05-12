# Release Age Gating

> A simple, highly effective defense against npm and PyPI supply‑chain attacks.

Software supply‑chain attacks via package registries (npm, PyPI, …) have become
one of the most reliable ways attackers compromise developer workstations,
CI/CD pipelines, and production systems. Maintainer accounts get phished,
malware is injected into a `postinstall` script, and a poisoned version is
published. Because most installs pull "latest" within minutes of publication —
well before security researchers can detect and yank it — the blast radius is
huge.

The lowest‑friction defense available today is **release age gating**: refuse
to install any version that was published more recently than a chosen
threshold (typically **3–7 days**). That window gives the community time to
detect, report, and remove malicious packages before they reach your machine.
A 7‑day cooldown would have blocked the majority of recent short‑lived attacks
(e.g. the [TanStack compromise](https://tanstack.com) that affected 42 packages
with credential‑stealing malware).

This repo ships a small tool, **`cooldown.sh`**, that configures this defense
across every major package manager in one shot, plus copy‑pasteable example
configs.

---

## Quickstart

Apply a 7‑day cooldown for the current user, across every package manager
that supports it:

```bash
./cooldown.sh apply
```

Apply it to a specific project (writes config files into the repo):

```bash
./cooldown.sh apply --project ~/work/my-app --days 7
```

Audit what's currently configured:

```bash
./cooldown.sh check
```

Preview without writing anything:

```bash
./cooldown.sh apply --dry-run
```

Pick a subset of managers, and also enable script‑disabling hardening:

```bash
./cooldown.sh apply --managers npm,pnpm --harden
```

`./cooldown.sh help` shows every option.

### What it touches

| Manager | Global file                              | Project file                      | Setting                             | Unit             |
| ------- | ---------------------------------------- | --------------------------------- | ----------------------------------- | ---------------- |
| npm     | `~/.npmrc`                               | `.npmrc`                          | `min-release-age`                   | days             |
| pnpm    | `~/.npmrc`                               | `.npmrc` + `pnpm-workspace.yaml`  | `minimum-release-age` / `minimumReleaseAge` | minutes  |
| bun     | `~/.bunfig.toml`                         | `bunfig.toml`                     | `[install] minimumReleaseAge`       | seconds          |
| yarn    | `~/.yarnrc.yml`                          | `.yarnrc.yml`                     | `npmMinimalAgeGate`                 | duration (`7d`)  |
| uv      | `~/.config/uv/uv.toml`                   | `pyproject.toml` or `uv.toml`     | `[tool.uv] exclude-newer`           | duration string  |
| pip     | `~/.config/pip/pip.conf`                 | `pip.conf`                        | `[install] uploaded-prior-to`       | ISO‑8601 (`P7D`) |

### Supported package manager versions

| Manager | **Minimum** version | Verified in functional test | Notes |
| ------- | ------------------- | --------------------------- | ----- |
| npm     | **11.10.0** (Feb 2026, [PR](https://github.com/npm/cli/issues/8570)) | **11.12.1** | Earlier npm silently ignores `min-release-age` |
| pnpm    | **10.16.0** ([release notes](https://github.com/pnpm/pnpm.io/blob/main/blog/releases/10.16.md)) | **11.1.0** | Default cooldown of 1 day was added in pnpm 11 |
| bun     | **~1.2.x** ([completed Oct 2025](https://github.com/oven-sh/bun/issues/22679)) | **1.3.13** | Latest stable recommended |
| yarn    | **4.10.0** (Berry) ([PR #6901](https://github.com/yarnpkg/berry/pull/6901)) | **4.14.1** | Yarn Classic (1.x) NOT supported — use Berry |
| uv      | recent (`exclude-newer` has been present since early 0.x) | **0.11.13** | — |
| pip     | **26.0** ([docs](https://pip.pypa.io)) | **26.1.1** | Earlier pip silently ignores `uploaded-prior-to` |

> **Heads up:** Distro package repos often ship outdated versions —
> Ubuntu 24.04 currently has npm 9.2.0 and pip 24.0, both of which
> **silently ignore** these settings (the config is loaded but never
> enforced). `cooldown.sh apply` warns when the detected version is too
> old. Upgrade with:
>
> ```bash
> npm install -g npm@latest                 # need ≥ 11.10
> python -m pip install --upgrade pip       # need ≥ 26.0 (use a venv)
> ```
>
> For the Node toolchain, the easiest way to get a working baseline in CI
> is the official `node:24-bookworm-slim` image, which ships npm 11.12.1
> directly. The `node:22` image's bundled npm 10.9.7 has a known
> self-upgrade bug.

The script writes each setting inside per‑manager marker comments so it can be
re‑run safely (idempotent) and the block is easy to spot or remove:

```ini
# >>> release-age-gating:npm >>>
min-release-age=7
# <<< release-age-gating:npm <<<
```

Tools that aren't installed locally are still configured — the file becomes
effective once the tool is installed.

---

## Manual configuration

If you'd rather copy a snippet by hand, see `examples/`:

```
examples/
  .npmrc              # npm + pnpm
  pnpm-workspace.yaml # pnpm (workspace)
  bunfig.toml         # bun
  .yarnrc.yml         # yarn
  uv.toml             # uv (global)
  pyproject.toml      # uv (per-project)
  pip.conf            # pip 26+
  renovate.json       # bot: Renovate
  dependabot.yml      # bot: Dependabot
```

### JavaScript ecosystem

**npm** (v11.10+, Feb 2026) — `~/.npmrc` or project `.npmrc`:

```ini
min-release-age=7
ignore-scripts=true
```

**pnpm** — same `~/.npmrc`, or workspace‑level `pnpm-workspace.yaml`:

```yaml
minimumReleaseAge: 10080   # minutes (7 days)
# minimumReleaseAgeExclude: [webpack, react]
```

**bun** — `bunfig.toml`:

```toml
[install]
minimumReleaseAge = 604800   # seconds (7 days)
```

**Yarn** — `.yarnrc.yml`:

```yaml
npmMinimalAgeGate: 7d
```

### Python ecosystem

**uv** (recommended) — `~/.config/uv/uv.toml` (global) or `pyproject.toml`:

```toml
[tool.uv]
exclude-newer = "7 days"
```

**pip** (v26+) — `~/.config/pip/pip.conf`:

```ini
[install]
uploaded-prior-to = P7D
```

Or pass it on the command line:

```bash
pip install -r requirements.txt --uploaded-prior-to=P7D
```

### Update bots

Align your bots so they don't re‑introduce brand‑new versions:

- **Renovate** — `minimumReleaseAge: "7 days"` in `renovate.json`.
- **Dependabot** — per‑ecosystem `cooldown.default-days: 7` in
  `.github/dependabot.yml`.

---

## Verification

The shipped configs and the script behavior are continuously verified by
two test suites under `test/`:

- **`test/in-container.sh`** — 62 unit assertions that run under
  `ubuntu:24.04` and verify file generation, idempotency, marker‑block
  isolation, the `check` audit, TOML/INI validity, etc. **No network and
  no real installs.**
- **`test/functional-in-container.sh`** — 8 end-to-end assertions that
  run under `node:24-bookworm-slim` + a Python venv with pip 26 / uv
  latest, apply a deliberately impossible cooldown (`--days 99999`), and
  attempt real installs of `lodash` and `requests` against the public
  npm and PyPI registries. **Every manager must refuse** with an error
  message that names the gate.

Run them yourself:

```bash
# Unit suite
docker run --rm -v $PWD:/repo:ro \
  -e DEBIAN_FRONTEND=noninteractive ubuntu:24.04 bash -c '
    apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      ca-certificates python3 python3-pip npm >/dev/null
    bash /repo/test/in-container.sh'

# Functional E2E suite
docker run --rm -v $PWD:/repo:ro \
  -e DEBIAN_FRONTEND=noninteractive node:24-bookworm-slim bash -c '
    apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      ca-certificates curl python3 python3-pip python3-venv >/dev/null
    corepack enable
    corepack prepare pnpm@latest --activate
    corepack prepare yarn@stable --activate
    npm install -g bun
    python3 -m venv /opt/venv
    /opt/venv/bin/pip install --upgrade pip uv
    PATH="/opt/venv/bin:$PATH" bash /repo/test/functional-in-container.sh'
```

---

## Recommended workstation baseline

1. **Set 7 days globally** (drop to 3 days for fast‑moving non‑critical tools).
2. **Use lockfiles aggressively** (`package-lock.json`, `pnpm-lock.yaml`,
   `uv.lock`, `requirements.txt` with hashes).
3. **Disable lifecycle scripts** where you can (`ignore-scripts=true` for npm).
4. **Align bots** (Dependabot, Renovate) with the same cooldown.
5. **Layered detection**: run `npm audit`, `pip-audit`, or [Socket](https://socket.dev)
   on top — gating is preventive, scanners are detective.

---

## Trade‑offs

**Pros**

- Extremely effective against zero‑day / timed attacks.
- Zero performance cost — the registry already exposes publish timestamps.
- Works on **transitive** dependencies, not just direct ones.
- Almost no maintenance — set once and forget.

**Cons**

- A few days of delay on legitimate brand‑new releases. Mitigations:
  - Maintain an allow‑list (e.g. pnpm's `minimumReleaseAgeExclude`,
    Renovate per‑package overrides).
  - Temporarily lower the threshold via `--days 1` when you genuinely need
    a fresh release.

---

## Bottom line

One or two lines in a config file dramatically reduce your exposure to the
single most common supply‑chain attack pattern in 2026. It turns a reactive
*"hope the registry catches it"* situation into proactive, reliable
protection — for both workstations and CI.

```bash
./cooldown.sh apply           # do it now, takes < 1 second
./cooldown.sh check           # verify
```

---

## References

- npm release notes — `min-release-age` (v11.10, Feb 2026)
- pnpm — [`minimumReleaseAge`](https://pnpm.io)
- Bun — `bunfig.toml` install settings
- Yarn — `npmMinimalAgeGate`
- uv — [`exclude-newer`](https://news.ycombinator.com)
- pip — [`--uploaded-prior-to` (PEP‑style duration)](https://pip.pypa.io)
- [socket.dev](https://socket.dev) — registry monitoring
