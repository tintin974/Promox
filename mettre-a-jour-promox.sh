#!/bin/sh
set -eu

depot=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
branche=$(git -C "$depot" branch --show-current)

if [ "$branche" != main ]; then
    printf 'Mise à jour annulée : branche actuelle %s. Passe sur main avant de relancer.\n' "${branche:-HEAD détachée}" >&2
    exit 1
fi

exec git -C "$depot" pull --no-rebase --ff-only origin main
