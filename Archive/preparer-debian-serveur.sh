#!/usr/bin/env bash
# Étape 2 : paramétrage du serveur Debian 13 sous Proxmox.
set -euo pipefail
umask 077

usage() {
    cat <<'USAGE'
Usage : sudo bash preparer-debian-serveur.sh [--interactive]
        sudo bash preparer-debian-serveur.sh --hostname NOM --ip IPv4 --mask MASQUE
        --gateway IPv4 [--interface ens18] [--admin admin] [--dns IPv4]

Exécuter d'abord preparer-debian-depots.sh pour installer les paquets.
Le masque accepte 255.255.254.0 ou /23. Le DNS est optionnel.
Exécuter en root. La configuration réseau prend effet au prochain démarrage.
USAGE
}

die() {
    printf 'Erreur : %s\n' "$*" >&2
    exit 1
}

ipv4_number() {
    local part total=0
    local -a octets
    [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$1"
    for part in "${octets[@]}"; do
        [[ $part == 0 || $part != 0* ]] || return 1
        (( 10#$part <= 255 )) || return 1
        total=$(( (total << 8) | 10#$part ))
    done
    printf '%s\n' "$total"
}

ask_value() {
    local variable=$1 prompt=$2 default=$3 answer
    if [[ -n $default ]]; then prompt="$prompt [$default]"; fi
    IFS= read -r -p "$prompt : " answer || die 'Saisie interrompue.'
    printf -v "$variable" '%s' "${answer:-$default}"
}

machine='' interface=ens18 address='' mask='' gateway='' admin=admin dns=''
interactive=0
if (( $# == 0 )); then
    interactive=1
elif [[ $1 == --interactive ]]; then
    (( $# == 1 )) || die "L'option --interactive s'utilise seule."
    interactive=1
    shift
fi
while (( $# )); do
    case $1 in
        --help|-h) usage; exit 0 ;;
        --hostname|--interface|--ip|--mask|--gateway|--admin|--dns) ;;
        *) die "Option inconnue : $1" ;;
    esac
    (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "Valeur manquante pour $1."
    case $1 in
        --hostname) machine=$2 ;;
        --interface) interface=$2 ;;
        --ip) address=$2 ;;
        --mask) mask=$2 ;;
        --gateway) gateway=$2 ;;
        --admin) admin=$2 ;;
        --dns) dns=$2 ;;
    esac
    shift 2
done

(( EUID == 0 )) || die 'Lancer le script en root depuis la console Proxmox.'
# Une session root ouverte avec su peut hériter du PATH d’un utilisateur standard.
export PATH="/usr/sbin:/sbin:/usr/bin:/bin${PATH:+:$PATH}"
source /etc/os-release
[[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]] || die 'Debian 13 est requis.'
command -v ifquery >/dev/null || die "ifquery introuvable. Vérifier le paquet ifupdown ou exécuter preparer-debian-depots.sh."

if (( interactive )); then
    [[ -t 0 ]] || die "Ouvrir une console interactive ou fournir les options de paramétrage."
    current_name=$(hostname -s)
    default_interface=$(ip -4 route show default | awk 'NR == 1 {
        for (i = 1; i < NF; i++) if ($i == "dev") print $(i+1)
    }')
    default_admin=${SUDO_USER:-admin}
    if [[ $default_admin == root ]]; then default_admin=admin; fi

    ask_value machine 'Nom court du serveur' "${current_name,,}"
    ask_value interface 'Interface réseau' "${default_interface:-ens18}"
    [[ $interface =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ && $interface != lo && -d /sys/class/net/$interface ]] ||
        die "Interface introuvable ou invalide : $interface."

    current_cidr=$(ip -o -4 addr show dev "$interface" scope global | awk 'NR == 1 {print $4}')
    default_mask=${current_cidr#*/}
    default_gateway=$(ip -4 route show default dev "$interface" | awk '$2 == "via" && !found {
        print $3
        found=1
    }')
    ask_value address 'Adresse IPv4 statique à attribuer' ''
    ask_value mask 'Masque ou préfixe IPv4' "$default_mask"
    ask_value gateway 'Passerelle IPv4' "$default_gateway"
    ask_value dns 'DNS IPv4 (Entrée pour conserver le DNS actuel)' ''
    ask_value admin 'Compte administrateur' "$default_admin"
fi
[[ $machine =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die 'Nom de machine court invalide.'
[[ $admin =~ ^[a-z_][a-z0-9_-]{0,30}$ && $admin != root ]] || die 'Nom de compte admin invalide.'
local_uid=$(awk -F: -v user="$admin" '$1 == user { print $3; exit }' /etc/passwd)
if [[ -n $local_uid ]]; then
    uid_min=$(awk '$1 == "UID_MIN" { print $2; exit }' /etc/login.defs)
    (( local_uid >= ${uid_min:-1000} )) || die "Le compte $admin est un compte système."
elif getent passwd "$admin" >/dev/null; then
    die "Le compte $admin existe déjà en dehors de la base locale."
else
    [[ -t 0 ]] || die 'Une console interactive est nécessaire pour le mot de passe admin.'
fi
[[ $interface =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ && $interface != lo && -d /sys/class/net/$interface ]] ||
    die "Interface introuvable ou invalide : $interface."
ip_number=$(ipv4_number "$address") || die 'Adresse IPv4 invalide.'
gateway_number=$(ipv4_number "$gateway") || die 'Passerelle IPv4 invalide.'
if [[ $mask =~ ^/?([1-9]|[12][0-9]|30)$ ]]; then
    prefix=${BASH_REMATCH[1]}
    mask_number=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
else
    mask_number=$(ipv4_number "$mask") || die 'Masque IPv4 invalide.'
    for (( prefix=1; prefix<=30; prefix++ )); do
        (( mask_number != ((0xffffffff << (32 - prefix)) & 0xffffffff) )) || break
    done
    (( prefix <= 30 )) || die 'Utiliser un masque contigu de /1 à /30.'
fi
network=$(( ip_number & mask_number ))
broadcast=$(( network | (0xffffffff ^ mask_number) ))
(( ip_number != gateway_number && ip_number > network && ip_number < broadcast &&
   gateway_number > network && gateway_number < broadcast )) ||
    die 'Adresse et passerelle doivent être deux adresses utilisables du même sous-réseau.'
resolv_head=''
if [[ -n $dns ]]; then
    ipv4_number "$dns" >/dev/null || die 'DNS IPv4 invalide.'
    [[ -f /etc/resolv.conf && ! -L /etc/resolv.conf ]] ||
        die '/etc/resolv.conf est géré autrement. Relancer sans --dns et configurer le DNS selon son gestionnaire.'
    if grep -q '^# Generated by dhcpcd' /etc/resolv.conf || command -v dhcpcd >/dev/null; then
        resolv_head=/etc/resolv.conf.head
        [[ ! -L $resolv_head && ( ! -e $resolv_head || -f $resolv_head ) ]] ||
            die "En-tête DNS non standard : $resolv_head."
    fi
fi

primary=/etc/network/interfaces
[[ -f $primary && ! -L $primary ]] || die "Fichier ifupdown standard introuvable : $primary."
inputs=("$primary")
shopt -s nullglob
while read -r directive path extra; do
    [[ -z $extra ]] || die "Directive réseau non prise en charge : $directive $path $extra."
    case "$directive $path" in
        'source /etc/network/interfaces.d/*'|'source interfaces.d/*')
            for file in /etc/network/interfaces.d/*; do
                [[ ! -d $file ]] || continue
                inputs+=("$file")
            done
            ;;
        'source-directory /etc/network/interfaces.d'|'source-directory interfaces.d')
            for file in /etc/network/interfaces.d/*; do
                [[ ! -d $file && ${file##*/} =~ ^[A-Za-z0-9_-]+$ ]] || continue
                inputs+=("$file")
            done
            ;;
        *) die "Inclusion réseau non prise en charge : $directive $path." ;;
    esac
