#!/bin/bash
# Smoke test for the installed Flatpak: launch Syncthing-GTK on a virtual X
# display with a pre-generated Syncthing configuration, let it start the
# daemon and connect, and fail on any Python traceback or if the app dies.
#
# Usage: ./smoke-test.sh [folders|no-folders]
#   no-folders (default) removes all folders from the generated Syncthing
#   config. Recent Syncthing omits the empty "folders" list from the REST
#   config, which used to crash the UI with KeyError: 'folders'.
#
# Environment:
#   APP_ID         Flatpak application id (default: me.kozec.syncthingtk)
#   FLATPAK_ARGS   extra args for `flatpak run`, e.g. "--user" (default: none)
#   BRANCH         Flatpak branch to run (default: unset -> flatpak's choice)
#   SMOKE_SECONDS  how long to let the app run (default: 30)
#   SMOKE_NO_XVFB  set to 1 to use the current $DISPLAY instead of Xvfb
set -u

APP_ID=${APP_ID:-me.kozec.syncthingtk}
SECONDS_TO_RUN=${SMOKE_SECONDS:-30}
MODE=${1:-no-folders}
GUI_PORT=18384

# Re-exec under a private session bus and a virtual display.
if [ -z "${SMOKE_INNER:-}" ]; then
    export SMOKE_INNER=1
    # Private runtime dir: the private session bus below activates its own
    # portals, which would otherwise fight over (and tear down) the host's
    # $XDG_RUNTIME_DIR/doc FUSE mount.
    SMOKE_RT=$(mktemp -d)
    chmod 700 "$SMOKE_RT"
    export SMOKE_RT XDG_RUNTIME_DIR="$SMOKE_RT"
    if [ "${SMOKE_NO_XVFB:-0}" = 1 ]; then
        exec dbus-run-session -- "$0" "$@"
    fi
    exec dbus-run-session -- xvfb-run -a -s "-screen 0 1280x1024x24" "$0" "$@"
fi

WORK=$(mktemp -d)
LOG="$WORK/app.log"
APP_PID=""
cleanup() {
    [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null
    flatpak kill "$APP_ID" 2>/dev/null
    rm -rf "$WORK"
    rm -rf "${SMOKE_RT:-/nonexistent}" 2>/dev/null
}
trap cleanup EXIT

fail() { echo "SMOKE TEST FAILED: $*" >&2; [ -f "$LOG" ] && sed 's/^/  | /' "$LOG" >&2; exit 1; }

# Isolate the app's data from the real user profile with a private $HOME:
# Flatpak keeps app data in $HOME/.var/app/<id>. (Older Flatpak versions ignore
# --env=XDG_CONFIG_HOME, so don't rely on that.) The user installation must be
# located before $HOME changes.
export FLATPAK_USER_DIR=${FLATPAK_USER_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/flatpak}
export HOME="$WORK/home"
CFG="$HOME/.var/app/$APP_ID/config"
mkdir -p "$CFG"
RUN=(flatpak run ${FLATPAK_ARGS:-} --no-documents-portal)
[ -n "${BRANCH:-}" ] && RUN+=(--branch="$BRANCH")

echo "== Generating Syncthing configuration ($MODE)"
"${RUN[@]}" --command=syncthing "$APP_ID" generate --home "$CFG/syncthing" \
    >"$WORK/generate.log" 2>&1 || { cat "$WORK/generate.log"; fail "syncthing generate"; }
CONFXML="$CFG/syncthing/config.xml"
[ -f "$CONFXML" ] || fail "config.xml was not generated at $CONFXML"

python3 - "$CONFXML" "$MODE" "$GUI_PORT" <<'EOF' || fail "could not edit config.xml"
import re, sys
path, mode, port = sys.argv[1:4]
s = open(path).read()
s = re.sub(r"(<gui[^>]*>.*?<address>)[^<]*(</address>)", r"\g<1>127.0.0.1:%s\g<2>" % port, s, flags=re.S)
if mode == "no-folders":
    s = re.sub(r"<folder\b.*?</folder>", "", s, flags=re.S)
    assert "<folder " not in s
# Don't talk to the outside world.
for opt in ("globalAnnounceEnabled", "relaysEnabled", "natEnabled", "localAnnounceEnabled"):
    s = re.sub(r"(<%s>)[^<]*(</%s>)" % (opt, opt), r"\1false\2", s)
open(path, "w").write(s)
EOF

mkdir -p "$CFG/syncthing-gtk"
cat >"$CFG/syncthing-gtk/config.json" <<EOF
{
    "autostart_daemon": 1,
    "autokill_daemon": 1,
    "syncthing_binary": "/app/bin/syncthing",
    "st_autoupdate": false,
    "minimize_on_start": false
}
EOF

# Stand-in for the desktop's tray: records what the app announces.
python3 "$(dirname "$0")/tray-probe.py" "$WORK/tray.json" "$((SECONDS_TO_RUN + 5))" >"$WORK/tray-probe.log" 2>&1 &

echo "== Starting Syncthing-GTK for ${SECONDS_TO_RUN}s"
# --home makes syncthing-gtk (and the daemon it spawns) use our config dir.
"${RUN[@]}" "$APP_ID" --home "$CFG/syncthing" >"$LOG" 2>&1 &
APP_PID=$!

sleep "$SECONDS_TO_RUN"

kill -0 "$APP_PID" 2>/dev/null || fail "application exited early"

echo "== Checking results"
# The tray is drawn by the desktop, outside the sandbox: the icon the app
# announces must be one that Flatpak exported to the host.
[ -f "$WORK/tray.json" ] || { cat "$WORK/tray-probe.log" >&2; fail "the app did not register a tray icon"; }
python3 - "$WORK/tray.json" "$FLATPAK_USER_DIR/exports/share/icons" /var/lib/flatpak/exports/share/icons <<'PY' \
    || fail "tray icon is not exported to the host"
import glob, json, sys
name = json.load(open(sys.argv[1]))["properties"]["IconName"]
hits = [f for d in sys.argv[2:] for f in glob.glob("%s/hicolor/*/*/%s.*" % (d, name))]
print("Tray icon %r -> %s" % (name, hits[0] if hits else "NOT EXPORTED"))
sys.exit(0 if hits else 1)
PY
# A "Connection refused" traceback is expected while the daemon is still
# starting (the app retries); any other traceback is a failure.
python3 - "$LOG" <<'PY' || fail "Python traceback in application output"
import re, sys
log = open(sys.argv[1], errors="replace").read()
blocks = ["Traceback" + b for b in log.split("Traceback")[1:]]
bad = [b for b in blocks if "Connection refused" not in b]
sys.exit(1 if bad else 0)
PY

APIKEY=$(sed -n 's:.*<apikey>\(.*\)</apikey>.*:\1:p' "$CONFXML" | head -1)
"${RUN[@]}" --command=python3 "$APP_ID" - "$GUI_PORT" "$APIKEY" >"$WORK/status.json" 2>&1 <<'PY' \
    || { cat "$WORK/status.json" >&2; fail "Syncthing daemon is not answering on port $GUI_PORT"; }
import sys, urllib.request
req = urllib.request.Request("http://127.0.0.1:%s/rest/system/status" % sys.argv[1],
                             headers={"X-API-Key": sys.argv[2]})
print(urllib.request.urlopen(req, timeout=10).read().decode())
PY

# The main window must actually be mapped on the display.
if command -v xwininfo >/dev/null; then
    xwininfo -root -tree | grep -qi syncthing || fail "no Syncthing window found on the display"
fi

echo "SMOKE TEST PASSED ($MODE)"
