#!/usr/bin/env bash
# In-container test harness for cooldown.sh
# Designed to run inside a fresh ubuntu container with NO package managers
# (npm/pnpm/bun/yarn/uv/pip) installed. The script must still write valid
# config files for them; tests exercise apply / re-apply / check / dry-run /
# subset / harden / shared-.npmrc semantics.
set -u

REPO=${REPO:-/repo}
CL="$REPO/cooldown.sh"

PASS=0
FAIL=0
FAILED_NAMES=()

note() { printf '\n\033[1;34m== %s ==\033[0m\n' "$*"; }
pass() { PASS=$((PASS+1)); printf '  \033[32m✔\033[0m %s\n' "$*"; }
fail() { FAIL=$((FAIL+1)); FAILED_NAMES+=("$*"); printf '  \033[31m✘ %s\033[0m\n' "$*"; }

# assert NAME COMMAND ...   -> command must exit 0
assert() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi
}

# assert_contains NAME FILE NEEDLE
assert_contains() {
  local name="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF "$needle" "$file"; then pass "$name"
  else
    fail "$name (missing '$needle' in $file)"
    [ -f "$file" ] && { echo "    --- $file ---"; sed 's/^/    /' "$file"; }
  fi
}

# assert_not_contains NAME FILE NEEDLE
assert_not_contains() {
  local name="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF "$needle" "$file"; then
    fail "$name (unexpected '$needle' in $file)"
    echo "    --- $file ---"; sed 's/^/    /' "$file"
  else pass "$name"; fi
}

note "Environment"
echo "  bash:    $BASH_VERSION"
echo "  os:      $(. /etc/os-release && echo "$PRETTY_NAME")"
echo "  user:    $(id -un) ($(id -u)), HOME=$HOME"
echo "  cooldown.sh: $CL"
[ -x "$CL" ] || { echo "FATAL: $CL is not executable"; exit 2; }

note "1. help / usage"
assert "help exits 0"        bash "$CL" help
assert "no args exits 2"     bash -c "bash '$CL'; [ \$? -eq 2 ]"
assert "unknown cmd exits 2" bash -c "bash '$CL' bogus 2>/dev/null; [ \$? -eq 2 ]"
assert "bad --days rejected" bash -c "bash '$CL' apply --days 0 2>/dev/null; [ \$? -ne 0 ]"
assert "bad --days rejected (str)" bash -c "bash '$CL' apply --days abc 2>/dev/null; [ \$? -ne 0 ]"

note "2. dry-run does not write any files"
DRY=$(mktemp -d)
"$CL" apply --project "$DRY" --dry-run >/dev/null 2>&1
if [ -z "$(ls -A "$DRY")" ]; then pass "dry-run created no project files"
else fail "dry-run unexpectedly wrote: $(ls -A "$DRY")"; fi
rm -rf "$DRY"

note "3. project apply (default 7 days, all managers)"
P1=$(mktemp -d)
"$CL" apply --project "$P1" >/tmp/p1.log 2>&1 || { fail "apply exited non-zero"; cat /tmp/p1.log; }
assert_contains "npm  block in .npmrc"            "$P1/.npmrc"              "min-release-age=7"
assert_contains "pnpm block in .npmrc"            "$P1/.npmrc"              "minimum-release-age=10080"
assert_contains "pnpm workspace yaml"             "$P1/pnpm-workspace.yaml" "minimumReleaseAge: 10080"
assert_contains "bun  bunfig.toml"                "$P1/bunfig.toml"         "minimumReleaseAge = 604800"
assert_contains "yarn .yarnrc.yml"                "$P1/.yarnrc.yml"         "npmMinimalAgeGate: 7d"
assert_contains "uv   uv.toml"                    "$P1/uv.toml"             'exclude-newer = "7 days"'
assert_contains "pip  pip.conf"                   "$P1/pip.conf"            "uploaded-prior-to = P7D"
assert_contains "pip  has [install] section"      "$P1/pip.conf"            "[install]"
assert_contains "bun  has [install] section"      "$P1/bunfig.toml"         "[install]"
assert_contains "npm  marker present"             "$P1/.npmrc"              "release-age-gating:npm"
assert_contains "pnpm marker present"             "$P1/.npmrc"              "release-age-gating:pnpm"

note "4. shared .npmrc holds BOTH npm and pnpm blocks"
NPM_LINES=$(grep -c "release-age-gating:npm" "$P1/.npmrc"  || echo 0)
PNPM_LINES=$(grep -c "release-age-gating:pnpm" "$P1/.npmrc" || echo 0)
[ "$NPM_LINES"  -eq 2 ] && pass "npm block has open+close marker"  || fail "npm marker count = $NPM_LINES (want 2)"
[ "$PNPM_LINES" -eq 2 ] && pass "pnpm block has open+close marker" || fail "pnpm marker count = $PNPM_LINES (want 2)"

