#!/usr/bin/env bash
# Point d'entrée interactif du lot de test OpenVPN.
set -euo pipefail
umask 077

if [[ $# != 1 || ( $1 != install && $1 != manage ) ]]; then
    printf 'Usage : %s {install|manage}\n' "$0" >&2
    exit 2
fi
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if (( EUID != 0 )); then
    exec sudo -- bash "$base/openvpn-test-48.sh" "$1"
fi

config=/etc/openvpn-profils
server=/etc/openvpn/server/server.conf
unit=openvpn-server@server.service
hook=/usr/local/sbin/openvpn-profils-connexion
worker=/usr/local/sbin/synchroniser-profils-openvpn

prompt() {
    local variable=$1 label=$2 fallback=${3-} value
    if [[ -n $fallback ]]; then label="$label [$fallback]"; fi
    IFS= read -r -p "$label : " value </dev/tty || return 1
    printf -v "$variable" '%s' "${value:-$fallback}"
}

prompt_days() {
    prompt VPN_CERT_DAYS 'Durée de validité des nouveaux certificats (en jours)' 2
    if [[ ! $VPN_CERT_DAYS =~ ^[1-9][0-9]{0,3}$ || $VPN_CERT_DAYS -gt 3650 ]]; then
        printf 'Choisir une durée de 1 à 3650 jours.\n' >&2
        return 1
    fi
}

prompt_prefix() {
    prompt VPN_PROFILE_PREFIX 'Préfixe des fichiers .ovpn' serveur
    if [[ ! $VPN_PROFILE_PREFIX =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]]; then
        printf 'Préfixe invalide. Utiliser 1 à 32 caractères : lettres, chiffres, _ ou -.\n' >&2
        return 1
    fi
}

enable_history() {
    local account group security backup
    account=$(awk '$1 == "user" {print $2; exit}' "$server")
    group=$(awk '$1 == "group" {print $2; exit}' "$server")
    install -d -o "${account:-root}" -g "${group:-root}" -m 0700 /var/lib/openvpn-profils-connexions
    install -o root -g root -m 0755 "$base/enregistrer-connexion.sh" "$hook"
    if grep -qxF "client-connect $hook" "$server"; then return 0; fi
    if grep -qE '^[[:space:]]*client-connect[[:space:]]' "$server"; then
        printf 'Un script client-connect est déjà configuré. Historique non activé.\n' >&2
        return 1
    fi
    security=$(awk '$1 == "script-security" {print $2; exit}' "$server")
    if [[ -n $security && $security != 2 && $security != 3 ]]; then
        printf 'La directive script-security existante doit être examinée.\n' >&2
        return 1
    fi
    backup=$(mktemp /etc/openvpn/server/.server.conf.historique.XXXXXX)
    cp -p -- "$server" "$backup"
    if [[ -z $security ]]; then printf '\nscript-security 2\n' >> "$server"; fi
    printf '\nclient-connect %s\n' "$hook" >> "$server"
    if ! systemctl restart "$unit" || ! systemctl is-active --quiet "$unit"; then
        cp -p -- "$backup" "$server"
        systemctl restart "$unit" || true
        printf 'Historique non activé. Configuration serveur précédente restaurée.\n' >&2
        return 1
    fi
}

case $1 in
    install)
        if [[ -f $server ]]; then
            printf 'OpenVPN est déjà installé. Utilise manage pour cette VM.\n' >&2
            exit 1
        fi
        remote_default=''
        bind_default=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1);exit}}') || bind_default=''
        if [[ -f $config/installation-test-48h ]]; then
            mapfile -t saved < "$config/installation-test-48h"
            remote_default=${saved[0]:-}
            bind_default=${saved[1]:-$bind_default}
        fi
        prompt endpoint 'Nom DNS ou IPv4 de connexion des clients' "$remote_default"
        prompt bind 'IPv4 locale d’écoute' "$bind_default"
        prompt VPN_PORT 'Port VPN' 1194
        prompt VPN_PROTOCOL 'Protocole VPN (udp ou tcp)' udp
        prompt_days
        prompt_prefix
        if [[ ! -e $config/msmtprc ]]; then
            prompt VPN_SMTP_HOST 'Serveur SMTP' smtp.orange.fr
            prompt VPN_SMTP_PORT 'Port SMTP' 465
            prompt VPN_SMTP_STARTTLS 'STARTTLS (on pour 587, off pour TLS implicite sur 465)' off
            prompt VPN_SMTP_SENDER 'Adresse expéditrice et identifiant SMTP' admin.runpsi@orange.fr
            export VPN_SMTP_HOST VPN_SMTP_PORT VPN_SMTP_STARTTLS VPN_SMTP_SENDER
        fi
        prompt list 'Chemin d’un CSV existant (Entrée pour une liste vierge)'
        if [[ -z $list ]]; then
            list=$(mktemp)
            trap 'rm -f -- "$list"' EXIT
            printf 'nom;email\n' > "$list"
        fi
        export VPN_PORT VPN_PROTOCOL VPN_CERT_DAYS VPN_PROFILE_PREFIX
        bash "$base/installer-openvpn.sh" "$endpoint" "$bind" "$list"
        enable_history
        ;;
    manage)
        [[ -f $server && -f $config/utilisateurs-vpn.csv && -f /var/lib/openvpn-profils/registre.json ]] || {
            printf 'Installation OpenVPN de test introuvable. Lance d’abord install.\n' >&2
            exit 1
        }
        if [[ ! -e $config/duree-certificats ]]; then
            prompt_days
            printf '%s\n' "$VPN_CERT_DAYS" > "$config/duree-certificats"
        fi
        if [[ ! -e $config/prefixe-profils ]]; then
            prompt_prefix
            printf '%s\n' "$VPN_PROFILE_PREFIX" > "$config/prefixe-profils"
        fi
        if ! cmp -s -- "$base/synchroniser-profils.py" "$worker"; then
            stage=$(mktemp /usr/local/sbin/.synchroniser-profils-openvpn.XXXXXX)
            trap 'rm -f -- "$stage"' EXIT
            install -o root -g root -m 0750 "$base/synchroniser-profils.py" "$stage"
            mv -f -- "$stage" "$worker"
            trap - EXIT
        fi
        if ! grep -qxF "client-connect $hook" "$server"; then
            prompt suivi 'Activer l’historique (redémarre OpenVPN et coupe les sessions actives) ? o/N' N
            if [[ $suivi == o || $suivi == O ]]; then enable_history || true; fi
        fi
        exec "$worker" --manage
        ;;
esac
