<#
.SYNOPSIS
    Plantilla de acceso SSH para administrar la VM del laboratorio desde el host.
    Copia este archivo como scripts/lab.ps1 (ignorado por Git) y completa tus valores reales.
#>
$profileDir = Split-Path -Parent $PROFILE
if (-not (Test-Path $profileDir)) { New-Item -ItemType Directory -Path $profileDir -Force | Out-Null }

$fn = @'

function lab {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args)
    $key = "<RUTA_CLAVE_PRIVADA_SSH>"      # Ej: C:\Users\<usuario>\.ssh\id_lab_vm
    $target = "<USUARIO_VM>@<IP_VM>"       # Ej: lab-user@192.168.x.x
    if ($Args.Count -gt 0) {
        ssh -i $key $target @Args
    } else {
        ssh -i $key $target
    }
}
'@

Add-Content -Path $PROFILE -Value $fn
. $PROFILE
