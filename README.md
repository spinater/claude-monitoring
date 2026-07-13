# a simple claude usage monitoring

macOS menu-bar app for Claude subscription usage. Slim vertical gauge + % for the
**current session** (5-hour window). Click it for a dark panel listing **every active limit**
(Session, Weekly, and per-model windows like "Weekly Fable") as slim segmented bars with % and
reset times, plus a refresh button and last-updated time. Numbers come from the same
`/api/oauth/usage` data Claude Code's `/usage` renders (`limits` array), so they match.

Requires macOS 13+.

<p align="center"><img src="example_app.png" alt="ClaudeTray screenshot" width="360"></p>

## Install
Grab `ClaudeTray.dmg` from [Releases](../../releases), drag ClaudeTray to Applications, and open it.
Or build from source:
```sh
bash build.sh          # -> ClaudeTray.app
open ClaudeTray.app
bash make-dmg.sh       # -> ClaudeTray.dmg
```
Bars turn **green → yellow (≥50%) → red (≥85% or severity critical)** as you approach a limit.

**First launch shows a Keychain prompt** — macOS asks whether ClaudeTray may read the
`Claude Code-credentials` item (your Claude login token). Click **Always Allow** once.

## Start at login
Click the icon and tick **Start at login** in the panel — no manual setup. (Uses the macOS
login-item API; toggling it off unregisters cleanly.)

## How it works
Reads the OAuth token from the Keychain, polls `GET /api/oauth/usage` every 5 min (and on click),
renders the `limits` array — each entry's `kind`/`scope.model.display_name` → label, `percent`,
`severity`, `resets_at`. No dependencies beyond the system frameworks. Offline logic check: `./ClaudeTray.app/Contents/MacOS/ClaudeTray --selftest`.

Rate-limit friendly: 60s throttle, single-flight fetch, and it honors the API's `Retry-After`
on 429 (serving cached data meanwhile). If the token expires it self-heals by invoking the
Claude CLI to refresh, then retries.
