# OpenVPN sur une VM Debian 13 vierge — test 48 h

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

Le timer vérifie les ajouts et les retraits du CSV **à chaque heure pleine, heure de La Réunion**. La campagne commune démarre à **00 h 00, heure de La Réunion**, tous les deux jours à partir du 26 novembre 2026. Elle concerne tous les utilisateurs présents, quelle que soit la validité restante de leur certificat. Chaque nouveau certificat est valable **48 heures à partir de sa création**. Après un arrêt, la dernière campagne est rattrapée. L’heure d’arrivée du courriel dépend du relais. Une interruption est possible jusqu’à l’importation du nouveau profil.

## Gérer la liste

Modifier la liste sur la VM avec `sudoedit /etc/openvpn-profils/utilisateurs-vpn.csv`. Le nom en minuscules sert d’identifiant et doit être unique. Une même adresse e-mail peut correspondre à plusieurs utilisateurs. La liste accepte les fichiers UTF-8 avec ou sans BOM et les fins de ligne Windows.

| Modification | Effet au prochain passage |
|---|---|
| Ajouter une ligne | Créer et envoyer un profil pour l’utilisateur ajouté. |
| Retirer une ligne | Annuler les envois en attente de cet utilisateur, révoquer tous ses certificats gérés encore valides et fermer leurs sessions actives. |
| Renouvellement | À chaque nouveau minuit de campagne, créer et envoyer un profil pour chaque utilisateur. L’ancien reste utilisable jusqu’à son échéance, puis sa session est fermée au prochain passage. |
| Fichier absent, vide ou invalide | Suspendre la synchronisation et journaliser l’erreur. |
| Fichier contenant uniquement `nom;email` | Liste valide de zéro utilisateur. Les accès gérés sont révoqués. |

Les pièces jointes `nomAAAAMMJJ.ovpn` sont envoyées directement avec leur clé privée, comme pour le premier essai. La date du nom est calculée en UTC+4. Le script de synchronisation possède son propre registre dans `/var/lib/openvpn-profils/registre.json`. Conserver ce registre avec la PKI dans les sauvegardes de la VM.

### Vérifier la liste avant une synchronisation

```bash
sudo /usr/local/sbin/synchroniser-profils-openvpn --verifier-csv /etc/openvpn-profils/utilisateurs-vpn.csv
systemctl list-timers openvpn-profils.timer
```
