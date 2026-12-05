#!/usr/bin/env bash
# setup.sh: first-run bootstrap for macOS and Linux. Run it with:  bash setup.sh
# It checks that PowerShell 7 (pwsh) is installed, prints the exact install command for your system if it is not, and then hands over to setup.ps1.
# It installs nothing itself and never downloads and runs a script.
#
#   bash setup.sh                    check everything, make your private home folder, print what is left to do
#   bash setup.sh --check            read-only: change nothing
#   bash setup.sh --install-missing  also offer the Homebrew command for each missing program (asks before each one; Linux prints, never runs)
#   bash setup.sh --yes              with --install-missing: answer yes to the questions
#   bash setup.sh --home <folder>    use another private home folder (default ~/.jobpilot)
#   bash setup.sh --skip-preflight   skip the engine preflight
# The --flags are passed on to setup.ps1 as -Check, -InstallMissing, -Yes, -Home and -SkipPreflight.
set -eu

here="$(cd "$(dirname "$0")" && pwd)"

if ! command -v pwsh >/dev/null 2>&1; then
  echo "PowerShell 7 (the program is called pwsh) is not installed."
  echo "Why: every script in this project is written for PowerShell 7, on every operating system."
  case "$(uname -s)" in
    Darwin)
      echo "Fix (macOS, with Homebrew):  brew install powershell"
      if ! command -v brew >/dev/null 2>&1; then
        echo "Homebrew is not installed either. Get it from https://brew.sh (that page shows its one install command; this script does not run it for you)."
        echo "Or download the installer package from https://aka.ms/powershell-release?tag=stable : pick osx-arm64 for an Apple Silicon Mac, osx-x64 for an Intel Mac, then open it."
      fi
      ;;
    Linux)
      echo "Fix (Linux):  sudo snap install powershell --classic"
      echo "No snap? See https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux for your distribution."
      ;;
    MINGW* | MSYS* | CYGWIN*)
      echo "Fix (Windows):  winget install --id Microsoft.PowerShell --source winget"
      echo "On Windows run setup in PowerShell 7 instead:  pwsh -NoProfile -File setup.ps1"
      ;;
    *)
      echo "Fix: see https://learn.microsoft.com/powershell/scripting/install/installing-powershell for your system."
      ;;
  esac
  echo "Then open a NEW terminal window (a program that was just installed only shows up in a new window) and run:  bash setup.sh"
  exit 1
fi

n=$#
while [ "$n" -gt 0 ]; do
  a="$1"
  shift
  n=$((n - 1))
  case "$a" in
    -h | --help)
      sed -n '2,13p' "$here/setup.sh" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    --check) set -- "$@" -Check ;;
    --home) set -- "$@" -Home ;;
    --install-missing) set -- "$@" -InstallMissing ;;
    --yes) set -- "$@" -Yes ;;
    --skip-preflight) set -- "$@" -SkipPreflight ;;
    *) set -- "$@" "$a" ;;
  esac
done

exec pwsh -NoProfile -File "$here/setup.ps1" "$@"
