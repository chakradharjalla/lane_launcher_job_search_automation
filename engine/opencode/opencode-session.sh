#!/usr/bin/env bash
# opencode-session.sh: OpenCode lane session adapter (macOS/Linux twin of opencode-session.ps1; keep the two in step).
#
# One lane = one long-lived OpenCode session (ses_lane_<lane>), resumed on every trigger.
# Zero cost only, by construction:
#   - the model must be in models.txt AND get a source class from its id alone: opencode-free, openrouter-free,
#     ollama-cloud or local (an Ollama id not ending :cloud); any other id is rejected (its free tier cannot be verified);
#   - for the cloud classes, when OpenCode's price catalog exists, an id priced above 0 is rejected;
#   - the run's own cost events are summed afterwards and ANY non-zero cost stands the backend down.
# Lane policy (one place: engine/lib/backend.lib.ps1, read through pwsh): score and discover try the classes in that order;
# a personal-data lane (apply-run, tailor, verify, followup, interview-prep, review, plus the owner's pii_lanes additions)
# runs on a LOCAL model only, whatever any terms record says; verify never uses the model that last ran apply-run.
# Candidates are the lane's classes in order, rotated inside each class. A model that hits a limit, an invalid-model error
# or a crash BEFORE any tool use is cooled (provider retryAfter, else 3600 s for a cloud class and 300 s for a local model)
# and the NEXT candidate is tried in the same trigger. After tool use (tool_use), or on a timeout, the run stops instead:
# a retry on another model could redo work. There is no global cooldown. MAX_ATTEMPTS covers the whole candidate list.
#
# The lane config is GENERATED per run and passed in OPENCODE_CONFIG_CONTENT, so it replaces the owner's global
# OpenCode config. Its bash fence comes from engine/lib/fence.lib.ps1 (Get-OpenCodeBashDenyMap and
# Get-OpenCodeToolPermissions), called through PowerShell 7 (pwsh); the config is assembled with jq.
#
# Kill switch + cost-tripwire stand-down:  <home>/state/opencode-off.txt   (home = $JOBPILOT_HOME, default ~/.jobpilot)
# State:   <home>/state/opencode/  (runs.log, cooldowns.json, sessions.json, rotation.json, last-result.json, lane-config.json, *.lock)
# Env seams: OPENCODE_BIN, JOBPILOT_HOME, OPENCODE_STATE_DIR, OPENCODE_LOG, OPENCODE_CATALOG, OPENCODE_POOL,
#            OPENCODE_TIMEOUT, OPENCODE_FENCE_LIB, OPENCODE_DISK_FLOOR_GB, OPENCODE_CAP_POLL, JOBPILOT_PYTHON (the MCP servers' interpreter)
# Requires: bash, jq, pwsh (PowerShell 7).
#
# Usage:
#   opencode-session.sh --lane discover --prompt-file brief.md [--dry-run]
#   opencode-session.sh --status
#
# Exit codes: 0 ran, 2 usage/guard, 3 cannot start before any work (off / no model / personal-data lane without a local model /
#             verify would reuse the apply-run model / all cooling / low disk / fence unreadable / binary missing),
#             1 the session ran but failed or cost money, 124 timed out, 126 stopped by the output cap.
set -u
set -o pipefail 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JOB_HOME="${JOBPILOT_HOME:-$HOME/.jobpilot}"
STATE_ROOT="$JOB_HOME/state"
STATE_DIR="${OPENCODE_STATE_DIR:-$STATE_ROOT/opencode}"
LOG_FILE="${OPENCODE_LOG:-$STATE_DIR/runs.log}"
KILL_SWITCH="$STATE_ROOT/opencode-off.txt"   # the kill switch AND the cost-tripwire stand-down
POOL_FILE="${OPENCODE_POOL:-$SCRIPT_DIR/models.txt}"
CATALOG="${OPENCODE_CATALOG:-$HOME/.cache/opencode/models.json}"
OPENCODE="${OPENCODE_BIN:-opencode}"
FENCE_LIB="$SCRIPT_DIR/../lib/fence.lib.ps1"
[ "${OPENCODE_ALLOW_TEST_SEAMS:-}" = "1" ] && FENCE_LIB="${OPENCODE_FENCE_LIB:-$FENCE_LIB}"   # a swapped fence is a test seam only: never honoured in a real run
BACKEND_LIB="$SCRIPT_DIR/../lib/backend.lib.ps1"
DISK_FLOOR_GB="${OPENCODE_DISK_FLOOR_GB:-10}"
CAP_MB=10
CAP_POLL="${OPENCODE_CAP_POLL:-15}"
CAP_ROOT="${TMPDIR:-/tmp}/opencode"

# The four source classes, tested in this order (first match wins). The patterns are the library's, letter for letter (a test compares them).
OPENCODE_FREE_ID_RE='^(opencode/[a-z0-9][a-z0-9.-]*-free|opencode-go/[a-z0-9][a-z0-9.-]*-free|opencode/big-pickle)$'
OPENROUTER_FREE_ID_RE='^openrouter/[a-z0-9][a-z0-9._-]*(/[a-z0-9][a-z0-9._-]*)+:free$'
OLLAMA_CLOUD_ID_RE='^ollama/[a-z0-9][a-z0-9._-]*:([a-z0-9._-]*-)?cloud$'
OLLAMA_LOCAL_ID_RE='^ollama/[a-z0-9][a-z0-9._-]*(:[a-z0-9._-]+)?$'
LANE=""; PROMPT_FILE=""; MESSAGE=""; MODEL=""; SESSION=""; REPO_DIR=""
NEW_SESSION=0; DRY_RUN=0; STATUS=0; SESSION_EXPLICIT=0
TIMEOUT_SECONDS="${OPENCODE_TIMEOUT:-14400}"
OUT_FILE=""; ERR_FILE=""; CONFIG_PATH=""; MAX_ATTEMPTS=20; RUN_ID=""
SESSION_USED=""; MODEL_USED=""

