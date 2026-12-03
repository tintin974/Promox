# Scripts Debian 13 pour Proxmox

Ce dépôt couvre la préparation du Master Debian, le paramétrage des clones, la gestion d’OpenVPN et de Samba, et l’envoi de la GED par VPN et SSH.

## Récupérer et mettre à jour le dépôt

```bash
mkdir -p "$HOME/scripts"
git clone https://github.com/tintin974/Promox.git "$HOME/scripts/Promox"
cd "$HOME/scripts/Promox"
```

Pour une copie existante sur `main`, lancez [mettre-a-jour-promox.sh](mettre-a-jour-promox.sh) avec le compte propriétaire du dépôt, sans `sudo`. Le script exécute `git pull --no-rebase --ff-only origin main`. En cas de modifications locales bloquantes, examinez `git status --short` et `git diff`.

## Scripts actifs

| Script | Machine | Fonction |
| --- | --- | --- |
| [preparer-debian-master.sh](preparer-debian-master.sh) | VM destinée à devenir le Master | Configure les dépôts, les outils de base, SSH, Fail2Ban, Webmin, le compte administrateur et le dépôt Git. |
| [parametrer-debian-serveur.sh](parametrer-debian-serveur.sh) | Clone du Master, depuis la console Proxmox | Configure le nom et le réseau IPv4 du clone. |
| [agrandir-racine-avec-swap-live.sh](agrandir-racine-avec-swap-live.sh) | VM Debian dont le disque virtuel a été agrandi | Migre le swap puis agrandit la partition racine ext4. |
| [openvpn.sh](openvpn.sh) | VM OpenVPN | Installe OpenVPN et gère les clients, les profils, les envois SMTP et la règle Fail2Ban. |
| [configurer-partages-manta.sh](configurer-partages-manta.sh) | Serveur Debian qui héberge les partages | Installe Samba et gère les partages et les comptes locaux Samba. |
| [preparer-reception-ged.sh](preparer-reception-ged.sh) | Récepteur GED `hfsql` | Prépare SSH, le compte `sync-manta`, les droits et la clé autorisée. |
| [activer-routage-vpn-ged.sh](activer-routage-vpn-ged.sh) | VM OpenVPN | Applique les règles de transfert et de NAT vers SSH sur le récepteur GED. |
| [synchroniser-ged-vpn.sh](synchroniser-ged-vpn.sh) | Serveur principal qui héberge la GED source | Ouvre le VPN, lance `rsync` via SSH et ferme le tunnel à la fin. |
| [mettre-a-jour-promox.sh](mettre-a-jour-promox.sh) | Machine sur laquelle le dépôt est cloné | Met à jour `main` par avance rapide. |

## Préparer le Master et configurer un clone

Sur le **Master Debian 13**, lancez `sudo ./preparer-debian-master.sh`. Le script vérifie APT et le DNS, installe les paquets de base et Webmin, active SSH et Fail2Ban, prépare les dépôts fournisseurs et propose de créer un administrateur. Il clone ou actualise le dépôt dans `~/scripts/Promox` pour le compte sélectionné. Les fichiers de configuration modifiés sont sauvegardés dans `/var/backups/debian-master.*`.

Sur le **clone**, lancez `sudo ./parametrer-debian-serveur.sh` depuis la console Proxmox. Le script utilise `ifupdown` et demande le nom de la machine, l’interface, l’adresse IPv4, le masque ou préfixe, la passerelle et le DNS. Il affiche les paramètres avant confirmation et sauvegarde les fichiers modifiés dans `/var/backups/debian-serveur-reseau.*`. Il peut aussi adapter l’adresse d’écoute Webmin lorsqu’elle correspond à l’ancienne adresse du clone.

Après validation, redémarrez depuis la console et contrôlez le réseau avec `ip -br -4 addr` et `ip -4 route show default`.

## Agrandir un disque racine ext4 avec swap

Le script cible un disque entier `/dev/sdX` ou `/dev/vdX` avec des secteurs logiques de 512 octets et une table **MBR/DOS**. Dans la disposition initiale, la racine ext4 montée sur `/` est en partition **1**, la partition étendue en **2** et le swap logique en **5**. Il faut de l’espace libre après l’ancienne partition étendue pour déplacer le swap vers la partition **3**. Vérifiez la sauvegarde Proxmox et le disque réellement utilisé avant l’application.

```bash
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS
sudo ./agrandir-racine-avec-swap-live.sh /dev/sda
```

Adaptez `/dev/sda` à la VM. La commande précédente simule l’opération. L’application exige `growpart`, fourni par `cloud-guest-utils`, puis la saisie du nom du disque pour confirmer.

