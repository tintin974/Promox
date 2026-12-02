#!/usr/bin/env bash
# Gestion interactive des partages et des comptes locaux Samba sous Debian 13.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077

die() { printf 'Arrêt : %s\n' "$*" >&2; exit 1; }

if [[ ${1:-} == --help && $# == 1 ]]; then
    printf 'Usage : sudo bash %s [--graphique]\n' "$0"
    exit 0
fi
(( EUID == 0 )) || die 'Exécuter avec sudo.'
[[ -t 0 ]] || die 'Ouvrir un terminal interactif.'
. /etc/os-release
[[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]] || die 'Ce script cible Debian 13.'
[[ -d /run/systemd/system ]] || die 'Démarrer sur le système Debian avec systemd.'

smb_conf=/etc/samba/smb.conf
guest_user=manta-invite
share_group=manta-partages
script=${BASH_SOURCE[0]}
interface=texte
if [[ ${1:-} == --graphique ]]; then
    shift
    if command -v whiptail >/dev/null && [[ ${TERM:-dumb} != dumb ]] &&
        dimensions=$(stty size </dev/tty 2>/dev/null); then
        read -r rows cols <<< "$dimensions"
        if (( rows >= 20 && cols >= 72 )); then interface=graphique; fi
    fi
    if [[ $interface == texte ]]; then
        printf '%s\n' 'Mode texte. Le mode graphique nécessite whiptail et un terminal d’au moins 72 × 20.' >&2
    fi
fi

dialogue() {
    LC_ALL=C.UTF-8 whiptail --title 'Gestion Samba Manta' --output-fd 3 \
        "$@" 3>&1 >/dev/tty </dev/tty
}

ask() {
    local prompt=$1 default=${2:-} answer
    if [[ $interface == graphique ]]; then
        answer=$(dialogue --ok-button Valider --cancel-button Annuler \
            --inputbox "$prompt" 11 72 "$default") || return 130
    else
        if [[ -n $default ]]; then prompt="$prompt [$default]"; fi
        IFS= read -r -p "$prompt : " answer || die 'Saisie interrompue.'
    fi
    printf '%s' "${answer:-$default}"
}

confirm() {
    local question=$1 details=${2:-}
    if [[ $interface == graphique ]]; then
        if [[ -n $details ]]; then question+=$'\n\n'"$details"; fi
        dialogue --yes-button Oui --no-button Non --defaultno --yesno "$question" 17 72
    else
        if [[ -n $details ]]; then printf '\n%s\n' "$details"; fi
        [[ $(ask "$question (oui/non)" non) == oui ]]
    fi
}

choose() {
    local title=$1 choice
    shift
    if [[ $interface == graphique ]]; then
        choice=$(dialogue --ok-button Ouvrir --cancel-button Retour \
            --menu "$title" 19 72 8 "$@") || choice=0
        printf '%s' "$choice"
        return
    fi
    printf '\n%s\n' "$title" >&2
    while (( $# )); do
        printf '  %s. %s\n' "$1" "$2" >&2
        shift 2
    done
    ask 'Choix' 0
}

valid_account() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; }

valid_share_name() {
    [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_.\ -]{0,62}$ && $1 != *' ' ]] || return 1
    case ${1,,} in global|homes|printers) return 1 ;; esac
}