say() { printf 'opencode-session: %s\n' "$*" >&2; }
# F20: every early exit leaves a run line and a last-result WITH a cause (die_c <cause> <message>; die uses opencode-usage), so a caller never reads a stale result.
die_c() { local c="$1"; shift; say "$*"; log_line failed 2 "$c"; write_result failed 2 "$c" '' 0 0 0; exit 2; }
die() { die_c opencode-usage "$@"; }
usage() { sed -n '2,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }
now_epoch() { date +%s; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

set_paths() { # derived from STATE_DIR; called again after --state-dir
  COOLDOWN_FILE="$STATE_DIR/cooldowns.json"; SESSIONS_FILE="$STATE_DIR/sessions.json"
  ROTATION_FILE="$STATE_DIR/rotation.json"; RESULT_FILE="$STATE_DIR/last-result.json"
}
set_paths

log_line() { # status, exit, cause, extra
  printf '%s lane=%s status=%s exit=%s model=%s session=%s cause=%s%s\n' \
    "$(now_iso)" "$LANE" "$1" "$2" "${MODEL_USED:--}" "${SESSION_USED:--}" "${3:--}" "${4:-}" >>"$LOG_FILE" 2>/dev/null || true
}

write_result() { # status, exit, cause, final, cost, turns, dur
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  local tmp="$STATE_DIR/.last-result.$$.$RANDOM.tmp"
  jq -n --arg lane "$LANE" --arg status "$1" --argjson exit "$2" --arg cause "$3" --arg model "$MODEL_USED" --arg session "$SESSION_USED" \
    --arg final "$4" --argjson cost "$5" --argjson turns "$6" --argjson dur "$7" --arg at "$(now_iso)" \
    '{lane:$lane,status:$status,exit:$exit,cause:$cause,model:$model,session:$session,final:$final,usd_equiv:$cost,turns:$turns,dur:$dur,at:$at}' >"$tmp" 2>/dev/null \
    && mv -f "$tmp" "$RESULT_FILE" || rm -f "$tmp"
}

# Every early exit leaves a log line AND a machine-readable result (a caller must never read the previous lane's result).
skip_exit() { log_line "$1" 3 "$2" "${3:-}"; write_result "$1" 3 "$2" '' 0 0 0; exit 3; }

while [ $# -gt 0 ]; do
  case "$1" in
    --lane) LANE="${2:-}"; shift 2 ;;
    --prompt-file) PROMPT_FILE="${2:-}"; shift 2 ;;
    --message) MESSAGE="${2:-}"; shift 2 ;;
    --model) MODEL="${2:-}"; shift 2 ;;
    --session) SESSION="${2:-}"; SESSION_EXPLICIT=1; shift 2 ;;
    --repo) REPO_DIR="${2:-}"; shift 2 ;;
    --timeout) TIMEOUT_SECONDS="${2:-}"; shift 2 ;;
    --home) JOB_HOME="${2:-}"; STATE_ROOT="$JOB_HOME/state"; KILL_SWITCH="$STATE_ROOT/opencode-off.txt"; STATE_DIR="$STATE_ROOT/opencode"; LOG_FILE="$STATE_DIR/runs.log"; set_paths; shift 2 ;;
    --state-dir) STATE_DIR="${2:-}"; LOG_FILE="$STATE_DIR/runs.log"; set_paths; shift 2 ;;
    --log-file) LOG_FILE="${2:-}"; shift 2 ;;
    --catalog) CATALOG="${2:-}"; shift 2 ;;
    --pool-file) POOL_FILE="${2:-}"; shift 2 ;;
    --out-file) OUT_FILE="${2:-}"; shift 2 ;;
    --err-file) ERR_FILE="${2:-}"; shift 2 ;;
    --config-path) CONFIG_PATH="${2:-}"; shift 2 ;;
    --run-id) RUN_ID="${2:-}"; shift 2 ;;
    --max-attempts) MAX_ATTEMPTS="${2:-}"; shift 2 ;;
    --opencode-bin) OPENCODE="${2:-}"; shift 2 ;;
    --new-session) NEW_SESSION=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --status) STATUS=1; shift ;;
    -h|--help) usage ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "required command not found: jq"
RUN_ID_RE='^[A-Za-z0-9._:-]{1,80}$'   # the id the launcher claimed the pulled job with (mirrors Test-McpRunId in engine/lib/mcp-config.lib.ps1)
[ -z "$RUN_ID" ] || [[ "$RUN_ID" =~ $RUN_ID_RE ]] || die_c opencode-bad-run-id '--run-id must be 1 to 80 characters: letters, digits and . _ : -'

# The MCP servers' interpreter: ONE rule, mirrored from Get-EnginePython in engine/lib/mcp-config.lib.ps1. Windows (Git Bash, MSYS, Cygwin) -> python; elsewhere -> python3.
# JOBPILOT_PYTHON overrides it only as a bare command name or an absolute path with no shell metacharacter; anything else is ignored.
mcp_python() {
  local o="${JOBPILOT_PYTHON:-}" bare_re='^[A-Za-z0-9._][A-Za-z0-9._-]*$' abs_re='^/[A-Za-z0-9._/ @-]+$'
  if [[ "$o" =~ $bare_re || "$o" =~ $abs_re ]]; then printf '%s' "$o"; return; fi
  case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) printf 'python' ;; *) printf 'python3' ;; esac
}

