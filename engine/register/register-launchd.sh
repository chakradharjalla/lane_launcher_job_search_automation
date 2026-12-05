#!/usr/bin/env bash
# macOS: writes a launchd plist into ~/Library/LaunchAgents and does NOT load it. The job stays DISABLED until the owner loads it.
#   register-launchd.sh --lane discover [--plan-only] [--enable]      register-launchd.sh --job blockers [--plan-only] [--enable]
# JOBPILOT_UNIT_DIR overrides the target directory (used by the tests). Refuses to replace an existing plist.
# --enable: after the plist is written, load it (launchctl bootstrap) so the job runs. Without it nothing is loaded. With --plan-only it only says it would.
# --plan-only also prints the plist text. The plist carries the ABSOLUTE pwsh (JOBPILOT_PWSH, else command -v pwsh; refuses when there is none), an explicit PATH, and JOBPILOT_HOME when set.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/schedule.lib.sh"
parse_args "$@"

DIR=${JOBPILOT_UNIT_DIR:-$HOME/Library/LaunchAgents}
LABEL="com.jobpilot.$NAME"
FILE="$DIR/$LABEL.plist"

# Every value is XML-escaped; each argument is its own <string>; the unit carries an absolute pwsh, an explicit PATH and, when the owner set one, JOBPILOT_HOME.
plist() {
  say '<?xml version="1.0" encoding="UTF-8"?>'
  say '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
  say '<plist version="1.0">'
  say '<dict>'
  say "  <key>Label</key>"; say "  <string>$LABEL</string>"
  say '  <key>ProgramArguments</key>'
  say '  <array>'
  for w in "${ARGV[@]}"; do say "    <string>$(xml_escape "$w")</string>"; done
  say '  </array>'
  say '  <key>WorkingDirectory</key>'; say "  <string>$(xml_escape "$ROOT")</string>"
  say '  <key>EnvironmentVariables</key>'
  say '  <dict>'
  say '    <key>PATH</key>'; say "    <string>$(xml_escape "$UNIT_PATH")</string>"
  say '    <key>JOBPILOT_PWSH</key>'; say "    <string>$(xml_escape "$PWSH")</string>"
  if [ -n "$UNIT_HOME" ]; then say '    <key>JOBPILOT_HOME</key>'; say "    <string>$(xml_escape "$UNIT_HOME")</string>"; fi
  say '  </dict>'
  say '  <key>RunAtLoad</key>'; say '  <false/>'
  say '  <key>StartCalendarInterval</key>'
  say '  <array>'
  for t in $(expand_times); do
    say '    <dict>'
    say '      <key>Hour</key>'; say "      <integer>$((10#${t%:*}))</integer>"
    say '      <key>Minute</key>'; say "      <integer>$((10#${t#*:}))</integer>"
    say '    </dict>'
  done
  say '  </array>'
  say '</dict>'
  say '</plist>'
}

instructions() {
  say "  file: $FILE"
  say "  load (the enable step, yours): launchctl bootstrap gui/\$(id -u) $FILE"
  say "  unload (disable):              launchctl bootout gui/\$(id -u) $FILE"
  say "  remove:                        rm $FILE"
}

# the one real scheduler call, reached only through --enable
enable_unit() {
  ${JOBPILOT_LAUNCHCTL:-launchctl} bootstrap "gui/$(id -u)" "$FILE"   # JOBPILOT_LAUNCHCTL: a test override, like JOBPILOT_UNIT_DIR
  say "loaded $LABEL: state=ENABLED (--enable). Stop it with: launchctl bootout gui/\$(id -u) $FILE"
}

enable_note() {
  say "  enable now (--enable): would run: launchctl bootstrap gui/\$(id -u) $FILE after writing it"
}

if [ "$PLAN_ONLY" = 1 ]; then
  say "PLAN ONLY (nothing is written): label=$LABEL state=DISABLED (plist is written but NOT loaded)"
  say "  times: $(times_csv)"
  say "  command: $COMMAND"
  say "  pwsh: $PWSH (recorded in the plist as JOBPILOT_PWSH)"
  if [ "$ENABLE" = 1 ]; then enable_note; fi
  instructions
  say "  --- the plist that would be written ---"
  plist
  say "  --- end of the plist ---"
  exit 0
fi

if [ -e "$FILE" ]; then
  if grep -qF -- "<string>$(xml_escape "$PWSH")</string>" "$FILE"; then die "$FILE already exists; remove it first."; fi
  die "$FILE already exists and was written for a different pwsh than the one in use now ($PWSH): remove it and register again."
fi
mkdir -p "$DIR"
plist > "$FILE"
say "wrote $FILE: state=DISABLED (NOT loaded)"
say "  times: $(times_csv)"
say "  pwsh: $PWSH (recorded in the plist as JOBPILOT_PWSH)"
instructions
if [ "$ENABLE" = 1 ]; then enable_unit; fi