```bash
sudo ./agrandir-racine-avec-swap-live.sh --appliquer /dev/sda
```

L’état de reprise et les copies locales sont conservés dans `/var/backups/agrandir-live-sda` pour cet exemple. Si le script demande un redémarrage, relancez la commande avec `--appliquer` après redémarrage. Vérifiez ensuite `df -hT /` et `sudo swapon --show`.

## Gérer OpenVPN et les profils

Sur la **VM OpenVPN Debian 13**, lancez `sudo ./openvpn.sh` pour ouvrir le menu. Un argument donne accès directement à l’action.

| Argument | Fonction |
| --- | --- |
| `install` | Installation interactive avec adresse locale d’écoute, nom public ou IP de connexion, port, protocole, durée des certificats, préfixe, CSV et configuration SMTP. |
| `parametres` | Modifie la durée des futurs certificats ou le préfixe des prochains profils. |
| `manage` | Liste les clients, ajoute ou retire un client dans le CSV, ou lance un traitement immédiat. |
| `fail2ban` | Propose un seuil, une fenêtre et une durée de bannissement pour les erreurs de signature du certificat client. |
| `status` | Affiche l’état du service OpenVPN et du minuteur des profils. |

Pour une première installation, préparez une VM dédiée et une IPv4 locale active. Le menu propose **UDP 1194**, **365 jours** pour les certificats clients et `serveur` comme préfixe. La durée de l’autorité de certification est vérifiée à **10 958 jours**. Sur une VM déjà configurée, le menu reprend les valeurs enregistrées.

Le CSV actif est `/etc/openvpn-profils/utilisateurs-vpn.csv`, avec l’en-tête `nom;email`. Le traitement s’exécute **chaque heure pleine, heure de La Réunion**. Les campagnes de renouvellement dépendent de la durée configurée. Dans `manage`, le choix **4** traite la liste immédiatement. Retirer un client provoque la révocation de ses certificats gérés au prochain passage. Un CSV contenant uniquement son en-tête représente une liste vide et entraîne la révocation de tous les clients gérés. Les pièces jointes suivent le format `Préfixe-NomAAAAMM.ovpn`.

Protégez les profils VPN, les secrets SMTP et les sauvegardes de la PKI avec le registre `/var/lib/openvpn-profils/registre.json`. L’activation de l’historique, quand elle est proposée dans `manage`, redémarre OpenVPN et coupe les sessions actives.

```bash
sudo ./openvpn.sh status
sudo /usr/local/sbin/synchroniser-profils-openvpn --verifier-csv /etc/openvpn-profils/utilisateurs-vpn.csv
sudo journalctl -u openvpn-profils.service -n 40 --no-pager
```

## Gérer les partages Samba

Sur la VM qui héberge les dossiers, lancez `sudo ./configurer-partages-manta.sh`. Le menu installe ou démarre Samba, liste les partages gérés, crée, modifie ou retire un partage et gère les comptes Samba locaux.

Pour les menus et champs de saisie graphiques dans le terminal, utilisez le mode `--graphique`. Il nécessite `whiptail` et un terminal d’au moins 72 colonnes sur 20 lignes.

```bash
sudo apt install whiptail
sudo ./configurer-partages-manta.sh --graphique
```

Utilisez les flèches pour naviguer, Tab pour passer d’un bouton à l’autre et Échap pour annuler. Les résultats des commandes et la saisie des mots de passe Samba restent dans le terminal.

Pour un partage, indiquez le **nom visible sur le réseau** et le **chemin complet du dossier à partager**. Par exemple, saisissez `ged` et `/srv/ged` pour publier directement `/srv/ged` sous le nom `ged`. Le chemin doit être absolu et sans lien symbolique. Lors d’une modification, le chemin actuel est proposé par défaut. Si le volume figure dans `/etc/fstab`, montez-le avant de continuer. Le menu propose les modèles `manta-documents` et `manta-sauvegardes`, l’accès invité ou par comptes, la lecture seule ou la lecture-écriture, et les réseaux autorisés. Le réseau proposé est `192.168.0.0/23`.