done < <(awk '$1 == "source" || $1 == "source-directory" { print }' "$primary")
shopt -u nullglob

network_file=$primary
definitions=0
activation=0
for file in "${inputs[@]}"; do
    [[ -f $file && ! -L $file ]] || die "Configuration réseau non standard : $file."
    if [[ $file != "$primary" ]] && grep -Eq '^[[:space:]]*source(-directory)?[[:space:]]' "$file"; then
        die "Inclusion réseau imbriquée : $file."
    fi
    read -r count starts < <(awk -v dev="$interface" '
        $1 == "iface" && $2 == dev && $3 == "inet" { count++ }
        $1 == "auto" || $1 == "allow-auto" || $1 == "allow-hotplug" {
            for (i = 2; i <= NF; i++) if ($i == dev) starts++
        }
        END { print count+0, starts+0 }
    ' "$file")
    if (( count )); then network_file=$file; fi
    definitions=$((definitions + count))
    activation=$((activation + starts))
done
(( definitions <= 1 )) || die "Plusieurs définitions IPv4 pour $interface."
if (( definitions )) && ! awk -v dev="$interface" '
    $1 == "iface" && $2 == dev && $3 == "inet" && ($4 == "dhcp" || $4 == "static") { found=1 }
    END { exit !found }
' "$network_file"; then
    die "La méthode IPv4 existante pour $interface est différente de DHCP ou statique."
fi

work=$(mktemp -d)
stage=''
trap '[[ -z $stage ]] || rm -f -- "$stage"; rm -f -- "$work"/*; rmdir -- "$work"' EXIT

awk -v dev="$interface" -v cidr="$address/$prefix" -v gw="$gateway" \
    -v dns="$dns" -v activation="$activation" '
    function static_ipv4() {
        print "iface " dev " inet static"
        print "    address " cidr
        print "    gateway " gw
        if (dns != "") print "    dns-nameservers " dns
    }
    $1 == "iface" || $1 == "mapping" || $1 == "auto" || $1 ~ /^allow-/ ||
    $1 == "source" || $1 == "source-directory" || $1 == "rename" ||
    $1 == "no-auto-down" || $1 == "no-scripts" { target=0 }
    $1 == "iface" && $2 == dev && $3 == "inet" {
        static_ipv4(); target=1; found=1; next
    }
    target && ($1 ~ /^(address|netmask|gateway|broadcast|network)$/ ||
               (dns != "" && $1 == "dns-nameservers")) { next }
    { print }
    END {
        if (!activation) { print ""; print "auto " dev }
        if (!found) { print ""; static_ipv4() }
    }
' "$network_file" > "$work/network"

printf '%s\n' "$machine" > "$work/hostname"
if ! read -r old_machine < /etc/hostname; then old_machine=$(hostname -s); fi
awk -v host="$machine" -v old="$old_machine" '
    $1 == "127.0.1.1" && !found {
        printf "127.0.1.1\t%s", host
        start = ($2 == old || $2 == host || index($2, old ".") == 1) ? 3 : 2
        for (i = start; i <= NF; i++) if ($i != host) printf " %s", $i
        printf "\n"; found=1; next
    }
    { print }
    END { if (!found) print "127.0.1.1\t" host }
' /etc/hosts > "$work/hosts"
if [[ -n $dns ]]; then
    dns_marker='# DNS géré par preparer-debian-serveur.sh'
    awk -v dns="$dns" -v marker="$dns_marker" '
        $1 != "nameserver" && $0 != marker { print }
        END { print "nameserver " dns }
    ' /etc/resolv.conf > "$work/resolv"
    if [[ -n $resolv_head ]]; then
        head_input=/dev/null
        if [[ -f $resolv_head ]]; then head_input=$resolv_head; fi
        awk -v dns="$dns" -v marker="$dns_marker" '
            BEGIN { print marker; print "nameserver " dns }
            $0 == marker { managed=1; next }
            managed { managed=0; if ($1 == "nameserver") next }
            $1 == "nameserver" && $2 == dns { next }
            { print }
        ' "$head_input" > "$work/resolv-head"
    fi
fi

cat > "$work/infos-serveur" <<'INFO'
#!/bin/sh
set -eu
if [ "$#" -gt 0 ]; then
    addresses=$(ip -o -4 addr show dev "$1" scope global | awk '{print $4}')
    gateways=$(ip -4 route show default dev "$1" | awk '$2=="via" {print $3}')
else
    addresses=$(ip -o -4 addr show scope global | awk '{print $4}')
    gateways=$(ip -4 route show default | awk '$2=="via" {print $3}')
fi
printf 'Nom de la machine : %s\n' "$(hostname)"
printf 'Adresse IPv4      : %s\n' "$(printf '%s' "${addresses:-aucune}" | paste -sd ' ' -)"
printf 'Passerelle IPv4   : %s\n' "$(printf '%s' "${gateways:-aucune}" | paste -sd ' ' -)"
INFO
cat > "$work/connexion" <<PROFILE
case \$- in
    *i*) [ ! -t 1 ] || /usr/local/bin/infos-serveur '$interface' || true ;;
