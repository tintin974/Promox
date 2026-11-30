# OpenVPN sur Debian 13

Le lot propose le port UDP 1194 et utilise le réseau VPN `10.8.0.0/24`. Le serveur crée sa CA pour 10 958 jours. Les clients utilisent le tunnel en IPv4. La configuration démarre avec les échanges entre clients VPN et le routage Internet et LAN désactivés.

## Installation depuis la console de la VM

1. Préparer une IPv4 fixe sur la VM. L’adresse d’écoute utilisée dans la commande doit déjà être active.
2. Extraire `openvpn-debian13-profils.zip` dans un même répertoire, ou utiliser les fichiers déjà présents dans `openvpn/` après un clone du dépôt. Lancer l’installateur interactif depuis ce répertoire.

   ```bash
   ./openvpn-profils.sh install
   ```

   Renseigner le nom DNS public ou l’adresse de connexion des clients, l’IPv4 locale, le port, le protocole, la durée des certificats de 1 à 3 650 jours entiers et le préfixe des profils. Le script propose **2 jours** et **`serveur`**. Il enregistre ces paramètres dans `/etc/openvpn-profils/duree-certificats` et `/etc/openvpn-profils/prefixe-profils`. Entrée pour démarrer avec un CSV vierge. Le relais SMTP Orange est proposé par défaut. Le mot de passe dédié est saisi à l’aveugle et stocké dans un fichier réservé à `root`.

3. Pour exécuter le premier contrôle dès maintenant, utiliser le menu de gestion ou les commandes suivantes. Elles peuvent envoyer des courriels aux adresses déjà présentes dans le CSV.

   ```bash
   sudo systemctl start openvpn-profils.service
   sudo journalctl -u openvpn-profils.service -n 50 --no-pager
   ```

Le timer vérifie les ajouts, les retraits du CSV et les campagnes à chaque heure pleine, heure de La Réunion. La première campagne démarre au premier contrôle avec des utilisateurs. L’intervalle correspond à la durée de validité moins la fenêtre de transition, calculée à 30/365 de la durée, arrondie à l’heure supérieure et plafonnée à 30 jours. Exemples : 44 h pour 2 jours de validité, 132 h pour 6 jours et 335 jours pour 365 jours. Une campagne due pendant un arrêt est lancée au premier contrôle après reprise, qui sert de point de départ au nouvel intervalle.

## Gérer la liste

```bash
./openvpn-profils.sh manage
```

Le menu affiche les clients, leur dernière connexion observée et l’expiration de leur dernier certificat. Les ajouts et les retraits modifient `/etc/openvpn-profils/utilisateurs-vpn.csv`. Choisir **Synchroniser maintenant** pour les traiter tout de suite, ou attendre l’heure pleine. Le nom en minuscules sert d’identifiant et doit être unique. Une même adresse e-mail peut correspondre à plusieurs utilisateurs.

Sur une VM déjà équipée de cette version interactive, `manage` met à jour le script de synchronisation en conservant la liste et les certificats. Au premier lancement, il demande la durée des futurs certificats et le préfixe si ces paramètres ne sont pas enregistrés. L’activation facultative de l’historique redémarre OpenVPN et coupe les sessions en cours. Les connexions terminées avant cette activation ne sont pas récupérées. Lors d’une migration depuis l’ancienne version de test, le premier contrôle qui initialise la campagne fixe le nouveau point de départ.

| Modification | Effet au prochain passage |
|---|---|
| Ajouter une ligne | Créer et envoyer un profil pour l’utilisateur ajouté. |
| Retirer une ligne | Annuler les envois en attente de cet utilisateur, révoquer tous ses certificats gérés encore valides et fermer leurs sessions actives. |
| Renouvellement | À chaque campagne, créer et envoyer un profil pour chaque utilisateur présent, même si son certificat est récent. L’ancien reste utilisable jusqu’à son échéance, puis sa session est fermée au prochain passage. |
| Fichier absent, vide ou invalide | Suspendre la synchronisation et journaliser l’erreur. |
| Fichier contenant uniquement `nom;email` | Liste valide de zéro utilisateur. Les accès gérés sont révoqués. |

Les pièces jointes suivent le format `Préfixe-NomClientAAAAMM.ovpn`, par exemple `serveur-Patrice202611.ovpn`. Le mois est calculé en UTC+4. Pour un même utilisateur, les envois successifs d’un même mois portent le même nom. Les profils contiennent leur clé privée. Le script possède son propre registre dans `/var/lib/openvpn-profils/registre.json`. Conserver ce registre avec la PKI dans les sauvegardes de la VM.

### Vérifier la liste avant une synchronisation

```bash
sudo /usr/local/sbin/synchroniser-profils-openvpn --verifier-csv /etc/openvpn-profils/utilisateurs-vpn.csv
systemctl list-timers openvpn-profils.timer
```
