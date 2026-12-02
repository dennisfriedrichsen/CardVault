#!/bin/bash
# Adds the edge-case files Docs/manual-removable-media-test.md asks a source
# card to hold beside the camera's own RAW, JPEG/HEIF and video files.
#
#   Scripts/populate-test-card.sh /Volumes/EOS_DIGITAL [--large]
#
# Use a disposable card. This writes to it, which CardVault itself never does,
# so it refuses a volume macOS does not report as removable, asks you to type
# the volume name back, and only ever creates two new folders,
# `DCIM/999CVTST` and `CVTEST`. It stops if either already exists, and it never
# changes or removes anything else on the card.
#
# --large adds a 4.3 GB file for the FAT32 `file-too-large` row. It needs an
# exFAT card (SDXC), since FAT32 cannot hold the file it is testing for.
set -euo pipefail

volume="${1:-}"
large=0
[ "${2:-}" = "--large" ] && large=1
if [ -z "$volume" ] || [ ! -d "$volume" ]; then
    echo "usage: $0 /Volumes/CARD [--large]" >&2
    exit 2
fi
volume="${volume%/}"

info="$(diskutil info "$volume")"
if ! grep -Eq 'Removable Media: +(Removable|Yes)' <<<"$info"; then
    echo "$volume is not reported as removable media; refusing to write to it" >&2
    exit 1
fi
format="$(awk -F': +' '/File System Personality/{print $2}' <<<"$info")"
name="$(basename "$volume")"

media="$volume/DCIM/999CVTST"
extras="$volume/CVTEST"
for folder in "$media" "$extras"; do
    if [ -e "$folder" ]; then
        echo "$folder already exists; this card has been populated before" >&2
        exit 1
    fi
done
if [ "$large" -eq 1 ] && [ "$format" != "ExFAT" ]; then
    echo "--large needs an exFAT card; $name is $format" >&2
    exit 1
fi

echo "This writes test files to $name ($format)."
read -r -p "Type the volume name to continue: " answer
[ "$answer" = "$name" ] || { echo "not confirmed; nothing written" >&2; exit 1; }

mkdir -p "$media" "$extras/nested/one/two/three/four/five"

# Zero-byte media: hashed, copied and verified like any other file.
: > "$media/EMPTY001.JPG"
# Unicode. The decomposed é (e + U+0301) is what macOS hands back for names
# typed on it; the others exercise multi-byte and astral-plane names.
printf 'nfd'    > "$media/$(printf 'Cafe\xcc\x81').JPG"
printf 'cjk'    > "$media/写真0001.JPG"
printf 'emoji'  > "$media/sunset 🌅.JPG"
# A sidecar beside its photo: Media Only keeps it, since a lost XMP is an edit
# the camera cannot regenerate.
printf 'raw'    > "$media/CVT_0001.CR3"
printf '<x:xmpmeta xmlns:x="adobe:ns:meta/"/>' > "$media/CVT_0001.XMP"
# Outside DCIM: copied by Preserve Card only.
printf 'notes'  > "$extras/README.TXT"
printf 'deep'   > "$extras/nested/one/two/three/four/five/DEEP0001.JPG"
# A long name, well under CardVault's 1,024-byte path limit.
printf 'long'   > "$extras/$(printf 'L%.0s' {1..200}).JPG"

if [ "$large" -eq 1 ]; then
    # Contents are irrelevant: preflight blocks on size before reading it.
    mkfile -n 4300m "$media/BIG_0001.MOV"
fi

echo "populated $media and $extras"
