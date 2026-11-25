# OpenVPN sur une VM Debian 13 vierge

Le lot installe OpenVPN en UDP 1194, avec un réseau VPN `10.8.0.0/24`. Le serveur crée sa CA pour 10 958 jours. Les clients utilisent le tunnel en IPv4. La configuration démarre avec les échanges entre clients VPN et le routage Internet et LAN désactivés.

## Installation depuis la console de la VM

1. Préparer une IPv4 fixe sur la VM. L’adresse d’écoute utilisée dans la commande doit déjà être active.
2. Copier les fichiers du lot dans un même répertoire. Préparer `utilisateurs-vpn.csv` à partir du fichier d’exemple. Vérifier les adresses, car le script envoie les profils aux destinataires indiqués.
3. Lancer la commande suivante en adaptant le nom DNS accessible par les clients et l’adresse d’écoute.

   ```bash
   bash -n installer-openvpn.sh && sudo bash installer-openvpn.sh vpn.exemple.fr 192.168.1.150 utilisateurs-vpn.csv
   ```

   Pour un essai local, il est possible de renseigner `192.168.1.150` à la place de `vpn.exemple.fr`. À l’invite du script, saisir le mot de passe dédié Orange du compte d’expédition `admin.runpsi@orange.fr`. La saisie est masquée et le secret est stocké dans un fichier local réservé à `root`. Les certificats et la tâche planifiée résident sur cette VM.

4. Pour exécuter une première synchronisation immédiatement, lancer la commande suivante. Elle peut envoyer des courriels aux adresses déjà présentes dans le CSV.

   ```bash
   sudo systemctl start openvpn-profils.service
   sudo journalctl -u openvpn-profils.service -n 50 --no-pager
   ```

Le timer lance la synchronisation chaque heure et reprend après un arrêt de la VM. La campagne annuelle commence le **1er décembre (UTC+4)**, au premier passage après minuit. En cas d’arrêt, le prochain passage traite la dernière campagne échue. Les erreurs de création, de révocation ou de remise SMTP sont journalisées et les opérations en attente sont retentées. La remise dans la boîte du destinataire dépend aussi du relais et de la disponibilité de la messagerie.

## Gérer la liste

Modifier la liste sur la VM avec `sudoedit /etc/openvpn-profils/utilisateurs-vpn.csv`. Le nom en minuscules sert d’identifiant et doit être unique. Une même adresse e-mail peut correspondre à plusieurs utilisateurs. La liste accepte les fichiers UTF-8 avec ou sans BOM et les fins de ligne Windows.

| Modification | Effet au prochain passage |
|---|---|
| Ajouter une ligne | Créer et envoyer un profil pour l’utilisateur ajouté. Un profil créé pendant la campagne annuelle compte pour cette campagne. |
| Retirer une ligne | Annuler les envois en attente de cet utilisateur, révoquer tous ses certificats gérés encore valides et fermer leurs sessions actives. |
| Campagne du 1er décembre | Créer et envoyer un profil à chaque utilisateur de la liste, y compris si le précédent certificat est récent. Une relance du timer ne crée pas de doublon pour une campagne déjà traitée. |
| Fin de la migration | Après acceptation du nouveau profil par Orange, laisser l’ancien utilisable jusqu’à 30 jours, dans la limite de son échéance. Au premier passage après ce délai, révoquer l’ancien certificat s’il est toujours valide et fermer sa session. |
| Fichier absent, vide ou invalide | Suspendre la synchronisation et journaliser l’erreur. |
| Fichier contenant uniquement `nom;email` | Liste valide de zéro utilisateur. Les accès gérés sont révoqués. |

Chaque nouveau certificat est valable un an calendaire plus 30 jours, soit 395 ou 396 jours selon l’année. Les pièces jointes `nomAAAAMMJJ.ovpn` sont envoyées directement avec leur clé privée, comme pour le premier essai. La date du nom est calculée en UTC+4. Le script de synchronisation possède son propre registre dans `/var/lib/openvpn-profils/registre.json`. Conserver ce registre avec la PKI dans les sauvegardes de la VM.

### Vérifier la liste avant une synchronisation

```bash
sudo /usr/local/sbin/synchroniser-profils-openvpn --verifier-csv /etc/openvpn-profils/utilisateurs-vpn.csv
systemctl list-timers openvpn-profils.timer
```
