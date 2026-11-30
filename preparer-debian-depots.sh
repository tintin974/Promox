#!/usr/bin/env bash
# Étape 1 : dépôts, prérequis et installation des paquets sur Debian 13.
set -euo pipefail
umask 077

die() {
    printf 'Erreur : %s\n' "$*" >&2
    exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    printf 'Usage : sudo bash preparer-debian-depots.sh\n'
    exit 0
fi
(( $# == 0 )) || die 'Ce script ne prend aucun argument.'
(( EUID == 0 )) || die 'Lancer ce script en root.'
source /etc/os-release
[[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]] || die 'Debian 13 est requis.'

work=$(mktemp -d)
stage=''
trap '[[ -z $stage ]] || rm -f -- "$stage"; rm -f -- "$work"/*; rmdir -- "$work"' EXIT

backup_dir=$(mktemp -d /var/backups/debian-serveur-depots.XXXXXX)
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

# Détecter les entrées APT dans les deux formats pris en charge par Debian.
shopt -s nullglob
apt_sources=(/etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources)
shopt -u nullglob

for file in "${apt_sources[@]}"; do
    [[ -f $file ]] || continue
    case "$file" in
        *.list)
            sed -E '/^[[:blank:]]*deb(-src)?[[:blank:]]+(\[[^]]*\][[:blank:]]+)?cdrom:/I s/^/# /' \
                "$file" > "$work/apt-source"
            ;;
        *.sources)
            # Les strophes DVD seules sont désactivées avec le champ Enabled.
            awk '
                function write_stanza(    i, uris, uri_field, enabled, disabled, dvd, other) {
                    uri_field=0
                    for (i=1; i<=count; i++) {
                        if (lines[i] ~ /^[[:blank:]]*#/) continue
                        if (lines[i] ~ /^[[:blank:]]/) {
                            if (uri_field) uris=uris " " lines[i]
                            continue
                        }
                        uri_field=(tolower(lines[i]) ~ /^uris:/)
                        if (uri_field) uris=substr(lines[i], index(lines[i], ":")+1)
                        if (tolower(lines[i]) ~ /^enabled:/) {
                            enabled=i
                            disabled=(tolower(lines[i]) ~ /^enabled:[[:blank:]]*no[[:blank:]]*$/)
                        }
                    }
                    dvd=(tolower(uris) ~ /(^|[[:blank:]])cdrom:/)
                    other=(tolower(uris) ~ /(^|[[:blank:]])(https?|ftp|file|copy|mirror[^:]*):/)
                    if (dvd && other && !disabled) { mixed=1; return }
                    if (dvd && !disabled && enabled) lines[enabled]="Enabled: no"
                    for (i=1; i<=count; i++) print lines[i]
                    if (dvd && !disabled && !enabled) print "Enabled: no"
                    count=0
                }
                /^[[:blank:]]*$/ { write_stanza(); if (mixed) exit 2; print; next }
                { lines[++count]=$0 }
                END { if (!mixed && count) write_stanza(); if (mixed) exit 2 }
            ' "$file" > "$work/apt-source" ||
                die "Impossible de traiter la source APT $file. Séparer une éventuelle entrée DVD des URI en ligne."
            ;;
    esac
    if ! cmp -s -- "$work/apt-source" "$file"; then
        save_file "$work/apt-source" "$file" 0644
        printf 'Dépôt DVD désactivé dans %s.\n' "$file"
    fi
done

# Demander à APT ses cibles actives, même avec des index encore vides.
targets=$(apt-get indextargets --no-release-info \
    --format '$(COMPONENT) $(RELEASE) $(REPO_URI)' 'Created-By: Packages') ||
    die 'Impossible de lire les dépôts APT. Vérifier les messages ci-dessus.'

if [[ $targets == *cdrom:* ]]; then
    die 'Une source DVD est encore active. Vérifier /etc/apt/sources.list et /etc/apt/sources.list.d/.'
fi

online_file=/etc/apt/sources.list.d/debian-serveur-online.sources
: > "$work/apt-online"
for suite in trixie trixie-updates trixie-security; do
    if awk -v suite="$suite" '
        $1 == "main" && $2 == suite &&
        $3 ~ /^https?:\/\/[^\/]+\/([^\/]+\/)*(debian|debian-security)\/?$/ { found=1 }
        END { exit !found }
    ' <<< "$targets"; then
        continue
    fi
    uri=http://deb.debian.org/debian
    if [[ $suite == trixie-security ]]; then uri=http://deb.debian.org/debian-security; fi
    cat >> "$work/apt-online" <<APT

Types: deb
URIs: $uri
Suites: $suite
Components: main non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
APT
    printf 'Dépôt Debian à ajouter : %s.\n' "$suite"
done
if [[ -s $work/apt-online ]]; then
    [[ -r /usr/share/keyrings/debian-archive-keyring.gpg ]] ||
        die 'Le trousseau officiel debian-archive-keyring est introuvable.'
    [[ ! -L $online_file ]] || die "Fichier cible symbolique : $online_file."
    if [[ -f $online_file ]]; then
        { cat -- "$online_file"; printf '\n'; cat -- "$work/apt-online"; } > "$work/apt-online-merged"
        save_file "$work/apt-online-merged" "$online_file" 0644
    else
        save_file "$work/apt-online" "$online_file" 0644
    fi
    printf 'Dépôts ajoutés dans %s.\n' "$online_file"
fi

apt-get update --error-on=any || die 'Échec de la mise à jour APT. Vérifier le réseau, le DNS et les dépôts affichés.'
apt-get install -y --no-install-recommends ca-certificates curl gnupg

if ! awk '
    $2 == "stable" && $3 ~ /^https?:\/\/download\.webmin\.com\/download\/(newkey\/)?repository\/?$/ { found=1 }
    END { exit !found }
' <<< "$targets"; then
    printf '%s\n' 'Configuration du dépôt stable officiel de Webmin.'
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --retry 3 --max-time 60 --output "$work/webmin-setup-repo.sh" \
        https://raw.githubusercontent.com/webmin/webmin/master/webmin-setup-repo.sh
    sh "$work/webmin-setup-repo.sh" --stable --force ||
        die 'Impossible de configurer le dépôt Webmin.'
    apt-get update --error-on=any ||
        die 'Échec de la mise à jour des index après la configuration du dépôt Webmin.'
fi

candidate=$(LC_ALL=C apt-cache policy webmin | awk '$1 == "Candidate:" {print $2; exit}')
[[ -n $candidate && $candidate != '(none)' ]] || die 'Aucun paquet Webmin disponible via APT.'
apt-get install -y --no-install-recommends sudo adduser git mc openssh-server iproute2 ifupdown
apt-get install -y --install-recommends webmin
printf 'Dépôts et paquets prêts.\n'
printf 'Sauvegardes des fichiers APT modifiés : %s\n' "$backup_dir"
