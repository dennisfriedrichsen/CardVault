#!/bin/bash
# Prints the facts a run of Docs/manual-removable-media-test.md has to record,
# as Markdown to paste into its results file. Reads only.
#
#   Scripts/capture-test-environment.sh /Volumes/CARD /Volumes/Drive /Volumes/share ...
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "## Environment"
echo
echo "- Date: $(date '+%Y-%m-%d %H:%M %Z')"
echo "- macOS: $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "- Mac: $(sysctl -n hw.model), $(($(sysctl -n hw.memsize) / 1073741824)) GB"
echo "- CardVault commit: $(git -C "$repo_root" rev-parse --short HEAD 2>/dev/null || echo unknown)"
echo "- Xcode: $(xcodebuild -version 2>/dev/null | head -1)"
echo
echo "## Volumes"
echo
echo "| Path | File system | Device | Protocol | Location | Removable | Size | Free |"
echo "| --- | --- | --- | --- | --- | --- | --- | --- |"
for volume in "$@"; do
    info="$(diskutil info "$volume" 2>/dev/null)"
    field() { awk -F': +' -v key="$1" '$1 ~ key {print $2; exit}' <<<"$info"; }
    if [ -n "$info" ]; then
        echo "| \`$volume\` | $(field 'File System Personality') | $(field 'Part of Whole') | $(field 'Protocol') | $(field 'Device Location') | $(field 'Removable Media') | $(field 'Disk Size' | cut -d'(' -f1) | $(field 'Container Free Space|Volume Free Space' | cut -d'(' -f1) |"
    else
        # Network mounts have no BSD device for diskutil to describe.
        source="$(mount | awk -v path="$volume" '$3 == path {print $1; exit}')"
        kind="$(mount | awk -v path="$volume" '$3 == path {gsub(/[(,]/, "", $4); print $4; exit}')"
        free="$(df -h "$volume" 2>/dev/null | awk 'NR == 2 {print $4}')"
        echo "| \`$volume\` | ${kind:-?} | \`${source:-not mounted}\` | network | — | — | — | ${free:-?} |"
    fi
done
echo

if mount | grep -q '(nfs'; then
    echo "## NFS mounts"
    echo
    echo '```'
    nfsstat -m 2>/dev/null | grep -E '^/|vers=' | sed 's/^ *//'
    echo '```'
    echo
fi
if mount | grep -q '(smbfs'; then
    echo "## SMB mounts"
    echo
    echo '```'
    smbutil statshares -a 2>/dev/null | grep -E 'SHARE|SMB_VERSION|SIGNING|ENCRYPT|SERVER_NAME' | sed 's/^ *//'
    echo '```'
    echo
fi