# ---------------------------------------------------------------- pool
cool_until() { # model -> epoch seconds (0 if none); accepts a number or {until:...}
  [ -f "$COOLDOWN_FILE" ] || { echo 0; return; }
  jq -r --arg k "$1" 'if has($k) then (.[$k] | if type=="number" then . elif type=="object" and has("until") then .until else 0 end) else 0 end' "$COOLDOWN_FILE" 2>/dev/null || echo 0
}
set_cool() { # model, until_epoch, why
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  local tmp="$STATE_DIR/.cooldowns.$$.$RANDOM.tmp" base='{}'
  [ -f "$COOLDOWN_FILE" ] && base="$(cat "$COOLDOWN_FILE" 2>/dev/null || echo '{}')"
  printf '%s' "$base" | jq --arg k "$1" --argjson u "$2" --arg w "$3" '. + {($k): {until:$u, why:$w}}' >"$tmp" 2>/dev/null && mv -f "$tmp" "$COOLDOWN_FILE" || rm -f "$tmp"
}
# prints the catalog price "<input> <output>" of an id, or nothing when the catalog does not list it
catalog_price() {
  [ -f "$CATALOG" ] || return 0
  jq -r --arg p "${1%%/*}" --arg n "${1#*/}" '.[$p].models[$n].cost // empty | "\(.input // 0) \(.output // 0)"' "$CATALOG" 2>/dev/null
}
model_class() { # id -> opencode-free | openrouter-free | ollama-cloud | local | (empty: no class, rejected)
  if [[ "$1" =~ $OPENCODE_FREE_ID_RE ]]; then echo opencode-free
  elif [[ "$1" =~ $OPENROUTER_FREE_ID_RE ]]; then echo openrouter-free
  elif [[ "$1" =~ $OLLAMA_CLOUD_ID_RE ]]; then echo ollama-cloud
  elif [[ "$1" =~ $OLLAMA_LOCAL_ID_RE ]]; then echo local
  fi
}
class_cooldown() { # class retry_ms bad(0|1) -> seconds: the provider's retryAfter when at least 60 s (cap 86400), an invalid cloud model 21600, else the class default
  local ms="${2%.*}" def=3600
  [ "$1" = local ] && def=300
  if [ "${3:-0}" -eq 1 ] && [ "$1" != local ]; then echo 21600; return; fi
  if [ "${ms:-0}" -ge 60000 ] 2>/dev/null; then [ "$ms" -gt 86400000 ] && ms=86400000; echo $(( ms / 1000 )); else echo "$def"; fi
}
USABLE=(); REJECTED=()
build_pool() {
  local line price cat_ok=1 cls
  [ -f "$CATALOG" ] && ! jq -e . "$CATALOG" >/dev/null 2>&1 && cat_ok=0   # a catalog that exists but cannot be read rejects every id
  [ -f "$POOL_FILE" ] || return 0                                          # a missing pool file is an EMPTY pool, never an open one
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ''|\#*) continue ;; esac
    cls="$(model_class "$line")"
    if [ -z "$cls" ]; then REJECTED+=("$line  (free tier cannot be verified from the id)"); continue; fi
    if [ "$cls" != local ]; then   # a local id costs nothing and has no catalog entry; the cloud classes are checked against the price catalog
      if [ "$cat_ok" -eq 0 ]; then REJECTED+=("$line  (the price catalog cannot be read)"); continue; fi
      price="$(catalog_price "$line")"
      if [ -n "$price" ] && [ "$(awk -v p="$price" 'BEGIN{split(p,a," "); print (a[1]>0 || a[2]>0) ? 1 : 0}')" = "1" ]; then
        REJECTED+=("$line  (catalog price above 0: $price)"); continue
      fi
    fi
    local dup=0 u; if [ "${#USABLE[@]}" -gt 0 ]; then for u in "${USABLE[@]}"; do [ "$u" = "$line" ] && dup=1; done; fi
    [ "$dup" -eq 0 ] && USABLE+=("$line")
  done < "$POOL_FILE"
}
build_pool

if [ "$STATUS" -eq 1 ]; then
  if [ -f "$KILL_SWITCH" ]; then echo "kill switch : ON ($KILL_SWITCH)"; else echo "kill switch : off"; fi
  echo "pool        : ${#USABLE[@]} usable, ${#REJECTED[@]} rejected (pool file: $POOL_FILE)"
  now="$(now_epoch)"
  if [ "${#USABLE[@]}" -gt 0 ]; then for m in "${USABLE[@]}"; do u="$(cool_until "$m")"; if [ "${u%.*}" -gt "$now" ] 2>/dev/null; then echo "  usable    : $m [$(model_class "$m")]  (cooling for $(( ${u%.*} - now ))s)"; else echo "  usable    : $m [$(model_class "$m")]"; fi; done; fi
  if [ "${#REJECTED[@]}" -gt 0 ]; then for r in "${REJECTED[@]}"; do echo "  rejected  : $r"; done; fi
  echo "cursor      : $([ -f "$ROTATION_FILE" ] && jq -r '.cursor // 0' "$ROTATION_FILE" 2>/dev/null || echo 0)"
  exit 0
fi

[ -n "$LANE" ] || die "--lane is required (or --status)"
case "$LANE" in discover|score|tailor|apply-run|verify|followup|interview-prep|review) ;; *) die "unknown lane '$LANE' (discover|score|tailor|apply-run|verify|followup|interview-prep|review)" ;; esac

# ---------------------------------------------------------------- guards (before anything heavy)
mkdir -p "$STATE_DIR" 2>/dev/null || true
touch "$LOG_FILE" 2>/dev/null || true
chmod 600 "$LOG_FILE" 2>/dev/null || true
[ -f "$KILL_SWITCH" ] && { say "kill switch $KILL_SWITCH exists; nothing started"; skip_exit skipped-killswitch opencode-off; }
free_gb="$(df -Pk "$STATE_DIR" 2>/dev/null | awk 'NR==2{printf "%.1f", $4/1048576}')"   # an unreadable disk is not a refusal
if [ -n "$free_gb" ] && [ "$(awk -v f="$free_gb" -v m="$DISK_FLOOR_GB" 'BEGIN{print (f<m) ? 1 : 0}')" = "1" ]; then
  say "only $free_gb GB free; nothing started"; skip_exit skipped-lowdisk opencode-lowdisk " free_gb=$free_gb"
fi

