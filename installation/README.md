# Ordre d’installation sur Proxmox

1. Crée une VM Debian 13 ou clone la VM Master. Prévois une adresse libre pour la VM cible.
2. [Récupère le dépôt](../README.md#1-récupérer-le-dépôt-avant-de-lancer-les-scripts) avec Git ou transfère le ZIP depuis PowerShell.
3. [Prépare Debian](../preparation/README.md) en exécutant le script des dépôts puis le script de configuration. Après redémarrage, vérifie l’IPv4, la passerelle et le DNS.
4. Sur la VM préparée, suis le guide du service.

| Service | Guide | Vérification |
|---|---|---|
| OpenVPN | [Installation interactive et gestion des profils](../openvpn/README.md) | `systemctl is-active openvpn-server@server.service openvpn-profils.timer` |
| Webmin | [Accès et vérifications](../webmin/README.md) | `systemctl is-active webmin` |
| EGroupware | [Installation sur une VM dédiée](../egroupware/README.md) | `sudo docker ps` |

Si tu utilises un modèle Master, lance les installations OpenVPN et EGroupware sur leurs clones dédiés.
