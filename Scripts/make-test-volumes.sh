#!/bin/bash
# Creates and mounts sparse disk images for the format rows of
# Docs/manual-removable-media-test.md: one destination per file system, and a
# case-sensitive source folder holding names an SD card cannot.
#
#   Scripts/make-test-volumes.sh [DIRECTORY]        # default ~/CardVaultTestVolumes
#   Scripts/make-test-volumes.sh --detach [DIRECTORY]
#
# Images grow as they fill and start near empty. Each mounts at
# /Volumes/CVT_<FORMAT>.
#
# Not for the device rows. Every image is reported to Disk Arbitration as its
# own external whole disk, so CardVault treats two images as separate hardware
# even though both live on this Mac's internal SSD. Use real drives wherever
# the checklist asks about independence.
set -euo pipefail

detach=0
if [ "${1:-}" = "--detach" ]; then detach=1; shift; fi
directory="${1:-$HOME/CardVaultTestVolumes}"

formats=("APFS:CVT_APFS" "HFS+:CVT_HFS" "ExFAT:CVT_EXFAT" "MS-DOS FAT32:CVT_FAT32" "Case-sensitive APFS:CVT_CASESRC")

if [ "$detach" -eq 1 ]; then
    for entry in "${formats[@]}"; do
        name="${entry#*:}"
        [ -d "/Volumes/$name" ] && hdiutil detach -quiet "/Volumes/$name" && echo "detached $name"
    done
    exit 0
fi

mkdir -p "$directory"
for entry in "${formats[@]}"; do
    fs="${entry%%:*}"
    name="${entry#*:}"
    image="$directory/$name.sparseimage"
    if [ ! -f "$image" ]; then
        # FAT32 tops out at 4 GiB - 1 per file, not per volume, so 8 GB is
        # enough for every row without filling the internal disk.
        hdiutil create -quiet -size 8g -type SPARSE -fs "$fs" -volname "$name" "${image%.sparseimage}"
        echo "created $image ($fs)"
    fi
    [ -d "/Volumes/$name" ] || hdiutil attach -quiet "$image"
    echo "mounted /Volumes/$name"
done

# Names an SD card cannot hold, on a source that can, one case per folder so
# each can be chosen as the source on its own (a blocking issue would hide the
# warning beside it):
#
# - case-only: two names differing only in case. Blocked as `case-collision`
#   on any destination whose mount is case-insensitive.
# - windows-names: characters Windows will not open. macOS writes them to FAT
#   and exFAT byte-identical, so since #45 they are a `windows-name` warning on
#   those destinations, never a block.
root="/Volumes/CVT_CASESRC"
if [ ! -e "$root/case-only" ]; then
    mkdir -p "$root/case-only/DCIM/100TEST" "$root/windows-names/DCIM/100TEST"
    printf 'upper' > "$root/case-only/DCIM/100TEST/IMG_0001.JPG"
    printf 'lower' > "$root/case-only/DCIM/100TEST/img_0001.jpg"
    printf 'colon' > "$root/windows-names/DCIM/100TEST/frame 12:30.JPG"
    printf 'query' > "$root/windows-names/DCIM/100TEST/what?.JPG"
    printf 'pipe'  > "$root/windows-names/DCIM/100TEST/a|b.JPG"
    echo "populated $root/case-only and $root/windows-names"
fi
