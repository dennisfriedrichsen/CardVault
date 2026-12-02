#!/bin/bash
# Compares a finished CardVault destination against its source with shasum,
# independently of CardVault's own verification. Used by
# Docs/manual-removable-media-test.md, whose acceptance criteria ask for source
# and destination SHA-256 values compared by something other than the app.
#
#   Scripts/compare-trees.sh [--preserve-card] /Volumes/CARD "/Volumes/Drive/2026-12-02"
#
# The second argument is the finalised transfer folder (the one holding
# `Originals/` and `.cardvault/`). Every file under `Originals/` is hashed and
# compared with the file at the same relative path on the source. Source files
# with no copy are listed too. They are expected in Media Only; pass
# --preserve-card for a Preserve Card transfer, where any of them fails the run.
#
# Hidden files are skipped on both sides, as CardVault's scanner skips them,
# which also leaves out the `._` sidecars macOS writes on NFS shares and FAT
# volumes. Reads only; writes nothing to either tree.
set -euo pipefail

preserve_card=0
if [ "${1:-}" = "--preserve-card" ]; then preserve_card=1; shift; fi
if [ $# -ne 2 ]; then
    echo "usage: $0 [--preserve-card] SOURCE_ROOT TRANSFER_FOLDER" >&2
    exit 2
fi
source_root="${1%/}"
originals="${2%/}/Originals"
[ -d "$source_root" ] || { echo "no source at $source_root" >&2; exit 2; }
[ -d "$originals" ] || { echo "no Originals folder in $2 — pass the finalised transfer folder" >&2; exit 2; }

matched=0
mismatched=0
missing_source=0
while IFS= read -r -d '' copy; do
    relative="${copy#"$originals"/}"
    original="$source_root/$relative"
    if [ ! -f "$original" ]; then
        echo "NO SOURCE  $relative"
        missing_source=$((missing_source + 1))
        continue
    fi
    copy_sum="$(shasum -a 256 "$copy" | awk '{print $1}')"
    source_sum="$(shasum -a 256 "$original" | awk '{print $1}')"
    if [ "$copy_sum" = "$source_sum" ]; then
        matched=$((matched + 1))
    else
        echo "MISMATCH   $relative"
        echo "           source $source_sum"
        echo "           copy   $copy_sum"
        mismatched=$((mismatched + 1))
    fi
done < <(find "$originals" -type f ! -name '.*' ! -path '*/.*/*' -print0)

not_copied=0
while IFS= read -r -d '' original; do
    relative="${original#"$source_root"/}"
    if [ ! -f "$originals/$relative" ]; then
        echo "NOT COPIED $relative"
        not_copied=$((not_copied + 1))
    fi
done < <(find "$source_root" -type f ! -name '.*' ! -path '*/.*/*' -print0)

echo
echo "matched=$matched mismatched=$mismatched no_source=$missing_source not_copied=$not_copied"
[ "$mismatched" -eq 0 ] && [ "$missing_source" -eq 0 ] && { [ "$preserve_card" -eq 0 ] || [ "$not_copied" -eq 0 ]; }
