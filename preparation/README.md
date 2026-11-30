# Préparer une VM Debian 13

[Récupérer les scripts](../README.md#1-récupérer-le-dépôt-avant-de-lancer-les-scripts) puis ouvrir le dossier du dépôt dans la console de la **VM Debian**.

## 1. Préparer les dépôts et les paquets

```bash
sudo bash ./preparer-debian-depots.sh
```

Le script désactive les sources DVD, complète les dépôts Debian 13 si nécessaire et installe notamment `sudo`, `git`, `mc`, OpenSSH, `iproute2`, `ifupdown`, Fail2Ban et Webmin. Les fichiers modifiés sont sauvegardés. Il affiche le chemin de cette sauvegarde à la fin.

Avant APT, le script vérifie que `deb.debian.org` se résout. Si aucun DNS n’est configuré dans `/etc/resolv.conf`, il essaie la passerelle IPv4 déjà en service et conserve ce DNS seulement si la résolution réussit. Lorsque `dhcpcd` gère le fichier, le réglage validé est aussi enregistré dans `/etc/resolv.conf.head`. Pour indiquer le DNS directement, par exemple sur le LAN du projet :

```bash
sudo bash ./preparer-debian-depots.sh --dns 192.168.0.1
```

Le script active Fail2Ban et vérifie la règle `sshd` fournie par Debian 13. La préparation commune couvre SSH. Les services comme Manta HFSQL nécessitent une règle adaptée à leurs journaux.

## 2. Configurer la VM

```bash
sudo bash ./preparer-debian-serveur.sh --interactive
```

Renseigne le nom, l’interface (par défaut `ens18`), l’IPv4, le masque, la passerelle, le compte administrateur et, si nécessaire, le DNS. Sur le réseau du projet, le masque est `/23` (ou `255.255.254.0`) et la passerelle est `192.168.0.1`. Choisis une IP libre propre à la VM.

Si tu saisis un DNS, par exemple `192.168.0.1` sur le réseau du projet, le script écrit `dns-nameservers` dans le bloc IPv4 statique. Il applique aussi le DNS immédiatement. Sur les VM où `dhcpcd` gère le DNS, le script renseigne `/etc/resolv.conf.head` pour que le même DNS soit repris lors de la régénération du fichier.

Le script active aussi les couleurs de l’invite Debian et de `ls` pour les sessions Bash interactives sur un terminal compatible. Le réglage système s’applique aux comptes existants et futurs, y compris `root`. Les invites personnalisées sont conservées. Ouvre une nouvelle session pour voir le changement.

Depuis la console Proxmox, redémarre la VM après le succès de la configuration. Reconnecte-toi puis vérifie l’adresse et l’accès à Internet.

```bash
sudo reboot
```

```bash
infos-serveur
ip -4 route
getent hosts deb.debian.org
```

## Dépannage du téléchargement

Si `git` est introuvable, reviens aux [commandes de démarrage](../README.md#1-récupérer-le-dépôt-avant-de-lancer-les-scripts).

Si APT réclame le DVD avant que le dépôt soit téléchargé, repère les sources concernées.

```bash
grep -nRi 'cdrom:' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null
```

Dans un fichier `.list`, commente l’entrée `deb cdrom:`. Dans un fichier `.sources`, ajoute `Enabled: no` à la strophe dédiée au DVD. Conserve les sources réseau. Si aucune n’est présente, ajoute les sources réseau officielles, puis relance la mise à jour APT. [Configuration des sources pour Debian 13](https://www.debian.org/doc/manuals/debian-reference/ch02.fr.html#_debian_archive_basics)

Si le DNS empêche le premier clonage, transfère le ZIP depuis Windows par SSH, puis lance le script des dépôts. Si la résolution échoue encore, vérifie l’IP, la route par défaut et le DNS depuis la console Proxmox.
