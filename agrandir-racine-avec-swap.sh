#!/usr/bin/env bash
# Agrandir une racine ext4 et recréer son swap à la fin d'un disque MBR.
set -euo pipefail
export LC_ALL=C
export PATH="/usr/sbin:/sbin:/usr/bin:/bin:$PATH"
umask 077

die() { printf 'Arrêt : %s\n' "$*" >&2; exit 1; }

apply=0
if [[ ${1:-} == --appliquer ]]; then apply=1; shift; fi
(( $# == 1 )) || die "Usage : sudo bash $0 [--appliquer] /dev/sda"
disk=$1
(( EUID == 0 )) || die 'Exécuter avec sudo.'
[[ $disk =~ ^/dev/([sv]d[a-z]+|nvme[0-9]+n[0-9]+)$ && -b $disk ]] ||
    die 'Indiquer un disque entier, par exemple /dev/sda.'
[[ $(blockdev --getss "$disk") == 512 ]] || die 'Secteurs logiques de 512 octets requis.'

original=$(sfdisk --dump "$disk")
grep -Fxq 'label: dos' <<< "$original" || die 'Table MBR (DOS) requise.'
sectors=$(blockdev --getsz "$disk")
(( sectors <= 4294967296 )) || die 'Capacité hors de la plage MBR.'
root='' swap='' extended='' last=0
line_pattern='^(/dev/[^[:space:]]+)[[:space:]]*:[[:space:]]*start=[[:space:]]*([0-9]+),[[:space:]]*size=[[:space:]]*([0-9]+),[[:space:]]*type=([[:xdigit:]]+)(,.*)?$'
declare -A starts=() sizes=()
while IFS= read -r line; do
    [[ $line == /dev/* ]] || continue
    [[ $line =~ $line_pattern ]] || die "Entrée sfdisk inattendue : $line"
    node=${BASH_REMATCH[1]} start=${BASH_REMATCH[2]} size=${BASH_REMATCH[3]}
    case ${BASH_REMATCH[4],,} in
        83) [[ -z $root ]] || die 'Plusieurs partitions Linux.'; root=$node ;;
        82) [[ -z $swap ]] || die 'Plusieurs partitions de swap.'; swap=$node ;;
        5|f|85) [[ -z $extended ]] || die 'Plusieurs partitions étendues.'; extended=$node ;;
        *) die "Partition supplémentaire : $node." ;;
    esac
    starts[$node]=$start sizes[$node]=$size
    end=$(( start + size ))
    if (( end > last )); then last=$end; fi
done <<< "$original"
[[ -n $root && -n $swap ]] || die 'Une partition Linux et une partition de swap sont requises.'
root_end=$(( starts[$root] + sizes[$root] ))
swap_end=$(( starts[$swap] + sizes[$swap] ))
(( root_end <= starts[$swap] && last <= sectors )) || die 'Disposition inattendue.'
if [[ -n $extended ]]; then
    (( root_end <= starts[$extended] && starts[$extended] < starts[$swap] &&
       swap_end <= starts[$extended] + sizes[$extended] )) ||
        die 'La partition étendue doit contenir seulement le swap.'
fi
[[ $(blkid -p -s TYPE -o value "$root") == ext4 ]] || die 'Système de fichiers ext4 requis.'
[[ $(blkid -p -s TYPE -o value "$swap") == swap ]] || die 'Signature de swap absente.'
swap_uuid=$(blkid -p -s UUID -o value "$swap")
[[ $swap_uuid =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] ||
    die 'UUID de swap invalide.'

# La racine peut occuper l'espace jusqu'à la première partition qui la suit.
next_partition=${extended:-$swap}
swap_shift=$(( (sectors - last) / 2048 * 2048 ))
root_size=$(( starts[$next_partition] + swap_shift - starts[$root] ))
(( root_size > sizes[$root] )) || { printf '%s\n' 'Aucun espace supplémentaire à intégrer.'; exit 0; }
proposal=$(
    while IFS= read -r line; do
        if [[ $line =~ $line_pattern ]]; then
            node=${BASH_REMATCH[1]}
            start=${BASH_REMATCH[2]} size=${BASH_REMATCH[3]}
            if [[ $node == "$root" ]]; then size=$root_size; else start=$(( start + swap_shift )); fi
            printf '%s : start=%s, size=%s, type=%s%s\n' "$node" "$start" "$size" \
                "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}"
        else
            printf '%s\n' "$line"
        fi
    done <<< "$original"
)
printf 'Disque %s : %s Mio\n' "$disk" "$(( sectors / 2048 ))"
printf 'Racine %s : %s → %s Mio\n' "$root" "$(( sizes[$root] / 2048 ))" "$(( root_size / 2048 ))"
printf 'Swap %s : %s Mio en fin de disque, UUID %s\n' "$swap" "$(( sizes[$swap] / 2048 ))" "$swap_uuid"
printf '\nTable proposée\n%s\n' "$proposal"
(( apply )) || exit 0

exec 9>/run/agrandir-racine-avec-swap.lock
flock -n 9 || die 'Une opération est déjà en cours.'
offline() {
    local devices swaps node kind mounted seen=0
    devices=$(lsblk --list --noheadings --paths --raw -o NAME,TYPE,MOUNTPOINTS "$disk")
    swaps=$(swapon --show=NAME --noheadings --raw)
    while read -r node kind mounted; do
        [[ -z $mounted ]] || die "$node est monté. Démarrer depuis un ISO de secours."
        if [[ $node == "$disk" && $kind == disk ]]; then continue; fi
        [[ $kind == part && -v 'starts[$node]' ]] || die "Périphérique inattendu : $node."
        if grep -Fxq -- "$node" <<< "$swaps"; then die "$node est utilisé comme swap."; fi
        seen=$(( seen + 1 ))
    done <<< "$devices"
    (( seen == ${#starts[@]} )) || die 'La table et les partitions détectées diffèrent.'
}
offline
flags=(--lock --wipe never --wipe-partitions never)
sfdisk "${flags[@]}" --no-act "$disk" <<< "$proposal"
[[ -t 0 ]] || die 'Console interactive requise.'
read -r -p "Sauvegarde Proxmox vérifiée ? Taper $disk pour appliquer : " confirm
[[ $confirm == "$disk" ]] || die 'Opération annulée.'

backup=$(mktemp -d /tmp/agrandir-racine.XXXXXXXX)
printf '%s\n' "$original" > "$backup/partitions.sfdisk"
printf 'Copie de la table dans la session de secours : %s\n' "$backup"
mount_dir=$(mktemp -d /run/agrandir-racine.XXXXXXXX)
cleanup() {
    if mountpoint -q "$mount_dir"; then umount "$mount_dir" || return; fi
    rmdir "$mount_dir"
}
trap cleanup EXIT

check=0
e2fsck -pf "$root" || check=$?
(( check <= 1 )) || die 'e2fsck demande une intervention. La table est intacte.'
mount -t ext4 -o ro,noload "$root" "$mount_dir"
fstab=$mount_dir/etc/fstab
[[ -f $fstab && ! -L $fstab ]] || die '/etc/fstab est absent ou inhabituel.'
cp -a -- "$fstab" "$backup/fstab"
found_root=0
while read -r source target filesystem _; do
    [[ $source != \#* && $target == / && $filesystem == ext4 ]] || continue
    if [[ $source == *=* ]]; then source=$(findfs "$source"); fi
    [[ $(readlink -f -- "$source") == "$root" ]] || die 'Le fstab pointe vers une autre racine.'
    found_root=1
done < "$backup/fstab"
(( found_root )) || die 'Montage racine ext4 introuvable dans fstab.'
if (( swap_shift > 0 )); then
    swap_label=$(blkid -p -s LABEL -o value "$swap" || true)
    {
        while IFS= read -r line || [[ -n $line ]]; do
            read -r source target filesystem _ <<< "$line"
            if [[ $source != \#* && $filesystem == swap ]]; then
                if [[ $source == /swapfile ]]; then
                    printf '# Remplacé par la partition de swap : %s\n' "$line"
                    continue
                fi
                if [[ $source == *=* ]]; then source=$(findfs "$source"); fi
                if [[ $(readlink -f -- "$source") == "$swap" ]]; then
                    printf '# Remplacé par la partition de swap : %s\n' "$line"
                    continue
                fi
            fi
            printf '%s\n' "$line"
        done < "$backup/fstab"
        printf 'UUID=%s none swap sw 0 0\n' "$swap_uuid"
    } > "$backup/fstab.nouveau"
fi
umount "$mount_dir"

offline
[[ $(sfdisk --dump "$disk") == "$original" ]] || die 'La table a changé depuis la simulation.'
sfdisk "${flags[@]}" "$disk" <<< "$proposal"
udevadm settle
actual=$(sfdisk --dump "$disk")
normalize() { sed -E 's/[[:blank:]]+//g' ; }
[[ $(normalize <<< "$actual") == "$(normalize <<< "$proposal")" ]] ||
    die 'La table relue diffère. Rester dans la session de secours.'
for node in "$root" "$swap"; do
    expected_start=${starts[$node]} expected_size=${sizes[$node]}
    if [[ $node == "$root" ]]; then expected_size=$root_size
    else expected_start=$(( expected_start + swap_shift ))
    fi
    [[ $(blockdev --getsz "$node") == "$expected_size" &&
       $(<"/sys/class/block/${node##*/}/start") == "$expected_start" ]] ||
        die "Le noyau ne voit pas la nouvelle géométrie de $node. Rester dans la session de secours."
done
if (( swap_shift > 0 )); then
    swap_args=(-U "$swap_uuid")
    if [[ -n $swap_label ]]; then swap_args+=(-L "$swap_label"); fi
    mkswap "${swap_args[@]}" "$swap"
fi
resize2fs "$root"

if (( swap_shift > 0 )); then
    mount -t ext4 "$root" "$mount_dir"
    cmp -s "$backup/fstab" "$fstab" || die 'fstab a changé pendant l’intervention.'
    replacement=$(mktemp "$mount_dir/etc/.fstab.XXXXXXXX")
    cp -p -- "$fstab" "$replacement"
    cat "$backup/fstab.nouveau" > "$replacement"
    mv -T -- "$replacement" "$fstab"
    umount "$mount_dir"
fi
lsblk -o NAME,SIZE,FSTYPE "$disk"
printf '%s\n' 'Terminé. Sous Debian, vérifier df -hT / et sudo swapon --show.'
