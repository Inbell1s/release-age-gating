#!/usr/bin/env bash
# Functional end-to-end verification: prove that the configs cooldown.sh
# writes are actually OBEYED by each package manager.
#
# Strategy:
#   1. Apply a cooldown so extreme that NO published version of any package
#      can satisfy it (--days 99999  ≈ 273 years).
#   2. Attempt a real install of a popular package against the live registry.
#   3. The install MUST fail. If it succeeds, the gate is not being enforced.
#   4. Then re-apply with --days 1, install an OLD pinned version → must succeed.

set -u

REPO=${REPO:-/repo}
CL="$REPO/cooldown.sh"

PASS=0
FAIL=0
FAILED=()
note()  { printf '\n\033[1;34m== %s ==\033[0m\n' "$*"; }
pass()  { PASS=$((PASS+1)); printf '  \033[32m✔\033[0m %s\n' "$*"; }
fail()  { FAIL=$((FAIL+1)); FAILED+=("$*"); printf '  \033[31m✘ %s\033[0m\n' "$*"; }
sub()   { sed 's/^/        /' "$1" 2>/dev/null | head -8; }

# expect_fail NAME LOGFILE  GREP_PATTERN  COMMAND...
# Runs COMMAND, expects non-zero exit AND log to mention the gate.
expect_fail() {
  local name="$1" log="$2" pat="$3"; shift 3
  if "$@" >"$log" 2>&1; then
    fail "$name (install unexpectedly SUCCEEDED — gate not enforced)"
    sub "$log"
    return
  fi
  if grep -qiE "$pat" "$log"; then
    pass "$name (refused, log matches /$pat/)"
  else
    fail "$name (refused but log doesn't mention the gate)"
    sub "$log"
  fi
}

note "Versions of installed package managers"
for t in node npm pnpm bun yarn python3 pip3 uv; do
  if command -v $t >/dev/null 2>&1; then
    printf '  %-8s %s\n' "$t" "$($t --version 2>&1 | head -n1)"
  else
    printf '  %-8s NOT INSTALLED\n' "$t"
  fi
done

# ---------------------------------------------------------------------------
# Step 1: extreme cooldown — apply via cooldown.sh
# ---------------------------------------------------------------------------
PROJ=$(mktemp -d)
cd "$PROJ"
echo "Project dir: $PROJ"
"$CL" apply --project "$PROJ" --days 99999 >/dev/null 2>&1
echo
echo "Generated config files:"
for f in .npmrc bunfig.toml .yarnrc.yml uv.toml pip.conf pnpm-workspace.yaml; do
  [ -f "$PROJ/$f" ] && { echo "  --- $f ---"; sed 's/^/    /' "$PROJ/$f"; }
done

# A minimal package.json so npm / pnpm / bun have a project to work in
cat > package.json <<'EOF'
{ "name": "cooldown-test", "version": "0.0.0", "private": true }
EOF

# ---------------------------------------------------------------------------
# npm
# ---------------------------------------------------------------------------
if command -v npm >/dev/null 2>&1; then
  note "npm: install lodash with min-release-age=99999 (MUST FAIL)"
  NPM_VER=$(npm --version)
  NPM_MAJOR=${NPM_VER%%.*}
  NPM_MINOR=$(echo "$NPM_VER" | cut -d. -f2)
  if [ "$NPM_MAJOR" -lt 11 ] || { [ "$NPM_MAJOR" -eq 11 ] && [ "$NPM_MINOR" -lt 10 ]; }; then
    echo "  ! npm $NPM_VER is too old for min-release-age (need ≥11.10) — skipping"
  else
    expect_fail "npm refuses install" /tmp/npm.log \
      "(release-age|too new|cooldown|minimum|published|EAGE|release age)" \
      npm install --no-fund --no-audit --no-save lodash
  fi
fi

# ---------------------------------------------------------------------------
# pnpm
# ---------------------------------------------------------------------------
if command -v pnpm >/dev/null 2>&1; then
  note "pnpm: install lodash with minimum-release-age (MUST FAIL)"
  rm -rf node_modules
  expect_fail "pnpm refuses install" /tmp/pnpm.log \
    "(release.age|too new|cooldown|minimum|ERR_PNPM|published)" \
    pnpm add --save-prod=false lodash
fi

# ---------------------------------------------------------------------------
# bun
# ---------------------------------------------------------------------------
if command -v bun >/dev/null 2>&1; then
  note "bun: add lodash with [install] minimumReleaseAge (MUST FAIL)"
  rm -rf node_modules
  expect_fail "bun refuses install" /tmp/bun.log \
    "(release.age|cooldown|minimum|too new|published|fail|error)" \
    bun add lodash
fi

