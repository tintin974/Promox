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

## Activer l’accès invité sans lancer le script

Sur le poste Windows qui doit ouvrir le partage, lancez **Windows PowerShell en tant qu’administrateur** et collez cette ligne.

```powershell
Set-SmbClientConfiguration -EnableInsecureGuestLogons $true -RequireSecuritySignature $false -Force
```

Vérifiez les réglages effectifs du client SMB.

```powershell
Get-SmbClientConfiguration | Format-List EnableInsecureGuestLogons,RequireSecuritySignature,RequireEncryption
```

Pour l’accès invité, `EnableInsecureGuestLogons` doit valoir `True`, `RequireSecuritySignature` doit valoir `False` et `RequireEncryption` doit valoir `False` lorsque ce dernier réglage est disponible. La commande d’activation ci-dessus modifie les deux premiers réglages.

## Si PowerShell bloque l’exécution du script

Si PowerShell indique que l’exécution de scripts est désactivée, ouvrez **Windows PowerShell en tant qu’administrateur** et placez-vous dans le dossier `PowerShell` sur le poste Windows. Vérifiez que le fichier provient bien de ce dépôt, puis collez cette ligne.

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop; Unblock-File -LiteralPath .\Activer-SmbInvite.ps1 -ErrorAction Stop; .\Activer-SmbInvite.ps1
```

`RemoteSigned` s’applique uniquement à la fenêtre PowerShell ouverte. `Unblock-File` retire le marquage de téléchargement du fichier indiqué. Pour simuler la modification SMB, ajoutez `-WhatIf` à la fin de la ligne.

Si le script reste bloqué, affichez les stratégies en vigueur.

```powershell
Get-ExecutionPolicy -List
```

Les stratégies de groupe `MachinePolicy` et `UserPolicy` sont prioritaires sur `Process`. [Documentation Microsoft sur les stratégies d’exécution PowerShell](https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_execution_policies)

## Si Windows refuse encore l’accès invité

Une stratégie d’entreprise peut continuer à bloquer l’accès invité ou à exiger la signature ou le chiffrement. [Documentation Microsoft sur les stratégies SMB](https://learn.microsoft.com/windows-server/storage/file-server/enable-insecure-guest-logons-smb2-and-smb3)

### Si `EnableInsecureGuestLogons` reste à `False`

Dans **PowerShell administrateur** sur le poste concerné, lisez la valeur de stratégie.

```powershell
reg.exe query "HKLM\SOFTWARE\Policies\Microsoft\Windows\LanmanWorkstation" /v AllowInsecureGuestAuth
```

| Résultat | Interprétation |
| --- | --- |
| `0x0` | La valeur de stratégie interdit l’accès invité. |
| `0x1` | La valeur de stratégie autorise l’accès invité. Comparez avec le résultat de `Get-SmbClientConfiguration`. |
| Clé ou valeur introuvable | Aucune valeur n’est définie à cet emplacement. |

Si le poste est géré par une organisation, demandez à son administrateur de vérifier la stratégie appliquée. Sur un poste que vous administrez vous-même, vous pouvez définir la valeur locale avec cette commande. Elle s’applique à tout le client SMB du poste. [Procédure Microsoft](https://learn.microsoft.com/en-us/troubleshoot/windows-client/networking/cannot-access-shared-folder-file-explorer)

```powershell
reg.exe add "HKLM\SOFTWARE\Policies\Microsoft\Windows\LanmanWorkstation" /v AllowInsecureGuestAuth /t REG_DWORD /d 1 /f
```

Vérifiez `EnableInsecureGuestLogons`, `RequireSecuritySignature` et `RequireEncryption` avec la commande de vérification ci-dessus, puis rouvrez le partage.

## Réactiver les protections

Depuis PowerShell administrateur, rétablissez l’interdiction des connexions invitées et l’obligation de signature.

```powershell
Set-SmbClientConfiguration -EnableInsecureGuestLogons $false -RequireSecuritySignature $true -Force
```

Si vous avez activé l’accès invité avec la valeur de stratégie locale ci-dessus, remettez aussi cette valeur à `0` sur le poste que vous administrez.

```powershell
reg.exe add "HKLM\SOFTWARE\Policies\Microsoft\Windows\LanmanWorkstation" /v AllowInsecureGuestAuth /t REG_DWORD /d 0 /f
```
