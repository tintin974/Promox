# Scripts Debian 13 pour Proxmox

## 1. Récupérer le dépôt avant de lancer les scripts

### Depuis Debian avec Git

Depuis la console Proxmox de la VM, connecte-toi avec le compte créé lors de l’installation de Debian. Ces commandes installent Git et téléchargent les scripts.

```bash
sudo apt-get update --error-on=any && sudo apt-get install -y git ca-certificates && git --version
```

Quand Git affiche sa version, récupère la branche `main`.

```bash
mkdir -p "$HOME/scripts" &&
    git clone --branch main --single-branch https://github.com/tintin974/Promox.git "$HOME/scripts/Promox" &&
    cd "$HOME/scripts/Promox"
```

Si `sudo` est introuvable et que le compte root est activé, lance `su -`, puis `apt-get update --error-on=any && apt-get install -y sudo git ca-certificates` et `exit`. Si ton compte ne dispose toujours pas de sudo, exécute ensuite les scripts depuis la console root, sans le préfixe `sudo`. Effectue le clonage avec ton compte habituel.

Si APT réclame le DVD ou échoue sur le DNS, consulte le [dépannage du téléchargement](preparation/README.md#dépannage-du-téléchargement). Si le dépôt est déjà cloné, utilise `git -C "$HOME/scripts/Promox" pull --ff-only` pour le mettre à jour.

### Depuis Windows avec PowerShell

Télécharge l’archive dans **Téléchargements**. Le transfert suppose qu’un serveur SSH est déjà actif sur la VM. Dans l’exemple, `admin@192.168.1.150` désigne la VM OpenVPN. Adapte le compte et l’IP à la VM visée. [Télécharger Promox-main.zip](https://github.com/tintin974/Promox/archive/refs/heads/main.zip)

```powershell
scp "$env:USERPROFILE\Downloads\Promox-main.zip" admin@192.168.1.150:~/
```

Sur Debian, extrais l’archive. Si `unzip` est introuvable, installe-le d’abord avec `sudo apt-get update && sudo apt-get install -y unzip`.

```bash
mkdir -p "$HOME/scripts"
unzip -n "$HOME/Promox-main.zip" -d "$HOME/scripts"
cd "$HOME/scripts/Promox-main"
```

Après l’extraction, le script `preparer-debian-depots.sh` installe aussi Git. Pour mettre à jour une copie téléchargée en ZIP, extrais la nouvelle archive dans un nouveau dossier. L’option `-n` préserve les fichiers déjà présents.

## 2. Préparer Debian et installer le service

| Étape | Script ou procédure | Guide |
|---|---|---|
| Préparer les dépôts et installer les paquets de base | [`preparer-debian-depots.sh`](preparer-debian-depots.sh) | [Préparation Debian](preparation/README.md) |
| Configurer le nom, l’IPv4 et le compte d’administration | [`preparer-debian-serveur.sh`](preparer-debian-serveur.sh) | [Préparation Debian](preparation/README.md) |
| Enchaîner les étapes sur une VM | Choisir le guide du service après le redémarrage de Debian | [Ordre d’installation](installation/README.md) |
| Installer et gérer OpenVPN | [`openvpn-profils.sh`](openvpn/openvpn-profils.sh), avec choix de la durée des certificats | [OpenVPN](openvpn/README.md) |
| Accéder à Webmin depuis le réseau local | Installation du paquet par le script de préparation des dépôts | [Webmin](webmin/README.md) |
| Installer EGroupware sur sa VM | Procédure manuelle via le dépôt EGroupware | [EGroupware](egroupware/README.md) |
