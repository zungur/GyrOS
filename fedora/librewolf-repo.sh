# shellcheck shell=bash
# Limit the build repository to LibreWolf. DNF uses the pinned key for repomd.xml.
key=$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")/librewolf-signing.asc") || exit 1
printf '\nincludepkgs=librewolf\ngpgkey=file://%s\n' "$key" >> "$1"