[ -n "$REPO_DIR" ] || REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"   # the engine repo root; the MCP commands are relative to it
[ -d "$REPO_DIR" ] || die_c opencode-repo-missing "repo directory not found: $REPO_DIR"

# ---------------------------------------------------------------- prompt
if [ -n "$PROMPT_FILE" ] && [ -n "$MESSAGE" ]; then die 'use --prompt-file or --message, not both'; fi
if [ -n "$PROMPT_FILE" ]; then
  [ -f "$PROMPT_FILE" ] || die_c opencode-nobrief "prompt file not found: $PROMPT_FILE"
  MESSAGE="$(cat "$PROMPT_FILE")"
fi
[ -n "$MESSAGE" ] || die_c opencode-nobrief '--prompt-file or --message is required'

# ---------------------------------------------------------------- session
[ -n "$SESSION" ] || SESSION="ses_lane_$LANE"
if [ "$NEW_SESSION" -eq 1 ] && [ "$SESSION_EXPLICIT" -eq 0 ]; then SESSION="ses_lane_${LANE}_$(date +%Y%m%d%H%M%S)"; fi
case "$SESSION" in ses*) ;; *) die_c opencode-bad-session "session id must start with 'ses': $SESSION" ;; esac
SESSION_USED="$SESSION"

