#!/bin/sh
# Builds the app, copies it to ~/Applications and (re)loads a LaunchAgent that starts it
# at login and restarts it if it crashes.
set -eu
cd "$(dirname "$0")"
./build.sh
LABEL=org.anybyte.xlite-mouse-control
APP="$HOME/Applications/XliteMouseControl.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
# One-time move from the old names MouseBattery (v1.0.x) and XliteBattery (v1.1-v1.2): stop and remove the old
# app, keep its settings (the first old name with settings wins).
for OLDNAME in XliteBattery:org.anybyte.xlite-battery MouseBattery:org.anybyte.mouse-battery; do
    OLDAPP=${OLDNAME%%:*}; OLD=${OLDNAME#*:}
    if [ -e "$HOME/Library/LaunchAgents/$OLD.plist" ] || [ -e "$HOME/Applications/$OLDAPP.app" ]; then
        launchctl bootout "gui/$(id -u)/$OLD" 2>/dev/null || true
        pkill -x "$OLDAPP" 2>/dev/null || true
        rm -rf "$HOME/Library/LaunchAgents/$OLD.plist" "$HOME/Applications/$OLDAPP.app"
        defaults read "$LABEL" >/dev/null 2>&1 || defaults export "$OLD" - 2>/dev/null | defaults import "$LABEL" - 2>/dev/null || true
    fi
done
JOBPID=$(launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }')
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# On SIGTERM the app finishes its queued mouse jobs first (a macro save) and bootout may return before it exits:
# bootstrapping the label while it is still being torn down fails. Wait for the job's process (ExitTimeOut below
# is 60 s); a copy started by hand is not the job's and is ended by the new instance.
i=0
while launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || { [ -n "$JOBPID" ] && kill -0 "$JOBPID" 2>/dev/null; }; do
    i=$((i + 1)); [ "$i" -gt 70 ] && break
    sleep 1
done
rm -rf "$APP"
ditto build.noindex/XliteMouseControl.app "$APP"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/XliteMouseControl</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>ExitTimeOut</key><integer>60</integer>
</dict></plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $APP and started $LABEL"
