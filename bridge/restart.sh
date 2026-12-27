#!/bin/bash
# Restart the Death Star Bridge safely.
# The pgrep pattern uses app[.]py (bracket form) so no shell whose
# command line merely mentions the app path can ever match itself.
# Invoke this script by name only; never paste the app path into the
# same ssh command line that runs pgrep.
APP=/home/r2-d2/network-dashboard/app.py
LOG=/home/r2-d2/network-dashboard/app.log
for pid in $(pgrep -f "network-dashboard/app[.]py"); do
  kill "$pid" 2>/dev/null || true
done
sleep 2
if pgrep -f "network-dashboard/app[.]py" >/dev/null; then
  echo "old instance still running; aborting"
  exit 1
fi
nohup /usr/bin/python3 "$APP" >> "$LOG" 2>&1 &
sleep 3
pgrep -af "network-dashboard/app[.]py"
curl -s -m 8 -o /dev/null -w "page: %{http_code}\n" http://127.0.0.1:8080/