# ---------------------------------------------------------------- lane policy: which classes this lane may use
# backend.lib.ps1 owns the policy (Get-LaneModelPool, read through pwsh): the lane's classes in order. A personal-data lane (the default list plus the owner's
# pii_lanes additions, which can only add) is LOCAL only; no terms record opens a cloud model to it. With only cloud models configured it refuses to start.
filter_lane_pool() {
  [ "${#USABLE[@]}" -gt 0 ] || return 0
  command -v pwsh >/dev/null 2>&1 || { say "pwsh (PowerShell 7) is needed to read the lane policy"; return 1; }
  local out
  out="$(BACKEND_LIB="$BACKEND_LIB" LANE_NAME="$LANE" STATE_ROOT="$STATE_ROOT" POOL="$(printf '%s\n' "${USABLE[@]}")" \
    pwsh -NoProfile -Command '. $env:BACKEND_LIB; $pii = @((Get-BackendSetting (Join-Path $env:STATE_ROOT "lane-backend.txt")).PiiLanes); Get-LaneModelPool $env:LANE_NAME @($env:POOL -split "`n" | Where-Object { $_ }) $pii' 2>/dev/null)" || return 1
  USABLE=(); while IFS= read -r m; do m="${m%$'\r'}"; [ -n "$m" ] && USABLE+=("$m"); done <<< "$out"   # pwsh.exe ends its lines with CRLF
  return 0
}
if [ "${#USABLE[@]}" -gt 0 ]; then
  before="${#USABLE[@]}"
  filter_lane_pool || { say "lane policy unreadable; nothing started"; skip_exit failed opencode-fence-unreadable; }
  if [ "${#USABLE[@]}" -eq 0 ] && [ "$before" -gt 0 ]; then say "lane $LANE carries personal data and runs on a local model only; none is configured in the pool ($POOL_FILE); nothing started"; skip_exit skipped-nowork opencode-pii-local; fi
fi

# ---------------------------------------------------------------- candidates + cooldowns
if [ -n "$MODEL" ]; then
  found=0; if [ "${#USABLE[@]}" -gt 0 ]; then for m in "${USABLE[@]}"; do [ "$m" = "$MODEL" ] && found=1; done; fi
  [ "$found" -eq 1 ] || die_c opencode-bad-model "--model '$MODEL' is not a usable id for lane $LANE in $POOL_FILE"
  USABLE=("$MODEL")
fi
[ "${#USABLE[@]}" -gt 0 ] || { say "no usable model in the pool ($POOL_FILE)"; skip_exit skipped-nowork opencode-no-model; }

ROT=0; HIST_JSON='{}'
if [ -f "$ROTATION_FILE" ]; then
  ROT="$(jq -r '.cursor // 0' "$ROTATION_FILE" 2>/dev/null || echo 0)"
  HIST_JSON="$(jq -c '.history // {}' "$ROTATION_FILE" 2>/dev/null || echo '{}')"
fi
ROT="${ROT%.*}"
# verify must not use the model that last ran apply-run (history in rotation.json). Another local model if there is one; otherwise it refuses.
if [ "$LANE" = verify ]; then
  last_apply="$(printf '%s' "$HIST_JSON" | jq -r '.["apply-run"] // empty' 2>/dev/null || true)"
  if [ -n "$last_apply" ]; then
    in_pool=0; OTHERS=(); for m in "${USABLE[@]}"; do if [ "$m" = "$last_apply" ]; then in_pool=1; else OTHERS+=("$m"); fi; done
    if [ "$in_pool" -eq 1 ]; then
      [ "${#OTHERS[@]}" -gt 0 ] || { say 'the only local model is the one apply-run used; verify needs a different one; nothing started'; skip_exit skipped-nowork opencode-verify-same-model; }
      USABLE=("${OTHERS[@]}")
    fi
  fi
fi

now="$(now_epoch)"
# A per-model cooldown only skips that model. This adapter never writes a global '*' cooldown; only an external '*' blocks.
g_until="$(cool_until '*')"
if [ "${g_until%.*}" -gt "$now" ] 2>/dev/null; then say 'free tier cooling (external * cooldown); nothing started'; skip_exit skipped-nowork opencode-free-limit; fi
FILTERED=()
for m in "${USABLE[@]}"; do mu="$(cool_until "$m")"; if [ "${mu%.*}" -le "$now" ] 2>/dev/null; then FILTERED+=("$m"); fi; done
[ "${#FILTERED[@]}" -gt 0 ] || { say 'every model this lane may use is cooling down; the lane waits'; skip_exit skipped-nowork opencode-pool-cooling; }
USABLE=("${FILTERED[@]}")

# ---------------------------------------------------------------- active model rotation
# Start every trigger at the NEXT position inside each class so lanes spread their load; the classes keep their order.
rotate_by_class() {
  local out=() classes=() c m g n off i
  for m in "${USABLE[@]}"; do c="$(model_class "$m")"; case " ${classes[*]-} " in *" $c "*) ;; *) classes+=("$c") ;; esac; done
  for c in "${classes[@]}"; do
    g=(); for m in "${USABLE[@]}"; do [ "$(model_class "$m")" = "$c" ] && g+=("$m"); done
    n=${#g[@]}; off=$(( ROT % n )); i=0
    while [ "$i" -lt "$n" ]; do out+=("${g[$(( (i + off) % n ))]}"); i=$((i + 1)); done
  done
  USABLE=("${out[@]}")
}
[ -z "$MODEL" ] && rotate_by_class
ROT=$(( ROT + 1 ))
write_rotation() {
  local h tmp="$STATE_DIR/.rotation.$$.$RANDOM.tmp"
  h="$(printf '%s' "$HIST_JSON" | jq --arg lane "$LANE" --arg model "$1" '. + {($lane): $model}' 2>/dev/null || echo "$HIST_JSON")"
  HIST_JSON="$h"
  jq -n --argjson c "$ROT" --argjson h "$h" '{cursor:$c, history:$h}' >"$tmp" 2>/dev/null && mv -f "$tmp" "$ROTATION_FILE" || rm -f "$tmp"
}
write_rotation "${USABLE[0]}"

# ---------------------------------------------------------------- lock
LOCK_DIR="$STATE_DIR/$LANE.lock"; LOCK_HELD=""
cleanup_lock() { [ -n "$LOCK_HELD" ] && rm -rf "$LOCK_DIR" 2>/dev/null; return 0; }
trap cleanup_lock EXIT
if [ -d "$LOCK_DIR" ]; then
  holder=""; [ -f "$LOCK_DIR/pid" ] && holder="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then say "lane $LANE is already running (pid $holder, $LOCK_DIR)"; skip_exit skipped-lockheld opencode-lockheld; fi
  rm -rf "$LOCK_DIR" 2>/dev/null || true
fi
mkdir -p "$LOCK_DIR" || { say "could not take lock $LOCK_DIR"; exit 3; }
printf '%s\n' "$$" >"$LOCK_DIR/pid"
LOCK_HELD=1

# ---------------------------------------------------------------- dry run
if [ "$DRY_RUN" -eq 1 ]; then
  printf 'lane=%s\nrepo=%s\nmodel=%s\nsession=%s\nprompt_chars=%s\ntimeout=%ss\n' "$LANE" "$REPO_DIR" "${USABLE[0]}" "$SESSION" "${#MESSAGE}" "$TIMEOUT_SECONDS"
  exit 0
fi

command -v "$OPENCODE" >/dev/null 2>&1 || { say "'$OPENCODE' not found on PATH"; log_line failed 3 opencode-missing; write_result failed 3 opencode-missing '' 0 0 0; exit 3; }
# F7 (mirrors Resolve-LaneCommand / Get-CmdShimRefusal in backend.lib.ps1): a Windows .cmd/.bat shim runs its arguments through cmd.exe. This twin does not look for the npm
# package behind the shim; it refuses when an argument holds a cmd metacharacter, and it sends the prompt in a file whenever the command is a shim, so a prompt is never an argument.
OPENCODE_PATH="$(command -v "$OPENCODE" 2>/dev/null || true)"; OPENCODE_SHIM=0
case "$OPENCODE_PATH" in *.[cC][mM][dD]|*.[bB][aA][tT]) OPENCODE_SHIM=1 ;; esac
CMD_META_RE='[&|<>^%!()"]'
shim_refuse() { # args...: exit 3 with cause opencode-cmd-shim-metachar when a shim would hand one of them to cmd.exe
  [ "$OPENCODE_SHIM" -eq 1 ] || return 0
  local i=0 a
  for a in "$@"; do
    i=$((i + 1))
    if [[ "$a" =~ $CMD_META_RE ]] || [[ "$a" == *$'\n'* ]] || [[ "$a" == *$'\r'* ]]; then
      say "refusing to start opencode: only the Windows shim $OPENCODE_PATH can start it, and argument $i holds a cmd.exe metacharacter; nothing started"
      log_line failed 3 opencode-cmd-shim-metachar " model=${MODEL_USED:--}"; write_result failed 3 opencode-cmd-shim-metachar '' 0 0 0; exit 3
    fi
  done
}

# ---------------------------------------------------------------- isolated lane config (no paid provider, no global config)
# Built from the lane's own deny lists (fence.lib.ps1 via pwsh). Fail closed: never start unfenced.
# MCP section: [VERIFY] the field names against your installed OpenCode version (they changed between releases; the guide shows mcp.servers.<name>).
# A server the lane may not use is left out AND its tools (<server>_*) are denied. Commands are relative to the repo root: no machine path in the config.
build_config() {
  local fence
  command -v pwsh >/dev/null 2>&1 || { say 'pwsh (PowerShell 7) is needed to read the lane fence'; return 1; }
  [ -f "$FENCE_LIB" ] || { say "fence library not found: $FENCE_LIB"; return 1; }
  fence="$(FENCE_LIB="$FENCE_LIB" LANE_NAME="$LANE" pwsh -NoProfile -Command '. $env:FENCE_LIB; [pscustomobject]@{ bash = (Get-OpenCodeBashDenyMap -Lane $env:LANE_NAME); tools = (Get-OpenCodeToolPermissions -Lane $env:LANE_NAME); servers = @(@($FenceLaneMatrix[$env:LANE_NAME].servers) + @(if ($FenceLaneMatrix[$env:LANE_NAME].browser -ne 'none') { 'browser' })) } | ConvertTo-Json -Depth 8 -Compress' 2>/dev/null)" || return 1
  printf '%s' "$fence" | jq --arg py "$(mcp_python)" --arg lane "$LANE" --arg rid "$RUN_ID" '
    if ((.bash // {}) | length) == 0 then error("empty bash deny map") else . end
    | {browser:{type:"local",command:["npx","@playwright/mcp@0.0.86","--cdp-endpoint=http://localhost:9222"]},
       vault:{type:"local",command:[$py,"-I","engine/tools/vault_mcp.py"]},
       mailbox:{type:"local",command:[$py,"-I","engine/tools/mailbox_mcp.py"]},
       ledger:({type:"local",command:[$py,"-I","engine/tools/ledger_mcp.py","--lane",$lane]} + (if $rid != "" then {environment:{JOBPILOT_RUN_ID:$rid}} else {} end)),
       profile:{type:"local",command:[$py,"-I","engine/tools/profile_mcp.py"]}} as $servers
    | . as $f
    | ($f.servers // []) as $allowed
    | {"$schema":"https://opencode.ai/config.json",
       mcp:{servers: ($servers | with_entries(select(.key as $k | $allowed | index($k))))},
       tools:{execute:"deny"},
       providers:{anthropic:{disabled:true},openai:{disabled:true},deepseek:{disabled:true}},
       permission: ({edit:"deny",webfetch:"deny",websearch:"deny",task:"deny",external_directory:"deny"}
                    + ($f.tools // {})
                    + ((($servers | keys) - $allowed) | map({key:(. + "_*"), value:"deny"}) | from_entries)
                    + {bash: ({"*":"deny"} + ($f.bash | with_entries(select(.key != "*")))), execute:"deny"}),
       agent:{}}'
}
[ -n "$CONFIG_PATH" ] || CONFIG_PATH="$STATE_DIR/lane-config.json"
CFG_JSON="$(build_config)" && [ -n "$CFG_JSON" ] || { say 'lane fence unreadable; nothing started'; log_line failed 3 opencode-fence-unreadable; write_result failed 3 opencode-fence-unreadable '' 0 0 0; exit 3; }
printf '%s\n' "$CFG_JSON" >"$CONFIG_PATH"
export OPENCODE_CONFIG="$CONFIG_PATH"
export OPENCODE_CONFIG_CONTENT="$CFG_JSON"
export OPENCODE_DISABLE_CLAUDE_CODE='1'
export JOBPILOT_HOME="$JOB_HOME"   # the MCP servers read their home from here; without it a --home run would serve the default ~/.jobpilot

# ---------------------------------------------------------------- run helpers
over_cap_files() { # text files over the cap under the watched root
  [ -d "$CAP_ROOT" ] || return 0
  find "$CAP_ROOT" \( -name node_modules -o -name .git \) -prune -o -type f \
    \( -name '*.md' -o -name '*.txt' -o -name '*.log' -o -name '*.out' -o -name '*.err' -o -name '*.json' -o -name '*.jsonl' -o -name '*.ndjson' -o -name '*.csv' \) \
    -size +"${CAP_MB}"M -print 2>/dev/null
}
# sets RC and CAP_BREACH. The watcher stops the session when a text file that was NOT over the cap at the start passes it (a file already over the cap is not a breach).
run_with_timeout() { # out_file err_file cmd...
  local out_f="$1" err_f="$2"; shift 2
  local baseline="$STATE_DIR/.cap-baseline.$$" breach="$STATE_DIR/.cap-breach.$$" tcmd=""
  over_cap_files >"$baseline" 2>/dev/null; rm -f "$breach"
  if command -v timeout >/dev/null 2>&1; then tcmd=timeout; elif command -v gtimeout >/dev/null 2>&1; then tcmd=gtimeout; fi
  local cpid wpid tpid=""
  if [ -n "$tcmd" ]; then "$tcmd" "${TIMEOUT_SECONDS}s" "$@" >"$out_f" 2>"$err_f" & cpid=$!
  else
    "$@" >"$out_f" 2>"$err_f" & cpid=$!
    ( sleep "$TIMEOUT_SECONDS"; kill -TERM "$cpid" 2>/dev/null; sleep 2; kill -KILL "$cpid" 2>/dev/null ) & tpid=$!
  fi
  ( while kill -0 "$cpid" 2>/dev/null; do
      sleep "$CAP_POLL"
      f="$(over_cap_files | grep -vxFf "$baseline" 2>/dev/null | head -1)"
      if [ -n "$f" ]; then printf '%s' "$f" >"$breach"; kill -TERM "$cpid" 2>/dev/null; break; fi
    done ) & wpid=$!
  wait "$cpid"; RC=$?
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
  [ -n "$tpid" ] && { kill "$tpid" 2>/dev/null; wait "$tpid" 2>/dev/null; }
  CAP_BREACH=""; [ -s "$breach" ] && CAP_BREACH="$(cat "$breach")"
  rm -f "$baseline" "$breach"
}
parse_events() { # sets COST TURNS SID FINAL from $STDOUT_CONTENT
  local ev; ev="$(printf '%s\n' "$STDOUT_CONTENT" | jq -sR '[split("\n")[] | select(length>0) | (try fromjson catch empty)]' 2>/dev/null || echo '[]')"
  COST="$(printf '%s' "$ev" | jq '[.[] | select(.type=="step_finish" and .part.cost!=null) | .part.cost] | add // 0' 2>/dev/null || echo 0)"
  TURNS="$(printf '%s' "$ev" | jq '[.[] | select(.type=="step_finish")] | length' 2>/dev/null || echo 0)"
  if [ "${TURNS:-0}" -eq 0 ] 2>/dev/null; then
    local c2; c2="$(printf '%s' "$STDOUT_CONTENT" | grep -oE '"cost"[[:space:]]*:[[:space:]]*[0-9.]+' | tail -1 | grep -oE '[0-9.]+' || true)"
    if [ -n "$c2" ]; then COST="$c2"; TURNS=1; fi
  fi
  SID="$(printf '%s' "$ev" | jq -r '[.[] | .sessionID // empty | select(length>0)] | last // ""' 2>/dev/null || echo '')"
  FINAL="$(printf '%s' "$ev" | jq -r '[.[] | select(.type=="text") | (.part.text // "")] | last // ""' 2>/dev/null || echo '')"
  ERR_JSON="$(printf '%s' "$ev" | jq -c '[.[] | select(.type=="error") | .error]' 2>/dev/null || echo '[]')"
  WORK="$(printf '%s' "$ev" | jq '[.[] | select(.type=="tool_use")] | length > 0' 2>/dev/null || echo false)"   # a tool ran: the session may have changed something
}
stop_after_work() { # cause: the run STOPS (exit 1, never 3): a retry on another model or backend could redo the work
  log_line failed 1 "$1" " dur=${dur}s model=$m class=$cls next=no tool-use=yes"
  write_result failed 1 "$1" "$FINAL" 0 "$TURNS" "$dur"
  [ -n "$ERR_FILE" ] && printf '%s' "$STDERR_CONTENT" >"$ERR_FILE"
  [ -n "$OUT_FILE" ] && printf '%s' "$FINAL" >"$OUT_FILE"
  say "model $m failed after tool use; not retrying on another model (it could redo the work)"
  exit 1
}
stop_for_cost() { # model, cost, why: stands the backend down (the kill-switch file)
  mkdir -p "$STATE_ROOT" 2>/dev/null || true
  printf '%s lane=%s model=%s cost=%s %s\n' "$(now_iso)" "$LANE" "$1" "$2" "${3:-}" >"$KILL_SWITCH" 2>/dev/null || true
  say "COST TRIPWIRE: model $1 cost $2; backend stood down by $KILL_SWITCH (delete it to switch the free backend on again)"
}

START_EPOCH="$(now_epoch)"
ATTEMPTS=0; DOWN_COUNT=0; LIMIT_SEEN=0; SUCCESS=0; LAST_FINAL=""; LAST_TURNS=0; STDERR_CONTENT=""

for m in "${USABLE[@]}"; do
  [ "$ATTEMPTS" -ge "$MAX_ATTEMPTS" ] && break
  ATTEMPTS=$((ATTEMPTS + 1))
  MODEL_USED="$m"; cls="$(model_class "$m")"
  attempt_session="$SESSION"; [ "$ATTEMPTS" -ne 1 ] && attempt_session="${SESSION}_m${ATTEMPTS}"
  SESSION_USED="$attempt_session"

  SEND="$MESSAGE"; ATTACH_ARGS=()
  if [ -n "$PROMPT_FILE" ] && { [ "${#MESSAGE}" -gt 8000 ] || [ "$OPENCODE_SHIM" -eq 1 ]; }; then
    attach="$STATE_DIR/prompt-$LANE-$ATTEMPTS.txt"; printf '%s' "$MESSAGE" >"$attach"
    ATTACH_ARGS=(--file "$attach"); SEND="Execute the attached LANE BRIEF for the $LANE lane."
  fi
  out_tmp="$STATE_DIR/.oc-out.$$.$ATTEMPTS.tmp"; err_tmp="$STATE_DIR/.oc-err.$$.$ATTEMPTS.tmp"
  : >"$out_tmp"; : >"$err_tmp"
  BASE_ARGS=(run --format json --model "$m" --session "$attempt_session" --title "lane $LANE" --archived --standalone --auto)
  shim_refuse "${BASE_ARGS[@]}" ${ATTACH_ARGS[@]+"${ATTACH_ARGS[@]}"} "$SEND"
  RC=0
  # the session runs in the repo root (sh -c cd; `env -C` is not on macOS)
  if [ "${#ATTACH_ARGS[@]}" -gt 0 ]; then
    run_with_timeout "$out_tmp" "$err_tmp" sh -c 'cd "$1" || exit 97; shift; exec "$@"' sh "$REPO_DIR" "$OPENCODE" "${BASE_ARGS[@]}" "${ATTACH_ARGS[@]}" "$SEND"
  else
    run_with_timeout "$out_tmp" "$err_tmp" sh -c 'cd "$1" || exit 97; shift; exec "$@"' sh "$REPO_DIR" "$OPENCODE" "${BASE_ARGS[@]}" "$SEND"
  fi
  STDOUT_CONTENT="$(cat "$out_tmp" 2>/dev/null || true)"; STDERR_CONTENT="$(cat "$err_tmp" 2>/dev/null || true)"
  rm -f "$out_tmp" "$err_tmp"
  dur=$(( $(now_epoch) - START_EPOCH ))

  parse_events
  [ -n "$SID" ] && SESSION_USED="$SID"
  LAST_FINAL="$FINAL"; LAST_TURNS="$TURNS"

  if [ -n "$CAP_BREACH" ]; then   # the tripwire applies on this exit too: a session stopped for its output may also have been spending
    if [ "$(awk -v c="$COST" 'BEGIN{print (c+0 > 0) ? 1 : 0}')" = "1" ]; then stop_for_cost "$m" "$COST" '(stopped for output cap)'; fi
    msg="OUTPUT CAP: $CAP_BREACH passed ${CAP_MB} MB; the session was stopped"
    [ -n "$ERR_FILE" ] && printf '%s\n%s' "$msg" "$STDERR_CONTENT" >"$ERR_FILE"
    log_line failed 126 output-cap " dur=${dur}s usd_equiv=$COST model=$m class=$cls file=$(basename "$CAP_BREACH")"
    write_result failed 126 output-cap "$msg" "$COST" "$TURNS" "$dur"
    say "$msg"; exit 126
  fi

  if [ "$RC" -eq 124 ]; then   # a timed-out session may have done work: cool the model and END the run. Never retried on another model, never followed by a fallback backend.
    set_cool "$m" $(( $(now_epoch) + $(class_cooldown "$cls" 0 0) )) timeout
    log_line failed 124 opencode-timeout " dur=${dur}s model=$m class=$cls"
    write_result failed 124 opencode-timeout '' 0 "$TURNS" "$dur"
    [ -n "$ERR_FILE" ] && printf '%s' "$STDERR_CONTENT" >"$ERR_FILE"
    say "model $m timed out; the run ends here (no retry on another model)"
    exit 124
  fi

  if [ "$(awk -v c="$COST" 'BEGIN{print (c+0 > 0) ? 1 : 0}')" = "1" ]; then
    stop_for_cost "$m" "$COST" ''
    log_line failed 1 opencode-cost " dur=${dur}s usd_equiv=$COST model=$m"
    write_result failed 1 opencode-cost "$FINAL" "$COST" "$TURNS" "$dur"
    [ -n "$ERR_FILE" ] && printf '%s' "$STDERR_CONTENT" >"$ERR_FILE"
    [ -n "$OUT_FILE" ] && printf '%s' "$FINAL" >"$OUT_FILE"
    exit 1
  fi

  err_text="$(printf '%s' "$ERR_JSON" | jq -r '.[] | "\(.type // "") \(.message // "")"' 2>/dev/null || true)"
  has_err="$(printf '%s' "$ERR_JSON" | jq 'length>0' 2>/dev/null || echo false)"
  retry_ms="$(printf '%s' "$ERR_JSON" | jq '[.[] | (.retryAfterMs // 0)] | max // 0' 2>/dev/null || echo 0)"
  is_limit=0; printf '%s' "$err_text" | grep -Eiq 'free|limit|rate|429|quota' && is_limit=1
  is_bad=0;   printf '%s' "$err_text" | grep -Eiq 'model|not-found|invalid' && is_bad=1

  if [ "$is_limit" -eq 1 ]; then
    LIMIT_SEEN=1
    secs="$(class_cooldown "$cls" "$retry_ms" 0)"
    set_cool "$m" $(( $(now_epoch) + secs )) limit
    [ "$WORK" = "true" ] && stop_after_work opencode-model-limit
    log_line skipped-nowork 3 opencode-model-limit " dur=${dur}s model=$m class=$cls retry=${secs}s next=yes"
    say "model $m hit its limit; cooling it and switching to the next candidate"
    continue
  fi
  # F20: the model's server could not be reached and no tool ran: opencode-down, not a model fault. Cool it briefly and try the next candidate.
  if { [ "$has_err" = "true" ] || [ "$RC" -ne 0 ]; } && [ "$WORK" != "true" ] && printf '%s %s' "$err_text" "$STDERR_CONTENT" | grep -Eiq 'ECONNREFUSED|connection refused|ENOTFOUND|getaddrinfo|fetch failed|unable to connect|unable to reach|socket hang up|ETIMEDOUT|EHOSTUNREACH|ENETUNREACH|could not connect'; then
    DOWN_COUNT=$((DOWN_COUNT + 1))
    set_cool "$m" $(( $(now_epoch) + $(class_cooldown "$cls" 0 0) )) opencode-down
    log_line skipped-nowork 3 opencode-down " dur=${dur}s model=$m class=$cls next=yes"
    say "model $m server unreachable; cooling it and switching to the next candidate"
    continue
  fi
  if [ "$has_err" = "true" ] || [ "$RC" -ne 0 ]; then
    secs="$(class_cooldown "$cls" 0 "$is_bad")"
    set_cool "$m" $(( $(now_epoch) + secs )) opencode-error
    [ "$WORK" = "true" ] && stop_after_work opencode-error
    first_type="$(printf '%s' "$ERR_JSON" | jq -r '.[0].type // empty' 2>/dev/null || true)"; [ -n "$first_type" ] || first_type="exit$RC"
    log_line failed 1 opencode-error " dur=${dur}s model=$m class=$cls type=$first_type"
    say "model $m failed (exit $RC); cooling it and switching to the next candidate"
    continue
  fi
  SUCCESS=1; break
done

# session ledger
led='{}'; [ -f "$SESSIONS_FILE" ] && led="$(cat "$SESSIONS_FILE" 2>/dev/null || echo '{}')"
led_tmp="$STATE_DIR/.sessions.$$.$RANDOM.tmp"
printf '%s' "$led" | jq --arg lane "$LANE" --arg sess "$SESSION_USED" --arg model "$MODEL_USED" --arg at "$(now_iso)" '. + {($lane): {session:$sess, model:$model, at:$at}}' >"$led_tmp" 2>/dev/null && mv -f "$led_tmp" "$SESSIONS_FILE" || rm -f "$led_tmp"

dur=$(( $(now_epoch) - START_EPOCH ))
[ -n "$ERR_FILE" ] && printf '%s' "$STDERR_CONTENT" >"$ERR_FILE"
[ -n "$OUT_FILE" ] && printf '%s' "$LAST_FINAL" >"$OUT_FILE"

if [ "$SUCCESS" -eq 1 ]; then
  write_rotation "$MODEL_USED"
  log_line ran 0 ok " dur=${dur}s turns=${LAST_TURNS:-0} usd_equiv=0 class=$(model_class "$MODEL_USED")"
  write_result ran 0 ok "$LAST_FINAL" 0 "${LAST_TURNS:-0}" "$dur"
  printf '%s\n' "$LAST_FINAL"
  exit 0
fi
# No global cooldown on purpose: failed models are already cooled individually.
if [ "$DOWN_COUNT" -gt 0 ] && [ "$DOWN_COUNT" -eq "$ATTEMPTS" ]; then cause=opencode-down; elif [ "$LIMIT_SEEN" -eq 1 ]; then cause=opencode-free-limit; else cause=opencode-no-model; fi
log_line skipped-nowork 3 "$cause" " dur=${dur}s models_tried=$ATTEMPTS"
write_result skipped-nowork 3 "$cause" '' 0 0 "$dur"
say "no model completed the run ($cause); the lane waits for the next trigger"
exit 3
