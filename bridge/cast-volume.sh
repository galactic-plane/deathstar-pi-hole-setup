#!/bin/bash
# Set the Office speaker volume via the Bridge Cast API, with an
# optional mute/unmute step so volume changes are silent.
# Usage: cast-volume.sh <level 0-100> [mute|unmute]
#   mute   -> mute first, then set volume (night: 10pm -> 0)
#   unmute -> set volume first, then unmute (morning: 10am -> 80)
# Cron: 10pm -> cast-volume.sh 0 mute, 10am -> cast-volume.sh 80 unmute.
# Targets the Office speaker by UUID so it works even if another
# device is selected on the Cast tab. Logs each run.
LEVEL="$1"
MODE="$2"
case "$LEVEL" in
    ''|*[!0-9]*)
        echo "usage: $0 <level 0-100> [mute|unmute]" >&2
        exit 1
        ;;
esac
if [ "$LEVEL" -gt 100 ]; then LEVEL=100; fi
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# Machine-specific Cast UUID lives in local_config.json (0600, untracked).
OFFICE_UUID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("office_cast_uuid",""))' "$SCRIPT_DIR/local_config.json" 2>/dev/null || true)
if [ -z "$OFFICE_UUID" ]; then
    echo "office_cast_uuid missing from $SCRIPT_DIR/local_config.json" >&2
    exit 1
fi
LOG="$SCRIPT_DIR/cast-volume.log"

cast_call() {
    curl -s --max-time 30 -X POST -H 'Content-Type: application/json' \
        -d "$1" http://127.0.0.1:8080/api/cast
}

if [ "$MODE" = "mute" ]; then
    MRESP=$(cast_call "{\"action\":\"mute\",\"muted\":true,\"uuid\":\"$OFFICE_UUID\"}")
    echo "$(date '+%Y-%m-%d %H:%M:%S') mute=true response=$MRESP" >> "$LOG"
fi

VRESP=$(cast_call "{\"action\":\"volume\",\"level\":$LEVEL,\"uuid\":\"$OFFICE_UUID\"}")
echo "$(date '+%Y-%m-%d %H:%M:%S') level=$LEVEL response=$VRESP" >> "$LOG"

if [ "$MODE" = "unmute" ]; then
    URESP=$(cast_call "{\"action\":\"mute\",\"muted\":false,\"uuid\":\"$OFFICE_UUID\"}")
    echo "$(date '+%Y-%m-%d %H:%M:%S') mute=false response=$URESP" >> "$LOG"
fi

echo "$VRESP"
