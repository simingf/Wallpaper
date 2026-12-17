#!/bin/bash
# Lists what upstream's Windows host and web UI use of the host protocol, and fails if
# anything is missing from contract.txt (i.e. the Mac host may need work for it).
# Run after merging upstream; build.sh runs it too.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../CosmoMediaPlayerPro-App/src"
web="$here/../CosmoMediaPlayerPro-App/web"

{
  # Page -> host: what the Windows host's message handler and media bridge accept,
  # and the media buttons in the page.
  grep -ohE 'cmd == "[a-z]+"|StartsWith\("[a-z]+:"\)' "$src"/*.cs | grep -oE '"[a-z]+' | tr -d '"' | sed 's/^/cmd /'
  grep -ohE 'case "[a-z]+":' "$src/MediaBridge.cs" | grep -oE '"[a-z]+' | tr -d '"' | sed 's/^/cmd /'
  grep -ohE 'data-cmd="[a-z]+"' "$web/index.html" | grep -oE '"[a-z]+' | tr -d '"' | sed 's/^/cmd /'
  # Host -> page.
  grep -ohE '\\"t\\":\\"[a-z]+\\"' "$src"/*.cs | grep -oE '[a-z]+\\"$' | tr -d '\\"' | sed 's/^/msg /'
  # Page loading.
  grep -ohE 'AddScriptToExecuteOnDocumentCreatedAsync\(.*' "$src"/*.cs | grep -oE '"[A-Za-z0-9_.-]+\.js"' | tr -d '"' | sed 's/^/inject /'
  grep -ohE 'SetVirtualHostNameToFolderMapping\("[^"]+"' "$src"/*.cs | grep -oE '"[^"]+"' | tr -d '"' | sed 's/^/host /'
} | sort -u > "${TMPDIR:-/tmp}/cosmo-upstream-contract.txt"

known=$(sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$here/contract.txt" | awk 'NF >= 2 { print $1 " " $2 }' | sort -u)
missing=$(comm -23 "${TMPDIR:-/tmp}/cosmo-upstream-contract.txt" <(echo "$known"))
gone=$(comm -13 "${TMPDIR:-/tmp}/cosmo-upstream-contract.txt" <(echo "$known"))

[ -z "$gone" ] || { echo "No longer used upstream (can be dropped from contract.txt and the Mac host):"; echo "$gone" | sed 's/^/  /'; }
if [ -n "$missing" ]; then
  echo "Upstream uses protocol entries the Mac host does not know yet:" >&2
  echo "$missing" | sed 's/^/  /' >&2
  echo "Handle them in Sources/ (see upstream's src/*.cs for what they do), then add them to contract.txt." >&2
  exit 1
fi
echo "host protocol: in step with upstream"
