#!/bin/sh
# Starts Pesty's clipboard watcher on a phone, unless it already runs. It lasts
# until the phone restarts or Pesty is updated or force-stopped.
# Usage: watch.sh <adb serial>
exec adb -s "${1:?usage: watch.sh <adb serial>}" shell '
running() { dumpsys activity processes | grep -q "ActiveInstrumentation{.*com.ericmigi.pesty/"; }
if running; then echo "already watching"; exit; fi
setsid am instrument -w --no-hidden-api-checks com.ericmigi.pesty/.ClipWatcher </dev/null >/dev/null 2>&1 &
sleep 4
running || { echo "the watcher did not start"; exit 1; }
echo watching'
