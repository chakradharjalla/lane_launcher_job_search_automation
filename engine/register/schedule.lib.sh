# Shared by register-launchd.sh and register-systemd.sh (sourced, not run). Same schedule as register-task.ps1; a test compares them.
# Nothing here loads, enables or starts anything: every scheduler verb below is inside a say line, i.e. printed text.
# (The only real scheduler call is enable_unit() in each register-*.sh, and it runs only when --enable was given.)

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 2; }

# Spec: 'at:HH:MM,HH:MM' = those daily times; 'hourly:MM:H1-H2' = minute MM of every hour H1..H2.
spec_for() {
  case "$1" in
    discover)       SPEC='at:07:12,18:47';       SCRIPT=launch-lane.ps1;    ARGS='-Lane discover';  LIMIT=28800 ;;
    score)          SPEC='at:07:38,19:13';       SCRIPT=launch-lane.ps1;    ARGS='-Lane score';     LIMIT=28800 ;;
    tailor)         SPEC='hourly:17:9-16';       SCRIPT=launch-lane.ps1;    ARGS='-Lane tailor';    LIMIT=28800 ;;
    apply-run)      SPEC='hourly:33:9-16';       SCRIPT=launch-lane.ps1;    ARGS='-Lane apply-run'; LIMIT=28800 ;;
    verify)         SPEC='hourly:49:9-16';       SCRIPT=launch-lane.ps1;    ARGS='-Lane verify';    LIMIT=28800 ;;
    followup)       SPEC='at:08:26,13:41,18:08'; SCRIPT=launch-lane.ps1;    ARGS='-Lane followup';  LIMIT=28800 ;;
    interview-prep) SPEC='at:08:52,12:19,17:34'; SCRIPT=launch-lane.ps1;    ARGS='-Lane interview-prep'; LIMIT=28800 ;;
    blockers)       SPEC='hourly:41:0-23';       SCRIPT=blockers.ps1;       ARGS='';                LIMIT=1800 ;;
    gates-check)    SPEC='at:03:23';             SCRIPT=gates/gates-stale-check.ps1; ARGS='';                LIMIT=900 ;;
    standing-loops) SPEC='hourly:07:0-23';       SCRIPT=launch-standing-loops.ps1; ARGS='';                LIMIT=1800 ;;
    disk-sentinel)  SPEC='at:02:57,08:57,14:57,20:57'; SCRIPT=disk-sentinel.ps1; ARGS='';           LIMIT=900 ;;
    submit-ready)   SPEC='hourly:55:9-17';       SCRIPT=submit-ready.ps1;   ARGS='';                LIMIT=1800 ;;
    ats-discover)   SPEC='at:06:07,10:07,14:07,18:07,22:07'; SCRIPT=ats-discover.ps1; ARGS='';       LIMIT=900 ;;
    weekly-analytics) SPEC='at:06:43';           SCRIPT=weekly-analytics.ps1; ARGS='-OnlyOn Monday'; LIMIT=900 ;;
    ghost-sweep)    SPEC='at:07:21';             SCRIPT=ghost-sweep.ps1;    ARGS='';                LIMIT=900 ;;
    mail-scan)      SPEC='at:07:07';             SCRIPT=mail-scan.ps1;      ARGS='';                LIMIT=900 ;;
    browser-up)     SPEC='at:07:02';             SCRIPT=start-browser.ps1;  ARGS='';                LIMIT=900 ;;
    watchdog)       SPEC='hourly:03:0-23';        SCRIPT=watchdog.ps1;       ARGS='';                LIMIT=900 ;;
    *) return 1 ;;
  esac
}

# One HH:MM per line.
expand_times() {
  local t rest mm range h1 h2 h
  case "$SPEC" in
    at:*) for t in $(printf '%s' "${SPEC#at:}" | tr ',' ' '); do say "$t"; done ;;
    hourly:*)
      rest=${SPEC#hourly:}; mm=${rest%%:*}; range=${rest#*:}; h1=${range%-*}; h2=${range#*-}
      for ((h = h1; h <= h2; h++)); do printf '%02d:%s\n' "$h" "$mm"; done ;;
  esac
}

times_csv() { expand_times | paste -s -d, -; }

# cron minute/hour fields, one line per distinct schedule entry
cron_lines() {
  local cmd="$1" t
  case "$SPEC" in
    at:*) for t in $(expand_times); do say "$((10#${t#*:})) $((10#${t%:*})) * * * $cmd"; done ;;
    hourly:*) local rest=${SPEC#hourly:}; say "${rest%%:*} ${rest#*:} * * * $cmd" ;;
  esac
}

