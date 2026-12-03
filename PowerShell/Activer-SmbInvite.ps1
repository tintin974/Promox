#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding(SupportsShouldProcess)]
param()

$avant = Get-SmbClientConfiguration -ErrorAction Stop
if (-not $avant.EnableInsecureGuestLogons -or $avant.RequireSecuritySignature) {
    if ($PSCmdlet.ShouldProcess('Client SMB de ce PC', 'Autoriser les invites et retirer la signature obligatoire')) {
        Set-SmbClientConfiguration -EnableInsecureGuestLogons $true -RequireSecuritySignature $false -Force -ErrorAction Stop
    }
}

$apres = Get-SmbClientConfiguration -ErrorAction Stop
$apres | Select-Object EnableInsecureGuestLogons, RequireSecuritySignature

if ($apres.RequireEncryption) {
    Write-Warning 'Ce PC exige le chiffrement SMB, qui est incompatible avec une connexion invitee.'
}
