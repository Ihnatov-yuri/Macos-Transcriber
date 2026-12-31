#!/bin/zsh
# Install the command-line tool where AI assistants start it as an MCP server:
#   ~/Library/Application Support/TranscriberrCLI/transcriberrcli mcp
# The settings of Claude Code and the Claude desktop app point there, not into
# .build: cleaning the build folder used to leave every assistant with
# "no such file or directory".
#
#   scripts/install-cli.sh           # install the Release build of this checkout
#   scripts/install-cli.sh --check   # only say whether the installed copy matches the app
#
# Run it after every release, once the new app has been installed and opened:
# the app upgrades the library, and a tool newer than the library cannot read it.
# Nothing is replaced unless the new copy starts and reads the library.
# Running servers notice the new file and restart themselves.
#
# CLI_DEST, CLI_BUILD and CLI_APP override the folders, for trying it out.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${CLI_DEST:-$HOME/Library/Application Support/TranscriberrCLI}"
REL="${CLI_BUILD:-$ROOT/.build/xcode/Build/Products/Release}"
APP="${CLI_APP:-/Applications/Transcriberr.app}"

cli_version() {
  otool -s __TEXT __info_plist -V "$1" 2>/dev/null | grep -A1 CFBundleShortVersionString \
    | grep -oE '[0-9]+(\.[0-9]+)+' | head -1 || true
}
APPV="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo none)"

case "${1:-}" in
  --check)
    HAVE="$(cli_version "$DEST/transcriberrcli")"
    if [ "${HAVE:-none}" = "$APPV" ]; then echo "assistants' copy of transcriberrcli is $HAVE, like the app"; exit 0; fi
    echo "assistants' copy of transcriberrcli is ${HAVE:-missing}, the app is $APPV: run scripts/install-cli.sh"; exit 1 ;;
  "") ;;
  *) echo "unknown option: $1" >&2; exit 64 ;;
esac

[ -x "$REL/transcriberrcli" ] || { echo "no Release build of transcriberrcli in $REL (scripts/release-gate.sh --build)" >&2; exit 1; }
NEWV="$(cli_version "$REL/transcriberrcli")"
[ "${NEWV:-none}" = "$APPV" ] || { echo "the build is ${NEWV:-unknown} and the installed app is $APPV: install and open the app first" >&2; exit 1; }

mkdir -p "$DEST"
# On the same disk as the destination, so that each swap is one rename.
STAGE="$(mktemp -d "$DEST/.new.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/new" "$STAGE/old"
# The tool loads UzuRuntime.framework and its resource bundles from its own folder.
for item in "$REL"/*.framework(N) "$REL"/*.bundle(N) "$REL/transcriberrcli"; do
  ditto "$item" "$STAGE/new/${item:t}"
done
# The requirement scripts/package.sh gives it: macOS keeps the Documents
# permission across versions instead of asking again.
if ! codesign -d -r- "$STAGE/new/transcriberrcli" 2>/dev/null | grep -q 'identifier "nl.ihnatov.TranscriberrCLI"'; then
  codesign --force -s - -i nl.ihnatov.TranscriberrCLI \
    -r='designated => identifier "nl.ihnatov.TranscriberrCLI"' "$STAGE/new/transcriberrcli" 2>/dev/null
fi
codesign --verify "$STAGE/new/transcriberrcli"

# One real MCP session, read-only: the server starts and reads the library.
REPLY="$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"install-cli","version":"1"}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"kb_stats","arguments":{"include_archive":true}}}' \
  | "$STAGE/new/transcriberrcli" mcp 2>"$STAGE/err" || true)"
print -r -- "$REPLY" | python3 -c '
import json, sys
want = sys.argv[1]
r = {d.get("id"): d for d in map(json.loads, filter(None, sys.stdin.read().split("\n")))}
version = r.get(1, {}).get("result", {}).get("serverInfo", {}).get("version")
stats = r.get(2, {}).get("result", {})
text = "".join(c.get("text", "") for c in stats.get("content", []))
if version != want or stats.get("isError") or "Recordings:" not in text:
    sys.exit("the new copy does not read the library (server %s): %s" % (version, text or r))
print(next(l for l in text.splitlines() if "Recordings:" in l).lstrip("- "))
' "$NEWV" || { cat "$STAGE/err" >&2; echo "not installed: the old copy is unchanged" >&2; exit 1; }

# The binary goes last: running servers restart when it changes, and must then
# find the new framework. Renamed, never overwritten: they still run the old files.
for item in "$STAGE"/new/*.framework(N) "$STAGE"/new/*.bundle(N) "$STAGE/new/transcriberrcli"; do
  [ ! -e "$DEST/${item:t}" ] || mv "$DEST/${item:t}" "$STAGE/old/"
  mv "$item" "$DEST/"
done
echo "installed transcriberrcli $NEWV in $DEST"
