# ClaudeTray

macOS menu-bar app for Claude subscription usage. Slim vertical gauge + % for the
**current session** (5-hour window). Click it for a dark panel listing **every active limit**
(Session, Weekly, and per-model windows like "Weekly Fable") as slim segmented bars with % and
reset times, plus a refresh button and last-updated time. Numbers come from the same
`/api/oauth/usage` data Claude Code's `/usage` renders (`limits` array), so they match.

## Build & run
```sh
bash build.sh          # -> ClaudeTray.app
open ClaudeTray.app
```
Bars turn **green → amber (≥50%) → red (≥90% or severity critical)** as you approach a limit.

**First launch shows a Keychain prompt** — macOS asks whether ClaudeTray may read the
`Claude Code-credentials` item (your Claude login token). Click **Always Allow** once.

## Start at login
```sh
cp com.claudetray.agent.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/com.claudetray.agent.plist
```
(The plist has the app's absolute path baked in — re-edit if you move the app.)

## How it works
Reads the OAuth token from the Keychain, polls `GET /api/oauth/usage` every 60s (and on click),
renders the `limits` array — each entry's `kind`/`scope.model.display_name` → label, `percent`,
`severity`, `resets_at`. No dependencies beyond the system frameworks. Offline logic check: `./ClaudeTray.app/Contents/MacOS/ClaudeTray --selftest`.

If your token expires, the icon shows ⚠ — open Claude Code once to refresh it (this app can't
refresh the OAuth token itself; the CLI owns that flow).