valid_network() {
    local network=$1 ip=${1%%/*} octet
    local -a octets
    [[ $ip =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    if [[ $network == */* ]]; then
        [[ ${network#*/} =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || return 1
    fi
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        (( octet <= 255 )) || return 1
    done
}

installed() {
    command -v smbd >/dev/null && command -v testparm >/dev/null &&
        command -v setfacl >/dev/null
}

install_samba() {
    confirm 'Installer ou démarrer Samba' || return 0
    if ! installed; then
        apt-get update
        apt-get install -y samba acl
    fi
    testparm -s "$smb_conf" >/dev/null
    systemctl enable --now smbd
    printf 'Samba est installé et démarré.\n'
}

cleanup() {
    local status=$?
    trap - EXIT
    if (( status != 0 && restore_acl )) && ! setfacl --restore="$workspace/acl"; then
        printf 'Restauration des ACL incomplète. Copie : %s/acl\n' "$workspace" >&2
        exit "$status"
    fi
    rm -f -- "$workspace"/{original,base,managed,parsed,diagnostic,shares,candidate,acl}
    rmdir -- "$workspace"
    exit "$status"
}

open_config() {
    installed || die 'Choisir d’abord l’installation de Samba dans le menu.'
    [[ -f $smb_conf && ! -L $smb_conf ]] || die "Configuration Samba inhabituelle : $smb_conf."
    workspace=$(mktemp -d /etc/samba/.manta.XXXXXXXX)
    restore_acl=0
    trap cleanup EXIT
    cp -p -- "$smb_conf" "$workspace/original"
    touch "$workspace/base" "$workspace/managed"
    awk -v base="$workspace/base" -v managed="$workspace/managed" '
        $0 == "# BEGIN PARTAGES MANTA" { if (inside || seen++) exit 2; inside=1; next }
        $0 == "# END PARTAGES MANTA" { if (!inside) exit 2; inside=0; next }
        { print > (inside ? managed : base) }
        END { if (inside) exit 2 }
    ' "$workspace/original" || die 'Bloc Manta existant incomplet ou dupliqué.'
    if ! testparm -s "$workspace/base" > "$workspace/parsed" 2> "$workspace/diagnostic"; then
        cat -- "$workspace/diagnostic" >&2
        die 'Configuration Samba existante invalide.'
    fi
    grep -Fxq 'Server role: ROLE_STANDALONE' "$workspace/diagnostic" ||
        die 'Ce menu de gestion utilise des comptes locaux Samba et nécessite un serveur autonome.'
}

# Lire ou retirer une section du bloc Manta, sans modifier les autres sections.
sections() {
    local mode=$1 name=${2:-} file=${3:-$workspace/managed}
    awk -v mode="$mode" -v target="$name" '
        /^[[:space:]]*\[[^]]+\][[:space:]]*$/ {
            section=$0
            sub(/^[[:space:]]*\[/, "", section)
            sub(/\][[:space:]]*$/, "", section)
            named=(tolower(section) == tolower(target))
            share=(tolower(section) != "global")
            if (mode == "names" && share) print section
        }
        mode == "one" && named { print }
        mode == "except" && share && !named { print }
    ' "$file"
}

field() {
    local key=$1
    awk -v key="$key" '
        index($0, "=") {
            name=substr($0, 1, index($0, "=")-1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
            if (tolower(name) != tolower(key)) next
            value=substr($0, index($0, "=")+1)
            sub(/^[[:space:]]+/, "", value)
            print value
            exit
        }
    '
}

list_shares() {
    local name data access kind found=0
    while IFS= read -r name; do
        data=$(sections one "$name")
        access='lecture-écriture'
        if [[ $(field 'read only' <<< "$data") == yes ]]; then access='lecture seule'; fi
        kind='comptes Samba'
        if [[ $(field 'guest ok' <<< "$data") == yes ]]; then kind='invité'; fi
        printf '  %s  →  %s  (%s, %s)\n' "$name" "$(field path <<< "$data")" "$kind" "$access"
        found=1
    done < <(sections names)
    if (( ! found )); then printf 'Aucun partage géré par ce script.\n'; fi
}

check_path() {
    local directory=$1 target=$1
    [[ $directory =~ ^(/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)+$ ]] ||
        die 'Indiquer un chemin absolu sans espace, par exemple /srv/manta.'
    [[ ! -L $directory && $(realpath -m -- "$directory") == "$directory" &&
       ( ! -e $directory || -d $directory ) ]] ||
        die "$directory doit être un répertoire sans lien symbolique dans le chemin."
    while [[ -n $target ]]; do
        [[ ! -e $target || -d $target ]] || die "$target doit être un répertoire."
        if findmnt --fstab --noheadings --mountpoint "$target" >/dev/null 2>&1 &&
            ! mountpoint -q -- "$target"; then
            die "Monter le volume déclaré dans /etc/fstab pour $target."
        fi
        target=${target%/*}
    done
}

samba_account() {
    local user=$1
    valid_account "$user" && [[ $user != root && $user != "$guest_user" ]] &&
        [[ $(id -u "$user" 2>/dev/null) =~ ^[1-9][0-9]*$ ]] &&
        [[ -n $(pdbedit -L -u "$user" 2>/dev/null) ]]
}

ask_local_account() {
    local prompt=$1 default=${2:-aucun} user
    user=$(ask "$prompt" "$default")
    if [[ $user == aucun ]]; then return 0; fi
    valid_account "$user" && [[ $user != "$guest_user" ]] && id "$user" >/dev/null 2>&1 ||
        die "Compte Linux non utilisable : $user."
    printf '%s' "$user"
}

prepare_permissions() {
    local sharing_dirs=rx sharing_files=r directory_acl file_acl old_user account
    if [[ $read_only == no ]]; then sharing_dirs=rwx; sharing_files=rw; fi
    if ! id "$guest_user" >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin -- "$guest_user"
    fi
    (( $(id -u "$guest_user") != 0 )) &&
        [[ $(getent passwd "$guest_user" | cut -d: -f7) == /usr/sbin/nologin ]] ||
        die "$guest_user doit être le compte local réservé au service."
    if ! getent group "$share_group" >/dev/null; then groupadd --system "$share_group"; fi
    usermod -aG "$share_group" -- "$guest_user"

    check_path "$directory"
    if findmnt -rn -o TARGET | awk -v prefix="$directory/" 'index($0,prefix)==1 { found=1 } END { exit !found }'; then
        die 'Un autre volume est monté sous le dossier partagé.'
    fi
    (umask 022; mkdir -p -m 0700 -- "$directory")
    getfacl -R -P -p -- "$directory" > "$workspace/acl"
    restore_acl=1

    if [[ $old_path == "$directory" ]]; then
        for old_user in "$old_writer" "$old_reader"; do
            [[ -n $old_user && $old_user != "$writer" && $old_user != "$reader" ]] || continue
            find "$directory" -xdev -type d -exec setfacl -x "u:$old_user,d:u:$old_user" -- {} +
            find "$directory" -xdev -type f -exec setfacl -x "u:$old_user" -- {} +
        done
    fi
    directory_acl="g:$share_group:$sharing_dirs,o::---"
    file_acl="g:$share_group:$sharing_files,o::---"
    if [[ -n $reader && $reader != "$writer" ]]; then
        directory_acl+=",u:$reader:rx"
        file_acl+=",u:$reader:r"
    fi
    if [[ -n $writer ]]; then
        directory_acl+=",u:$writer:rwx"
        file_acl+=",u:$writer:rw"
    fi
    find "$directory" -xdev -type d -exec setfacl -m "$directory_acl" -- {} +
    find "$directory" -xdev -type d -exec setfacl -d -m "$directory_acl" -- {} +
    find "$directory" -xdev -type f -exec setfacl -m "$file_acl" -- {} +
    for account in "$guest_user" "$reader" "$writer"; do
        [[ -n $account ]] || continue
        runuser -u "$account" -- test -r "$directory" &&
            runuser -u "$account" -- test -x "$directory" ||
            die "$account ne peut pas accéder à $directory. Vérifier les dossiers parents."
    done
    if [[ $read_only == no ]]; then
        runuser -u "$guest_user" -- test -w "$directory" || die "Samba ne peut pas écrire dans $directory."
    fi
    if [[ -n $writer ]]; then
        runuser -u "$writer" -- test -w "$directory" || die "$writer ne peut pas écrire dans $directory."
    fi
}

save_shares() {
    local apply_permissions=$1 backup
    cp -p -- "$workspace/original" "$workspace/candidate"
    {
        cat -- "$workspace/base"
        if [[ -s $workspace/shares ]]; then
            printf '# BEGIN PARTAGES MANTA\n'
            if grep -Eq '^[[:space:]]*guest ok = yes[[:space:]]*$' "$workspace/shares"; then
                printf '[global]\n    map to guest = Bad User\n\n'
            fi
            cat -- "$workspace/shares"
            printf '# END PARTAGES MANTA\n'
        fi
    } > "$workspace/candidate"
    testparm -s "$workspace/candidate" >/dev/null || die 'La nouvelle configuration Samba est invalide.'
    if [[ $apply_permissions == yes ]]; then prepare_permissions; fi
    cmp -s -- "$workspace/original" "$smb_conf" || die 'La configuration Samba a changé pendant l’opération.'
    backup=$(mktemp /var/backups/smb.conf.manta.XXXXXXXX)
    cat -- "$workspace/original" > "$backup"
    mv -T -- "$workspace/candidate" "$smb_conf"
    if systemctl is-active --quiet smbd && ! systemctl reload smbd; then
        mv -T -- "$workspace/original" "$smb_conf"
        systemctl reload smbd || true
        die "Configuration Samba précédente rétablie. Copie : $backup."
    fi
    restore_acl=0
    printf 'Configuration enregistrée. Copie précédente : %s\n' "$backup"
}

configure_share() {
    local profile=${1:-} old_name=${2:-} old_data='' default_name default_directory
    local name directory old_path old_writer old_reader writer reader
    local mode default_mode=invite access default_access=ecriture read_only guest users='' input network
    local other other_path match account summary
    local -a networks=() names=()

    case $profile in
        documents) default_name=manta-documents; default_directory=/srv/manta/documents ;;
        sauvegardes) default_name=manta-sauvegardes; default_directory=/srv/manta/sauvegardes ;;
        *) default_name=''; default_directory='' ;;
    esac
    if [[ -n $old_name ]]; then
        old_data=$(sections one "$old_name")
        default_name=$old_name
        if [[ $(field 'read only' <<< "$old_data") == yes ]]; then default_access=lecture; fi
        if [[ $(field 'guest ok' <<< "$old_data") != yes ]]; then default_mode=comptes; fi
    fi
    old_path=$(field path <<< "$old_data")
    old_writer=$(field '# manta-writer' <<< "$old_data")
    old_reader=$(field '# manta-reader' <<< "$old_data")

    name=$(ask 'Nom du partage visible sur le réseau' "$default_name")
    valid_share_name "$name" || die 'Nom invalide. Utiliser des lettres, chiffres, espaces, points, tirets ou soulignés.'
    match=$(sections one "$name")
    if [[ -n $match && ${name,,} != "${old_name,,}" ]] ||
        [[ -n $(sections one "$name" "$workspace/parsed") ]]; then
        die "Le nom $name est déjà utilisé par Samba."
    fi

    directory=$(ask 'Chemin complet du dossier à partager' "${old_path:-${default_directory:-/srv/manta/${name// /-}}}")
    directory=${directory%/}
    check_path "$directory"
    while IFS= read -r other; do
        other_path=$(sections one "$other" | field path)
        if [[ -n $other_path && ${other,,} == "${old_name,,}" ]]; then continue; fi
        if [[ -z $other_path ]]; then
            other_path=$(sections one "$other" "$workspace/parsed" | field path)
        fi
        [[ $other_path == /* ]] || continue
        if [[ $directory == "$other_path" || $directory == "$other_path/"* || $other_path == "$directory/"* ]]; then
            die "Ce dossier chevauche le partage $other ($other_path)."
        fi
    done < <(sections names; sections names '' "$workspace/parsed")

    mode=$(ask 'Accès au partage (invite ou comptes)' "$default_mode")
    case $mode in
        invite) guest=yes ;;
        comptes)
            guest=no
            input=$(ask 'Comptes Samba autorisés, séparés par des espaces' "$(field 'valid users' <<< "$old_data")")
            read -r -a names <<< "$input"
            (( ${#names[@]} > 0 )) || die 'Indiquer au moins un compte Samba.'
            for account in "${names[@]}"; do
                samba_account "$account" || die "Compte Samba inconnu ou réservé : $account."
            done
            users=${names[*]}
            ;;
        *) die 'Choisir invite ou comptes.' ;;
    esac
    access=$(ask 'Droits SMB (lecture ou ecriture)' "$default_access")
    case $access in
        lecture) read_only=yes ;;
        ecriture) read_only=no ;;
        *) die 'Choisir lecture ou ecriture.' ;;
    esac
    input=$(field 'hosts allow' <<< "$old_data")
    input=$(ask 'IPv4 ou réseaux CIDR autorisés, séparés par des espaces' "${input:-192.168.0.0/23}")
    read -r -a networks <<< "$input"
    (( ${#networks[@]} > 0 )) || die 'Indiquer au moins un réseau.'
    for network in "${networks[@]}"; do
        valid_network "$network" || die "Adresse réseau invalide : $network."
    done
    if awk '
        /^\[/ { global=(tolower($0) == "[global]") }
        global && /^[[:space:]]*hosts (allow|deny)[[:space:]]*=/ { found=1 }
        END { exit !found }
    ' "$workspace/parsed"; then
        die 'Une restriction réseau globale Samba est déjà présente. Vérifier sa compatibilité avant de configurer les accès par partage.'
    fi
    writer=$(ask_local_account 'Compte Linux local en écriture (ou aucun)' "${old_writer:-aucun}")
    reader=$(ask_local_account 'Compte Linux de l’agent local en lecture (ou aucun)' "${old_reader:-aucun}")

    summary=$(printf '%s → %s (%s, %s)\nRéseaux : %s\nLes droits seront appliqués aux fichiers présents.' \
        "$name" "$directory" "$mode" "$access" "${networks[*]}")
    if [[ -n $old_path && $old_path != "$directory" ]]; then
        summary+=$'\n'"Emplacement actuel des fichiers : $old_path"
    fi
    if [[ -n $old_name ]]; then summary+=$'\n''Les connexions au partage seront fermées.'; fi
    confirm 'Appliquer ce partage' "$summary" || return 0

    sections except "$old_name" > "$workspace/shares"
    {
        printf '[%s]\n    path = %s\n' "$name" "$directory"
        printf '    # manta-writer = %s\n    # manta-reader = %s\n' "$writer" "$reader"
        printf '    guest ok = %s\n    guest only = %s\n    force user = %s\n' "$guest" "$guest" "$guest_user"
        printf '    valid users = %s\n    invalid users =\n    admin users =\n    read list =\n    write list =\n' "$users"
        printf '    read only = %s\n    inherit acls = yes\n    wide links = no\n' "$read_only"
        printf '    hosts allow = %s\n    hosts deny = ALL\n\n' "${networks[*]}"
    } >> "$workspace/shares"
    save_shares yes
    if [[ -n $old_name ]]; then close_share "$old_name"; fi
    printf 'Adresse réseau : %s\n' "\\\\$(hostname -s)\\$name"
}

close_share() {
    if systemctl is-active --quiet smbd; then
        smbcontrol smbd close-share "$1" ||
            printf 'Impossible de fermer les connexions existantes à %s.\n' "$1" >&2
    fi
}

manage_existing_share() {
    local operation=$1 name data
    list_shares
    name=$(ask 'Nom du partage')
    valid_share_name "$name" || die 'Nom de partage invalide.'
    data=$(sections one "$name")
    [[ -n $data ]] || die "Partage géré introuvable : $name."
    name=$(printf '%s\n' "$data" | awk 'NR==1 { print substr($0,2,length($0)-2) }')
    if [[ $operation == edit ]]; then
        configure_share '' "$name"
        return
    fi
    confirm "Supprimer le partage réseau $name et fermer ses connexions" \
        "Dossier conservé sur le serveur : $(field path <<< "$data")." || return 0
    sections except "$name" > "$workspace/shares"
    save_shares no
    close_share "$name"
}

manage_account() {
    local operation=$1 user
    if [[ $operation == comptes-liste ]]; then
        pdbedit -L | cut -d: -f1
        return
    fi
    user=$(ask 'Nom du compte Samba')
    valid_account "$user" && [[ $user != root && $user != "$guest_user" ]] ||
        die 'Nom de compte invalide ou réservé.'
    if [[ $operation == comptes-ajout ]]; then
        if samba_account "$user"; then die "Le compte Samba $user existe déjà."; fi
        confirm "Créer le compte Samba $user" || return 0
        if ! id "$user" >/dev/null 2>&1; then
            useradd --no-create-home --shell /usr/sbin/nologin -- "$user"
        fi
        (( $(id -u "$user") != 0 )) || die 'Les comptes privilégiés ne sont pas autorisés.'
        smbpasswd -a "$user"
        return
    fi
    samba_account "$user" || die "Compte Samba introuvable : $user."
    case $operation in
        comptes-mdp) smbpasswd "$user" ;;
        comptes-activer) smbpasswd -e "$user" ;;
        comptes-desactiver)
            confirm "Désactiver le compte Samba $user" || return 0
            smbpasswd -d "$user"
            ;;
        comptes-supprimer)
            confirm "Supprimer le compte Samba $user et conserver son compte Linux" || return 0
            smbpasswd -x "$user"
            ;;
    esac
}

run_action() {
    local status=0
    local -a arguments=()
    if [[ $interface == graphique ]]; then arguments+=(--graphique); fi
    bash "$script" "${arguments[@]}" --action "$@" || status=$?
    if (( status != 0 && status != 130 )); then printf 'Retour au menu.\n' >&2; fi
    if [[ $interface == graphique ]] && (( status != 130 )); then
        IFS= read -r -p 'Entrée pour revenir au menu… ' _ || true
    fi
}

if [[ ${1:-} == --action ]]; then
    (( $# >= 2 && $# <= 3 )) || die 'Action invalide.'
    action=$2
    exec 9>/run/configurer-partages-manta.lock
    flock -n 9 || die 'Une action de gestion Samba est déjà en cours.'
    if [[ $action == install ]]; then install_samba; exit 0; fi
    open_config
    case $action in
        list) list_shares ;;
        create) configure_share "${3:-}" ;;
        edit|remove) manage_existing_share "$action" ;;
        comptes-liste|comptes-ajout|comptes-mdp|comptes-activer|comptes-desactiver|comptes-supprimer)
            manage_account "$action" ;;
        *) die 'Action invalide.' ;;
    esac
    exit 0
fi
(( $# == 0 )) || die "Usage : sudo bash $0"

accounts_menu() {
    local choice
    while true; do
        choice=$(choose 'Comptes Samba' \
            1 Lister 2 Ajouter 3 'Changer un mot de passe' 4 Activer \
            5 Désactiver 6 Supprimer 0 Retour)
        case $choice in
            1) run_action comptes-liste ;;
            2) run_action comptes-ajout ;;
            3) run_action comptes-mdp ;;
            4) run_action comptes-activer ;;
            5) run_action comptes-desactiver ;;
            6) run_action comptes-supprimer ;;
            0) return ;;
            *) printf 'Choix invalide.\n' ;;
        esac
    done
}

while true; do
    choice=$(choose 'Gestion des partages Manta' \
        1 'Installer ou démarrer Samba' 2 'Lister les partages gérés' \
        3 'Créer un partage' 4 'Modifier un partage' 5 'Supprimer un partage' \
        6 'Gérer les comptes Samba' 0 Quitter)
    case $choice in
        1)
            run_action install
            if systemctl is-active --quiet smbd && confirm 'Configurer les deux partages Manta maintenant'; then
                run_action create documents
                run_action create sauvegardes
            fi
            ;;
        2) run_action list ;;
        3) run_action create ;;
        4) run_action edit ;;
        5) run_action remove ;;
        6) accounts_menu ;;
        0) exit 0 ;;
        *) printf 'Choix invalide.\n' ;;
    esac
done
