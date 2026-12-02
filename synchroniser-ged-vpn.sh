#!/usr/bin/env bash
# Synchroniser le contenu de /home/partage/GED via un tunnel OpenVPN dédié.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077

usage() {
    printf 'Usage : sudo %s [--appliquer] [PROFIL_OVPN [CLE_SSH]]\n' "$0"
    printf '%s\n' 'Sans --appliquer, une simulation rsync est effectuée.'
}

die() { printf 'Arrêt : %s\n' "$*" >&2; exit 1; }

if [[ ${1:-} == --help ]]; then usage; exit 0; fi
apply=0
if [[ ${1:-} == --appliquer ]]; then apply=1; shift; fi
(( $# <= 2 )) || { usage >&2; exit 2; }
(( EUID == 0 )) || die 'Exécuter le script avec sudo.'

source=/home/partage/GED
profile=${1:-/etc/openvpn/client/tintin-Backup202612.ovpn}
receiver=192.168.1.232
destination="sync-manta@$receiver:./"
device=tun-ged
sender=${SUDO_USER:-root}
sender_entry=$(getent passwd "$sender") || die "Compte local introuvable : $sender."
IFS=: read -r _ _ sender_uid _ _ sender_home _ <<< "$sender_entry"
key=${2:-$sender_home/.ssh/manta-documents}

for command in openvpn rsync ssh ip flock runuser; do
    command -v "$command" >/dev/null || die "Commande requise absente : $command."
done
[[ -f $profile && ! -L $profile ]] || die "Profil OpenVPN introuvable ou non ordinaire : $profile."
profile=$(realpath -e -- "$profile")
read -r owner mode < <(stat -c '%u %a' -- "$profile")
[[ $owner == 0 && $mode == 600 ]] || die "Le profil doit appartenir à root et être en mode 600 : $profile."
runuser -u "$sender" -- test -d "$source" &&
    runuser -u "$sender" -- test -r "$source" &&
    runuser -u "$sender" -- test -x "$source" ||
    die "$sender ne peut pas lire $source."
[[ $key =~ ^/[a-zA-Z0-9_./-]+$ ]] || die 'Indiquer un chemin absolu de clé SSH sans espace.'
runuser -u "$sender" -- test -f "$key" && runuser -u "$sender" -- test -r "$key" ||
    die "$sender ne peut pas lire la clé SSH $key."

exec 9>/run/synchroniser-ged-vpn.lock
flock -n 9 || die 'Une synchronisation GED est déjà en cours.'
if ip link show dev "$device" >/dev/null 2>&1; then
    die "L’interface $device existe déjà. Vérifier la connexion OpenVPN en cours."
fi

workdir=$(mktemp -d /run/synchroniser-ged-vpn.XXXXXXXX)
log=$workdir/openvpn.log
vpn_pid=''
route_added=0
cleanup() {
    local status=$?
    trap - EXIT
    if (( route_added )); then
        ip -4 route del "$receiver/32" dev "$device" 2>/dev/null || true
    fi
    if [[ -n $vpn_pid ]]; then
        kill "$vpn_pid" 2>/dev/null || true
        wait "$vpn_pid" 2>/dev/null || true
    fi
    rm -f -- "$log"
    rmdir -- "$workdir"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

vpn_error() {
    if [[ -s $log ]]; then tail -n 20 -- "$log" >&2; fi
    die "$*"
}

printf 'Connexion VPN avec %s…\n' "${profile##*/}"
# Le script ajoute uniquement la route du récepteur, sans reprendre les routes du profil.
openvpn --cd "$(dirname -- "$profile")" --config "$profile" \
    --dev "$device" --dev-type tun --route-nopull --route-noexec \
    --auth-nocache --log "$log" --verb 3 </dev/null 9>&- &
vpn_pid=$!

deadline=$(( SECONDS + 60 ))
until [[ -f $log ]] && grep -Fq 'Initialization Sequence Completed' "$log"; do
    kill -0 "$vpn_pid" 2>/dev/null || vpn_error 'Le processus OpenVPN s’est arrêté.'
    (( SECONDS < deadline )) || vpn_error 'Le tunnel VPN ne s’est pas établi en 60 secondes.'
    sleep 1
done
kill -0 "$vpn_pid" 2>/dev/null || vpn_error 'Le tunnel VPN s’est interrompu.'

ip -4 route add "$receiver/32" dev "$device" ||
    die "Impossible d’ajouter la route VPN vers $receiver. Vérifier les routes existantes."
route_added=1
route=$(ip -4 -o route get "$receiver" uid "$sender_uid") ||
    die "Aucune route sélectionnée vers $receiver."
vpn_ip=$(awk -v expected="$device" '
    {
        for (i=1; i<NF; i++) {
            if ($i=="dev") device=$(i+1)
            if ($i=="src") source=$(i+1)
        }
    }
    END {
        if (device!=expected || source=="") exit 1
        print source
    }
' <<< "$route") || die "Le trafic vers $receiver ne passe pas par $device."
printf 'Tunnel actif. Destination : %s via %s.\n' "$receiver" "$device"

ssh_command="ssh -F /dev/null -p 22 -b $vpn_ip -i $key -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes"
ssh_command+=' -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no'
if [[ ! -t 0 ]]; then ssh_command+=' -o BatchMode=yes'; fi
ssh_command+=' -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -S none'
# Les profils VPN peuvent contenir des clés privées.
rsync_options=(--recursive --times --omit-dir-times --itemize-changes --timeout=120
    --exclude='*.[oO][vV][pP][nN]')
if (( ! apply )); then
    rsync_options+=(--dry-run)
    printf 'Simulation : aucun fichier ne sera copié.\n'
fi

# La clé SSH du compte appelant est utilisée, et les deux dossiers sont comparés
# sans propager les suppressions.
runuser -u "$sender" -- rsync "${rsync_options[@]}" -e "$ssh_command" -- "$source/" "$destination"
if (( apply )); then
    printf 'Synchronisation terminée. Fermeture du tunnel.\n'
else
    printf 'Simulation terminée. Fermeture du tunnel.\n'
fi
