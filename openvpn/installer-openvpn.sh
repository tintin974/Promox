#!/usr/bin/env bash
# Installation pour une VM Debian 13 dédiée, sans PKI OpenVPN préexistante.
set -euo pipefail
umask 077

usage() {
    printf 'Usage : sudo bash installer-openvpn.sh ENDPOINT_IPV4 IP_ECOUTE FICHIER_CSV\n'
}

die() {
    printf 'Erreur : %s\n' "$*" >&2
    exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    usage
    exit 0
fi
[[ $# -eq 3 ]] || { usage >&2; exit 2; }
(( EUID == 0 )) || die 'Exécuter cet installateur avec sudo.'
source /etc/os-release
[[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]] || die 'Debian 13 est requis.'

endpoint=$1
bind_ip=$2
list=$3
[[ $endpoint =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$ ]] || die 'Indiquer un nom DNS ou une IPv4.'
[[ -f $list && -r $list ]] || die "CSV introuvable ou illisible : $list."
bundle=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config=/etc/openvpn-profils
state=/var/lib/openvpn-profils
server=/etc/openvpn/server/server.conf
pki=/etc/openvpn/server/easy-rsa/pki
installer=/usr/local/sbin/openvpn-install-ca30.sh
apt_keyring_dir=/etc/apt/keyrings
openvpn_repo_key=$apt_keyring_dir/openvpn-repo-public.asc
marker=$config/installation-test-48h
revision=ad22fd9eb0c8569a885f836ef6e37576d8702e9f
original_sha=f10e139ee7f7a52fc022208c1c9ac110093605bddbe7e3fa19897d1af0c77c51
patched_sha=aaaa364c67dbbc504191ac486f6b4042b0bf57084fa3de31bb8b69f965267aee
unit=openvpn-server@server.service
expected=$(printf '%s\n%s' "$endpoint" "$bind_ip")

if [[ -e $marker ]]; then
    [[ $(cat -- "$marker") == "$expected" ]] || die 'Les paramètres diffèrent de ceux de la première installation.'
elif [[ -e $server || -e $pki || -e /etc/openvpn/server.conf || -e $state/registre.json ]]; then
    die 'Une installation OpenVPN ou un registre existe déjà. Utiliser une VM vierge.'
fi
if [[ -e $pki && ! -f $server ]]; then
    die 'Une installation précédente a laissé une PKI sans configuration serveur. Examiner cet état avant de reprendre.'
fi

# En cas de reprise, APT doit pouvoir lire la clé publique dès le premier update.
[[ ! -L $openvpn_repo_key ]] || die 'La clé du dépôt OpenVPN doit être un fichier ordinaire.'
if [[ -f $openvpn_repo_key ]]; then
    chmod 0755 -- "$apt_keyring_dir"
    chmod 0644 -- "$openvpn_repo_key"
fi
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl iproute2 msmtp openssl python3 tzdata
python3 - "$bind_ip" <<'PY'
from ipaddress import IPv4Address
import sys

IPv4Address(sys.argv[1])
PY
ip -4 -o addr show | awk -v expected="$bind_ip" '
    { split($4, addr, "/"); if (addr[1] == expected) found=1 }
    END { exit !found }
' || die "L'adresse $bind_ip doit déjà être active sur la VM."
python3 "$bundle/synchroniser-profils.py" --verifier-csv "$list"

install -d -m 0700 "$config" "$state" "$state/profils"
printf '%s\n' "$expected" > "$marker"
if [[ ! -e $config/utilisateurs-vpn.csv ]]; then
    install -m 0600 -- "$list" "$config/utilisateurs-vpn.csv"
fi
if [[ ! -e $state/registre.json ]]; then
    [[ ! -e $server ]] || die 'Registre de gestion introuvable sur une VM déjà installée.'
    printf '{"users":{}}\n' > "$state/registre.json"
fi
if [[ ! -s $config/smtp-password ]]; then
    IFS= read -r -s -p 'Mot de passe dédié Orange : ' secret </dev/tty || die 'Saisie interrompue.'
    printf '\n'
    [[ -n $secret ]] || die 'Mot de passe dédié vide.'
    printf '%s\n' "$secret" > "$config/smtp-password"
    unset secret
fi
chmod 0600 "$config/smtp-password"
if [[ ! -e $config/msmtprc ]]; then
    cat > "$config/msmtprc" <<'CONF'
account vpn
host smtp.orange.fr
port 465
tls on
tls_starttls off
tls_certcheck on
auth on
user admin.runpsi@orange.fr
from admin.runpsi@orange.fr
passwordeval /usr/bin/cat /etc/openvpn-profils/smtp-password
CONF
fi
chmod 0600 "$config/msmtprc"

apparmor=/etc/apparmor.d/usr.bin.msmtp
local_rules=/etc/apparmor.d/local/usr.bin.msmtp
rule='  /etc/openvpn-profils/msmtprc r,'
if [[ -f $apparmor ]]; then
    grep -qF '<local/usr.bin.msmtp>' "$apparmor" || die 'Emplacement des règles locales de msmtp introuvable.'
    if ! grep -qxF -- "$rule" "$local_rules" 2>/dev/null; then
        printf '\n%s\n' "$rule" >> "$local_rules"
    fi
    if grep -Eq '^msmtp[[:space:]]' /sys/kernel/security/apparmor/profiles 2>/dev/null; then
        apparmor_parser -r "$apparmor"
    fi
fi
msmtp --file="$config/msmtprc" --account=vpn --pretend -- test@example.net >/dev/null

if [[ ! -e $installer ]]; then
    download=$(mktemp)
    trap 'rm -f -- "$download"' EXIT
    curl --fail --silent --show-error --location --max-time 60 \
        "https://raw.githubusercontent.com/angristan/openvpn-install/$revision/openvpn-install.sh" \
        --output "$download"
    printf '%s  %s\n' "$original_sha" "$download" | sha256sum -c -
    sed -i 's/export EASYRSA_CA_EXPIRE=\$DEFAULT_CERT_VALIDITY_DURATION_DAYS$/export EASYRSA_CA_EXPIRE=10958/' "$download"
    printf '%s  %s\n' "$patched_sha" "$download" | sha256sum -c -
    bash -n "$download"
    install -o root -g root -m 0750 "$download" "$installer"
fi
printf '%s  %s\n' "$patched_sha" "$installer" | sha256sum -c -

if [[ ! -f $server ]]; then
    # curl écrit dans ce fichier existant pendant l'installation Angristan.
    # Préserver l'umask strict pour les fichiers qui contiennent des secrets.
    install -d -m 0755 -- "$apt_keyring_dir"
    if [[ ! -e $openvpn_repo_key ]]; then
        install -m 0644 -- /dev/null "$openvpn_repo_key"
    fi
    "$installer" install --ip "$bind_ip" --endpoint "$endpoint" --endpoint-type 4 \
        --protocol udp --port 1194 --subnet-ipv4 10.8.0.0 \
        --no-client-ipv6 --no-route-internet --no-client-to-client --auth-mode pki --no-client
fi

python3 - "$pki/ca.crt" <<'PY'
import os
import subprocess
import sys
from datetime import datetime, timedelta

text = subprocess.check_output(['openssl', 'x509', '-in', sys.argv[1], '-noout', '-dates'],
                               text=True, env={**os.environ, 'LC_ALL': 'C'})
dates = dict(line.split('=', 1) for line in text.splitlines())
start, end = (datetime.strptime(dates[key], '%b %d %H:%M:%S %Y GMT')
              for key in ('notBefore', 'notAfter'))
if end - start != timedelta(days=10958):
    sys.exit('La durée de la CA ne correspond pas à 10 958 jours.')
print(f'CA validée : expiration le {end:%Y-%m-%d %H:%M:%S} UTC.')
PY

configured=$(awk '$1 == "local" { print $2 }' "$server")
if [[ -z $configured ]]; then
    printf '\nlocal %s\n' "$bind_ip" >> "$server"
    systemctl restart "$unit"
elif [[ $configured != "$bind_ip" ]]; then
    die "OpenVPN utilise déjà une autre directive local : $configured."
fi
systemctl is-active --quiet "$unit" || die 'OpenVPN n’est pas actif.'
ss -Hlun 'sport = :1194' | awk -v expected="$bind_ip:1194" '
    $4 == expected { found=1 }
    END { exit !found }
' || die "OpenVPN n’écoute pas sur $bind_ip:1194."
grep -qE '^crl-verify[[:space:]]+crl\.pem([[:space:]]|$)' "$server" || die 'CRL OpenVPN non configurée.'
[[ -S /run/openvpn-server/server.sock ]] || die 'Socket de gestion OpenVPN indisponible.'

install -o root -g root -m 0750 "$bundle/synchroniser-profils.py" /usr/local/sbin/synchroniser-profils-openvpn
install -o root -g root -m 0644 "$bundle/openvpn-profils.service" "$bundle/openvpn-profils.timer" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now openvpn-profils.timer
printf '\nSynchronisation horaire active. CSV : %s\n' "$config/utilisateurs-vpn.csv"
printf 'Pour lancer le premier traitement : sudo systemctl start openvpn-profils.service\n'
