#!/usr/bin/env bash
# Registers EVERY lane and job with the scheduler of this machine (launchd on macOS, systemd user timers on Linux).
# DISABLED unless you pass --enable. Safe to run again: an item that already exists is never replaced; with --enable it is switched on.
#
#   bash engine/register/register-all.sh [--plan-only] [--enable]
#
# Nothing here submits anything: nothing submits until state/submitter.txt names a command (see README.md).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LANES="discover score tailor apply-run verify followup interview-prep"
JOBS="blockers gates-check standing-loops disk-sentinel submit-ready ats-discover weekly-analytics ghost-sweep mail-scan browser-up watchdog"   # keep in step with register-task.ps1 (a test compares)

FLAGS=()
for a in "$@"; do
  case "$a" in
    --plan-only|--enable) FLAGS+=("$a") ;;
    -h|--help) sed -n '2,7p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown option: $a (use --plan-only or --enable)" >&2; exit 2 ;;
  esac
done

case "$(uname -s)" in
  Darwin) REG="$HERE/register-launchd.sh" ;;
  Linux)  REG="$HERE/register-systemd.sh" ;;
  *) echo "This script is for macOS and Linux. On Windows run: pwsh -NoProfile -File engine/register/register-all.ps1" >&2; exit 2 ;;
esac
[ -f "$REG" ] || { echo "FAIL  cannot find $REG" >&2; exit 1; }

fail=0; moved=0
# an item registered earlier without --enable: switch it on (the same command the register scripts run for --enable)
enable_existing() {
  if [ "$(uname -s)" = Darwin ]; then
    ${JOBPILOT_LAUNCHCTL:-launchctl} bootstrap "gui/$(id -u)" "${JOBPILOT_UNIT_DIR:-$HOME/Library/LaunchAgents}/com.jobpilot.$1.plist" 2>/dev/null || ${JOBPILOT_LAUNCHCTL:-launchctl} print "gui/$(id -u)/com.jobpilot.$1" >/dev/null 2>&1
  else   # the override is left unquoted on purpose: a test passes 'echo FAKE ...' (the same seam the register scripts use)
    ${JOBPILOT_SYSTEMCTL:-systemctl} --user daemon-reload && ${JOBPILOT_SYSTEMCTL:-systemctl} --user enable --now "jobpilot-$1.timer"
  fi
}
run_one() { # kind name
  local out code state stale=0
  out="$(bash "$REG" "--$1" "$2" "${FLAGS[@]+"${FLAGS[@]}"}" 2>&1)"; code=$?
  if [ $code -eq 0 ]; then state="done"
  elif printf '%s' "$out" | grep -qiE 'already (exists?|registered)|refus[a-z]* to replace'; then
    state="already registered (left as it is)"
    # a unit written for another pwsh (a brew upgrade moved it) would fail every run: say so, and never switch it on
    if printf '%s' "$out" | grep -q 'different pwsh'; then state="already registered for another pwsh (left as it is, NOT enabled)"; stale=1; moved=1
    else case " ${FLAGS[*]-} " in *" --enable "*) case " ${FLAGS[*]-} " in *" --plan-only "*) ;; *) enable_existing "$2" && state="already registered, now enabled" || state="already registered (could not enable it: see below)" ;; esac ;; esac
    fi
  else state="FAILED"; fail=1; fi
  printf '%-5s %-16s %s\n' "$1" "$2" "$state"
  if [ "$state" = "FAILED" ] || [ $stale -eq 1 ]; then printf '      %s\n' "$(printf '%s' "$out" | tail -n 1)"; fi
}
for l in $LANES; do run_one lane "$l"; done
for j in $JOBS; do run_one job "$j"; done
echo
if [ $fail -ne 0 ]; then echo "Some items failed (see above)."; exit 1; fi
if [ $moved -ne 0 ]; then echo "Some items were written for another pwsh than the one in use now (it moved): they were left alone and NOT enabled. Remove those units (the commands are in each unit's plan) and run this again."; fi
case " ${FLAGS[*]-} " in
  *" --plan-only "*) echo "Plan only: nothing was registered." ;;
  *" --enable "*) echo "Done. Every item is enabled and starts at its next scheduled time. Nothing submits until state/submitter.txt names a command." ;;
  *) echo "Done. Every item is registered but NOT enabled. Run again with --enable to switch them on." ;;
esac
