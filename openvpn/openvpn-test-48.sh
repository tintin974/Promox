#!/usr/bin/env bash
# Ancien nom conservé pour les commandes déjà utilisées.
set -euo pipefail
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec bash "$base/openvpn-profils.sh" "$@"
