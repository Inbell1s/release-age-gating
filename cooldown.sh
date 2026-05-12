#!/usr/bin/env bash
# cooldown.sh — Apply and audit release-age-gating ("cooldowns") across
# popular package managers (npm, pnpm, bun, yarn, uv, pip) to defend
# against fast-moving supply-chain attacks via package registries.
#
# Repo: supply-chain-attack-prevention
# License: MIT

set -euo pipefail

# ----- defaults ---------------------------------------------------------------
DAYS=7
SCOPE="global"            # global | project
PROJECT_DIR=""
DRY_RUN=0
MANAGERS_CSV="npm,pnpm,bun,yarn,uv,pip"
ALSO_HARDEN=0             # add ignore-scripts and similar hardening

MARK_PREFIX="release-age-gating"

# ----- pretty output ----------------------------------------------------------
if [ -t 1 ]; then
  C_RESET=$'\e[0m'; C_DIM=$'\e[2m'; C_BOLD=$'\e[1m'
  C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_RED=$'\e[31m'; C_BLUE=$'\e[34m'
else
  C_RESET=""; C_DIM=""; C_BOLD=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_BLUE=""
fi

log()  { printf '%s\n' "$*"; }
info() { printf '%b%s%b\n' "${C_BLUE}" "==> $*" "${C_RESET}"; }
ok()   { printf '%b%s%b\n' "${C_GREEN}" "  ✓ $*" "${C_RESET}"; }
warn() { printf '%b%s%b\n' "${C_YELLOW}" "  ! $*" "${C_RESET}"; }
err()  { printf '%b%s%b\n' "${C_RED}"   "  ✗ $*" "${C_RESET}" 1>&2; }
dim()  { printf '%b%s%b\n' "${C_DIM}"   "    $*" "${C_RESET}"; }

# ----- helpers ----------------------------------------------------------------
in_csv() {
  # in_csv NEEDLE CSV
  local needle="$1" csv="$2"
  case ",${csv}," in *",${needle},"*) return 0 ;; esac
  return 1
}

# version_lt A B  ->  returns 0 if version A < version B (major.minor compare)
version_lt() {
  local a="$1" b="$2"
  local a_maj a_min b_maj b_min
  a_maj="${a%%.*}"; a="${a#*.}"; a_min="${a%%.*}"
  b_maj="${b%%.*}"; b="${b#*.}"; b_min="${b%%.*}"
  a_maj=$(printf '%d' "$a_maj" 2>/dev/null || echo 0)
  a_min=$(printf '%d' "$a_min" 2>/dev/null || echo 0)
  b_maj=$(printf '%d' "$b_maj" 2>/dev/null || echo 0)
  b_min=$(printf '%d' "$b_min" 2>/dev/null || echo 0)
  if   [ "$a_maj" -lt "$b_maj" ]; then return 0
  elif [ "$a_maj" -gt "$b_maj" ]; then return 1
  elif [ "$a_min" -lt "$b_min" ]; then return 0
  else return 1; fi
}

# version_warn TOOL CURRENT MIN
# Prints a yellow warning if CURRENT < MIN. The cooldown setting is silently
# ignored by older versions of npm and pip — easy to miss without this.
version_warn() {
  local tool="$1" current="$2" min="$3"
  if [ -z "$current" ]; then return; fi
  if version_lt "$current" "$min"; then
    warn "$tool $current is OLDER than $min — the cooldown will be SILENTLY IGNORED. Upgrade with:"
    case "$tool" in
      npm) dim "  npm install -g npm@latest   # latest is 11.x" ;;
      pip) dim "  python -m pip install --upgrade pip   # need ≥26" ;;
    esac
  fi
}

ensure_dir() {
  local d="$1"
  if [ "$DRY_RUN" -eq 1 ]; then
    [ -d "$d" ] || dim "(dry-run) mkdir -p $d"
    return 0
  fi
  mkdir -p "$d"
}