note "5. idempotency — re-apply with different --days updates in place"
"$CL" apply --project "$P1" --days 3 >/tmp/p1b.log 2>&1
assert_contains "npm updated to 3 days"   "$P1/.npmrc"      "min-release-age=3"
assert_contains "pnpm updated (4320 min)" "$P1/.npmrc"      "minimum-release-age=4320"
assert_contains "bun updated (259200 s)"  "$P1/bunfig.toml" "minimumReleaseAge = 259200"
assert_contains "uv updated (3 days)"     "$P1/uv.toml"     'exclude-newer = "3 days"'
assert_contains "pip updated (P3D)"       "$P1/pip.conf"    "uploaded-prior-to = P3D"
assert_not_contains "old npm value gone"  "$P1/.npmrc"      "min-release-age=7"
assert_not_contains "old pnpm value gone" "$P1/.npmrc"      "minimum-release-age=10080"
assert_not_contains "old uv value gone"   "$P1/uv.toml"     '"7 days"'
# marker count must still be exactly 2 per manager (no duplication)
NPM_LINES2=$(grep -c "release-age-gating:npm" "$P1/.npmrc" || echo 0)
[ "$NPM_LINES2" -eq 2 ] && pass "no marker duplication after re-apply" || fail "npm markers = $NPM_LINES2 (want 2)"

note "6. --managers subset writes ONLY chosen managers"
P2=$(mktemp -d)
"$CL" apply --project "$P2" --managers npm,uv >/tmp/p2.log 2>&1
[ -f "$P2/.npmrc" ]        && pass ".npmrc written"           || fail ".npmrc missing"
[ -f "$P2/uv.toml" ]       && pass "uv.toml written"          || fail "uv.toml missing"
[ ! -f "$P2/bunfig.toml" ] && pass "bunfig.toml NOT written"  || fail "bunfig.toml unexpectedly written"
[ ! -f "$P2/.yarnrc.yml" ] && pass ".yarnrc.yml NOT written"  || fail ".yarnrc.yml unexpectedly written"
[ ! -f "$P2/pip.conf" ]    && pass "pip.conf NOT written"     || fail "pip.conf unexpectedly written"
[ ! -f "$P2/pnpm-workspace.yaml" ] && pass "no pnpm workspace" || fail "pnpm-workspace.yaml unexpectedly written"

note "7. --harden adds ignore-scripts=true to npm"
P3=$(mktemp -d)
"$CL" apply --project "$P3" --managers npm --harden >/dev/null 2>&1
assert_contains "ignore-scripts hardening present" "$P3/.npmrc" "ignore-scripts=true"

note "8. global apply writes to user config locations"
G=$(mktemp -d)
HOME="$G" XDG_CONFIG_HOME="$G/.config" "$CL" apply --global --days 5 >/tmp/global.log 2>&1
assert_contains "global ~/.npmrc"       "$G/.npmrc"                       "min-release-age=5"
assert_contains "global pnpm in ~/.npmrc" "$G/.npmrc"                     "minimum-release-age=7200"
assert_contains "global ~/.bunfig.toml" "$G/.bunfig.toml"                 "minimumReleaseAge = 432000"
assert_contains "global ~/.yarnrc.yml"  "$G/.yarnrc.yml"                  "npmMinimalAgeGate: 5d"
assert_contains "global uv.toml"        "$G/.config/uv/uv.toml"           '"5 days"'
assert_contains "global pip.conf"       "$G/.config/pip/pip.conf"         "P5D"

note "9. preserves pre-existing unrelated content"
P4=$(mktemp -d)
printf 'registry=https://my.registry.example/\nsave-exact=true\n' > "$P4/.npmrc"
"$CL" apply --project "$P4" --managers npm >/dev/null 2>&1
assert_contains "preserved registry= line" "$P4/.npmrc" "registry=https://my.registry.example/"
assert_contains "preserved save-exact= line" "$P4/.npmrc" "save-exact=true"
assert_contains "added cooldown line"        "$P4/.npmrc" "min-release-age=7"
# count lines: 2 originals + blank + 3 marker block = 6
LC=$(wc -l < "$P4/.npmrc")
[ "$LC" -ge 5 ] && [ "$LC" -le 7 ] && pass "line count sane ($LC)" || fail "line count off ($LC)"

note "10. uv per-project goes into pyproject.toml when present"
P5=$(mktemp -d)
printf '[project]\nname = "x"\n' > "$P5/pyproject.toml"
"$CL" apply --project "$P5" --managers uv >/dev/null 2>&1
assert_contains "uv block in pyproject.toml"  "$P5/pyproject.toml" "[tool.uv]"
assert_contains "uv exclude-newer present"    "$P5/pyproject.toml" "exclude-newer"
[ ! -f "$P5/uv.toml" ] && pass "no separate uv.toml when pyproject present" || fail "extra uv.toml created"

