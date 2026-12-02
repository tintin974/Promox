#!/usr/bin/env bash
# OpenVPN interactif pour une VM Debian 13 dédiée.
set -euo pipefail
umask 077

usage() {
    printf 'Usage : sudo bash %s [install|parametres|manage|fail2ban|status]\n' "${0##*/}"
    printf '%s\n' 'Sans argument, ouvre le menu.'
}

die() {
    printf 'Erreur : %s\n' "$*" >&2
    exit 1
}

(( $# <= 1 )) || die 'Indiquer une seule action.'
case "${1:-menu}" in
    --help|-h) usage; exit 0 ;;
    menu|install|parametres|manage|fail2ban|status) ;;
    *) usage >&2; exit 2 ;;
esac
export PATH="/usr/sbin:/sbin:/usr/bin:/bin${PATH:+:$PATH}"
source /etc/os-release
[[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]] || die 'Debian 13 est requis.'
if (( EUID != 0 )); then
    exec sudo -- bash "$(realpath -- "${BASH_SOURCE[0]}")" "$@"
fi
mode=${1:-menu}
if [[ $mode != status && ! -t 0 ]]; then
    die 'Ouvrir une session interactive pour cette action.'
fi

config=/etc/openvpn-profils
state=/var/lib/openvpn-profils
server=/etc/openvpn/server/server.conf
unit=openvpn-server@server.service
timer=openvpn-profils.timer
hook=/usr/local/sbin/openvpn-profils-connexion
worker=/usr/local/sbin/synchroniser-profils-openvpn
bundle=''
stage=''
cleanup() {
    if [[ -n $stage ]]; then rm -f -- "$stage"; fi
    if [[ -n $bundle ]]; then rm -rf -- "$bundle"; fi
}
trap cleanup EXIT

prompt() {
    local variable=$1 label=$2 fallback=${3-} value
    if [[ -n $fallback ]]; then label="$label [$fallback]"; fi
    IFS= read -r -p "$label : " value </dev/tty || return 1
    printf -v "$variable" '%s' "${value:-$fallback}"
}

prompt_days() {
    prompt VPN_CERT_DAYS 'Durée de validité des nouveaux certificats (en jours)' "${1:-365}"
    if [[ ! $VPN_CERT_DAYS =~ ^[1-9][0-9]{0,3}$ || $VPN_CERT_DAYS -gt 3650 ]]; then
        printf 'Choisir une durée de 1 à 3650 jours.\n' >&2
        return 1
    fi
}

