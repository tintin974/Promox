#!/usr/bin/env bash
# Appelé par OpenVPN après l'authentification du client.
umask 077
directory=/var/lib/openvpn-profils-connexions
if [[ ${common_name:-} =~ ^gestion-([a-z][a-z0-9_-]{0,23})-[0-9a-f]{16}$ ]]; then
    user=${BASH_REMATCH[1]}
    temporary=$(mktemp "$directory/.connexion.XXXXXX") || exit 0
    trap 'rm -f -- "$temporary"' EXIT
    date +%s > "$temporary" && mv -fT -- "$temporary" "$directory/$user"
fi
exit 0
