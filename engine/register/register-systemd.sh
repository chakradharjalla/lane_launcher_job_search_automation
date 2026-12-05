#!/usr/bin/env bash
# Linux: writes a systemd USER service + timer and does NOT enable or start them (stays DISABLED). Also prints a cron line as the fallback.
#   register-systemd.sh --lane discover [--plan-only] [--enable]      register-systemd.sh --job blockers [--plan-only] [--enable]
# JOBPILOT_UNIT_DIR overrides the target directory (used by the tests). Refuses to replace existing units.
# --enable: after the units are written, enable and start the timer (systemctl --user). Without it nothing is enabled. With --plan-only it only says it would.
# --plan-only also prints the unit text. The service carries the ABSOLUTE pwsh (JOBPILOT_PWSH, else command -v pwsh; refuses when there is none), an explicit PATH, and JOBPILOT_HOME when set.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/schedule.lib.sh"
parse_args "$@"

DIR=${JOBPILOT_UNIT_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}
UNIT="jobpilot-$NAME"

# No shell: systemd splits ExecStart itself, so each argument is quoted by unit_arg (when it needs it) and % is doubled. The unit carries an absolute pwsh, an explicit PATH
# and, when the owner set one, JOBPILOT_HOME.
service() {
  local a x=''
  for a in "${ARGV[@]}"; do x="$x${x:+ }$(unit_arg "$a")"; done
  say '[Unit]'; say "Description=JobPilot $NAME (registered DISABLED)"
  say '[Service]'; say 'Type=oneshot'; say "WorkingDirectory=$(unit_pct "$ROOT")"
  unit_env PATH "$UNIT_PATH"; unit_env JOBPILOT_PWSH "$PWSH"
  if [ -n "$UNIT_HOME" ]; then unit_env JOBPILOT_HOME "$UNIT_HOME"; fi
  say "ExecStart=$x"
  say "RuntimeMaxSec=$LIMIT"
}
timer() {
  say '[Unit]'; say "Description=JobPilot $NAME schedule (registered DISABLED)"
  say '[Timer]'
  for t in $(expand_times); do say "OnCalendar=*-*-* $t:00"; done
  say 'Persistent=false'
  say '[Install]'; say 'WantedBy=timers.target'
}

instructions() {
  say "  files: $DIR/$UNIT.service and $DIR/$UNIT.timer"
  say "  enable (yours): systemctl --user daemon-reload && systemctl --user enable --now $UNIT.timer"
  say "  disable:        systemctl --user disable --now $UNIT.timer"
  say "  remove:         rm $DIR/$UNIT.service $DIR/$UNIT.timer"
  say '  cron fallback (NOT installed; add it with crontab -e if you have no systemd):'
  cron_lines "$CRON_CMD" | while IFS= read -r l; do say "    $l"; done
}

enable_note() {
  say "  enable now (--enable): would run: systemctl --user daemon-reload && systemctl --user enable --now $UNIT.timer after writing the units"
}

# the one real scheduler call, reached only through --enable
enable_unit() {
  ${JOBPILOT_SYSTEMCTL:-systemctl} --user daemon-reload   # JOBPILOT_SYSTEMCTL: a test override, like JOBPILOT_UNIT_DIR
  ${JOBPILOT_SYSTEMCTL:-systemctl} --user enable --now "$UNIT.timer"
  say "enabled $UNIT.timer: state=ENABLED (--enable). Stop it with: systemctl --user disable --now $UNIT.timer"
}

if [ "$PLAN_ONLY" = 1 ]; then
  say "PLAN ONLY (nothing is written): unit=$UNIT state=DISABLED (units are written but NOT enabled or started)"
  say "  times: $(times_csv)"
  say "  command: $COMMAND"
  say "  pwsh: $PWSH (recorded in the service as JOBPILOT_PWSH)"
  if [ "$ENABLE" = 1 ]; then enable_note; fi
  instructions
  say "  --- $UNIT.service that would be written ---"
  service
  say "  --- $UNIT.timer that would be written ---"
  timer
  say "  --- end of the units ---"
  exit 0
fi

if [ -e "$DIR/$UNIT.service" ] || [ -e "$DIR/$UNIT.timer" ]; then
  if [ -f "$DIR/$UNIT.service" ] && ! grep -qxF -- "$(unit_env JOBPILOT_PWSH "$PWSH")" "$DIR/$UNIT.service"; then
    die "$UNIT units already exist and were written for a different pwsh than the one in use now ($PWSH): remove them and register again."
  fi
  die "$UNIT units already exist; remove them first."
fi
mkdir -p "$DIR"
service > "$DIR/$UNIT.service"
timer > "$DIR/$UNIT.timer"
say "wrote $UNIT.service and $UNIT.timer: state=DISABLED (NOT enabled, NOT started)"
say "  times: $(times_csv)"
say "  pwsh: $PWSH (recorded in the service as JOBPILOT_PWSH)"
instructions
if [ "$ENABLE" = 1 ]; then enable_unit; fi