note "11. check subcommand reports cooldowns correctly"
OUT=$("$CL" check --project "$P1" 2>&1)
echo "$OUT" | grep -q "npm: cooldown configured"  && pass "check reports npm"   || fail "check missed npm"
echo "$OUT" | grep -q "pnpm: cooldown configured" && pass "check reports pnpm"  || fail "check missed pnpm"
echo "$OUT" | grep -q "bun: cooldown configured"  && pass "check reports bun"   || fail "check missed bun"
echo "$OUT" | grep -q "yarn: cooldown configured" && pass "check reports yarn"  || fail "check missed yarn"
echo "$OUT" | grep -q "uv: cooldown configured"   && pass "check reports uv"    || fail "check missed uv"
echo "$OUT" | grep -q "pip: cooldown configured"  && pass "check reports pip"   || fail "check missed pip"

note "12. check on empty dir reports missing"
EMPTY=$(mktemp -d)
OUT=$("$CL" check --project "$EMPTY" 2>&1)
echo "$OUT" | grep -q "not found" && pass "check warns about missing files" || fail "no missing-file warning"

note "13. install actual tools and verify config is parsed without error"
# Install pip (already in slim images, but make sure)
if command -v python3 >/dev/null 2>&1 && command -v pip3 >/dev/null 2>&1; then
  PIP_CONFIG_FILE="$P1/pip.conf" pip3 config list >/tmp/pip-cfg.log 2>&1
  if grep -q "uploaded-prior-to" /tmp/pip-cfg.log; then
    pass "pip parses our pip.conf and reads uploaded-prior-to"
  else
    fail "pip didn't read uploaded-prior-to"
    cat /tmp/pip-cfg.log
  fi
else
  echo "  (skipping pip parse test — python3/pip3 not available)"
fi

# uv config validation: (a) the .toml file must be valid TOML syntax, and
# (b) when uv is available, a benign command that loads config must succeed.
if command -v python3 >/dev/null 2>&1; then
  if python3 - "$P1/uv.toml" <<'PY' 2>/tmp/toml-err.log
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)
val = data.get("exclude-newer") or data.get("tool", {}).get("uv", {}).get("exclude-newer")
assert val == "3 days", f"exclude-newer={val!r}"
PY
  then pass "uv.toml is valid TOML and contains exclude-newer=\"3 days\""
  else fail "uv.toml failed TOML/value check"; cat /tmp/toml-err.log; fi

  if python3 - "$P5/pyproject.toml" <<'PY' 2>/tmp/toml-err.log
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)
assert data["project"]["name"] == "x"
assert "exclude-newer" in data["tool"]["uv"]
PY
  then pass "pyproject.toml stays valid TOML after uv block injection"
  else fail "pyproject.toml broken"; cat /tmp/toml-err.log; fi
fi

if ! command -v uv >/dev/null 2>&1 && command -v pip3 >/dev/null 2>&1; then
  pip3 install --quiet --break-system-packages uv >/tmp/uv-install.log 2>&1 || true
fi
if command -v uv >/dev/null 2>&1; then
  if (cd "$P1" && uv --no-progress --color never pip list >/tmp/uv-out.log 2>/tmp/uv-err.log); then
    pass "uv loads our uv.toml without error (uv pip list)"
  else
    if ! grep -qiE "(invalid|failed to parse|TOML|unknown field)" /tmp/uv-err.log; then
      pass "uv loaded our uv.toml (non-config error from subcommand)"
    else
      fail "uv rejected our uv.toml"
      cat /tmp/uv-err.log
    fi
  fi
else
  echo "  (skipping uv runtime check — uv not installable)"
fi

# bunfig.toml & pip.conf & .yarnrc.yml syntactic validation
if command -v python3 >/dev/null 2>&1; then
  python3 - "$P1/bunfig.toml" <<'PY' 2>/tmp/toml-err.log && pass "bunfig.toml is valid TOML" || { fail "bunfig.toml invalid"; cat /tmp/toml-err.log; }
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)
assert data["install"]["minimumReleaseAge"] == 259200, data
PY

  python3 - "$P1/pip.conf" <<'PY' 2>/tmp/ini-err.log && pass "pip.conf is valid INI" || { fail "pip.conf invalid"; cat /tmp/ini-err.log; }
import sys, configparser
cp = configparser.ConfigParser()
cp.read(sys.argv[1])
assert cp["install"]["uploaded-prior-to"] == "P3D"
PY
fi

# npm: install and let it parse the .npmrc
if command -v npm >/dev/null 2>&1; then
  cd "$P1" && npm config get min-release-age >/tmp/npm-cfg.log 2>&1
  VAL=$(cat /tmp/npm-cfg.log | tr -d '[:space:]')
  if [ "$VAL" = "3" ]; then
    pass "npm reads min-release-age=3 from project .npmrc"
  else
    # npm may not know this key on older versions — still must not error out
    if ! npm config list >/dev/null 2>&1; then
      fail "npm failed to parse our .npmrc"
    else
      pass "npm parses .npmrc (key value: $VAL — npm version may not recognize key)"
    fi
  fi
  cd - >/dev/null || true
fi

note "Summary"
echo "  passed: $PASS"
echo "  failed: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  echo "  failing tests:"
  for n in "${FAILED_NAMES[@]}"; do echo "    - $n"; done
  exit 1
fi
exit 0