# ---------------------------------------------------------------------------
# yarn berry
# ---------------------------------------------------------------------------
if command -v yarn >/dev/null 2>&1; then
  note "yarn: add lodash with npmMinimalAgeGate=99999d (MUST FAIL)"
  rm -rf node_modules .yarn yarn.lock
  # yarn berry needs to be enabled in the project
  yarn set version berry >/tmp/yarn-setup.log 2>&1 || true
  # Re-apply (yarn set version may have rewritten .yarnrc.yml)
  "$CL" apply --project "$PROJ" --days 99999 --managers yarn >/dev/null 2>&1
  expect_fail "yarn refuses install" /tmp/yarn.log \
    "(age.gate|cooldown|minimum|too new|published|fail|error)" \
    yarn add lodash
fi

# ---------------------------------------------------------------------------
# uv
# ---------------------------------------------------------------------------
if command -v uv >/dev/null 2>&1; then
  note "uv: pip install requests with exclude-newer=99999 days (MUST FAIL)"
  # uv reads pyproject.toml [tool.uv]; rewrite pyproject for uv
  rm -f pyproject.toml uv.toml
  cat > pyproject.toml <<'PY'
[project]
name = "cooldown-test"
version = "0.0.0"
requires-python = ">=3.10"
PY
  "$CL" apply --project "$PROJ" --days 99999 --managers uv >/dev/null 2>&1
  uv venv --quiet .venv >/dev/null 2>&1 || true
  expect_fail "uv refuses install" /tmp/uv.log \
    "(exclude.newer|no.*matching|no solution|no version|published|requires.*older)" \
    uv pip install --python .venv/bin/python requests
fi

# ---------------------------------------------------------------------------
# pip
# ---------------------------------------------------------------------------
if command -v pip3 >/dev/null 2>&1; then
  note "pip: install requests with uploaded-prior-to=P99999D (MUST FAIL)"
  PIP_CONFIG_FILE="$PROJ/pip.conf" pip3 config list >/tmp/pip-cfg.log 2>&1
  echo "      pip effective config:"; sed 's/^/        /' /tmp/pip-cfg.log
  # Use a clean venv, then upgrade pip inside it to ≥26 so the config option
  # is actually recognized (older pip silently ignores unknown config keys).
  python3 -m venv /tmp/pipenv >/dev/null 2>&1
  /tmp/pipenv/bin/pip install --quiet --upgrade pip >/dev/null 2>&1
  PIP_VER=$(/tmp/pipenv/bin/pip --version | awk "{print \$2}")
  echo "      using venv pip $PIP_VER"
  case "$PIP_VER" in
    25.*|24.*|23.*|22.*|21.*|20.*)
      echo "      ! pip $PIP_VER is too old for uploaded-prior-to (need ≥26) — skipping"
      ;;
    *)
      expect_fail "pip refuses install" /tmp/pip.log \
        "(uploaded.prior|no.*matching|no version|cannot find|could not find|no candidates)" \
        env PIP_CONFIG_FILE="$PROJ/pip.conf" /tmp/pipenv/bin/pip install --no-cache-dir requests
      ;;
  esac
fi

# ---------------------------------------------------------------------------
# Sanity flip: 1-day cooldown must allow installing a >1-day-old version
# ---------------------------------------------------------------------------
note "Sanity: with --days 1, installing a known-old pinned version must SUCCEED"

if command -v npm >/dev/null 2>&1; then
  rm -rf node_modules package-lock.json
  cat > package.json <<'EOF'
{ "name": "cooldown-test", "version": "0.0.0", "private": true }
EOF
  "$CL" apply --project "$PROJ" --days 1 --managers npm >/dev/null 2>&1
  if npm install --no-fund --no-audit --no-save lodash@4.17.20 >/tmp/npm-old.log 2>&1; then
    pass "npm installs lodash@4.17.20 (published 2020) with 1-day cooldown"
  else
    fail "npm refused an old version with 1-day cooldown"
    sub /tmp/npm-old.log
  fi
fi

if command -v pip3 >/dev/null 2>&1; then
  "$CL" apply --project "$PROJ" --days 1 --managers pip >/dev/null 2>&1
  if PIP_CONFIG_FILE="$PROJ/pip.conf" /tmp/pipenv/bin/pip install --no-cache-dir 'requests==2.20.0' >/tmp/pip-old.log 2>&1; then
    pass "pip installs requests==2.20.0 (published 2018) with 1-day cooldown"
  else
    fail "pip refused an old version with 1-day cooldown"
    sub /tmp/pip-old.log
  fi
fi

# ---------------------------------------------------------------------------
note "Summary"
echo "  passed: $PASS"
echo "  failed: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  echo "  failing:"
  for n in "${FAILED[@]}"; do echo "    - $n"; done
  exit 1
fi
exit 0
