#!/bin/sh
# Entry point run by the firmware boot hook. Supervises the XPRS daemon.
DIR=$(cd "$(dirname "$0")" && pwd)
chmod +x "$DIR/xprsbcast" "$DIR/xprsbell.sh" 2>/dev/null
echo "$(date -u) reobell boot" 
while :; do
  "$DIR/xprsbell.sh"
  sleep 5
done
