# EGroupware sur Debian 13

Exécute cette procédure sur la **VM EGroupware** après la [préparation Debian](../preparation/README.md). Pour une VM où EGroupware fonctionne déjà, vérifie le dépôt APT existant avant d’en ajouter un.

## Installer EGroupware Community Edition

Sur une installation neuve, ajoute le dépôt EGroupware pour Debian 13 et sa clé dédiée. Le paquet `egroupware-docker` installe le déploiement EGroupware en conteneurs. [Procédure officielle EGroupware](https://github.com/EGroupware/egroupware/wiki/Installation-using-egroupware-docker-RPM-DEB-package)

```bash
(
    set -euo pipefail
    egw_repo='https://download.opensuse.org/repositories/server:/eGroupWare/Debian_13'
    egw_key=$(mktemp)
    trap 'rm -f -- "$egw_key"' EXIT
    curl -fsSL "$egw_repo/Release.key" -o "$egw_key"
    sudo install -D -o root -g root -m 0644 "$egw_key" /etc/apt/keyrings/egroupware.asc
    printf 'deb [signed-by=/etc/apt/keyrings/egroupware.asc] %s/ /\n' "$egw_repo" |
        sudo tee /etc/apt/sources.list.d/egroupware.list >/dev/null
    sudo apt-get update --error-on=any
    sudo apt-get install egroupware-docker
)
```

## Vérifier l’installation

```bash
sudo docker ps
sudo docker logs --tail 50 egroupware
```

Depuis le LAN, ouvre `http://IP_DE_LA_VM/egroupware/` ou l’URL HTTPS si le déploiement redirige déjà le trafic. L’installateur indique les accès initiaux. Ils sont aussi disponibles localement dans `/var/lib/egroupware/egroupware-docker-install.log`. Ce fichier contient des identifiants et doit rester privé.

Pour un accès public, configure le DNS et un certificat HTTPS pour le nom retenu, puis vérifie la page de connexion depuis l’extérieur. Un retour HTTP 502 peut indiquer que le conteneur applicatif n’est pas prêt. Vérifie les journaux d’`egroupware` et d’`egroupware-nginx`.
