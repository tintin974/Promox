# Webmin sur Debian 13

Le script [`preparer-debian-depots.sh`](../preparer-debian-depots.sh) configure le dépôt stable de Webmin et installe son paquet. Exécute l’[étape de préparation](../preparation/README.md) si elle reste à faire.

## Vérifier le service

```bash
sudo systemctl is-active webmin
sudo ss -ltn 'sport = :10000'
```

Depuis un poste du LAN, ouvre `https://IP_DE_LA_VM:10000/`. Pour la VM OpenVPN, l’adresse est `https://192.168.1.150:10000/` si son IP a été conservée.

Limite l’accès TCP 10000 au réseau d’administration, par exemple le LAN `192.168.0.0/23`. Vérifie les règles du pare-feu de la VM ou de Proxmox et l’absence de redirection du port depuis Internet. Le script de dépôts installe le paquet. Le filtrage des accès se configure séparément.

En cas d’échec, consulte le journal.

```bash
sudo journalctl -u webmin -n 50 --no-pager
```

[Documentation officielle de Webmin](https://webmin.com/download/)