esac
PROFILE

bashrc=/etc/bash.bashrc
[[ -f $bashrc && ! -L $bashrc ]] || die "Fichier Bash système non standard : $bashrc."
color_start='# BEGIN preparer-debian-serveur.sh : couleurs Bash'
color_end='# END preparer-debian-serveur.sh : couleurs Bash'
awk -v start="$color_start" -v end="$color_end" '
    $0 == start { if (managed) exit 1; managed=1; next }
    $0 == end { if (!managed) exit 1; managed=0; next }
    !managed { print }
    END { if (managed) exit 1 }
' "$bashrc" > "$work/bashrc" || die 'Bloc des couleurs Bash incomplet dans /etc/bash.bashrc.'
printf '%s\n' "$color_start" >> "$work/bashrc"
cat >> "$work/bashrc" <<'BASH_COLORS'
if [[ $- == *i* && -t 2 && -z ${NO_COLOR:-} ]] &&
   /usr/bin/tput setaf 1 >/dev/null 2>&1; then
    if ! alias ls >/dev/null 2>&1; then
        alias ls='ls --color=auto'
    fi

    if ! declare -F __promox_color_prompt >/dev/null; then
        __promox_color_prompt() {
            local status=$? prompt=$PS1 title='' color=32
            local debian_title="\[\e]0;${debian_chroot:+($debian_chroot)}\u@\h: \w\a\]"
            if [[ $prompt == "$debian_title"* ]]; then
                title=$debian_title
                prompt=${prompt#"$debian_title"}
            fi

            case "$prompt" in
                '\u@\h:\w\$ '|'${debian_chroot:+($debian_chroot)}\u@\h:\w\$ ')
                    if (( EUID == 0 )); then color=31; fi
                    PS1=$title'${debian_chroot:+($debian_chroot)}\[\e[1;'"$color"'m\]\u@\h\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ '
                    ;;
            esac
            return "$status"
        }
        # L'invite personnelle peut être définie après le fichier Bash système.
        PROMPT_COMMAND+=(__promox_color_prompt)
    fi
