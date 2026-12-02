#!/usr/bin/env bash
# Préparer un compte et une clé SSH de réception rsync sur Debian.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077

die() { printf 'Arrêt : %s\n' "$*" >&2; exit 1; }
ask() {
    local answer
    IFS= read -r -p "$1${2:+ [$2]} : " answer || die 'Saisie interrompue.'
    printf '%s' "${answer:-${2:-}}"
}

if [[ ${1:-} == --help ]]; then printf 'Usage : sudo %s\n' "$0"; exit 0; fi
(( $# == 0 && EUID == 0 )) || die "Usage : sudo $0"
[[ -t 0 ]] || die 'Ouvrir un terminal interactif.'
. /etc/os-release
[[ ${ID:-} == debian ]] || die 'Ce script cible Debian.'
[[ -d /run/systemd/system ]] || die 'Le système doit utiliser systemd.'

account=$(ask 'Compte SSH de réception' sync-manta)
[[ $account =~ ^[a-z][a-z0-9_-]{0,30}$ && $account != root ]] || die 'Nom de compte invalide.'
dest=$(ask 'Dossier de destination sur ce serveur' /srv/ged)
[[ $dest =~ ^(/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)+/?$ ]] || die 'Indiquer un chemin absolu sans espace.'
dest=${dest%/}
[[ ! -L $dest && $(realpath -m -- "$dest") == "$dest" && ( ! -e $dest || -d $dest ) ]] ||
    die 'La destination doit être un dossier et son chemin ne doit pas contenir de lien symbolique.'
case "$dest/" in
    /etc/*|/root/*|/usr/*|/dev/*|/proc/*|/sys/*|/boot/*|/run/*)
        die 'Choisir un dossier de données en dehors des répertoires système.' ;;
esac
storage=$dest
while [[ -n $storage ]]; do
    if findmnt --fstab --noheadings --mountpoint "$storage" >/dev/null 2>&1 &&
        ! mountpoint -q -- "$storage"; then
        die "Le volume déclaré pour $storage doit être monté."
    fi
    storage=${storage%/*}
done
mode=$(ask 'Mode (mise-a-jour ou depot)' mise-a-jour)
case $mode in
    mise-a-jour) restriction='-wo -no-del' ;;
    depot) restriction='-wo -no-del -no-overwrite' ;;
    *) die 'Choisir mise-a-jour ou depot.' ;;
esac
public=$(ask 'Coller la ligne de la clé publique du serveur principal (fichier .pub)')
read -r key_type key_blob _ <<< "$public"
[[ $key_type == ssh-ed25519 && $key_blob =~ ^[A-Za-z0-9+/]+={0,2}$ ]] ||
    die 'Une clé publique ssh-ed25519 est attendue.'

entry=$(getent passwd "$account" || true)
if [[ -n $entry ]]; then
    IFS=: read -r _ _ uid _ _ home shell <<< "$entry"
    (( uid != 0 )) || die 'Compte privilégié interdit.'
    [[ -d $home && ! -L $home && $(realpath -e -- "$home") == "$home" ]] ||
        die 'Le compte existant doit posséder un dossier personnel ordinaire.'
    printf 'Compte existant : %s, dossier personnel %s.\n' "$account" "$home"
    if [[ $shell != /bin/sh && $shell != /bin/dash && $shell != /usr/bin/dash ]]; then
        [[ $(ask "Utiliser /bin/sh pour le compte dédié $account au lieu de $shell (oui/non)" non) == oui ]] ||
            die 'Choisir un compte dédié disposant du shell /bin/sh.'
    fi
fi

printf '\nDossier : %s\nCompte : %s\nMode : %s\n' "$dest" "$account" "$mode"
printf 'La clé sera limitée à rsync dans ce dossier. Les autres clés seront conservées.\n'
[[ $(ask 'Installer les paquets manquants et appliquer (oui/non)' non) == oui ]] || exit 0

exec 9>/run/preparer-reception-ged.lock
flock -n 9 || die 'Une configuration de réception est déjà en cours.'
if ! command -v sshd >/dev/null || ! command -v rrsync >/dev/null ||
    ! command -v setfacl >/dev/null || ! command -v python3 >/dev/null; then
    apt-get update
    apt-get install -y openssh-server rsync acl python3
fi
rrsync_path=$(command -v rrsync)
work=$(mktemp -d /run/preparer-reception-ged.XXXXXXXX)
restore_acl=0
cleanup() {
    local status=$?
    if (( status != 0 && restore_acl )) && ! setfacl --restore="$work/acl"; then
        printf 'Restauration des ACL incomplète. Copie : %s/acl\n' "$work" >&2
        return
    fi
    rm -f -- "$work/cle.pub" "$work/acl"
    rmdir -- "$work"
}
trap cleanup EXIT
printf '%s %s\n' "$key_type" "$key_blob" > "$work/cle.pub"
ssh-keygen -lf "$work/cle.pub" || die 'La clé publique n’est pas valide.'

if [[ -z $entry ]]; then
    adduser --disabled-password --comment "" --shell /bin/sh "$account"
elif [[ $shell != /bin/sh && $shell != /bin/dash && $shell != /usr/bin/dash ]]; then
    usermod --shell /bin/sh "$account"
fi
IFS=: read -r _ _ uid gid _ home _ <<< "$(getent passwd "$account")"
[[ -d $home && ! -L $home && $(realpath -e -- "$home") == "$home" ]] ||
    die 'Dossier personnel inutilisable.'
[[ $dest != "$home" && $dest != "$home/"* && $home != "$dest/"* ]] ||
    die 'Choisir un dossier de réception distinct du dossier personnel du compte.'
[[ ! -L $home/.ssh && ! -L $home/.ssh/authorized_keys ]] ||
    die 'Le dossier .ssh et le fichier authorized_keys doivent être ordinaires.'
[[ ! -e $home/.ssh/authorized_keys || -f $home/.ssh/authorized_keys ]] ||
    die 'Le fichier authorized_keys est inhabituel.'
install -d -m 700 -o "$uid" -g "$gid" -- "$home/.ssh"

if [[ ! -d /run/sshd ]]; then install -d -m 755 /run/sshd; fi
sshd -t
if ! systemctl is-active --quiet ssh.service && ! systemctl is-active --quiet ssh.socket; then
    systemctl enable --now ssh.service
fi

check_access() {
    local result
    result=$(runuser -u "$account" -- find "$dest" -xdev \
        \( -type d \( ! -readable -o ! -writable -o ! -executable \) -o -type f ! -readable \) \
        -print -quit) || return 1
    [[ -z $result ]]
}

if [[ ! -e $dest ]]; then
    install -d -m 700 -o "$uid" -g "$gid" -- "$dest"
elif ! check_access; then
    [[ $(ask "Ajouter les droits de $account sur $dest avec des ACL (oui/non)" non) == oui ]] ||
        die 'Le compte doit pouvoir lire les fichiers et écrire dans les dossiers.'
    if findmnt -rn -o TARGET | awk -v prefix="$dest/" 'index($0,prefix)==1 { found=1 } END { exit !found }'; then
        die 'Un autre volume est monté sous le dossier de réception.'
    fi
    getfacl -R -P -p -- "$dest" > "$work/acl"
    restore_acl=1
    find "$dest" -xdev -type d -exec setfacl -m "u:$account:rwx,d:u:$account:rwx" -- {} +
    find "$dest" -xdev -type f -exec setfacl -m "u:$account:r" -- {} +
    check_access || die 'Accès incomplet. Vérifier également les droits des dossiers parents.'
fi
check_access || die 'Accès incomplet. Vérifier également les droits des dossiers parents.'

# Mettre à jour uniquement l’entrée de cette clé. Le reste du fichier est conservé.
python3 - "$home/.ssh/authorized_keys" "$uid" "$gid" "$key_type" "$key_blob" \
    "$rrsync_path $restriction $dest" <<'PY'
import os
import shlex
import stat
import sys
import tempfile
from pathlib import Path

filename, uid, gid, key_type, key_blob, command = sys.argv[1:]
path = Path(filename)
try:
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except FileNotFoundError:
    content = b""
else:
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise SystemExit("authorized_keys doit être un fichier ordinaire.")
        content = stream.read()


def same_key(line):
    line = line.lstrip()
    if not line or line.startswith(b"#"):
        return False
    lexer = shlex.shlex(line.decode("utf-8", "surrogateescape"), posix=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        token = lexer.get_token()
        if token != key_type:
            token = lexer.get_token()
        return token == key_type and lexer.get_token() == key_blob
    except ValueError:
        return False


lines = [line for line in content.splitlines(keepends=True) if not same_key(line)]
existing = b"".join(lines)
if existing and not existing.endswith(b"\n"):
    existing += b"\n"
new_line = f'restrict,command="{command}" {key_type} {key_blob} ged-serveur-principal\n'
fd, temp = tempfile.mkstemp(prefix=".ged.", dir=path.parent)
try:
    with os.fdopen(fd, "wb") as stream:
        os.fchown(stream.fileno(), int(uid), int(gid))
        stream.write(existing + new_line.encode("ascii"))
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temp, path)
finally:
    if os.path.exists(temp):
        os.unlink(temp)
PY
restore_acl=0

printf '\nRéception prête pour %s dans %s.\n' "$account" "$dest"
if [[ -r /etc/ssh/ssh_host_ed25519_key.pub ]]; then
    printf 'Clé publique de ce serveur à vérifier et inscrire dans known_hosts côté principal :\n'
    cat /etc/ssh/ssh_host_ed25519_key.pub
    ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
fi