write_managed_block() {
  # write_managed_block TAG FILE BLOCK_CONTENT
  # Idempotently inserts/updates a marker-bounded block in FILE.
  # TAG namespaces the block (e.g. "npm", "pnpm") so multiple managers
  # can coexist in the same file (e.g. shared ~/.npmrc).
  local tag="$1" file="$2" content="$3"
  local begin="# >>> ${MARK_PREFIX}:${tag} >>>"
  local end="# <<< ${MARK_PREFIX}:${tag} <<<"

  ensure_dir "$(dirname "$file")"

  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -f "$file" ] && grep -qF "$begin" "$file" 2>/dev/null; then
      dim "(dry-run) update [${tag}] block in $file"
    else
      dim "(dry-run) append [${tag}] block to $file"
    fi
    printf '%b' "${C_DIM}"
    printf '    %s\n' "$begin"
    while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$content"
    printf '    %s\n' "$end"
    printf '%b' "${C_RESET}"
    return 0
  fi

  local tmp
  tmp="$(mktemp)"
  if [ -f "$file" ] && grep -qF "$begin" "$file" 2>/dev/null; then
    awk -v b="$begin" -v e="$end" '
      $0==b {skip=1; next}
      $0==e {skip=0; next}
      skip!=1 {print}
    ' "$file" > "$tmp"
  else
    [ -f "$file" ] && cat "$file" > "$tmp"
    [ -s "$tmp" ] && [ "$(tail -c1 "$tmp" | wc -l)" -eq 0 ] && printf '\n' >> "$tmp"
    [ -s "$tmp" ] && printf '\n' >> "$tmp"
  fi
  {
    printf '%s\n' "$begin"
    printf '%s\n' "$content"
    printf '%s\n' "$end"
  } >> "$tmp"
  mv "$tmp" "$file"
}

# ----- per-manager configurators ---------------------------------------------

cfg_path_npm() {
  if [ "$SCOPE" = "global" ]; then echo "$HOME/.npmrc"
  else echo "$PROJECT_DIR/.npmrc"; fi
}

cfg_path_pnpm() {
  # pnpm reads ~/.npmrc too; we use the same file for global,
  # and a project-level pnpm-workspace.yaml for per-project pnpm-specific keys.
  if [ "$SCOPE" = "global" ]; then echo "$HOME/.npmrc"
  else echo "$PROJECT_DIR/.npmrc"; fi
}

cfg_path_bun() {
  if [ "$SCOPE" = "global" ]; then echo "$HOME/.bunfig.toml"
  else echo "$PROJECT_DIR/bunfig.toml"; fi
}

cfg_path_yarn() {
  if [ "$SCOPE" = "global" ]; then echo "$HOME/.yarnrc.yml"
  else echo "$PROJECT_DIR/.yarnrc.yml"; fi
}

cfg_path_uv() {
  if [ "$SCOPE" = "global" ]; then
    echo "${XDG_CONFIG_HOME:-$HOME/.config}/uv/uv.toml"
  else
    # Per-project: prefer pyproject.toml if present, else uv.toml
    if [ -f "$PROJECT_DIR/pyproject.toml" ]; then echo "$PROJECT_DIR/pyproject.toml"
    else echo "$PROJECT_DIR/uv.toml"; fi
  fi
}

cfg_path_pip() {
  if [ "$SCOPE" = "global" ]; then
    echo "${XDG_CONFIG_HOME:-$HOME/.config}/pip/pip.conf"
  else
    echo "$PROJECT_DIR/pip.conf"
  fi
}

apply_npm() {
  info "npm — min-release-age=${DAYS} (days)"
  local file; file="$(cfg_path_npm)"
  local block="min-release-age=${DAYS}"
  if [ "$ALSO_HARDEN" -eq 1 ]; then
    block="${block}
ignore-scripts=true"
  fi
  write_managed_block "npm" "$file" "$block"
  ok "wrote $file"
  if command -v npm >/dev/null 2>&1; then
    local v; v="$(npm --version 2>/dev/null)"
    dim "npm $v detected"
    version_warn npm "$v" "11.10"
  else
    warn "npm is not installed locally — config is still valid for future installs"
  fi
}

apply_pnpm() {
  local minutes=$(( DAYS * 24 * 60 ))
  info "pnpm — minimum-release-age=${minutes} (minutes ≈ ${DAYS}d)"
  local file; file="$(cfg_path_pnpm)"
  write_managed_block "pnpm" "$file" "minimum-release-age=${minutes}"
  ok "wrote $file"

  if [ "$SCOPE" = "project" ]; then
    local ws="$PROJECT_DIR/pnpm-workspace.yaml"
    write_managed_block "pnpm" "$ws" "minimumReleaseAge: ${minutes}"
    ok "wrote $ws"
  fi
  command -v pnpm >/dev/null 2>&1 && dim "pnpm $(pnpm --version 2>/dev/null) detected" \
    || warn "pnpm is not installed locally"
}