# F10. launchd and systemd user units start with a minimal PATH, no shell profile and no login environment, so a unit must not rely on any of it.
# PWSH is the ABSOLUTE path of pwsh: JOBPILOT_PWSH when set (also the test seam), else `command -v pwsh` at registration time. It is written into the unit AND recorded in it
# as JOBPILOT_PWSH, so a later move of pwsh (a brew upgrade, a reinstall) is visible: a register script that finds an existing unit written for another pwsh says so.
resolve_pwsh() {
  local why
  PWSH=${JOBPILOT_PWSH:-}
  [ -n "$PWSH" ] || PWSH=$(command -v pwsh 2>/dev/null) || PWSH=''
  case "$PWSH" in /*) [ -x "$PWSH" ] || PWSH='' ;; *) PWSH='' ;; esac
  if [ -z "$PWSH" ]; then
    if [ -n "${JOBPILOT_PWSH:-}" ]; then why="JOBPILOT_PWSH=$JOBPILOT_PWSH is not the absolute path of an executable file"; else why='pwsh is not on PATH'; fi
    die "no pwsh (PowerShell 7) to put in the unit: $why. A scheduled job cannot find pwsh by name, so the unit needs its full path. Install it (macOS: brew install powershell), open a new terminal, check that 'command -v pwsh' prints a path, and run this again."
  fi
  UNIT_HOME=${JOBPILOT_HOME:-}   # passed through only when the owner set one; otherwise the engine's default applies
  # the five folders a job needs (pwsh, python3, ollama, claude, opencode, uv live in some of them), then the folder pwsh itself is in when it is none of those
  UNIT_PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin"
  local d; d=$(dirname "$PWSH")
  case ":$UNIT_PATH:" in *":$d:"*) ;; *) UNIT_PATH="$UNIT_PATH:$d" ;; esac
}

# One shell-quoted command line (for printing and for the cron fallback). cron treats a bare % as a newline, so % is escaped there.
shell_join() { local s='' a; for a in "$@"; do s="$s${s:+ }$(printf '%q' "$a")"; done; printf '%s' "$s"; }

# launchd plist text nodes: & < > escaped.
xml_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# systemd unit text. No shell is involved: systemd splits ExecStart itself. % starts a specifier (doubled everywhere); $ starts a variable in ExecStart (doubled there).
unit_pct() { printf '%s' "$1" | sed 's/%/%%/g'; }
# one ExecStart argument: left bare when it holds only plain characters, else in double quotes with \ and " escaped
unit_arg() {
  local s; s=$(printf '%s' "$1" | sed -e 's/%/%%/g' -e 's/\$/$$/g')
  case "$s" in
    ''|*[!A-Za-z0-9_./:=+,@%-]*) s=$(printf '%s' "$s" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'); s="\"$s\"" ;;
  esac
  printf '%s' "$s"
}
# one Environment= line: the whole NAME=value in double quotes, \ and " escaped, % doubled ($ means nothing here)
unit_env() { printf 'Environment="%s=%s"\n' "$1" "$(printf '%s' "$2" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g')"; }

# Sets KIND (lane|job), NAME, PLAN_ONLY, ENABLE (default 0: register disabled), ROOT (repo root), the SPEC fields, then PWSH, UNIT_PATH, UNIT_HOME,
# ARGV (the command, one element per argument), COMMAND (ARGV shell-quoted) and CRON_CMD.
parse_args() {
  KIND=''; NAME=''; PLAN_ONLY=0; ENABLE=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --lane) KIND=lane; NAME="${2:-}"; shift 2 ;;
      --job)  KIND=job;  NAME="${2:-}"; shift 2 ;;
      --plan-only) PLAN_ONLY=1; shift ;;
      --enable) ENABLE=1; shift ;;
      *) die "unknown argument: $1 (use --lane <name> | --job <name> [--plan-only] [--enable])" ;;
    esac
  done
  [ -n "$NAME" ] || die 'give --lane <discover|score|tailor|apply-run|verify|followup|interview-prep> or --job <blockers|gates-check|standing-loops|disk-sentinel|submit-ready|ats-discover|weekly-analytics|ghost-sweep|mail-scan|browser-up|watchdog>'
  spec_for "$NAME" || die "unknown name: $NAME"
  case "$KIND:$NAME" in
    lane:blockers|lane:gates-check|lane:standing-loops|lane:disk-sentinel|lane:submit-ready|lane:ats-discover|lane:weekly-analytics|lane:ghost-sweep|lane:mail-scan|lane:browser-up|lane:watchdog) die "$NAME is a job: use --job" ;;
    job:discover|job:score|job:tailor|job:apply-run|job:verify|job:followup|job:interview-prep) die "$NAME is a lane: use --lane" ;;
  esac
  ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
  resolve_pwsh
  ARGV=("$PWSH" -NoProfile -NonInteractive -File "$ROOT/engine/$SCRIPT")   # one element per argument: never one string that something later splits
  local a; for a in $ARGS; do ARGV+=("$a"); done
  COMMAND=$(shell_join "${ARGV[@]}")
  CRON_CMD=$(printf '%s' "PATH=$(printf '%q' "$UNIT_PATH") ${UNIT_HOME:+JOBPILOT_HOME=$(printf '%q' "$UNIT_HOME") }$COMMAND" | sed 's/%/\\%/g')
}
