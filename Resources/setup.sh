#!/usr/bin/env bash
# shellcheck disable=SC2088  # "~/..." in messages is display text
# setup.sh: dbVoiceAnywhere's machine steps; ships as dbVoiceAnywhere.app/Contents/Resources/setup.sh (~/.dotfiles/CONVENTIONS.md).
#   setup.sh install|check|permissions|stop|logs|uninstall   (~/.dotfiles/setup.sh apps runs install + permissions)
#   DRY=1 setup.sh install   print the commands only.  Settings (UserDefaults) and logs (~/Library/Logs/dbVoiceAnywhere) are kept.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"   # dbVoiceAnywhere.app/Contents/Resources, or the repo's Resources/
APP="/Applications/dbVoiceAnywhere.app"
case "$ROOT" in *.app/Contents/Resources) APP="${ROOT%/Contents/Resources}" ;; esac
BUNDLE_ID="ai.pivotstudio.dbvoiceanywhere"
PANES="Accessibility Microphone"

# ---- shared helpers v1: identical in ~/.dotfiles/setup.sh and every app's setup.sh (setup.sh check compares) ----
ok() { printf '\033[32m  ✔ %s\033[0m\n' "$1"; }
bad() { printf '  \033[31m✘\033[0m %s%s\n' "$1" "${2:+$(printf '  \033[2m→ %s\033[0m' "$2")}"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$1"; }
dry() { [ "${DRY:-0}" = 1 ]; }
quote() { local c; c="$(printf '%q ' "$@")"; printf '%s' "${c% }"; }
show() { local c; c="$(quote "$@")"; printf '\033[2m  $ %s\033[0m\n' "${c//"$HOME"/\~}" >&2; }
# run CMD...: print the exact command, run it (DRY=1: print only); on failure print it to retry by hand
run() {
    local e
    show "$@"
    dry && return 0
    "$@" && return 0
    e=$?
    printf '\033[31m  ✘ exit %s. Retry by hand:\n    %s\033[0m\n' "$e" "$(quote "$@")" >&2
    return "$e"
}
# try CMD...: like run, but failing is fine (pkill with nothing running, unloading something not loaded)
try() { show "$@"; dry || "$@" >/dev/null 2>&1 || true; }
# ---- end shared helpers ----

install() { run open -g "$APP"; }

check() {
    pgrep -qf "$APP/Contents/MacOS/" && ok "running" || { bad "not running" "open -g $APP"; return 1; }
}

# one privacy pane at a time; grants are keyed to the signing cert, so this is needed once per Mac
permissions() {
    local p
    for p in $PANES; do
        echo "  Turn ON dbVoiceAnywhere in Privacy & Security ▸ $p (not listed? drag it in from the Finder window)."
        run open "x-apple.systempreferences:com.apple.preference.security?Privacy_$p"
        run open -R "$APP"
        if ! dry && [ -t 0 ] && [ "${YES_ALL:-0}" != 1 ]; then read -r -p "    Enter when done… " _ || true; fi
    done
}

stop() { try pkill -f "$APP/Contents/MacOS/"; }

logs() { echo "$HOME/Library/Logs/dbVoiceAnywhere/dbVoiceAnywhere.log"; }

uninstall() {
    stop
    [ -e "$APP" ] && run sudo rm -rf "$APP"
    try tccutil reset All "$BUNDLE_ID"
    echo "Kept: settings (defaults read $BUNDLE_ID) and logs (~/Library/Logs/dbVoiceAnywhere)"
}

case "${1:-}" in
    install) install ;;
    check) check ;;
    permissions) permissions ;;
    stop) stop ;;
    logs) logs ;;
    uninstall) uninstall ;;
    *) sed -n '3,5p' "$0" >&2; exit 2 ;;
esac