apply_bun() {
  local seconds=$(( DAYS * 24 * 60 * 60 ))
  info "bun — install.minimumReleaseAge=${seconds} (seconds ≈ ${DAYS}d)"
  local file; file="$(cfg_path_bun)"
  local block="[install]
minimumReleaseAge = ${seconds}"
  write_managed_block "bun" "$file" "$block"
  ok "wrote $file"
  command -v bun >/dev/null 2>&1 && dim "bun $(bun --version 2>/dev/null) detected" \
    || warn "bun is not installed locally"
}

apply_yarn() {
  info "yarn — npmMinimalAgeGate=${DAYS}d"
  local file; file="$(cfg_path_yarn)"
  write_managed_block "yarn" "$file" "npmMinimalAgeGate: ${DAYS}d"
  ok "wrote $file"
  command -v yarn >/dev/null 2>&1 && dim "yarn $(yarn --version 2>/dev/null) detected" \
    || warn "yarn is not installed locally"
}

apply_uv() {
  info "uv — exclude-newer=\"${DAYS} days\""
  local file; file="$(cfg_path_uv)"
  local block
  if [ "$(basename "$file")" = "pyproject.toml" ]; then
    block="[tool.uv]
exclude-newer = \"${DAYS} days\""
  else
    block="exclude-newer = \"${DAYS} days\""
  fi
  write_managed_block "uv" "$file" "$block"
  ok "wrote $file"
  if command -v uv >/dev/null 2>&1; then dim "$(uv --version 2>/dev/null | head -n1) detected"
  else warn "uv is not installed locally"; fi
}

apply_pip() {
  info "pip — install.uploaded-prior-to=P${DAYS}D (ISO-8601 duration)"
  local file; file="$(cfg_path_pip)"
  local block="[install]
uploaded-prior-to = P${DAYS}D"
  write_managed_block "pip" "$file" "$block"
  ok "wrote $file"
  if command -v pip >/dev/null 2>&1; then
    local v; v="$(pip --version 2>/dev/null | awk '{print $2}')"
    dim "pip $v detected"
    version_warn pip "$v" "26.0"
    dim "for older pip, also pass on CLI: pip install --uploaded-prior-to=P${DAYS}D ..."
  else
    warn "pip is not installed locally"
  fi
}

# ----- audit -----------------------------------------------------------------

check_one() {
  # check_one MANAGER FILE PATTERN
  local mgr="$1" file="$2" pattern="$3"
  if [ ! -f "$file" ]; then
    warn "$mgr: $file not found"
    return
  fi
  if grep -qE "$pattern" "$file"; then
    ok "$mgr: cooldown configured in $file"
    grep -nE "$pattern" "$file" | sed 's/^/    /'
  else
    warn "$mgr: $file exists but no cooldown setting found"
  fi
}

audit() {
  info "Auditing release-age-gating settings (${SCOPE})"
  in_csv npm  "$MANAGERS_CSV" && check_one  npm  "$(cfg_path_npm)"  '^[[:space:]]*min-release-age[[:space:]]*='
  in_csv pnpm "$MANAGERS_CSV" && check_one  pnpm "$(cfg_path_pnpm)" '^[[:space:]]*minimum-release-age[[:space:]]*='
  in_csv bun  "$MANAGERS_CSV" && check_one  bun  "$(cfg_path_bun)"  '^[[:space:]]*minimumReleaseAge[[:space:]]*='
  in_csv yarn "$MANAGERS_CSV" && check_one  yarn "$(cfg_path_yarn)" '^[[:space:]]*npmMinimalAgeGate[[:space:]]*:'
  in_csv uv   "$MANAGERS_CSV" && check_one  uv   "$(cfg_path_uv)"   '^[[:space:]]*exclude-newer[[:space:]]*='
  in_csv pip  "$MANAGERS_CSV" && check_one  pip  "$(cfg_path_pip)"  '^[[:space:]]*uploaded-prior-to[[:space:]]*='
}

