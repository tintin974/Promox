#!/usr/bin/env bash
# Rétablir les règles testées pour le transfert GED après le chargement du pare-feu OpenVPN.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

if ! iptables -w -C OPENVPN_INSTALL_FORWARD -j REJECT 2>/dev/null &&
   ! iptables -w -C OPENVPN_INSTALL_FORWARD -j DROP 2>/dev/null; then
    printf '%s\n' 'Arrêt : aucun refus général trouvé dans la chaîne OpenVPN.' >&2
    exit 1
fi

acces=(-i tun0 -o ens18 -s 10.8.0.0/24 -d 192.168.1.232/32 -p tcp --dport 22)
retour=(-i ens18 -o tun0 -d 10.8.0.0/24 -m conntrack --ctstate NEW)
nat=(-o ens18 -s 10.8.0.0/24 -d 192.168.1.232/32 -p tcp --dport 22)

iptables -w -C OPENVPN_INSTALL_FORWARD "${acces[@]}" -j ACCEPT 2>/dev/null ||
    iptables -w -I OPENVPN_INSTALL_FORWARD 1 "${acces[@]}" -j ACCEPT
iptables -w -C FORWARD "${retour[@]}" -j DROP 2>/dev/null ||
    iptables -w -I FORWARD 1 "${retour[@]}" -j DROP
iptables -w -t nat -C POSTROUTING "${nat[@]}" -j MASQUERADE 2>/dev/null ||
    iptables -w -t nat -I POSTROUTING 1 "${nat[@]}" -j MASQUERADE

sysctl -w net.ipv4.ip_forward=1
