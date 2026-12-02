#!/usr/bin/env bash
# Installation et paramétrage interactifs des partages Manta en accès invité.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077

die() { printf 'Arrêt : %s\n' "$*" >&2; exit 1; }

if [[ ${1:-} == --help && $# == 1 ]]; then
    printf 'Usage : sudo bash %s\n' "$0"
    exit 0
fi
(( $# == 0 )) || die "Usage : sudo bash $0"
(( EUID == 0 )) || die 'Exécuter avec sudo.'
[[ -t 0 ]] || die 'Ouvrir un terminal interactif.'
. /etc/os-release
[[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]] || die 'Ce script cible Debian 13.'
[[ -d /run/systemd/system ]] || die 'Démarrer sur le système Debian avec systemd.'

ask() {
    local text=$1 default=${2:-} answer
    if [[ -n $default ]]; then text="$text [$default]"; fi
    IFS= read -r -p "$text : " answer || die 'Saisie interrompue.'
    printf '%s' "${answer:-$default}"
}

valid_account() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; }

valid_ipv4() {
    local ip=$1 octet
    local -a octets
    [[ $ip =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        (( octet <= 255 )) || return 1
    done
}

data_dir=$(ask 'Dossier des données Manta' /srv/manta)
[[ $data_dir =~ ^(/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)+$ ]] ||
    die 'Indiquer un chemin absolu sans espace, par exemple /srv/manta.'

check_data_dir() {
    [[ ! -L $data_dir && $(realpath -m -- "$data_dir") == "$data_dir" &&
       ( ! -e $data_dir || -d $data_dir ) ]] ||
        die "$data_dir doit être un répertoire sans lien symbolique dans le chemin."
    if findmnt --fstab --noheadings --mountpoint "$data_dir" >/dev/null 2>&1 &&
        ! mountpoint -q -- "$data_dir"; then
        die "Le volume déclaré dans /etc/fstab pour $data_dir doit être monté."
    fi
}
check_data_dir

backup_dir=$data_dir/sauvegardes
docs_dir=$data_dir/documents
for target in "$backup_dir" "$docs_dir"; do
    [[ ! -L $target && ( ! -e $target || -d $target ) ]] ||
        die "$target doit être un répertoire ordinaire."
    if mountpoint -q -- "$target"; then die "$target est un autre point de montage."; fi
done
if findmnt -rn -o TARGET | awk -v backups="$backup_dir/" -v docs="$docs_dir/" '
    index($0, backups) == 1 || index($0, docs) == 1 { found=1 }
    END { exit !found }
'; then
    die 'Un autre volume est monté sous un dossier Manta.'
fi

producer=$(ask 'Compte Linux sous lequel Manta écrit ses sauvegardes')
valid_account "$producer" && id "$producer" >/dev/null 2>&1 ||
    die 'Indiquer le compte Linux existant utilisé par Manta.'

agent=$(ask 'Compte Linux de l’agent local, si nécessaire (Entrée pour ignorer)')
if [[ -n $agent ]]; then
    valid_account "$agent" && id "$agent" >/dev/null 2>&1 ||
        die 'Indiquer le compte Linux existant de l’agent.'
fi

guest_user=manta-invite
[[ $producer != "$guest_user" && $agent != "$guest_user" ]] ||
    die "$guest_user est réservé aux connexions SMB invitées."

backup_access=$(ask 'Accès SMB aux sauvegardes (lecture ou ecriture)' ecriture)
case $backup_access in
    lecture) backup_read_only=yes; backup_dir_permissions=rx; backup_file_permissions=r ;;
    ecriture) backup_read_only=no; backup_dir_permissions=rwx; backup_file_permissions=rw ;;
    *) die 'Choisir lecture ou ecriture.' ;;
esac

read -r -a networks <<< "$(ask 'Adresses IPv4 ou réseaux CIDR autorisés pour les deux partages' '192.168.0.0/23')"
(( ${#networks[@]} > 0 )) || die 'Indiquer au moins une adresse ou un réseau autorisé.'
for network in "${networks[@]}"; do
    valid_ipv4 "${network%%/*}" || die "Adresse réseau invalide : $network."
    if [[ $network == */* ]]; then
        prefix=${network#*/}
        [[ $prefix =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] ||
            die "Préfixe CIDR invalide : $network."
    fi
done

printf '\nDossier des données : %s (créé s’il est absent)\n' "$data_dir"
printf 'Dépôt HFSQL : %s (écriture locale par %s)\n' "$backup_dir" "$producer"
printf 'PDF : %s (lecture, modification et suppression)\n' "$docs_dir"
printf 'Les deux partages seront accessibles sans identifiant ni mot de passe.\n'
printf 'Réseaux autorisés : %s\n' "${networks[*]}"
if [[ -n $agent ]]; then printf 'Agent local : %s\n' "$agent"; fi
if [[ $backup_read_only == no ]]; then
    printf 'Tout appareil autorisé pourra écrire et supprimer des sauvegardes.\n'
else
    printf 'Le partage SMB des sauvegardes sera en lecture seule.\n'
fi
printf 'Samba traitera globalement les identifiants inconnus comme des connexions invitées.\n'
printf 'Les ACL seront appliquées aux fichiers et dossiers existants de ces deux répertoires.\n'
[[ $(ask 'Installer Samba et appliquer cette configuration (oui/non)' non) == oui ]] ||
    die 'Installation annulée.'

exec 9>/run/configurer-partages-manta.lock
flock -n 9 || die 'Une configuration Manta est déjà en cours.'
apt-get update
apt-get install -y samba acl

smb_conf=/etc/samba/smb.conf
[[ -f $smb_conf && ! -L $smb_conf ]] || die "Configuration Samba inhabituelle : $smb_conf."
workspace=$(mktemp -d /etc/samba/.manta.XXXXXXXX)
original=$workspace/original.conf
base=$workspace/base.conf
candidate=$workspace/smb.conf
parsed=$workspace/parsed.conf
diagnostic=$workspace/testparm.log
trap 'rm -f -- "$original" "$base" "$candidate" "$parsed" "$diagnostic"; rmdir -- "$workspace"' EXIT
cp -p -- "$smb_conf" "$original"

# Retirer uniquement le bloc géré par ce script.
awk '
    $0 == "# BEGIN PARTAGES MANTA" { if (inside || seen++) exit 2; inside=1; next }
    $0 == "# END PARTAGES MANTA" { if (!inside) exit 2; inside=0; next }
    !inside { print }
    END { if (inside) exit 2 }
' "$original" > "$base" || die 'Bloc Manta existant incomplet ou dupliqué.'
if ! testparm -s "$base" > "$parsed" 2> "$diagnostic"; then
    cat -- "$diagnostic" >&2
    die 'Configuration Samba existante invalide.'
fi
if grep -Eiq '^[[:space:]]*\[manta-(documents|sauvegardes)\][[:space:]]*$' "$parsed"; then
    die 'Un partage Manta est déjà défini hors du bloc géré.'
fi
grep -Fxq 'Server role: ROLE_STANDALONE' "$diagnostic" ||
    die 'Cette installation avec comptes locaux Samba nécessite un serveur autonome.'
if awk '
    /^\[/ { global=(tolower($0) == "[global]") }
    global && /^[[:space:]]*hosts (allow|deny)[[:space:]]*=/ { found=1 }
    END { exit !found }
' "$parsed"; then
    die 'Une restriction réseau existe dans [global]. Vérifier sa compatibilité avant de configurer les accès par partage.'
fi

cp -p -- "$original" "$candidate"
write_share() {
    local name=$1 directory=$2 read_only=$3
    printf '[%s]\n    path = %s\n' "$name" "$directory"
    printf '    guest ok = yes\n    guest only = yes\n    force user = %s\n' "$guest_user"
    printf '    valid users =\n    invalid users =\n    admin users =\n    read list =\n    write list =\n'
    printf '    read only = %s\n    inherit acls = yes\n' "$read_only"
    printf '    hosts allow = %s\n    hosts deny = ALL\n' "${networks[*]}"
}
{
    cat -- "$base"
    printf '# BEGIN PARTAGES MANTA\n'
    printf '[global]\n    map to guest = Bad User\n\n'
    write_share manta-documents "$docs_dir" no
    printf '\n'
    write_share manta-sauvegardes "$backup_dir" "$backup_read_only"
    printf '# END PARTAGES MANTA\n'
} > "$candidate"
testparm -s "$candidate" >/dev/null || die 'La nouvelle configuration Samba est invalide.'

share_group=manta-partages
backup_group=manta-lecteurs
if ! id "$guest_user" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin -- "$guest_user"
fi
(( $(id -u "$guest_user") != 0 )) || die "$guest_user ne peut pas être un compte privilégié."
[[ $(getent passwd "$guest_user" | cut -d: -f7) == /usr/sbin/nologin ]] ||
    die "$guest_user doit être un compte local réservé au service."
for group in "$share_group" "$backup_group"; do
    if ! getent group "$group" >/dev/null; then groupadd --system "$group"; fi
done
gpasswd -M "$guest_user" "$share_group"
gpasswd -M "$agent" "$backup_group"

check_data_dir
# Le répertoire parent doit être traversable. Les sous-dossiers restent
# privés et leurs accès sont attribués par les ACL ci-dessous.
(umask 022; mkdir -p -- "$data_dir")
mkdir -p -- "$docs_dir" "$backup_dir"
# Accorder les accès sur les données existantes et par défaut dans les nouveaux dossiers.
find "$docs_dir" -xdev -type d -exec setfacl -m "g:$share_group:rwx,d:g:$share_group:rwx" -- {} +
find "$docs_dir" -xdev -type f -exec setfacl -m "g:$share_group:rw" -- {} +
backup_dir_acl="u:$producer:rwx,g:$backup_group:rx,g:$share_group:$backup_dir_permissions,o::---"
find "$backup_dir" -xdev -type d -exec setfacl -m \
    "$backup_dir_acl" -- {} +
find "$backup_dir" -xdev -type d -exec setfacl -d -m "$backup_dir_acl" -- {} +
find "$backup_dir" -xdev -type f -exec setfacl -m \
    "u:$producer:rw,g:$backup_group:r,g:$share_group:$backup_file_permissions,o::---" -- {} +
runuser -u "$producer" -- test -w "$backup_dir" &&
    runuser -u "$producer" -- test -x "$backup_dir" ||
    die "$producer ne peut pas écrire dans $backup_dir. Vérifier les droits sur le dossier et ses parents."
if [[ -n $agent ]]; then
    runuser -u "$agent" -- test -r "$backup_dir" && runuser -u "$agent" -- test -x "$backup_dir" ||
        die "$agent ne peut pas lire $backup_dir. Vérifier les droits sur le dossier et ses parents."
fi
runuser -u "$guest_user" -- test -r "$docs_dir" &&
    runuser -u "$guest_user" -- test -w "$docs_dir" &&
    runuser -u "$guest_user" -- test -x "$docs_dir" ||
    die "Le compte invité ne peut pas accéder à $docs_dir. Vérifier les droits sur le dossier et ses parents."
runuser -u "$guest_user" -- test -r "$backup_dir" &&
    runuser -u "$guest_user" -- test -x "$backup_dir" ||
    die "Le compte invité ne peut pas lire $backup_dir. Vérifier les droits sur le dossier et ses parents."
if [[ $backup_read_only == no ]]; then
    runuser -u "$guest_user" -- test -w "$backup_dir" ||
        die "Le compte invité ne peut pas écrire dans $backup_dir. Vérifier les droits sur le dossier et ses parents."
fi

backup=$(mktemp /var/backups/smb.conf.manta.XXXXXXXX)
cat -- "$original" > "$backup"
cmp -s -- "$original" "$smb_conf" || die 'La configuration Samba a été modifiée pendant l’installation.'
if ! cmp -s -- "$smb_conf" "$candidate"; then
    mv -T -- "$candidate" "$smb_conf"
fi
if ! systemctl enable --now smbd || ! systemctl reload smbd; then
    cp -p -- "$smb_conf" "$candidate"
    cat -- "$backup" > "$candidate"
    mv -T -- "$candidate" "$smb_conf"
    systemctl reload smbd || true
    die "Configuration Samba précédente restaurée depuis $backup."
fi

server=$(hostname -s)
printf '\nPartage des PDF : %s\n' "\\\\$server\\manta-documents"
printf 'Partage des sauvegardes : %s\n' "\\\\$server\\manta-sauvegardes"
if [[ -n $agent ]]; then printf 'Chemin de l’agent local : %s\n' "$backup_dir"; fi
printf 'Copie de la configuration Samba précédente : %s\n' "$backup"
printf 'Après la première sauvegarde HFSQL, vérifier la lecture des fichiers avec le compte de l’agent.\n'
