# Accès invité à un partage Samba depuis Windows

[Activer-SmbInvite.ps1](Activer-SmbInvite.ps1) autorise les connexions SMB invitées et retire l’obligation de signature côté client. Ces deux réglages s’appliquent à l’ensemble des connexions SMB sortantes de ce PC. Utilisez ce mode sur un poste que vous administrez et sur un réseau de confiance. [Documentation Microsoft sur l’accès SMB invité](https://learn.microsoft.com/windows-server/storage/file-server/enable-insecure-guest-logons-smb2-and-smb3)

## Lancer le script

1. Récupérez le dossier `PowerShell` depuis la branche `main` du dépôt.
2. Ouvrez **Windows PowerShell en tant qu’administrateur**, puis placez-vous dans ce dossier.
3. Vérifiez d’abord les changements proposés en simulation.

```powershell
.\Activer-SmbInvite.ps1 -WhatIf
```

Appliquez ensuite les réglages.

```powershell
.\Activer-SmbInvite.ps1
```

Le script affiche les réglages après exécution. Le résultat attendu est `EnableInsecureGuestLogons = True` et `RequireSecuritySignature = False`. Ouvrez ensuite le partage dans l’Explorateur, par exemple `\\HFSQL\ged`.

Si Windows bloque un fichier téléchargé, vérifiez sa provenance avant d’utiliser `Unblock-File -LiteralPath .\Activer-SmbInvite.ps1`. Une stratégie d’entreprise peut continuer à bloquer l’accès invité ou à exiger la signature ou le chiffrement. [Documentation Microsoft sur les stratégies SMB](https://learn.microsoft.com/windows-server/storage/file-server/enable-insecure-guest-logons-smb2-and-smb3)

## Réactiver les protections

Depuis PowerShell administrateur, rétablissez l’interdiction des connexions invitées et l’obligation de signature.

```powershell
Set-SmbClientConfiguration -EnableInsecureGuestLogons $false -RequireSecuritySignature $true -Force
```
