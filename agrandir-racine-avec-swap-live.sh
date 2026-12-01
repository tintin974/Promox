#!/usr/bin/env bash
# Agrandir à chaud une racine ext4 après migration du swap MBR en fin de disque.
set -euo pipefail
export LC_ALL=C
export PATH="/usr/sbin:/sbin:/usr/bin:/bin:$PATH"
umask 077

die() { printf 'Arrêt : %s\n' "$*" >&2; exit 1; }
dry=1
if [[ ${1:-} == --appliquer ]]; then dry=0; shift; fi
(( $# == 1 && EUID == 0 )) || die "Usage : sudo bash $0 [--appliquer] /dev/sda"
disk=$1
[[ $disk =~ ^/dev/[sv]d[a-z]+$ && -b $disk ]] || die 'Indiquer un disque entier /dev/sdX ou /dev/vdX.'
root=${disk}1
extended=${disk}2
new_swap=${disk}3
old_swap=${disk}5
[[ $(findmnt -nro FSTYPE --mountpoint /) == ext4 &&
   $(readlink -f "$(findmnt -nro SOURCE --mountpoint /)") == "$root" ]] ||
    die "$root doit être la racine ext4 montée."
[[ $(blockdev --getss "$disk") == 512 ]] || die 'Secteurs logiques de 512 octets requis.'

state=/var/backups/agrandir-live-${disk##*/}
if (( ! dry )); then
    command -v growpart >/dev/null || die 'Installer cloud-guest-utils, puis relancer.'
    exec 9>/run/agrandir-racine-avec-swap-live.lock
    flock -n 9 || die 'Une opération est déjà en cours.'
fi
dump() { sfdisk --dump "$disk"; }
canonical() { sed -E 's/[[:blank:]]+//g; /^$/d' | sort; }
same() { [[ $(canonical <<< "$1") == "$(canonical <<< "$2")" ]]; }

# Lire une entrée de la table exportée sans dépendre de l'affichage de lsblk.
entry() {
    awk -v node="$1" '$1 == node {
        gsub(/[[:space:]]/, ""); sub(/^.*:/, ""); print
    }' <<< "$2"
}
layout=$(dump)
original=$layout
if [[ -e $state ]]; then
    [[ -d $state && ! -L $state && -f $state/partitions.sfdisk && -f $state/swap.uuid ]] ||
        die "Sauvegarde locale incomplète dans $state."
    original=$(<"$state/partitions.sfdisk")
fi
grep -Fxq 'label: dos' <<< "$original" || die 'Table MBR (DOS) requise.'
[[ $(grep -c '^/dev/' <<< "$original") == 3 ]] ||
    die 'Disposition prise en charge : racine 1, partition étendue 2 et swap logique 5.'
root_entry=$(entry "$root" "$original")
extended_entry=$(entry "$extended" "$original")
swap_entry=$(entry "$old_swap" "$original")
[[ $root_entry =~ ^start=([0-9]+),size=([0-9]+),type=83(,bootable)?$ ]] || die 'Partition racine 1 inattendue.'
root_start=${BASH_REMATCH[1]} root_size=${BASH_REMATCH[2]}
[[ $extended_entry =~ ^start=([0-9]+),size=([0-9]+),type=(5|f|85)$ ]] || die 'Partition étendue 2 inattendue.'
extended_start=${BASH_REMATCH[1]} extended_size=${BASH_REMATCH[2]}
[[ $swap_entry =~ ^start=([0-9]+),size=([0-9]+),type=82$ ]] || die 'Partition de swap 5 inattendue.'
swap_start=${BASH_REMATCH[1]} swap_size=${BASH_REMATCH[2]}
sectors=$(blockdev --getsz "$disk")
new_start=$(( (sectors - swap_size) / 2048 * 2048 ))
(( sectors <= 4294967296 && root_start + root_size <= extended_start &&
   extended_start < swap_start && swap_start + swap_size <= extended_start + extended_size &&
   new_start >= extended_start + extended_size && new_start > root_start + root_size )) ||
    die 'Pas assez d’espace libre en fin de disque pour le nouveau swap, ou géométrie inattendue.'

new_entry="start=$new_start,size=$swap_size,type=82"
with_swap=$(printf '%s\n%s : %s\n' "$original" "$new_swap" "$new_entry")
without_old=$(awk -v ext="$extended" -v swap="$old_swap" '$1 != ext && $1 != swap' <<< "$with_swap")
if same "$layout" "$original"; then
    stage=initial
elif [[ -d $state ]] && same "$layout" "$with_swap"; then
    stage=migration
elif [[ -d $state ]] && same "$layout" "$without_old"; then
    stage=croissance
else
    current_root=$(entry "$root" "$layout")
    if [[ -d $state && $current_root =~ ^start=([0-9]+),size=([0-9]+),type=83(,bootable)?$ ]]; then
        start=${BASH_REMATCH[1]} size=${BASH_REMATCH[2]}
        current_with_original_root=$(awk -v dev="$root" -v saved="$root_entry" '
            $1 == dev { print dev " : " saved; next } { print }
        ' <<< "$layout")
        (( start == root_start && size > root_size && start + size <= new_start )) &&
            same "$current_with_original_root" "$without_old" || die 'Table différente des étapes prévues.'
        stage=ext4
    else
        die 'Table différente des étapes prévues.'
    fi
fi
printf 'Disque %s, étape %s\nRacine %s : jusqu’à %s Mio\nSwap %s : %s Mio à partir du secteur %s\n' \
    "$disk" "$stage" "$root" "$(( (new_start - root_start) / 2048 ))" \
    "$new_swap" "$(( swap_size / 2048 ))" "$new_start"
(( ! dry )) || exit 0

[[ -t 0 ]] || die 'Console interactive requise.'
read -r -p "Sauvegarde Proxmox vérifiée ? Taper $disk pour appliquer : " confirmation
[[ $confirmation == "$disk" ]] || die 'Opération annulée.'
[[ -f /etc/fstab && ! -L /etc/fstab ]] || die '/etc/fstab doit être un fichier ordinaire.'
same "$(dump)" "$layout" || die 'La table a changé depuis la préparation.'
if [[ ! -d $state ]]; then
    [[ $(blkid -p -s TYPE -o value "$old_swap") == swap ]] || die 'Signature de l’ancien swap absente.'
    old_uuid=$(blkid -p -s UUID -o value "$old_swap")
    [[ -n $old_uuid ]] || die 'UUID de l’ancien swap absent.'
    prepared=$(mktemp -d "$state.XXXXXXXX")
    printf '%s\n' "$original" > "$prepared/partitions.sfdisk"
    printf '%s\n' "$old_uuid" > "$prepared/swap.uuid"
    cp -a -- /etc/fstab "$prepared/fstab"
    mv -T -- "$prepared" "$state"
fi
old_uuid=$(<"$state/swap.uuid")
printf 'Sauvegardes locales dans %s\n' "$state"

kernel_matches() {
    local node=$1 expected_start=$2 expected_size=$3 sys
    sys=/sys/class/block/${node##*/}
    [[ -r $sys/start && -r $sys/size && $(<"$sys/start") == "$expected_start" &&
       $(<"$sys/size") == "$expected_size" ]]
}
retry_boot() {
    printf '%s\n' 'Redémarrer normalement Debian, puis relancer ce script avec --appliquer.' >&2
    exit 1
}
write_table() {
    local before=$1 after=$2
    local -a flags=(--lock --no-reread --no-tell-kernel --wipe never --wipe-partitions never)
    same "$(dump)" "$before" || die 'La table a changé pendant l’intervention.'
    sfdisk "${flags[@]}" --no-act "$disk" <<< "$after"
    sfdisk "${flags[@]}" "$disk" <<< "$after"
    same "$(dump)" "$after" || die 'La table relue diffère. Vérifier avant de poursuivre.'
}
swap_on() { swapon --noheadings --raw --show=NAME | grep -Fx -- "$1" >/dev/null; }

if [[ $stage == initial ]]; then
    # Ajouter le swap dans l'espace libre sans modifier les partitions utilisées.
    write_table "$original" "$with_swap"
    stage=migration
fi
if ! kernel_matches "$new_swap" "$new_start" "$swap_size"; then
    partx --add --nr 3 "$disk" || retry_boot
    udevadm settle
fi
kernel_matches "$new_swap" "$new_start" "$swap_size" || retry_boot

# Employer un UUID distinct pour éviter toute ambiguïté pendant la transition.
if [[ ! -f $state/nouveau-swap.uuid ]]; then
    cat /proc/sys/kernel/random/uuid > "$state/nouveau-swap.uuid.tmp"
    mv -T -- "$state/nouveau-swap.uuid.tmp" "$state/nouveau-swap.uuid"
fi
uuid=$(<"$state/nouveau-swap.uuid")
[[ $uuid =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] || die 'UUID de migration invalide.'
signature=$(blkid -p -s TYPE -o value "$new_swap") || {
    code=$?
    (( code == 2 )) || die "Lecture de la signature de $new_swap échouée."
    signature=''
}
if [[ -z $signature ]]; then
    mkswap -U "$uuid" "$new_swap"
else
    [[ $signature == swap && $(blkid -p -s UUID -o value "$new_swap") == "$uuid" ]] ||
        die "Signature inattendue sur $new_swap."
fi
if ! swap_on "$new_swap"; then swapon "$new_swap"; fi
swap_on "$new_swap" || die 'Le nouveau swap est inactif.'

temp=$(mktemp /etc/.fstab.XXXXXXXX)
trap 'rm -f -- "$temp"' EXIT
cp -p -- /etc/fstab "$temp"
awk -v old="$old_swap" -v new="$new_swap" -v old_id="UUID=$old_uuid" -v new_id="UUID=$uuid" '
    $1 !~ /^#/ && $3 == "swap" {
        if ($1 == old || $1 == old_id || $1 == "/swapfile") {
            print "# Remplace par la partition de swap : " $0; next
        }
        if ($1 == new || $1 == new_id) {
            if (++found != 1) exit 2
            print new_id " none swap sw 0 0"; next
        }
        printf "Entree swap non reconnue dans fstab : %s\n", $1 > "/dev/stderr"; exit 2
    }
    { print }
    END { if (!found) print new_id " none swap sw 0 0" }
' /etc/fstab > "$temp"
if ! cmp -s /etc/fstab "$temp"; then mv -T -- "$temp" /etc/fstab; fi

if [[ $stage == migration ]]; then
    if swap_on "$old_swap"; then swapoff "$old_swap"; fi
    if swap_on "$old_swap"; then die "Ancien swap encore actif : $old_swap."; fi
    for node in "$old_swap" "$extended"; do
        [[ -z $(lsblk --nodeps --noheadings --raw --output MOUNTPOINT "$node") ]] ||
            die "$node est monté."
        [[ -z $(ls -A "/sys/class/block/${node##*/}/holders") ]] || die "$node est encore utilisé."
    done
    write_table "$with_swap" "$without_old"
    stage=croissance
fi
for number in 5 2; do
    if [[ -e /sys/class/block/${disk##*/}$number ]]; then
        partx --delete --nr "$number" "$disk" || retry_boot
    fi
done
if [[ $stage == croissance ]]; then
    growpart "$disk" 1 || retry_boot
fi
grown=$(entry "$root" "$(dump)")
[[ $grown =~ ^start=([0-9]+),size=([0-9]+),type=83(,bootable)?$ ]] || die 'Racine inattendue après growpart.'
start=${BASH_REMATCH[1]} size=${BASH_REMATCH[2]}
(( start == root_start && size > root_size && start + size <= new_start )) ||
    die 'Géométrie finale inattendue.'
if ! kernel_matches "$root" "$start" "$size"; then partx --update --nr 1 "$disk" || retry_boot; fi
kernel_matches "$root" "$start" "$size" || retry_boot
resize2fs "$root"
if swap_on /swapfile; then swapoff /swapfile; fi
df -hT /
swapon --show