fi
BASH_COLORS
printf '%s\n' "$color_end" >> "$work/bashrc"
bash -n "$work/bashrc" || die 'Syntaxe invalide dans le fichier Bash système préparé.'

save_file() {
    local input=$1 target=$2 mode=$3
    [[ ! -L $target ]] || die "Fichier cible symbolique : $target."
    if [[ -f $target ]] && cmp -s -- "$input" "$target"; then return 0; fi
    stage=$(mktemp "$(dirname -- "$target")/.debian-serveur-base.XXXXXX")
    if [[ -f $target ]]; then
        cp -a --parents -- "$target" "$backup_dir"
        cp -p -- "$target" "$stage"
        cat -- "$input" > "$stage"
    else
        install -m "$mode" -- "$input" "$stage"
    fi
    mv -fT -- "$stage" "$target"
    stage=''
}

for file in "${inputs[@]}"; do
    input=$file
    if [[ $file == "$network_file" ]]; then input=$work/network; fi
    awk '$1 != "source" && $1 != "source-directory" { print }' "$input"
    printf '\n'
done > "$work/ifquery"
ifquery -i "$work/ifquery" "$interface" >/dev/null || die 'Validation de la future configuration réseau échouée.'

if (( interactive )); then
    printf '\nNom : %s | Interface : %s | IPv4 : %s/%s | Passerelle : %s\n' \
        "$machine" "$interface" "$address" "$prefix" "$gateway"
    printf 'DNS : %s | Compte sudo : %s\n' "${dns:-conservé}" "$admin"
    IFS= read -r -p 'Enregistrer ces paramètres ? [o/N] ' confirmation ||
        die 'Saisie interrompue.'
    case "${confirmation,,}" in
        o|oui|y|yes) ;;
        *) printf '%s\n' 'Paramétrage annulé.'; exit 0 ;;
    esac
fi

backup_dir=$(mktemp -d /var/backups/debian-serveur-base.XXXXXX)
if [[ -z $local_uid ]]; then
    adduser --comment 'Administration du serveur' "$admin"
fi
usermod -aG sudo "$admin"


save_file "$work/hostname" /etc/hostname 0644
save_file "$work/hosts" /etc/hosts 0644
save_file "$work/network" "$network_file" 0644
if [[ -n $resolv_head ]]; then save_file "$work/resolv-head" "$resolv_head" 0644; fi
if [[ -n $dns ]]; then save_file "$work/resolv" /etc/resolv.conf 0644; fi
save_file "$work/infos-serveur" /usr/local/bin/infos-serveur 0755
save_file "$work/connexion" /etc/profile.d/90-serveur-info.sh 0644
save_file "$work/bashrc" "$bashrc" 0644
chmod 0755 /usr/local/bin/infos-serveur

printf '\nConfiguration enregistrée dans %s.\n' "$network_file"
printf 'Nom : %s | Interface : %s | IPv4 : %s/%s | Passerelle : %s\n' \
    "$machine" "$interface" "$address" "$prefix" "$gateway"
printf 'Compte sudo : %s\nSauvegardes : %s\n' "$admin" "$backup_dir"
printf 'Appliquer le nom et le réseau au redémarrage depuis la console Proxmox.\n'