prompt_prefix() {
    prompt VPN_PROFILE_PREFIX 'Préfixe des fichiers .ovpn' "${1:-serveur}"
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
    install -o root -g root -m 0755 "$bundle/enregistrer-connexion.sh" "$hook"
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

unpack_bundle() {
    if [[ -n $bundle ]]; then return; fi
    bundle=$(mktemp -d)
    cat > "$bundle/installer-openvpn.sh" <<'OPENVPN_COMPONENT_0'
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
port=${VPN_PORT:-1194}
protocol=${VPN_PROTOCOL:-udp}
certificate_days=${VPN_CERT_DAYS:-2}
profile_prefix=${VPN_PROFILE_PREFIX:-serveur}
smtp_host=${VPN_SMTP_HOST:-smtp.orange.fr}
smtp_port=${VPN_SMTP_PORT:-465}
smtp_starttls=${VPN_SMTP_STARTTLS:-off}
smtp_sender=${VPN_SMTP_SENDER:-}
config=/etc/openvpn-profils
[[ $endpoint =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$ ]] || die 'Indiquer un nom DNS ou une IPv4.'
[[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 && $smtp_port =~ ^[1-9][0-9]{0,4}$ && $smtp_port -le 65535 ]] || die 'Port invalide.'
[[ $protocol == udp || $protocol == tcp ]] || die 'Protocole VPN attendu : udp ou tcp.'
[[ $certificate_days =~ ^[1-9][0-9]{0,3}$ && $certificate_days -le 3650 ]] || die 'Indiquer une durée de 1 à 3650 jours.'
[[ $profile_prefix =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]] || die 'Préfixe de fichiers .ovpn invalide.'
[[ $smtp_host =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$ ]] || die 'Serveur SMTP invalide.'
[[ $smtp_starttls == on || $smtp_starttls == off ]] || die 'STARTTLS attendu : on ou off.'
[[ -f $config/msmtprc || $smtp_sender =~ ^[a-zA-Z0-9._+%-]+@[a-zA-Z0-9.-]+$ ]] || die 'Adresse expéditrice invalide.'
[[ -f $list && -r $list ]] || die "CSV introuvable ou illisible : $list."
bundle=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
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
apt-get -o APT::Update::Error-Mode=any update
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
if [[ ! -e $config/duree-certificats ]]; then
    printf '%s\n' "$certificate_days" > "$config/duree-certificats"
elif [[ $(cat "$config/duree-certificats") != "$certificate_days" ]]; then
    die 'La durée saisie diffère de celle enregistrée lors de la première installation.'
fi
if [[ ! -e $config/prefixe-profils ]]; then
    printf '%s\n' "$profile_prefix" > "$config/prefixe-profils"
elif [[ $(cat "$config/prefixe-profils") != "$profile_prefix" ]]; then
    die 'Le préfixe saisi diffère de celui enregistré lors de la première installation.'
fi
if [[ ! -e $config/utilisateurs-vpn.csv ]]; then
    install -m 0600 -- "$list" "$config/utilisateurs-vpn.csv"
fi
if [[ ! -e $state/registre.json ]]; then
    [[ ! -e $server ]] || die 'Registre de gestion introuvable sur une VM déjà installée.'
    printf '{"users":{}}\n' > "$state/registre.json"
fi
if [[ ! -s $config/smtp-password ]]; then
    IFS= read -r -s -p 'Mot de passe dédié SMTP : ' secret </dev/tty || die 'Saisie interrompue.'
    printf '\n'
    [[ -n $secret ]] || die 'Mot de passe dédié vide.'
    printf '%s\n' "$secret" > "$config/smtp-password"
    unset secret
fi
chmod 0600 "$config/smtp-password"
if [[ ! -e $config/msmtprc ]]; then
    cat > "$config/msmtprc" <<CONF
account vpn
host $smtp_host
port $smtp_port
tls on
tls_starttls $smtp_starttls
tls_certcheck on
auth on
user $smtp_sender
from $smtp_sender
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
        --protocol "$protocol" --port "$port" --subnet-ipv4 10.8.0.0 \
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
if [[ $protocol == udp ]]; then ss_flag=-Hlun; else ss_flag=-Hltn; fi
ss "$ss_flag" "sport = :$port" | awk -v expected="$bind_ip:$port" '
    $4 == expected { found=1 }
    END { exit !found }
' || die "OpenVPN n’écoute pas sur $bind_ip:$port ($protocol)."
grep -qE '^crl-verify[[:space:]]+crl\.pem([[:space:]]|$)' "$server" || die 'CRL OpenVPN non configurée.'
[[ -S /run/openvpn-server/server.sock ]] || die 'Socket de gestion OpenVPN indisponible.'

install -o root -g root -m 0750 "$bundle/synchroniser-profils.py" /usr/local/sbin/synchroniser-profils-openvpn
install -o root -g root -m 0644 "$bundle/openvpn-profils.service" "$bundle/openvpn-profils.timer" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now openvpn-profils.timer
printf '\nSynchronisation horaire active. CSV : %s\n' "$config/utilisateurs-vpn.csv"
printf 'Pour lancer le premier traitement : sudo systemctl start openvpn-profils.service\n'
OPENVPN_COMPONENT_0
    cat > "$bundle/synchroniser-profils.py" <<'OPENVPN_COMPONENT_1'
#!/usr/bin/env python3
"""Synchronise le registre CSV des accès OpenVPN avec la PKI et l’envoi SMTP."""

import argparse
from contextlib import contextmanager
import csv
import fcntl
import io
import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from email import policy
from email.headerregistry import Address
from email.message import EmailMessage
from email.utils import format_datetime
from pathlib import Path
from uuid import uuid4
from zoneinfo import ZoneInfo


CONFIG = Path('/etc/openvpn-profils')
STATE = Path('/var/lib/openvpn-profils')
SERVER = Path('/etc/openvpn/server')
EASYRSA = SERVER / 'easy-rsa'
PKI = EASYRSA / 'pki'
INSTALLER = Path('/usr/local/sbin/openvpn-install-ca30.sh')
MANAGEMENT = '/run/openvpn-server/server.sock'
UNIT = 'openvpn-server@server.service'
FILE_TIMEZONE = 'Indian/Reunion'
CONNECTION_HISTORY = Path('/var/lib/openvpn-profils-connexions')
USER = re.compile(r'[a-z][a-z0-9_-]{0,23}\Z')
PREFIX = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}\Z')
CN_SUFFIX = re.compile(r'[0-9a-f]{16}\Z')
MANAGED_CN = re.compile(r'gestion-([a-z][a-z0-9_-]{0,23})-[0-9a-f]{16}\Z')


def now():
    return datetime.now(timezone.utc)


def campaign_interval_hours(days):
    transition = min(30 * 24, (days * 30 * 24 + 364) // 365)
    return days * 24 - transition


def run(*args, data=None, cwd=None, timeout=90, extra_env=None):
    result = subprocess.run(
        args, input=data if data is not None else b'', capture_output=True,
        cwd=cwd, timeout=timeout, env={**os.environ, 'LC_ALL': 'C', **(extra_env or {})},
    )
    if result.returncode:
        errors = result.stderr.decode(errors='replace').strip()
        if not errors and args[0] == str(INSTALLER):
            errors = result.stdout.decode(errors='replace').strip()
        detail = f' : {errors[-600:]}' if errors else ''
        raise ValueError(f'{Path(args[0]).name}, code {result.returncode}{detail}')
    return result.stdout


def read_users(path, private=False):
    data = read_private(path) if private else path.read_bytes()
    with io.StringIO(data.decode('utf-8-sig'), newline='') as stream:
        rows = csv.reader(stream, delimiter=';', strict=True)
        if next(rows, None) != ['nom', 'email']:
            raise ValueError('En-tête du CSV attendu : nom;email.')
        users = {}
        for row in rows:
            if not row:
                continue
            if len(row) != 2:
                raise ValueError(f'Ligne {rows.line_num} : deux colonnes attendues.')
            user, email = (field.strip() for field in row)
            if not USER.fullmatch(user) or user in users:
                raise ValueError(f'Ligne {rows.line_num} : nom invalide ou en double.')
            if not valid_email(email):
                raise ValueError(f'Ligne {rows.line_num} : adresse e-mail invalide.')
            users[user] = email
        return users


def valid_email(email):
    try:
        recipient = Address(addr_spec=email)
        return email.isascii() and bool(recipient.domain) and recipient.addr_spec == email
    except ValueError:
        return False


def certificate_days():
    days = int(read_private(CONFIG / 'duree-certificats').decode('ascii').strip())
    if not 1 <= days <= 3650:
        raise ValueError('Durée des certificats attendue : de 1 à 3650 jours.')
    return days


def read_private(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o077:
        raise ValueError(f'{path} doit appartenir à root et être accessible à root seul.')
    return path.read_bytes()


def atomic_write(path, data, mode=0o600):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f'.{path.name}.', delete=False) as stream:
        temporary = Path(stream.name)
        try:
            os.fchmod(stream.fileno(), mode)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
            temporary.replace(path)
            directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
        finally:
            temporary.unlink(missing_ok=True)


def read_state(path):
    state = json.loads(read_private(path))
    if (not isinstance(state, dict) or set(state) - {'campaign_hour'} != {'users'}
            or not isinstance(state['users'], dict)
            or ('campaign_hour' in state and (type(state['campaign_hour']) is not int or state['campaign_hour'] < 0))):
        raise ValueError('Registre local invalide.')
    for user, record in state['users'].items():
        if (not USER.fullmatch(user) or set(record) != {'retiring', 'profiles'}
                or type(record['retiring']) is not bool or not isinstance(record['profiles'], list)):
            raise ValueError('Registre local invalide.')
        prefix = f'gestion-{user}-'
        identifiers = set()
        pending = 0
        for profile in record['profiles']:
            cn = profile['cn']
            if (set(profile) - {'campaign', 'days'} != {'cn', 'status'} or not cn.startswith(prefix)
                    or not CN_SUFFIX.fullmatch(cn[len(prefix):]) or cn in identifiers
                    or profile['status'] not in {'pending', 'sent'}
                    or ('campaign' in profile and type(profile['campaign']) is not int)
                    or ('days' in profile and (type(profile['days']) is not int or not 1 <= profile['days'] <= 3650))):
                raise ValueError('Certificat invalide ou en double dans le registre.')
            identifiers.add(cn)
            pending += profile['status'] == 'pending'
        if pending > 1:
            raise ValueError('Plusieurs envois en attente pour un même utilisateur.')
    return state


@dataclass(frozen=True)
class Certificate:
    status: str
    expires: datetime
    serial: int

    def is_valid(self):
        return self.status == 'V' and self.expires > now()


def index_expiry(value):
    if re.fullmatch(r'[0-9]{12}Z', value):
        value = ('20' if int(value[:2]) < 50 else '19') + value
    return datetime.strptime(value, '%Y%m%d%H%M%SZ').replace(tzinfo=timezone.utc)


def read_index():
    certificates = {}
    for line in (PKI / 'index.txt').read_text(encoding='ascii').splitlines():
        status, expiry, _, serial, _, subject = line.split('\t', 5)
        match = re.fullmatch(r'/CN=(gestion-[a-z][a-z0-9_-]{0,23}-[0-9a-f]{16})', subject)
        if match:
            cn = match[1]
            if cn in certificates or status not in {'V', 'R', 'E'}:
                raise ValueError('Entrée inattendue dans l’index de la PKI.')
            certificates[cn] = Certificate(status, index_expiry(expiry), int(serial, 16))
    return certificates


def verify_profile(draft, cn, expires, days):
    profile = read_private(draft)
    match = re.search(rb'(?ms)^<cert>\s*(.*?)^</cert>', profile)
    if not match or not re.search(rb'(?m)^remote\s+\S+', profile) or b'<key>' not in profile:
        raise ValueError('Le fichier OpenVPN généré est incomplet.')
    issued = PKI / 'issued' / f'{cn}.crt'
    embedded = run('openssl', 'x509', '-outform', 'DER', data=match[1])
    if embedded != run('openssl', 'x509', '-in', str(issued), '-outform', 'DER'):
        raise ValueError('Le certificat du fichier OpenVPN diffère du certificat émis.')
    dates = run('openssl', 'x509', '-in', str(issued), '-noout', '-dates').decode('ascii')
    values = dict(line.split('=', 1) for line in dates.splitlines())
    start, end = (datetime.strptime(values[key], '%b %d %H:%M:%S %Y GMT').replace(tzinfo=timezone.utc)
                  for key in ('notBefore', 'notAfter'))
    if end - start != timedelta(days=days) or end != expires or not start <= now() < end:
        raise ValueError(f'La durée du certificat émis ne correspond pas aux {days} jours attendus.')
    run('openssl', 'verify', '-purpose', 'sslclient', '-CAfile', str(PKI / 'ca.crt'), str(issued))
    return profile, start


def crl_serials(path):
    data = run('openssl', 'crl', '-in', str(path), '-noout', '-text',
               '-verify', '-CAfile', str(PKI / 'ca.crt'))
    return {int(serial, 16) for serial in re.findall(rb'Serial Number: ([0-9A-Fa-f]+)', data)}


def disconnect(cn):
    state = subprocess.run(['systemctl', 'show', '--property=ActiveState', '--value', UNIT],
                           capture_output=True, text=True, check=True, timeout=10).stdout.strip()
    if state in {'inactive', 'failed'}:
        return
    with socket.socket(socket.AF_UNIX) as channel:
        channel.settimeout(5)
        channel.connect(MANAGEMENT)
        channel.sendall(f'kill {cn}\n'.encode('ascii'))
        with channel.makefile('rb') as response:
            for line in response:
                if line.startswith(b'SUCCESS:') or (line.startswith(b'ERROR:') and b'not found' in line.lower()):
                    return
                if line.startswith(b'ERROR:'):
                    break
    raise ValueError(f'OpenVPN n’a pas confirmé la déconnexion pour {cn}.')


def revoke(cn, certificate):
    if certificate.is_valid():
        run(str(EASYRSA / 'easyrsa'), '--batch', 'revoke-issued', cn, cwd=EASYRSA)
        certificate = read_index()[cn]
        if certificate.status != 'R':
            raise ValueError(f'La PKI n’a pas confirmé la révocation pour {cn}.')
    if certificate.status == 'R' and certificate.expires > now():
        crl = SERVER / 'crl.pem'
        if not crl.is_file() or certificate.serial not in crl_serials(crl):
            run(str(EASYRSA / 'easyrsa'), '--batch', 'gen-crl', cwd=EASYRSA,
                extra_env={'EASYRSA_CRL_DAYS': '5475'})
            fresh_crl = PKI / 'crl.pem'
            if certificate.serial not in crl_serials(fresh_crl):
                raise ValueError(f'Le certificat {cn} manque dans la nouvelle CRL.')
            atomic_write(crl, fresh_crl.read_bytes(), mode=0o644)
    disconnect(cn)
    print(f'Accès clôturé : {cn}', flush=True)


def send_profile(user, email, cn, expires, start, profile):
    local_start = start.astimezone(ZoneInfo(FILE_TIMEZONE))
    prefix = read_private(CONFIG / 'prefixe-profils').decode('ascii').strip()
    if not PREFIX.fullmatch(prefix):
        raise ValueError('Préfixe de fichiers .ovpn invalide.')
    attachment = f'{prefix}-{user.capitalize()}{local_start:%Y%m}.ovpn'
    message = EmailMessage(policy=policy.SMTP)
    smtp = read_private(CONFIG / 'msmtprc').decode('utf-8')
    sender = next((line.split(None, 1)[1].strip() for line in smtp.splitlines()
                   if line.split()[:1] == ['from'] and len(line.split()) > 1), '')
    if not valid_email(sender):
        raise ValueError('Adresse expéditrice introuvable dans la configuration SMTP.')
    message['From'] = sender
    message['To'] = email
    message['Subject'] = f'Profil OpenVPN – {user}'
    message['Date'] = format_datetime(start, usegmt=True)
    message['Message-ID'] = f'<{cn}@{Address(addr_spec=sender).domain}>'
    message.set_content(
        f'Enregistre et importe le fichier joint dans OpenVPN Connect.\n'
        f'Expiration du certificat : {expires:%Y-%m-%d %H:%M:%S} UTC.\n'
    )
    message.add_attachment(profile, maintype='application', subtype='octet-stream', filename=attachment)
    run('msmtp', f'--file={CONFIG / "msmtprc"}', '--account=vpn', '--', email,
        data=message.as_bytes())
    print(f'Profil {attachment} accepté par le relais SMTP pour {user}.', flush=True)


class Synchronizer:
    def __init__(self, users, directory, csv_path):
        self.users = users
        self.csv_path = csv_path
        self.spool = directory / 'profils'
        self.path = directory / 'registre.json'
        self.state = read_state(self.path)
        self.days = certificate_days()

    def save(self):
        atomic_write(self.path, json.dumps(self.state, indent=2).encode('utf-8') + b'\n')

    def current_campaign(self):
        hour = int(now().timestamp()) // 3600
        previous = self.state.get('campaign_hour')
        interval = campaign_interval_hours(self.days)
        if previous is not None:
            current_days = (profile.get('days', 2)
                            for record in self.state['users'].values()
                            for profile in record['profiles'] if profile.get('campaign') == previous)
            interval = min(interval, campaign_interval_hours(min(current_days, default=self.days)))
        if previous is None or hour >= previous + interval:
            self.state['campaign_hour'] = hour
            self.save()
            print(f'Campagne commune lancée. Intervalle configuré : {campaign_interval_hours(self.days)} h.', flush=True)
        return self.state['campaign_hour']

    def close_profile(self, record, profile):
        cn = profile['cn']
        certificate = read_index().get(cn)
        if certificate is not None:
            revoke(cn, certificate)
        (self.spool / f'{cn}.ovpn').unlink(missing_ok=True)
        record['profiles'].remove(profile)
        self.save()

    def retirement(self, user, record):
        if not record['retiring']:
            record['retiring'] = True
            self.save()
        for profile in record['profiles']:
            (self.spool / f'{profile["cn"]}.ovpn').unlink(missing_ok=True)
        certificates = read_index()
        errors = []
        for profile in record['profiles']:
            cn = profile['cn']
            if cn in certificates:
                try:
                    revoke(cn, certificates[cn])
                except (OSError, ValueError, subprocess.SubprocessError) as error:
                    errors.append(str(error))
        if errors:
            raise ValueError(' | '.join(errors))
        del self.state['users'][user]
        self.save()

    def provision(self, user, current_campaign):
        record = self.state['users'].setdefault(user, {'retiring': False, 'profiles': []})
        if record['retiring']:
            return
        certificates = read_index()
        for profile in list(record['profiles']):
            certificate = certificates.get(profile['cn'])
            if certificate is not None and not certificate.is_valid():
                self.close_profile(record, profile)
        pending = next((item for item in record['profiles'] if item['status'] == 'pending'), None)
        if pending is not None and pending.get('campaign') != current_campaign:
            self.close_profile(record, pending)
            pending = None
        if pending is None:
            if any(item.get('campaign') == current_campaign and item['cn'] in certificates
                   and certificates[item['cn']].is_valid()
                   for item in record['profiles']):
                return
            pending = {'cn': f'gestion-{user}-{uuid4().hex[:16]}', 'status': 'pending',
                       'campaign': current_campaign, 'days': self.days}
            record['profiles'].append(pending)
            self.save()

        cn = pending['cn']
        days = pending.get('days', 2) if certificates.get(cn) else self.days
        draft = self.spool / f'{cn}.ovpn'
        certificate = certificates.get(cn)
        try:
            if certificate is None:
                if pending.get('days') != days:
                    pending['days'] = days
                    self.save()
                draft.unlink(missing_ok=True)
                # Angristan attribue sinon le profil au compte qui a lancé sudo.
                run(str(INSTALLER), '--no-log', 'client', 'add', cn, '--cert-days', str(days),
                    '--output', str(draft), cwd=self.spool, extra_env={'SUDO_USER': 'root'})
                certificate = read_index()[cn]
            if not certificate.is_valid():
                raise ValueError(f'Certificat en attente invalide : {cn}.')
            profile, start = verify_profile(draft, cn, certificate.expires, days)
        except (OSError, KeyError, ValueError, subprocess.SubprocessError):
            self.close_profile(record, pending)
            raise

        # Le même profil et le même Message-ID sont réutilisés après un refus SMTP.
        if read_users(self.csv_path, private=True).get(user) != self.users[user]:
            raise ValueError('Utilisateur ou adresse modifiés pendant le traitement. Nouvel examen au prochain passage.')
        send_profile(user, self.users[user], cn, certificate.expires, start, profile)
        pending['status'] = 'sent'
        self.save()
        draft.unlink(missing_ok=True)

    def sync(self):
        errors = []
        for user, record in list(self.state['users'].items()):
            if user not in self.users or record['retiring']:
                try:
                    self.retirement(user, record)
                except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
                    errors.append(f'{user} : révocation en attente : {error}')
        if self.users:
            current_campaign = self.current_campaign()
            for user in self.users:
                try:
                    self.provision(user, current_campaign)
                except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
                    errors.append(f'{user} : création ou envoi en attente : {error}')
        for error in errors:
            print(error, file=sys.stderr)
        return int(bool(errors))


def connected_clients():
    connections = {}
    fields = None
    with socket.socket(socket.AF_UNIX) as channel:
        channel.settimeout(5)
        channel.connect(MANAGEMENT)
        channel.sendall(b'status 3\n')
        with channel.makefile('r', encoding='utf-8', errors='replace') as response:
            for line in response:
                row = line.rstrip('\r\n').split('\t')
                if row[:2] == ['HEADER', 'CLIENT_LIST']:
                    fields = row[2:]
                elif row[0] == 'CLIENT_LIST' and fields is not None:
                    record = dict(zip(fields, row[1:]))
                    match = MANAGED_CN.fullmatch(record.get('Common Name', ''))
                    if match:
                        joined = int(record['Connected Since (time_t)'])
                        user = match[1]
                        connections[user] = max(joined, connections.get(user, 0))
                elif row[0] == 'END':
                    return connections
                elif row[0].startswith('ERROR:'):
                    break
    raise ValueError('Réponse incomplète du socket OpenVPN.')


def last_connection(user):
    try:
        fd = os.open(CONNECTION_HISTORY / user, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            if stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                timestamp = int(stream.read(24))
                if 0 < timestamp <= int(now().timestamp()):
                    return timestamp
    except (OSError, ValueError):
        pass
    return 0


def local_time(instant):
    return instant.astimezone(ZoneInfo(FILE_TIMEZONE)).strftime('%Y-%m-%d %H:%M:%S')


def show_clients(users):
    state = read_state(STATE / 'registre.json')['users']
    certificates = read_index()
    try:
        connected = connected_clients()
    except (OSError, ValueError, KeyError) as error:
        print(f'État des connexions indisponible : {error}')
        connected = None
    print('Nom | État | Dernière connexion (La Réunion) | Expiration du dernier certificat')
    for user in sorted(users.keys() | state.keys()):
        if connected is None:
            online, current = 'inconnu', 0
        else:
            current = connected.get(user, 0)
            online = 'connecté' if current else 'déconnecté'
        if user not in users:
            online += ' / retrait en attente'
        last = max(last_connection(user), current)
        seen = local_time(datetime.fromtimestamp(last, timezone.utc)) if last else 'aucune enregistrée'
        dates = [certificates[item['cn']].expires for item in state.get(user, {}).get('profiles', [])
                 if item['cn'] in certificates and certificates[item['cn']].is_valid()]
        expires = local_time(max(dates)) if dates else 'aucun valide'
        print(f'{user} | {online} | {seen} | {expires}')


@contextmanager
def locked():
    with (STATE / 'synchronisation.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def save_users(path, users):
    stream = io.StringIO(newline='')
    rows = csv.writer(stream, delimiter=';', lineterminator='\n')
    rows.writerow(('nom', 'email'))
    rows.writerows(users.items())
    atomic_write(path, stream.getvalue().encode('utf-8'))


def manage_clients(path):
    actions = '\n1. Lister les clients\n2. Ajouter au CSV\n3. Retirer du CSV\n4. Synchroniser maintenant\n0. Quitter\n'
    while True:
        print(actions)
        try:
            choice = input('Choix : ').strip()
            if choice == '0':
                return 0
            if choice in {'2', '3'}:
                user = input('Nom du client : ').strip()
                if not USER.fullmatch(user):
                    raise ValueError('Nom invalide. Utiliser des minuscules, chiffres, _ ou -.')
                if choice == '2':
                    email = input('Adresse e-mail : ').strip()
                    if not valid_email(email):
                        raise ValueError('Adresse e-mail invalide.')
                elif input(f'Retirer {user} et révoquer ses certificats ? [o/N] ').strip().lower() != 'o':
                    continue
            elif choice not in {'1', '4'}:
                raise ValueError('Choix inconnu.')
            with locked():
                users = read_users(path, private=True)
                if choice == '1':
                    show_clients(users)
                elif choice == '4':
                    if Synchronizer(users, STATE, path).sync():
                        print('Le traitement a signalé des erreurs. Les opérations en attente seront retentées.')
                else:
                    if choice == '2':
                        if user in users:
                            raise ValueError('Ce nom existe déjà dans le CSV.')
                        users[user] = email
                    else:
                        if user not in users:
                            raise ValueError('Ce nom ne figure pas dans le CSV.')
                        del users[user]
                    save_users(path, users)
                    print('CSV mis à jour. Traitement à la prochaine heure pleine ou via le choix 4.')
        except EOFError:
            return 0
        except (OSError, ValueError, KeyError, csv.Error) as error:
            print(f'Erreur : {error}', file=sys.stderr)


def configure_profiles():
    print('\n1. Durée des nouveaux certificats\n2. Préfixe des prochains fichiers .ovpn\n0. Retour')
    try:
        choice = input('Choix : ').strip()
        if choice == '0':
            return 0
        if choice == '1':
            path = CONFIG / 'duree-certificats'
            current = certificate_days()
            label = 'Durée en jours (1 à 3650)'
        elif choice == '2':
            path = CONFIG / 'prefixe-profils'
            current = read_private(path).decode('ascii').strip()
            label = 'Préfixe'
        else:
            raise ValueError('Choix inconnu.')
        value = input(f'{label} [{current}] : ').strip()
        if not value:
            return 0
        if choice == '1' and (not re.fullmatch(r'[1-9][0-9]{0,3}', value) or int(value) > 3650):
            raise ValueError('Durée attendue : de 1 à 3650 jours.')
        if choice == '2' and not PREFIX.fullmatch(value):
            raise ValueError('Préfixe invalide. Utiliser 1 à 32 caractères : lettres, chiffres, _ ou -.')
        if input('Enregistrer ? [o/N] ').strip().lower() not in {'o', 'oui'}:
            return 0
        with locked():
            atomic_write(path, (value + '\n').encode('ascii'))
        print('Paramètre enregistré. Les certificats déjà émis gardent leur échéance.')
        return 0
    except EOFError:
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verifier-csv', type=Path, help='Contrôle la liste sans agir sur le VPN.')
    parser.add_argument('--manage', action='store_true', help='Ouvre le menu de gestion des clients.')
    parser.add_argument('--parametres', action='store_true', help='Configure les futurs profils.')
    args = parser.parse_args()
    if args.verifier_csv:
        print(f'CSV valide : {len(read_users(args.verifier_csv))} utilisateur(s).')
        return 0
    if os.geteuid() != 0:
        raise ValueError('La synchronisation doit être exécutée par root.')
    os.umask(0o077)
    csv_path = CONFIG / 'utilisateurs-vpn.csv'
    if args.manage:
        return manage_clients(csv_path)
    if args.parametres:
        return configure_profiles()
    with locked():
        users = read_users(csv_path, private=True)
        return Synchronizer(users, STATE, csv_path).sync()


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, csv.Error, subprocess.SubprocessError) as error:
        sys.exit(f'Synchronisation interrompue : {error}')
OPENVPN_COMPONENT_1
    cat > "$bundle/enregistrer-connexion.sh" <<'OPENVPN_COMPONENT_2'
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
OPENVPN_COMPONENT_2
    cat > "$bundle/openvpn-profils.service" <<'OPENVPN_COMPONENT_3'
[Unit]
Description=Synchroniser le registre des profils OpenVPN et leur envoi
Wants=network-online.target
After=network-online.target openvpn-server@server.service

[Service]
Type=oneshot
UMask=0077
ExecStart=/usr/local/sbin/synchroniser-profils-openvpn
TimeoutStartSec=30min
OPENVPN_COMPONENT_3
    cat > "$bundle/openvpn-profils.timer" <<'OPENVPN_COMPONENT_4'
[Unit]
Description=Vérifier les profils OpenVPN chaque heure

[Timer]
OnCalendar=*-*-* *:00:00 Indian/Reunion
Persistent=true
AccuracySec=1s

[Install]
WantedBy=timers.target
OPENVPN_COMPONENT_4
    cat > "$bundle/fail2ban-openvpn.sh" <<'OPENVPN_COMPONENT_5'
#!/usr/bin/env bash
# Debian 13. Jail Fail2ban limitée aux erreurs de signature du certificat client.
set -Eeuo pipefail
export LC_ALL=C
umask 077

jail=openvpn-signature
vpn_unit=openvpn-server@server.service
vpn_config=/etc/openvpn/server/server.conf
filter_path=/etc/fail2ban/filter.d/$jail.conf
jail_path=/etc/fail2ban/jail.d/$jail.local

die() {
    printf 'Erreur : %s\n' "$*" >&2
    exit 1
}

usage() {
    printf 'Usage : %s --test | --install SEUIL FENETRE_MIN BAN_MIN | --help\n' "${0##*/}"
    printf '%s\n' '  --test      Vérifie des exemples sans changer la configuration.'
    printf '%s\n' '  --install   Teste et active la jail sur le serveur OpenVPN.'
}

mode=${1:---help}
case "$mode" in
    --help|-h) usage; exit 0 ;;
    --test) [[ $# -eq 1 ]] || die 'Indiquer un seul mode.' ;;
    --install)
        [[ $# -eq 4 ]] || die 'Indiquer le seuil et les deux durées en minutes.'
        maxretry=$2
        find_minutes=$3
        ban_minutes=$4
        [[ $maxretry =~ ^[1-9][0-9]{0,2}$ && $maxretry -le 100 ]] ||
            die 'Le seuil doit être compris entre 1 et 100.'
        [[ $find_minutes =~ ^[1-9][0-9]{0,4}$ && $find_minutes -le 10080 &&
           $ban_minutes =~ ^[1-9][0-9]{0,4}$ && $ban_minutes -le 10080 ]] ||
            die 'Les durées doivent être comprises entre 1 et 10 080 minutes.'
        ;;
    *) usage >&2; exit 2 ;;
esac

if [[ $mode == --install && $EUID -ne 0 ]]; then
    die 'Relancer le mode --install avec sudo.'
fi
command -v fail2ban-regex >/dev/null || die 'Installer le paquet Debian fail2ban.'

workdir=$(mktemp -d)
rollback=0
cleanup() {
    local rc=$?
    if (( rollback )); then
        set +e
        printf '%s\n' 'Restauration de la configuration précédente.' >&2
        local destination backup
        for destination in "$filter_path" "$jail_path"; do
            backup=$workdir/original-${destination##*/}
            if [[ -e $backup ]]; then
                cp -a -- "$backup" "$destination" || rc=1
            else
                rm -f -- "$destination" || rc=1
            fi
        done
        fail2ban-client reload >&2 || rc=1
    fi
    rm -r -- "$workdir"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

candidate_filter=$workdir/$jail.conf
cat > "$candidate_filter" <<'FILTER'
[Definition]
failregex = ^[ \t]*(?:(?:[^ \t]+[ \t]+)?(?:openvpn|ovpn-server)(?:\[[0-9]+\])?:[ \t]+)?(?:[A-Za-z0-9_.-]+/)?(?:\[AF_INET6?\])?\[?<ADDR>\]?:[0-9]+[ \t]+VERIFY ERROR: depth=0, error=certificate signature failure(?::[ \t]|$).*$
ignoreregex =
journalmatch = _SYSTEMD_UNIT=openvpn-server@server.service
FILTER

assert_matches() {
    local log=$1 expected=$2 result
    if ! result=$(fail2ban-regex --print-all-matched "$log" "$candidate_filter" 2>&1); then
        printf '%s\n' "$result" >&2
        die 'Le filtre ne peut pas être chargé.'
    fi
    if ! grep -Eq "^Lines: [0-9]+ lines?, (0 ignored, )?$expected matched," <<< "$result"; then
        printf '%s\n' "$result" >&2
        die "Résultat inattendu pour ${log##*/} ($expected correspondance(s) attendue(s))."
    fi
}

cat > "$workdir/positifs.log" <<'LOG'
2026-11-26 10:00:01 vpn openvpn[1234]: 198.51.100.11:51001 VERIFY ERROR: depth=0, error=certificate signature failure: CN=exemple, serial=123
2026-11-26 10:00:02 vpn ovpn-server[1234]: exemple/198.51.100.12:51002 VERIFY ERROR: depth=0, error=certificate signature failure: CN=exemple, serial=124
2026-11-26 10:00:03 vpn openvpn[1234]: [AF_INET6][2001:db8::13]:51003 VERIFY ERROR: depth=0, error=certificate signature failure: CN=exemple, serial=125
2026-11-26 10:00:04 198.51.100.22:51012 VERIFY ERROR: depth=0, error=certificate signature failure: CN=exemple, serial=126
LOG
cat > "$workdir/negatifs.log" <<'LOG'
2026-11-26 10:00:04 vpn openvpn[1234]: 198.51.100.14:51004 VERIFY ERROR: depth=0, error=certificate has expired: CN=exemple
2026-11-26 10:00:05 vpn openvpn[1234]: 198.51.100.15:51005 VERIFY ERROR: depth=0, error=certificate revoked: CN=exemple
2026-11-26 10:00:06 vpn openvpn[1234]: 198.51.100.16:51006 TLS Error: TLS handshake failed
2026-11-26 10:00:07 vpn openvpn[1234]: 198.51.100.17:51007 TLS Error: TLS key negotiation failed to occur within 60 seconds
2026-11-26 10:00:08 vpn openvpn[1234]: 198.51.100.18:51008 VERIFY ERROR: depth=1, error=certificate signature failure: CN=ca
2026-11-26 10:00:09 vpn openvpn[1234]: 198.51.100.19:51009 VERIFY ERROR: depth=0, error=certificate has expired: CN=certificate signature failure
2026-11-26 10:00:10 vpn openvpn[1234]: 198.51.100.20:51010 VERIFY ERROR: depth=0, error=unable to get local issuer certificate: CN=exemple
2026-11-26 10:00:11 vpn openvpn[1234]: 198.51.100.21:51011 VERIFY OK: depth=0, CN=exemple
LOG
assert_matches "$workdir/positifs.log" 4
assert_matches "$workdir/negatifs.log" 0
printf '%s\n' 'Filtre validé sur les exemples : 4 signatures invalides détectées, 0 autre erreur retenue.'
[[ $mode == --install ]] || exit 0

command -v nft >/dev/null || die 'Installer le paquet Debian nftables.'
systemctl is-active --quiet fail2ban.service || die 'Le service fail2ban doit être actif.'
systemctl is-active --quiet "$vpn_unit" || die "Le service $vpn_unit doit être actif."
[[ -r $vpn_config ]] || die "Configuration OpenVPN introuvable : $vpn_config"
if grep -Eq '^[[:space:]]*config[[:space:]]' "$vpn_config"; then
    die 'server.conf inclut une autre configuration. Vérifier le port et la source du journal.'
fi
nft list tables >/dev/null || die 'Impossible de lire les tables nftables.'

read_setting() {
    awk -v key="$1" '$1 == key { value = $2 } END { print value }' "$vpn_config"
}
log_file=$(awk '$1 == "log" || $1 == "log-append" { value = $2 } END { print value }' "$vpn_config")
backend=systemd
logpath_line=
if [[ -n $log_file ]]; then
    [[ $log_file =~ ^[A-Za-z0-9_./-]+$ ]] || die "Chemin de journal OpenVPN non pris en charge : $log_file"
    if [[ $log_file != /* ]]; then
        log_file=${vpn_config%/*}/$log_file
    fi
    [[ -f $log_file && -r $log_file ]] || die "Journal OpenVPN introuvable ou illisible : $log_file"
    backend=polling
    logpath_line="logpath = $log_file"
elif ! /usr/bin/python3 -c 'import systemd.journal'; then
    die 'Installer le paquet Debian python3-systemd pour lire le journal systemd.'
fi

port=$(awk '$1 == "port" || $1 == "lport" { value = $2 } END { print value }' "$vpn_config")
port=${port:-1194}
[[ $port =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) ||
    die "Port OpenVPN invalide : $port"
port=$((10#$port))

protocol=$(read_setting proto)
case "${protocol:-udp}" in
    udp|udp4|udp6) protocol=udp ;;
    tcp|tcp-server|tcp4-server|tcp6-server) protocol=tcp ;;
    *) die "Protocole OpenVPN non reconnu : $protocol" ;;
esac

candidate_jail=$workdir/$jail.local
cat > "$candidate_jail" <<JAIL
[$jail]
enabled = true
backend = $backend
$logpath_line
filter = $jail
usedns = no
port = $port
protocol = $protocol
maxretry = $maxretry
findtime = ${find_minutes}m
bantime = ${ban_minutes}m
action = nftables-multiport[name=$jail, port="%(port)s", protocol="%(protocol)s"]
JAIL

for destination in "$filter_path" "$jail_path"; do
    if [[ -L $destination || ( -e $destination && ! -f $destination ) ]]; then
        die "Type de fichier inattendu : $destination"
    fi
    if [[ -e $destination ]]; then
        cp -a -- "$destination" "$workdir/original-${destination##*/}"
    fi
done
rollback=1
install -o root -g root -m 0644 "$candidate_filter" "$filter_path"
install -o root -g root -m 0644 "$candidate_jail" "$jail_path"
fail2ban-client -t
fail2ban-client reload
fail2ban-client status "$jail"
rollback=0
printf 'Jail %s active sur le port %s/%s.\n' "$jail" "$port" "$protocol"
OPENVPN_COMPONENT_5
}

install_openvpn() {
    local endpoint bind list remote_default='' bind_default port_default=1194
    local protocol_default=udp days_default=365 prefix_default=serveur
    local -a saved=()
    if [[ -f $server && ( ! -f $config/installation-test-48h || -x $worker ) ]]; then
        printf '%s\n' 'OpenVPN est déjà installé sur cette VM. Utiliser Paramètres ou Clients.' >&2
        return 0
    fi
    bind_default=$(ip -4 route get 1.1.1.1 2>/dev/null |
        awk '{for (i=1; i<NF; i++) if ($i=="src") {print $(i+1); exit}}') || bind_default=''
    if [[ -f $config/installation-test-48h ]]; then
        mapfile -t saved < "$config/installation-test-48h"
        remote_default=${saved[0]:-}
        bind_default=${saved[1]:-$bind_default}
    fi
    if [[ -f $server ]]; then
        port_default=$(awk '$1 == "port" {print $2; exit}' "$server")
        if grep -qE '^proto[[:blank:]]+tcp' "$server"; then protocol_default=tcp; fi
    fi
    if [[ -f $config/duree-certificats ]]; then days_default=$(cat "$config/duree-certificats"); fi
    if [[ -f $config/prefixe-profils ]]; then prefix_default=$(cat "$config/prefixe-profils"); fi

    prompt endpoint 'Nom DNS public ou IPv4 de connexion des clients' "$remote_default"
    prompt bind 'IPv4 locale d’écoute' "$bind_default"
    prompt VPN_PORT 'Port VPN' "${port_default:-1194}"
    prompt VPN_PROTOCOL 'Protocole VPN (udp ou tcp)' "$protocol_default"
    prompt_days "$days_default"
    prompt_prefix "$prefix_default"
    if [[ ! -e $config/msmtprc ]]; then
        prompt VPN_SMTP_HOST 'Serveur SMTP' smtp.orange.fr
        prompt VPN_SMTP_PORT 'Port SMTP' 465
        prompt VPN_SMTP_STARTTLS 'STARTTLS (on pour 587, off pour TLS implicite sur 465)' off
        prompt VPN_SMTP_SENDER 'Adresse expéditrice et identifiant SMTP'
        export VPN_SMTP_HOST VPN_SMTP_PORT VPN_SMTP_STARTTLS VPN_SMTP_SENDER
    fi
    prompt list 'Chemin d’un CSV existant (Entrée pour une liste vierge)'
    unpack_bundle
    if [[ -z $list ]]; then
        list=$bundle/utilisateurs-vpn.csv
        printf 'nom;email\n' > "$list"
    fi
    export VPN_PORT VPN_PROTOCOL VPN_CERT_DAYS VPN_PROFILE_PREFIX
    bash "$bundle/installer-openvpn.sh" "$endpoint" "$bind" "$list"
    enable_history
    printf '%s\n' 'OpenVPN est prêt. Utiliser le menu Clients pour gérer les profils.'
}

manage_openvpn() {
    local action=$1 suivi
    if [[ ! -f $server || ! -f $config/utilisateurs-vpn.csv || ! -f $state/registre.json ]]; then
        printf '%s\n' 'Installation OpenVPN gérée introuvable. Utiliser Installer.' >&2
        return 0
    fi
    unpack_bundle
    if [[ ! -e $config/duree-certificats ]]; then
        prompt_days
        printf '%s\n' "$VPN_CERT_DAYS" > "$config/duree-certificats"
    fi
    if [[ ! -e $config/prefixe-profils ]]; then
        prompt_prefix
        printf '%s\n' "$VPN_PROFILE_PREFIX" > "$config/prefixe-profils"
    fi
    if ! cmp -s -- "$bundle/synchroniser-profils.py" "$worker"; then
        stage=$(mktemp /usr/local/sbin/.synchroniser-profils-openvpn.XXXXXX)
        install -o root -g root -m 0750 "$bundle/synchroniser-profils.py" "$stage"
        mv -fT -- "$stage" "$worker"
        stage=''
    fi
    if [[ $action == --manage ]] && ! grep -qxF "client-connect $hook" "$server"; then
        prompt suivi 'Activer l’historique (redémarre OpenVPN et coupe les sessions actives) ? o/N' N
        if [[ $suivi == o || $suivi == O ]]; then enable_history || true; fi
    fi
    if [[ $mode == menu ]]; then
        "$worker" "$action" || true
    else
        "$worker" "$action"
    fi
}

configure_fail2ban() {
    local maxretry find_minutes ban_minutes answer
    if ! systemctl is-active --quiet "$unit"; then
        printf '%s\n' 'Démarrer le serveur OpenVPN avant de configurer sa règle Fail2Ban.' >&2
        return 0
    fi
    printf '%s\n' 'Seules les erreurs de signature du certificat client seront comptées.'
    prompt maxretry 'Nombre d’échecs avant bannissement' 5
    prompt find_minutes 'Fenêtre de comptage en minutes' 10
    prompt ban_minutes 'Durée du bannissement en minutes' 60
    prompt answer 'Appliquer cette règle OpenVPN ? o/N' N
    if [[ $answer != o && $answer != O ]]; then return 0; fi
    if ! command -v fail2ban-client >/dev/null || ! command -v nft >/dev/null ||
       ! /usr/bin/python3 -c 'import systemd.journal' >/dev/null 2>&1; then
        apt-get update --error-on=any
        apt-get install -y --no-install-recommends fail2ban python3-systemd nftables
    fi
    systemctl enable --now fail2ban.service
    unpack_bundle
    bash "$bundle/fail2ban-openvpn.sh" --install "$maxretry" "$find_minutes" "$ban_minutes"
}

show_status() {
    printf '%s\n' 'État du serveur OpenVPN puis du minuteur de synchronisation'
    systemctl is-active "$unit" "$timer" || true
    systemctl list-timers "$timer" --no-pager
}

case "$mode" in
    install) install_openvpn ;;
    parametres) manage_openvpn --parametres ;;
    manage) manage_openvpn --manage ;;
    fail2ban) configure_fail2ban ;;
    status) show_status ;;
    menu)
        while true; do
            printf '\nOpenVPN\n1. Installer et configurer\n2. Paramètres des profils\n3. Clients et synchronisation\n4. État du service\n5. Paramétrer Fail2Ban pour OpenVPN\n0. Quitter\n'
            if ! IFS= read -r -p 'Choix : ' choice; then break; fi
            case "$choice" in
                1) install_openvpn ;;
                2) manage_openvpn --parametres ;;
                3) manage_openvpn --manage ;;
                4) show_status ;;
                5) configure_fail2ban ;;
                0) break ;;
                *) printf '%s\n' 'Choix inconnu.' ;;
            esac
        done
        ;;
esac