# ----- usage -----------------------------------------------------------------

usage() {
  cat <<EOF
${C_BOLD}cooldown.sh${C_RESET} — apply / audit release-age-gating across package managers

USAGE
  ./cooldown.sh apply  [options]
  ./cooldown.sh check  [options]
  ./cooldown.sh help

OPTIONS
  --days N              Cooldown threshold in days (default: 7)
  --global              Write to user-level config files (default)
  --project [DIR]       Write to project-level config files (default: cwd)
  --managers LIST       Comma-separated list (default: npm,pnpm,bun,yarn,uv,pip)
  --harden              Also enable ignore-scripts=true for npm
  --dry-run             Print what would change, but don't write

EXAMPLES
  # Apply 7-day cooldown to all detected managers, globally
  ./cooldown.sh apply

  # Apply only to uv and pip in the current project
  ./cooldown.sh apply --project --managers uv,pip --days 5

  # Audit current settings
  ./cooldown.sh check

  # Preview changes for a given project
  ./cooldown.sh apply --project ~/work/my-app --dry-run

NOTES
  • Edits are idempotent and bounded by per-manager marker comments:
      # >>> ${MARK_PREFIX}:<manager> >>>
      # <<< ${MARK_PREFIX}:<manager> <<<
    Re-running updates the block in place; delete the block to revert.
  • Tools that aren't installed are still configured — the file will
    take effect once the tool is installed.
  • For CI, prefer running 'cooldown.sh apply --project' inside the repo
    and committing the resulting config files.
EOF
}

# ----- arg parsing ------------------------------------------------------------

if [ "$#" -lt 1 ]; then usage; exit 2; fi
CMD="$1"; shift || true

while [ "$#" -gt 0 ]; do
  case "$1" in
    --days)        DAYS="${2:?--days needs a value}"; shift 2 ;;
    --days=*)      DAYS="${1#*=}"; shift ;;
    --global)      SCOPE="global"; shift ;;
    --project)     SCOPE="project"
                   if [ "${2:-}" ] && [ "${2:0:2}" != "--" ]; then
                     PROJECT_DIR="$2"; shift 2
                   else
                     PROJECT_DIR="$(pwd)"; shift
                   fi ;;
    --project=*)   SCOPE="project"; PROJECT_DIR="${1#*=}"; shift ;;
    --managers)    MANAGERS_CSV="${2:?--managers needs a value}"; shift 2 ;;
    --managers=*)  MANAGERS_CSV="${1#*=}"; shift ;;
    --harden)      ALSO_HARDEN=1; shift ;;
    --dry-run)     DRY_RUN=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) err "unknown option: $1"; usage; exit 2 ;;
  esac
done

if [ "$SCOPE" = "project" ] && [ -z "$PROJECT_DIR" ]; then
  PROJECT_DIR="$(pwd)"
fi
if [ "$SCOPE" = "project" ] && [ ! -d "$PROJECT_DIR" ]; then
  err "project directory does not exist: $PROJECT_DIR"; exit 1
fi
if ! [[ "$DAYS" =~ ^[0-9]+$ ]] || [ "$DAYS" -lt 1 ]; then
  err "--days must be a positive integer (got: $DAYS)"; exit 1
fi

case "$CMD" in
  apply)
    info "Applying ${DAYS}-day cooldown (scope=${SCOPE}${PROJECT_DIR:+, dir=$PROJECT_DIR})"
    [ "$DRY_RUN" -eq 1 ] && warn "DRY-RUN: no files will be changed"
    in_csv npm  "$MANAGERS_CSV" && apply_npm
    in_csv pnpm "$MANAGERS_CSV" && apply_pnpm
    in_csv bun  "$MANAGERS_CSV" && apply_bun
    in_csv yarn "$MANAGERS_CSV" && apply_yarn
    in_csv uv   "$MANAGERS_CSV" && apply_uv
    in_csv pip  "$MANAGERS_CSV" && apply_pip
    info "Done. Run './cooldown.sh check${SCOPE:+ --$SCOPE}' to verify."
    ;;
  check|audit)
    audit
    ;;
  help|-h|--help)
    usage
    ;;
  *)
    err "unknown command: $CMD"
    usage
    exit 2
    ;;
esac