Le script sauvegarde et valide `/etc/samba/smb.conf` et applique les ACL à l’emplacement choisi après confirmation. Le retrait d’un partage retire sa publication Samba et ferme ses connexions, tout en conservant le dossier et ses fichiers. Le mode invité en écriture permet aussi de supprimer les fichiers du partage. Windows peut bloquer les connexions invitées selon sa configuration SMB. [Documentation Microsoft sur l’accès SMB invité](https://learn.microsoft.com/windows-server/storage/file-server/enable-insecure-guest-logons-smb2-and-smb3)

Pour le poste Windows, consultez la [procédure PowerShell d’accès SMB invité](PowerShell/README.md).

## Synchroniser la GED par VPN et SSH

L’envoi est à sens unique. Le serveur principal envoie le contenu de `/home/partage/GED/` à `sync-manta@192.168.1.232`, dans le dossier reçu par `rrsync`, normalement `/srv/ged/`. Le script ouvre son interface `tun-ged`, vérifie la route de la destination et ferme le tunnel à la fin. Il conserve les fichiers supplémentaires à destination, maintient les dates des fichiers et exclut les noms terminés par `.ovpn` quelle que soit leur casse. Vérifiez aussi le contenu des archives avant de les inclure dans l’envoi, car le filtre s’applique à leur nom.

### 1. Configurer le récepteur hfsql

Lancez `sudo ./preparer-reception-ged.sh`. Les valeurs proposées sont `sync-manta`, `/srv/ged` et `mise-a-jour`. Collez la ligne complète de la **clé publique SSH** du serveur principal, en commençant par `ssh-ed25519`. Le script vérifie SSH, installe les paquets manquants, crée le compte s’il manque et propose les ACL si le dossier existant requiert des droits supplémentaires. Il conserve les autres clés déjà autorisées.

| Mode | Transfert autorisé via la clé |
| --- | --- |
| `mise-a-jour` | Ajout et mise à jour des fichiers dans le dossier choisi. |
| `depot` | Ajout de nouveaux fichiers, avec protection contre l’écrasement. |

Les deux modes bloquent les suppressions demandées via `rsync`. Vérifiez sur `hfsql` la clé d’hôte publique affichée et inscrivez-la dans `known_hosts` côté principal, pour `192.168.1.232`. La clé privée SSH reste sur le serveur qui l’utilise.

### 2. Rétablir le routage au démarrage de la VM OpenVPN

Le [script de routage](activer-routage-vpn-ged.sh) correspond à l’installation qui utilise `iptables-openvpn.service`, la chaîne `OPENVPN_INSTALL_FORWARD`, le tunnel `tun0` et le LAN sur `ens18`. Il ajoute un accès TCP de `10.8.0.0/24` vers `192.168.1.232:22`, applique le NAT de retour à ce flux, bloque les nouvelles connexions inverses du LAN vers ce tunnel et active le transfert IPv4. Il vérifie d’abord la présence d’une règle générale de refus dans la chaîne OpenVPN.

Installez le script et [routage-vpn-ged.service](routage-vpn-ged.service) depuis le dépôt sur la **VM OpenVPN**. Le service charge ces règles après le pare-feu OpenVPN.

```bash
sudo install -m 755 activer-routage-vpn-ged.sh /usr/local/sbin/
sudo install -m 644 routage-vpn-ged.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now routage-vpn-ged.service
sudo systemctl status routage-vpn-ged.service --no-pager
```

### 3. Simuler puis lancer un envoi sur le serveur principal

Installez `openvpn`, `rsync` et `openssh-client`. Le profil utilisé par défaut est `/etc/openvpn/client/tintin-Backup202612.ovpn`, propriétaire `root` et mode `600`. La clé manuelle par défaut est `~/.ssh/manta-documents` du compte appelant. Le profil et la clé privée peuvent être fournis en arguments, après `--appliquer` si cette option est utilisée.

Exécutez la simulation depuis le compte dont la clé est autorisée sur le récepteur. Si la clé est protégée par une phrase secrète, chargez-la dans un agent SSH avant l’ouverture du VPN. Depuis `root`, pour la clé stockée sous `/root/.ssh`, la commande de simulation est `ssh-agent bash -c 'ssh-add /root/.ssh/manta-documents && exec ./synchroniser-ged-vpn.sh'`.

```bash
sudo ./synchroniser-ged-vpn.sh
```

Appliquez ensuite la copie après avoir vérifié la liste.

```bash
sudo ./synchroniser-ged-vpn.sh --appliquer
```

### 4. Activer l’envoi quotidien

[synchroniser-ged-vpn.service](synchroniser-ged-vpn.service) lance l’envoi réel avec le profil ci-dessus et la clé `/root/.ssh/manta-documents-auto`. [synchroniser-ged-vpn.timer](synchroniser-ged-vpn.timer) le déclenche **une fois par jour à 00:00, heure de La Réunion**.

Créez une clé dédiée depuis `root` sur le **serveur principal**. Collez ensuite la ligne publique dans `preparer-reception-ged.sh` sur `hfsql` avec le compte `sync-manta` et le mode `mise-a-jour`.

```bash
ssh-keygen -t ed25519 -N '' -f /root/.ssh/manta-documents-auto -C "ged-minuit"
cat /root/.ssh/manta-documents-auto.pub
```

La commande ci-dessous simule l’envoi avant d’activer le timer. Exécutez-la depuis le dépôt sur le **serveur principal**, sous `root`.

```bash
./synchroniser-ged-vpn.sh \
  /etc/openvpn/client/tintin-Backup202612.ovpn /root/.ssh/manta-documents-auto &&
install -m 755 synchroniser-ged-vpn.sh /usr/local/sbin/ &&
install -m 644 synchroniser-ged-vpn.service synchroniser-ged-vpn.timer /etc/systemd/system/ &&
systemctl daemon-reload &&
systemctl enable --now synchroniser-ged-vpn.timer
```

Suivez le prochain déclenchement dans la colonne `NEXT` et le dernier dans `LAST`. Renouvelez le profil VPN avant l’expiration de son certificat et gardez le profil installé au chemin déclaré dans le service.

```bash
systemctl list-timers --all synchroniser-ged-vpn.timer
journalctl -u synchroniser-ged-vpn.service -n 40 --no-pager
```

| Symptôme | Vérification |
| --- | --- |
| Délai d’attente sur `192.168.1.232:22` après ouverture du VPN | Sur la VM OpenVPN, contrôlez `routage-vpn-ged.service`, `net.ipv4.ip_forward` et la chaîne `OPENVPN_INSTALL_FORWARD`. Vérifiez que SSH écoute sur `hfsql`. |
| `Permission denied (publickey,password)` | Comparez l’empreinte de la clé utilisée à celles autorisées pour `sync-manta` sur `hfsql`. |
| `No entries` dans le journal du service | Vérifiez les colonnes `NEXT` et `LAST`. Une simulation en ligne de commande ne déclenche pas le service. |
| `GED` et `ged` semblent afficher la même chose sous Windows | Comparez les chemins et le contenu localement sur Debian. Les deux noms peuvent coexister sur le disque et être ambigus pour un client SMB Windows. |

## Archives et branche de test

| Fichier archivé | Fonction ou usage historique |
| --- | --- |
| [preparer-debian-depots.sh](Archive/preparer-debian-depots.sh) | Préparation APT et installation des paquets. Usage historique `sudo bash preparer-debian-depots.sh [--dns IPv4]`. |
| [preparer-debian-serveur.sh](Archive/preparer-debian-serveur.sh) | Ancien paramétrage Debian avec `--interactive` ou les options réseau explicites. |
| [installer-openvpn.sh](Archive/openvpn/installer-openvpn.sh) | Installe le lot historique sur une VM dédiée. Arguments `ENDPOINT_IPV4 IP_ECOUTE FICHIER_CSV`. |
| [openvpn-profils.sh](Archive/openvpn/openvpn-profils.sh) | Menu historique à invoquer avec `install` ou `manage`. |
| [synchroniser-profils.py](Archive/openvpn/synchroniser-profils.py) | Programme appelé par le service. Lit le CSV, gère les certificats et envoie les profils via SMTP. |
| [enregistrer-connexion.sh](Archive/openvpn/enregistrer-connexion.sh) | Script appelé par OpenVPN après authentification. Enregistre la dernière connexion d’un client géré. |
| [openvpn-profils.service](Archive/openvpn/openvpn-profils.service) et [openvpn-profils.timer](Archive/openvpn/openvpn-profils.timer) | Unités historiques de vérification horaire des profils. |
| [utilisateurs-vpn.exemple.csv](Archive/openvpn/utilisateurs-vpn.exemple.csv) et [openvpn-debian13-profils.zip](Archive/openvpn/openvpn-debian13-profils.zip) | CSV exemple et ancien lot de distribution OpenVPN. |

Les anciens guides restent consultables dans [Archive](Archive/README.md), notamment la [préparation Debian](Archive/preparation/README.md), l’[ordre d’installation](Archive/installation/README.md), [OpenVPN](Archive/openvpn/README.md), [EGroupware](Archive/egroupware/README.md) et [Webmin](Archive/webmin/README.md).

La branche [test-openvpn-48h](https://github.com/tintin974/Promox/tree/test-openvpn-48h/openvpn) contient le lot de test. Son menu `openvpn-profils.sh` propose **2 jours** par défaut. [openvpn-test-48.sh](https://github.com/tintin974/Promox/blob/test-openvpn-48h/openvpn/openvpn-test-48.sh) est un alias historique qui transmet ses arguments à ce menu.
