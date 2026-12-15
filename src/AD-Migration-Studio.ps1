<#
=============================================================================
 AD MIGRATION STUDIO (Suite Centralizada Todo-en-Uno)
 Ejecutar en el Servidor/PC del NUEVO dominio.
=============================================================================
 NOTA DE DISENO
 Sigue siendo un unico archivo .ps1. La logica que no toca Active Directory
 esta en funciones puras (reciben el mapa y los datos por parametro), de modo
 que se puede cargar con dot-sourcing y probar con Pester:

     . .\src\AD-Migration-Studio.ps1

 Al cargarlo asi NO se ejecuta el menu ni se lee el dominio. Los requisitos
 (modulo ActiveDirectory y permisos de administrador) se comprueban en tiempo
 de ejecucion, no con #Requires, para no impedir las pruebas.
=============================================================================
#>

[CmdletBinding()]
param ()

# ---------------------------------------------------------------------
# Estado del script. Nunca $Global: para no ensuciar la sesion del usuario
# cuando el archivo se carga desde los tests.
# ---------------------------------------------------------------------
$script:CacheDir       = "C:\AD_Migration_Cache"
$script:StudioVersion  = '2.3.2'
$script:TargetDomain   = $null
$script:TargetDomainDN = $null
$script:TargetSuffix   = $null

# Mapa de etiquetas del dominio: origen -> destino (ej. origen -> destino).
# Se construye comparando ambos FQDN etiqueta por etiqueta.
$script:TextMap = [ordered]@{}

# Registro de resultados de la importacion (informe CSV al final)
$script:Results = [System.Collections.Generic.List[object]]::new()

function Add-Result {
    param(
        [string]$Object,
        [string]$Type,
        [ValidateSet('OK','Error','Omitido')][string]$Status,
        [string]$Message = ''
    )
    $script:Results.Add([pscustomobject]@{
        Object = $Object; Type = $Type; Status = $Status; Message = $Message
    })
}

function Get-ResultSummary {
    param([object[]]$Results)
    $lista = @($Results)
    return [pscustomobject]@{
        OK      = @($lista | Where-Object { $_.Status -eq 'OK' }).Count
        Error   = @($lista | Where-Object { $_.Status -eq 'Error' }).Count
        Omitido = @($lista | Where-Object { $_.Status -eq 'Omitido' }).Count
    }
}

# ---------------------------------------------------------------------
# Requisitos de ejecucion (sustituyen a los antiguos #Requires)
# ---------------------------------------------------------------------
function Test-Administrator {
    try {
        $identidad = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identidad)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Test-MigrationPrerequisites {
    $errores = @()
    if (-not (Get-Command Get-ADDomain -ErrorAction SilentlyContinue)) {
        $errores += "No se encontro el modulo ActiveDirectory (cmdlet Get-ADDomain). Instale 'RSAT-AD-PowerShell' en el equipo del dominio DESTINO."
    }
    if (-not (Test-Administrator)) {
        $errores += "El script debe ejecutarse como Administrador: crea objetos en Active Directory."
    }
    return $errores
}

function Initialize-MigrationEnvironment {
    try {
        $dominio = Get-ADDomain -ErrorAction Stop
    } catch {
        Write-Host "[ERROR] No se pudo leer el dominio local: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "        Este script se ejecuta en el dominio DESTINO." -ForegroundColor Red
        return $false
    }
    $script:TargetDomain   = $dominio
    $script:TargetDomainDN = $dominio.DistinguishedName
    $script:TargetSuffix   = $dominio.DNSRoot
    return $true
}

# ---------------------------------------------------------------------
# Traduccion de etiquetas del dominio origen al destino
# ---------------------------------------------------------------------
function Initialize-TextMap {
    param(
        [string]$OldFQDN,
        [string]$NewFQDN
    )
    $mapa = [ordered]@{}
    if ([string]::IsNullOrWhiteSpace($OldFQDN) -or [string]::IsNullOrWhiteSpace($NewFQDN)) { return $mapa }

    $viejo = $OldFQDN.ToLowerInvariant().Split('.')
    $nuevo = $NewFQDN.ToLowerInvariant().Split('.')
    $total = [Math]::Min($viejo.Count, $nuevo.Count)

    if ($viejo.Count -ne $nuevo.Count) {
        Write-Warning "Origen y destino tienen distinta cantidad de etiquetas DNS ($($viejo.Count) vs $($nuevo.Count)). Revise el mapeo generado antes de importar."
    }

    for ($i = 0; $i -lt $total; $i++) {
        if ($viejo[$i] -and $viejo[$i] -ne $nuevo[$i]) {
            $mapa[$viejo[$i]] = $nuevo[$i]
        }
    }
    if ($mapa.Count -gt 0) {
        $pares = $mapa.GetEnumerator() | ForEach-Object { "$($_.Key) -> $($_.Value)" }
        Write-Host "[MAPEO] Etiquetas de dominio: $($pares -join ', ')" -ForegroundColor DarkCyan
    }
    return $mapa
}

# Sustituye etiquetas del dominio antiguo por las nuevas en cualquier texto.
# Respeta limites de palabra (no toca 'origenes' ni 'destino'), conserva mayusculas
# y es idempotente: ejecutarlo dos veces no cambia el resultado.
function Convert-DomainText {
    param(
        [string]$Text,
        [System.Collections.IDictionary]$Map = $script:TextMap
    )
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    if ($null -eq $Map -or $Map.Count -eq 0) { return $Text }

    $resultado = $Text
    $ini = '(?<![A-Za-z0-9])'
    $fin = '(?![A-Za-z0-9])'

    foreach ($clave in @($Map.Keys)) {
        $valor = [string]$Map[$clave]
        $mayus = (Get-Culture).TextInfo.ToTitleCase($clave.ToLowerInvariant())
        $valorMayus = (Get-Culture).TextInfo.ToTitleCase($valor.ToLowerInvariant())

        $resultado = $resultado -creplace "$ini$([regex]::Escape($clave.ToUpperInvariant()))$fin", $valor.ToUpperInvariant()
        $resultado = $resultado -creplace "$ini$([regex]::Escape($mayus))$fin", $valorMayus
        $resultado = $resultado -creplace "$ini$([regex]::Escape($clave.ToLowerInvariant()))$fin", $valor.ToLowerInvariant()
        # Casos mixtos poco frecuentes (p. ej. 'OrIgEn')
        $resultado = $resultado -replace "(?i)$ini$([regex]::Escape($clave))$fin", $valor.ToLowerInvariant()
    }
    return $resultado
}

# ---------------------------------------------------------------------
# Saneado de nombres y rutas (funciones puras)
# ---------------------------------------------------------------------

# SAM de usuario: traduce, quita caracteres no validos, minusculas, limite 20.
# SAM de grupo: parte del SAM o, si viene vacio/invalido, del nombre del grupo;
# traduce y aplica el limite que usaba el script (256). El limite real de
# sAMAccountName es 20 tambien en grupos: se conserva el comportamiento actual
# y queda documentado como pendiente de la v2.4.
function Convert-SafeSamAccountName {
    param(
        [string]$Sam,
        [string]$Name,
        [ValidateSet('User','Group')][string]$Mode = 'User',
        [System.Collections.IDictionary]$Map = $script:TextMap
    )
    $original = [string]$Sam

    if ($Mode -eq 'Group') {
        $base = if (-not [string]::IsNullOrWhiteSpace($original) -and $original -notmatch 'ADPropertyValueCollection') {
            $original.Trim()
        } else {
            ([string]$Name -replace '["/\\\[\]:;|=,+*?<>@]', '').Trim()
        }
        $resultado = Convert-DomainText -Text $base -Map $Map
        $limite = 256
    } else {
        $resultado = Convert-DomainText -Text $original -Map $Map
        $resultado = ($resultado -replace '["/\\\[\]:;|=,+*?<>@ ]', '').ToLower().Trim()
        $limite = 20
    }

    $longitudOriginal = $resultado.Length
    $truncado = $false
    if ($resultado.Length -gt $limite) {
        $truncado = $true
        $resultado = $resultado.Substring(0, $limite)
    }

    return [pscustomobject]@{
        Sam            = $resultado
        Truncated      = $truncado
        OriginalLength = $longitudOriginal
    }
}

# CN de usuario: quita caracteres que rompen el RDN, colapsa espacios y limita a 64.
function Convert-SafeCommonName {
    param(
        [string]$DisplayName,
        [string]$Fallback,
        [int]$MaxLength = 64
    )
    $cn = ([string]$DisplayName -replace '[,+\\"<>;=]', ' ').Trim() -replace '\s+', ' '
    if ([string]::IsNullOrWhiteSpace($cn)) { $cn = [string]$Fallback }
    if ($cn.Length -gt $MaxLength) { $cn = $cn.Substring(0, $MaxLength).Trim() }
    return $cn
}

# DN de origen -> DN de destino: sustituye el DN del dominio y traduce etiquetas.
function Convert-DistinguishedPath {
    param(
        [string]$Path,
        [string]$OldDomainDN,
        [string]$NewDomainDN,
        [System.Collections.IDictionary]$Map = $script:TextMap
    )
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    $reemplazado = $Path
    if (-not [string]::IsNullOrEmpty($OldDomainDN)) {
        $reemplazado = $Path -replace [regex]::Escape($OldDomainDN), $NewDomainDN
    }
    return Convert-DomainText -Text $reemplazado -Map $Map
}

# Contenedor padre de una OU a partir de su DN (quita el primer RDN).
function Get-ParentContainerPath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    return $Path -replace '^OU=[^,]+,', ''
}

# OU destino de un contacto: se queda con la parte que empieza por OU= o CN=.
function Resolve-ContactTargetOu {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    if ($Path -match '((?:OU|CN)=.+)$') { return $matches[1] }
    return $Path
}

# ---------------------------------------------------------------------
# Contrasena inicial: requisitos y validacion local (sin tocar el dominio)
# ---------------------------------------------------------------------
function Resolve-PasswordRequirements {
    param(
        $DomainPolicy,
        [object[]]$FineGrainedPolicies
    )
    $minLongitud = 12
    $requiereComplejidad = $true

    if ($DomainPolicy) {
        if ($DomainPolicy.MinPasswordLength -gt 0) { $minLongitud = [int]$DomainPolicy.MinPasswordLength }
        $requiereComplejidad = [bool]$DomainPolicy.ComplexityEnabled
    }

    $politicasPSO = @($FineGrainedPolicies | Where-Object { $_ })
    foreach ($pso in $politicasPSO) {
        if ($pso.MinPasswordLength -gt $minLongitud) { $minLongitud = [int]$pso.MinPasswordLength }
    }

    if ($minLongitud -lt 12) { $minLongitud = 12 }  # suelo de seguridad propio

    return [pscustomobject]@{
        MinLength         = $minLongitud
        ComplexityEnabled = $requiereComplejidad
        PsoCount          = $politicasPSO.Count
    }
}

# Devuelve la lista de incumplimientos (vacia si la contrasena es valida).
function Test-InitialPassword {
    param(
        [string]$Password,
        [int]$MinLength = 12,
        [bool]$RequireComplexity = $true
    )
    if ($null -eq $Password) { $Password = '' }

    $categorias = 0
    if ($Password -cmatch '[a-z]')            { $categorias++ }
    if ($Password -cmatch '[A-Z]')            { $categorias++ }
    if ($Password -match '\d')                { $categorias++ }
    if ($Password -match '[^a-zA-Z0-9]')      { $categorias++ }

    $fallos = @()
    if ($Password.Length -lt $MinLength) { $fallos += "longitud $($Password.Length) (minimo $MinLength)" }
    if ($RequireComplexity -and $categorias -lt 3) { $fallos += "$categorias de 4 categorias (minimo 3)" }
    return $fallos
}

# ---------------------------------------------------------------------
# Resolucion de membresias (que objeto del destino corresponde a cada miembro)
# ---------------------------------------------------------------------
function Resolve-MembershipTarget {
    param(
        [string]$GroupSam,
        [string]$MemberSam,
        [string]$MemberClass,
        [string]$MemberDn,
        [System.Collections.IDictionary]$UserMap,
        [System.Collections.IDictionary]$GroupMap,
        [System.Collections.IDictionary]$ContactMap,
        [string]$OldDomainDN,
        [string]$NewDomainDN,
        [System.Collections.IDictionary]$Map = $script:TextMap
    )

    # Grupo destino: usar el SAM real creado (puede haber cambiado al sanearse)
    $grupoDestino = if ($GroupSam -and $GroupMap -and $GroupMap.Contains($GroupSam.ToLower())) { $GroupMap[$GroupSam.ToLower()] } else { $GroupSam }

    $clase = ([string]$MemberClass).ToLower()
    $miembroDestino = $null

    if ($clase -match 'contact') {
        # Contactos: resolver por DN origen, por CN o por nombre saneado; si no, traducir el DN
        $dnOrigen = ([string]$MemberDn).ToLower()
        if ($dnOrigen -and $ContactMap -and $ContactMap.Contains($dnOrigen)) {
            $miembroDestino = $ContactMap[$dnOrigen]
        } else {
            $cnCrudo = if ($MemberDn -match '^CN=((?:[^,\\]|\\.)+),') { $matches[1] } else { '' }
            $cnPlano = $cnCrudo -replace '\\(.)', '$1'
            $cnSaneado = ($cnPlano -replace ',', ' -').Trim()
            $cnPlano = Convert-DomainText -Text $cnPlano -Map $Map
            $cnSaneado = Convert-DomainText -Text $cnSaneado -Map $Map
            if ($cnPlano -and $ContactMap -and $ContactMap.Contains($cnPlano.ToLower())) {
                $miembroDestino = $ContactMap[$cnPlano.ToLower()]
            } elseif ($cnSaneado -and $ContactMap -and $ContactMap.Contains($cnSaneado.ToLower())) {
                $miembroDestino = $ContactMap[$cnSaneado.ToLower()]
            } elseif (-not [string]::IsNullOrWhiteSpace($MemberDn)) {
                $miembroDestino = Convert-DomainText -Text ($MemberDn -replace [regex]::Escape($OldDomainDN), $NewDomainDN) -Map $Map
            }
        }
    } else {
        # Usuarios y grupos: resolver SAM origen -> SAM destino
        $samMiembro = [string]$MemberSam
        if ([string]::IsNullOrWhiteSpace($samMiembro)) {
            return [pscustomobject]@{
                Group = $grupoDestino; Target = $null; Status = 'Error'; Message = 'Miembro sin SamAccountName'
                Object = "$grupoDestino <- (sin SAM)"
            }
        }
        if ($UserMap -and $UserMap.Contains($samMiembro.ToLower())) {
            $miembroDestino = $UserMap[$samMiembro.ToLower()]
        } elseif ($GroupMap -and $GroupMap.Contains($samMiembro.ToLower())) {
            $miembroDestino = $GroupMap[$samMiembro.ToLower()]
        } elseif ($samMiembro.EndsWith('$')) {
            # Cuentas de equipo: esta herramienta no migra equipos
            return [pscustomobject]@{
                Group = $grupoDestino; Target = $null; Status = 'Omitido'; Message = 'Cuenta de equipo: no se migran equipos'
                Object = "$grupoDestino <- $samMiembro"
            }
        } else {
            return [pscustomobject]@{
                Group = $grupoDestino; Target = $null; Status = 'Omitido'; Message = 'Miembro no creado o excluido en origen (cuenta de servicio, cuenta integrada o creacion fallida)'
                Object = "$grupoDestino <- $samMiembro"
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($miembroDestino)) {
        return [pscustomobject]@{
            Group = $grupoDestino; Target = $null; Status = 'Omitido'; Message = 'El objeto del miembro no se creo en destino (ver el error de Contacto/Usuario correspondiente)'
            Object = "$grupoDestino <- $MemberSam$MemberDn"
        }
    }

    return [pscustomobject]@{
        Group = $grupoDestino; Target = $miembroDestino; Status = 'OK'; Message = ''
        Object = "$grupoDestino <- $miembroDestino"
    }
}

# ---------------------------------------------------------------------
# Consola
# ---------------------------------------------------------------------
function Show-Header {
    Clear-Host
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ("        ACTIVE DIRECTORY MIGRATION STUDIO v{0}          " -f $script:StudioVersion) -ForegroundColor Cyan
    Write-Host "   Dominio Local (Destino): $($script:TargetSuffix)" -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan
}

function Get-SourceConnection {
    Write-Host "`n[CONFIGURACION DE CONEXION AL DOMINIO ORIGEN]" -ForegroundColor Yellow
    $script:SourceServer = Read-Host "Nombre FQDN o IP del Servidor/Dominio Origen (ej. dc1.origen.local)"
    Write-Host "Ingrese las credenciales del Administrador del dominio ORIGEN:" -ForegroundColor Yellow
    $script:SourceCred = Get-Credential
    if (-not $script:SourceCred) {
        Write-Host "[ERROR] No se proporcionaron credenciales. Se cancela la conexion." -ForegroundColor Red
        return $false
    }

    # Probar conexion remota
    Write-Host "`nProbando conexion remota con $script:SourceServer..." -ForegroundColor Cyan
    try {
        $test = Get-ADDomain -Server $script:SourceServer -Credential $script:SourceCred -ErrorAction Stop
        $script:SourceDomainDN = $test.DistinguishedName
        $script:SourceDomainFQDN = $test.DNSRoot

        # Guarda de seguridad: el origen y el destino deben ser dominios distintos.
        # Las escrituras del script van SIEMPRE al dominio del equipo donde se ejecuta.
        if ($test.DNSRoot -eq $script:TargetSuffix) {
            Write-Host "[ERROR] El origen y el destino son el mismo dominio ($($test.DNSRoot))." -ForegroundColor Red
            Write-Host "        Ejecute el script desde el dominio DESTINO y apunte al origen remoto." -ForegroundColor Red
            Write-Host "        No se ha leido ni escrito ningun objeto." -ForegroundColor Red
            return $false
        }

        Write-Host "[OK] Conectado exitosamente a $($script:SourceDomainFQDN)" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "[ERROR] No se pudo conectar al dominio origen: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

function Export-RemoteData {
    if (-not (Test-Path $script:CacheDir)) {
        New-Item -ItemType Directory -Path $script:CacheDir -Force | Out-Null
    }

    Write-Host "`n=== INICIANDO EXTRACCION REMOTA DESDE $($script:SourceDomainFQDN) ===" -ForegroundColor Cyan

    # 1. OUs
    Write-Host "1/5 Extrayendo Unidades Organizativas remotas..." -ForegroundColor Yellow
    Get-ADOrganizationalUnit -Filter * -Server $script:SourceServer -Credential $script:SourceCred |
    Where-Object { $_.DistinguishedName -notmatch "OU=Domain Controllers" } |
    Select-Object @{N="Name"; E={[string]$_.Name}}, @{N="DistinguishedName"; E={[string]$_.DistinguishedName}} |
    Export-Csv -Path "$script:CacheDir\1_OUs.csv" -NoTypeInformation -Encoding UTF8

    # 2. Contactos
    Write-Host "2/5 Extrayendo Contactos remotos..." -ForegroundColor Yellow
    Get-ADObject -Filter 'ObjectClass -eq "contact"' -Server $script:SourceServer -Credential $script:SourceCred -Properties Name, DisplayName, GivenName, Sn, Mail, Description |
    Select-Object `
        @{N="Name"; E={[string]$_.Name}}, `
        @{N="DisplayName"; E={[string]$_.DisplayName}}, `
        @{N="GivenName"; E={[string]$_.GivenName}}, `
        @{N="Surname"; E={[string]$_.Sn}}, `
        @{N="Mail"; E={[string]$_.Mail}}, `
        @{N="Description"; E={[string]($_.Description -join " ")}}, `
        @{N="TargetOU"; E={[string]($_.DistinguishedName -replace '^CN=[^,]+,','')}} |
    Export-Csv -Path "$script:CacheDir\2_Contactos.csv" -NoTypeInformation -Encoding UTF8

    # 3. Grupos
    Write-Host "3/5 Extrayendo Grupos remotos..." -ForegroundColor Yellow
    Get-ADGroup -Filter * -Server $script:SourceServer -Credential $script:SourceCred -Properties Description, Mail |
    Where-Object { $_.IsCriticalSystemObject -ne $true -and $_.SamAccountName -notmatch "DnsAdmins|DnsUpdateProxy" -and $_.DistinguishedName -notmatch "CN=Builtin" } |
    Select-Object `
        @{N="Name"; E={[string]$_.Name}}, `
        @{N="SamAccountName"; E={[string]$_.SamAccountName}}, `
        @{N="GroupScope"; E={[string]$_.GroupScope}}, `
        @{N="GroupCategory"; E={[string]$_.GroupCategory}}, `
        @{N="Description"; E={[string]($_.Description -join " ")}}, `
        @{N="Mail"; E={[string]$_.Mail}}, `
        @{N="TargetOU"; E={[string]($_.DistinguishedName -replace '^CN=[^,]+,','')}} |
    Export-Csv -Path "$script:CacheDir\3_Grupos.csv" -NoTypeInformation -Encoding UTF8

    # 4. Usuarios
    Write-Host "4/5 Extrayendo Usuarios remotos..." -ForegroundColor Yellow
    Get-ADUser -Filter * -Server $script:SourceServer -Credential $script:SourceCred -Properties DisplayName, GivenName, Surname, SamAccountName, Mail, Department, Title, Description, Enabled, telephoneNumber |
    Where-Object { $_.IsCriticalSystemObject -ne $true -and $_.SID.Value -notmatch "-500$|-501$|-502$" -and $_.SamAccountName -notin @('Administrator', 'Administrador', 'Guest', 'Invitado', 'krbtgt', 'DefaultAccount') } |
    Select-Object `
        @{N="Name"; E={[string]$_.Name}}, `
        @{N="DisplayName"; E={[string]$_.DisplayName}}, `
        @{N="GivenName"; E={[string]$_.GivenName}}, `
        @{N="Surname"; E={[string]$_.Surname}}, `
        @{N="SamAccountName"; E={[string]$_.SamAccountName}}, `
        @{N="Mail"; E={[string]$_.Mail}}, `
        @{N="Department"; E={[string]$_.Department}}, `
        @{N="Title"; E={[string]$_.Title}}, `
        @{N="Description"; E={[string]($_.Description -join " ")}}, `
        @{N="OfficePhone"; E={[string]$_.telephoneNumber}}, `
        @{N="Enabled"; E={[string]$_.Enabled}}, `
        @{N="TargetOU"; E={[string]($_.DistinguishedName -replace '^CN=[^,]+,','')}} |
    Export-Csv -Path "$script:CacheDir\4_Usuarios.csv" -NoTypeInformation -Encoding UTF8

    # 5. Membresias
    Write-Host "5/5 Extrayendo Membresias remotas..." -ForegroundColor Yellow
    $gruposRemotos = Get-ADGroup -Filter * -Server $script:SourceServer -Credential $script:SourceCred | Where-Object { $_.IsCriticalSystemObject -ne $true -and $_.DistinguishedName -notmatch "CN=Builtin" }
    $membresias = foreach ($g in $gruposRemotos) {
        Get-ADGroupMember -Identity $g -Server $script:SourceServer -Credential $script:SourceCred -ErrorAction SilentlyContinue | Select-Object `
            @{N="GroupSam"; E={[string]$g.SamAccountName}}, `
            @{N="MemberSam"; E={[string]$_.SamAccountName}}, `
            @{N="MemberClass"; E={[string]$_.objectClass}}, `
            @{N="MemberDistinguishedName"; E={[string]$_.DistinguishedName}}
    }
    $membresias | Export-Csv -Path "$script:CacheDir\5_Membresias.csv" -NoTypeInformation -Encoding UTF8

    # Guardar metadatos de conexion para la importacion
    [PSCustomObject]@{
        OldDomainFQDN = $script:SourceDomainFQDN
        OldDomainDN   = $script:SourceDomainDN
    } | Export-Clixml -Path "$script:CacheDir\metadata.xml"

    Write-Host "`n[EXITO] Extraccion finalizada y guardada en cache local: $script:CacheDir" -ForegroundColor Green
}

function Import-LocalData {
    if (-not (Test-Path "$script:CacheDir\1_OUs.csv")) {
        Write-Host "`n[ERROR] No hay datos en cache. Ejecute primero la opcion de extraccion." -ForegroundColor Red
        return
    }

    # Leer metadatos del dominio viejo
    if (Test-Path "$script:CacheDir\metadata.xml") {
        $meta = Import-Clixml -Path "$script:CacheDir\metadata.xml"
        $oldDomainDN = $meta.OldDomainDN
        $oldDomainFQDN = $meta.OldDomainFQDN
    } else {
        $oldDomainFQDN = Read-Host "`nIngrese el FQDN del dominio viejo"
        $oldDomainDN = ($oldDomainFQDN.Split('.') | ForEach-Object { "DC=$_" }) -join ','
    }

    # Mapa de sustitucion de etiquetas del dominio antiguo en nombres, correos y descripciones
    $script:TextMap = Initialize-TextMap -OldFQDN $oldDomainFQDN -NewFQDN $script:TargetSuffix

    # Contrasena inicial: se lee sin mostrarla en pantalla y se valida antes de empezar.
    # No se modifica la politica de contrasenas del dominio.
    $politicaDominio = $null
    try {
        $politicaDominio = Get-ADDefaultDomainPasswordPolicy -Identity $script:TargetSuffix -ErrorAction Stop
    } catch {
        Write-Warning "No se pudo leer la politica de contrasenas del dominio: $($_.Exception.Message). Se usan valores por defecto."
    }

    # Politicas granulares (PSO): avisar con la longitud mas exigente
    $politicasPSO = @()
    try {
        $politicasPSO = @(Get-ADFineGrainedPasswordPolicy -Filter * -ErrorAction Stop)
    } catch { }

    $requisitos = Resolve-PasswordRequirements -DomainPolicy $politicaDominio -FineGrainedPolicies $politicasPSO

    Write-Host "`nRequisitos de la contrasena inicial en '$($script:TargetSuffix)':" -ForegroundColor Cyan
    Write-Host "  - Longitud minima: $($requisitos.MinLength) caracteres"
    if ($requisitos.ComplexityEnabled) {
        Write-Host "  - Complejidad: al menos 3 de 4 categorias (minuscula, mayuscula, digito, simbolo)"
        Write-Host "  - No puede contener el nombre de la organizacion ni partes del nombre de las cuentas"
    }
    if ($requisitos.PsoCount -gt 0) {
        Write-Host "  - Hay $($requisitos.PsoCount) politica(s) granular(es) (PSO); se exige la longitud mas alta." -ForegroundColor DarkYellow
    }
    Write-Host "  - Cada usuario debera cambiarla en su primer inicio de sesion." -ForegroundColor Gray

    $passSecure = Read-Host "`nDefina la contrasenia inicial para los usuarios migrados" -AsSecureString

    # Validacion local antes de crear nada
    $passCheck = [System.Net.NetworkCredential]::new('', $passSecure).Password
    $fallosPolitica = @(Test-InitialPassword -Password $passCheck -MinLength $requisitos.MinLength -RequireComplexity $requisitos.ComplexityEnabled)
    if ($fallosPolitica.Count -gt 0) {
        Write-Host "[ERROR] La contrasena inicial no cumple la politica del dominio: $($fallosPolitica -join '; ')." -ForegroundColor Red
        Write-Host "        No se ha creado ningun objeto." -ForegroundColor Red
        $passCheck = $null
        return
    }
    $passCheck = $null

    Write-Host "`n=== CONSTRUYENDO ENTORNO EN DOMINIO LOCAL: $($script:TargetSuffix) ===" -ForegroundColor Cyan

    # Reiniciar el registro de resultados de esta ejecucion
    $script:Results.Clear()

    # Mapas origen -> destino para resolver membresias sin ambiguedad
    $mapUsuarios  = @{}
    $mapGrupos    = @{}
    $mapContactos = @{}

    # 1. OUs
    Write-Host "`n[1/5] Recreando Unidades Organizativas..." -ForegroundColor Yellow
    $csvOUs = Import-Csv -Path "$script:CacheDir\1_OUs.csv" -Encoding UTF8
    $ousOrdenadas = $csvOUs | Sort-Object { $_.DistinguishedName.Length }

    foreach ($ou in $ousOrdenadas) {
        $nuevaRuta = Convert-DistinguishedPath -Path $ou.DistinguishedName -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN
        $parentPath = Get-ParentContainerPath -Path $nuevaRuta
        $nombreOU = Convert-DomainText -Text $ou.Name.Trim()

        if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$nuevaRuta'" -ErrorAction SilentlyContinue)) {
            try {
                New-ADOrganizationalUnit -Name $nombreOU -Path $parentPath -ErrorAction Stop
                Write-Host "   [OU CREADA] $nombreOU" -ForegroundColor Green
                Add-Result -Object $nuevaRuta -Type 'OU' -Status 'OK'
            } catch {
                Write-Warning "Fallo creando OU $nombreOU : $($_.Exception.Message)"
                Add-Result -Object $nuevaRuta -Type 'OU' -Status 'Error' -Message $_.Exception.Message
            }
        } else {
            Add-Result -Object $nuevaRuta -Type 'OU' -Status 'Omitido' -Message 'Ya existia en destino'
        }
    }

    # 2. Contactos
    Write-Host "`n[2/5] Creando Contactos..." -ForegroundColor Yellow
    if (Test-Path "$script:CacheDir\2_Contactos.csv") {
        $contactos = Import-Csv -Path "$script:CacheDir\2_Contactos.csv" -Encoding UTF8
        foreach ($c in $contactos) {
            if ([string]::IsNullOrWhiteSpace($c.Name)) { continue }

            $rutaBruta = Convert-DistinguishedPath -Path $c.TargetOU -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN
            $targetOU = Resolve-ContactTargetOu -Path $rutaBruta

            $nombreContacto = Convert-DomainText -Text ([string]$c.Name)
            $nombreSeguroRDN = ($nombreContacto -replace ',', ' -').Trim() -replace '\s+', ' '
            $nombreFiltro = $nombreSeguroRDN -replace "'", "''"

            $existe = $null
            try {
                $existe = Get-ADObject -Filter "Name -eq '$nombreFiltro' -and ObjectClass -eq 'contact'" -SearchBase $targetOU -ErrorAction Stop
            } catch { $existe = $null }

            if ($existe) {
                # Ya existe: registrar su DN para que las membresias puedan resolverlo
                $dnExistente = [string](@($existe)[0].DistinguishedName)
                $mapContactos[$c.Name.ToLower()] = $dnExistente
                $mapContactos[$nombreContacto.ToLower()] = $dnExistente
                $mapContactos[$nombreSeguroRDN.ToLower()] = $dnExistente
                $mapContactos[("CN=$($c.Name),$($c.TargetOU)").ToLower()] = $dnExistente
                Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'Omitido' -Message 'Ya existia en destino'
            } else {
                try {
                    $mailNuevo = if ($c.Mail) { Convert-DomainText -Text $c.Mail } else { $null }
                    $displayContacto = if ($c.DisplayName) { Convert-DomainText -Text $c.DisplayName } else { $nombreContacto }
                    $attr = @{ displayName = $displayContacto }
                    if ($c.GivenName)   { $attr["givenName"] = Convert-DomainText -Text $c.GivenName }
                    if ($c.Surname)     { $attr["sn"] = Convert-DomainText -Text $c.Surname }
                    if ($mailNuevo)     { $attr["mail"] = $mailNuevo }
                    if ($c.Description) { $attr["description"] = Convert-DomainText -Text $c.Description }

                    $nuevoContacto = New-ADObject -Name $nombreSeguroRDN -Type contact -Path $targetOU -OtherAttributes $attr -PassThru -ErrorAction Stop
                    Write-Host "   [CONTACTO] $nombreSeguroRDN" -ForegroundColor Green

                    # Mapa: nombre origen y DN origen -> DN real creado (el RDN puede haber cambiado)
                    $dnCreado = [string]$nuevoContacto.DistinguishedName
                    $mapContactos[$c.Name.ToLower()] = $dnCreado
                    $mapContactos[$nombreContacto.ToLower()] = $dnCreado
                    $mapContactos[$nombreSeguroRDN.ToLower()] = $dnCreado
                    $mapContactos[("CN=$($c.Name),$($c.TargetOU)").ToLower()] = $dnCreado
                    Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'OK'
                } catch {
                    Write-Warning "Error contacto '$nombreContacto': $($_.Exception.Message)"
                    Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'Error' -Message $_.Exception.Message
                }
            }
        }
    }

    # 3. Grupos
    Write-Host "`n[3/5] Creando Grupos..." -ForegroundColor Yellow
    $grupos = Import-Csv -Path "$script:CacheDir\3_Grupos.csv" -Encoding UTF8
    foreach ($g in $grupos) {
        if ([string]::IsNullOrWhiteSpace($g.Name)) { continue }
        $samOrigen = [string]$g.SamAccountName
        $sam = (Convert-SafeSamAccountName -Sam $samOrigen -Name $g.Name -Mode 'Group').Sam

        $targetOU = Convert-DistinguishedPath -Path $g.TargetOU -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN
        $mailNuevo = if ($g.Mail) { Convert-DomainText -Text $g.Mail } else { $null }
        $nombreGrupo = Convert-DomainText -Text $g.Name.Trim()

        $grupoExistente = Get-ADGroup -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue
        if ($grupoExistente) {
            $mapGrupos[$samOrigen.ToLower()] = [string](@($grupoExistente)[0].SamAccountName)
            if ($samOrigen -and $samOrigen.ToLower() -ne $sam.ToLower()) {
                $mapGrupos[$sam.ToLower()] = [string](@($grupoExistente)[0].SamAccountName)
            }
            Add-Result -Object $sam -Type 'Grupo' -Status 'Omitido' -Message 'Ya existia en destino'
        } else {
            try {
                $params = @{
                    Name           = $nombreGrupo
                    SamAccountName = $sam
                    GroupScope     = $g.GroupScope
                    GroupCategory  = $g.GroupCategory
                    Path           = $targetOU
                }
                if (-not [string]::IsNullOrWhiteSpace($g.Description)) { $params["Description"] = Convert-DomainText -Text $g.Description.Trim() }

                $nuevoGrupo = New-ADGroup @params -PassThru -ErrorAction Stop
                if ($mailNuevo) {
                    Set-ADGroup -Identity $nuevoGrupo.DistinguishedName -Add @{mail=$mailNuevo.Trim()} -ErrorAction SilentlyContinue
                }
                Write-Host "   [GRUPO] $sam" -ForegroundColor Green

                # Mapa: SAM origen -> SAM real; tambien por SAM saneado
                $mapGrupos[$samOrigen.ToLower()] = $sam
                $mapGrupos[$sam.ToLower()] = $sam
                Add-Result -Object $sam -Type 'Grupo' -Status 'OK'
            } catch {
                Write-Warning "Error grupo $sam : $($_.Exception.Message)"
                Add-Result -Object $sam -Type 'Grupo' -Status 'Error' -Message $_.Exception.Message
            }
        }
    }

    # 4. Usuarios
    # NOTA: no se desactiva la complejidad de contrasenas del dominio.
    # La contrasena inicial se valida al inicio (min. 12 caracteres, 3 de 4 categorias).
    Write-Host "`n[4/5] Creando y Configurando Usuarios..." -ForegroundColor Yellow

    $usuarios = Import-Csv -Path "$script:CacheDir\4_Usuarios.csv" -Encoding UTF8
    foreach ($u in $usuarios) {
        if ([string]::IsNullOrWhiteSpace($u.SamAccountName)) { continue }

        $samOrigen = [string]$u.SamAccountName
        $resultadoSam = Convert-SafeSamAccountName -Sam $samOrigen -Mode 'User'
        $sam = $resultadoSam.Sam
        $avisoSam = ''
        if ($resultadoSam.Truncated) {
            $avisoSam = "SAM traducido y truncado de $($resultadoSam.OriginalLength) a 20 caracteres"
        }

        $targetOU = Convert-DistinguishedPath -Path $u.TargetOU -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN
        $upnNuevo = "$sam@$($script:TargetSuffix)"
        $mailNuevo = if ($u.Mail) { Convert-DomainText -Text $u.Mail } else { "$sam@$($script:TargetSuffix)" }

        $displayName = if (-not [string]::IsNullOrWhiteSpace($u.DisplayName)) {
            $u.DisplayName.Trim()
        } elseif ($u.GivenName -or $u.Surname) {
            "$($u.GivenName) $($u.Surname)".Trim()
        } else { $sam }
        $displayName = Convert-DomainText -Text $displayName

        # CN saneado y sin colisiones dentro de la OU destino (New-ADUser usa -Name como CN)
        $cnBase = Convert-SafeCommonName -DisplayName $displayName -Fallback $sam
        $cnFiltro = $cnBase -replace "'", "''"

        $usuarioExistente = Get-ADUser -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue

        # Get-ADObject falla al resolver -SearchBase si la OU destino no existe, y ese error no lo
        # silencia -ErrorAction (salta antes de aplicar el filtro): se captura para no romper la consola.
        $cnOcupado = $null
        if (-not $usuarioExistente) {
            try {
                $cnOcupado = Get-ADObject -Filter "Name -eq '$cnFiltro'" -SearchBase $targetOU -ErrorAction Stop
            } catch {
                Add-Result -Object $sam -Type 'Usuario' -Status 'Error' -Message "OU destino no accesible o inexistente: $targetOU"
                continue
            }
        }

        if ($usuarioExistente) {
            $mapUsuarios[$samOrigen.ToLower()] = [string](@($usuarioExistente)[0].SamAccountName)
            $mapUsuarios[$sam.ToLower()] = [string](@($usuarioExistente)[0].SamAccountName)
            Add-Result -Object $sam -Type 'Usuario' -Status 'Omitido' -Message 'Ya existia en destino'
        } elseif ($cnOcupado) {
            # Hay un objeto con ese CN pero no es esta cuenta: no se duplica, se reporta
            Add-Result -Object $sam -Type 'Usuario' -Status 'Omitido' -Message "CN '$cnBase' ya existe en '$targetOU' y no corresponde a este sAMAccountName; revisar manualmente"
        } else {
            try {
                $params = @{
                    Name                  = $cnBase
                    SamAccountName        = $sam
                    UserPrincipalName     = $upnNuevo
                    DisplayName           = $displayName
                    AccountPassword       = $passSecure
                    ChangePasswordAtLogon = $true
                    Path                  = $targetOU
                    Enabled               = $true
                }
                if (-not [string]::IsNullOrWhiteSpace($u.GivenName))   { $params["GivenName"]   = Convert-DomainText -Text $u.GivenName.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Surname))     { $params["Surname"]     = Convert-DomainText -Text $u.Surname.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Department))  { $params["Department"]  = Convert-DomainText -Text $u.Department.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Title))       { $params["Title"]       = Convert-DomainText -Text $u.Title.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Description)) { $params["Description"] = Convert-DomainText -Text $u.Description.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.OfficePhone)) { $params["OfficePhone"] = $u.OfficePhone.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($mailNuevo))     { $params["EmailAddress"]= $mailNuevo.Trim() }

                $nuevoUsuario = New-ADUser @params -PassThru -ErrorAction Stop

                if ($u.Enabled -eq "False") {
                    Disable-ADAccount -Identity $nuevoUsuario.DistinguishedName
                    Write-Host "   [USUARIO (DESHABILITADO)] $sam" -ForegroundColor DarkGray
                } else {
                    Write-Host "   [USUARIO (ACTIVO)] $sam" -ForegroundColor Green
                }

                # Mapa: SAM origen -> SAM real, para resolver las membresias
                $mapUsuarios[$samOrigen.ToLower()] = $sam
                $mapUsuarios[$sam.ToLower()] = $sam
                if ($avisoSam) {
                    Add-Result -Object $sam -Type 'Usuario' -Status 'OK' -Message $avisoSam
                } else {
                    Add-Result -Object $sam -Type 'Usuario' -Status 'OK'
                }
            } catch {
                $mensajeError = $_.Exception.Message
                if ($mensajeError -match 'contras|password') {
                    $mensajeError = "$mensajeError | La contrasena inicial no cumple la politica aplicable a '$sam' (dominio o PSO). Pruebe una contrasena mas larga que no contenga el nombre de la organizacion ni partes de los nombres de usuario."
                }
                Write-Warning "Error usuario $sam (OU: $targetOU): $mensajeError"
                Add-Result -Object $sam -Type 'Usuario' -Status 'Error' -Message "$mensajeError | OU destino: $targetOU"
            }
        }
    }
    # 5. Membresias
    Write-Host "`n[5/5] Restaurando Membresias..." -ForegroundColor Yellow
    $membresias = Import-Csv -Path "$script:CacheDir\5_Membresias.csv" -Encoding UTF8
    foreach ($m in $membresias) {
        if ([string]::IsNullOrWhiteSpace($m.GroupSam)) {
            Add-Result -Object '(grupo vacio)' -Type 'Membresia' -Status 'Omitido' -Message 'GroupSam vacio en el CSV'
            continue
        }

        $resolucion = Resolve-MembershipTarget -GroupSam $m.GroupSam -MemberSam $m.MemberSam -MemberClass $m.MemberClass `
            -MemberDn $m.MemberDistinguishedName -UserMap $mapUsuarios -GroupMap $mapGrupos -ContactMap $mapContactos `
            -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN

        if ([string]::IsNullOrWhiteSpace($resolucion.Target)) {
            Add-Result -Object $resolucion.Object -Type 'Membresia' -Status $resolucion.Status -Message $resolucion.Message
            continue
        }

        try {
            Add-ADGroupMember -Identity $resolucion.Group -Members $resolucion.Target -ErrorAction Stop
            Add-Result -Object $resolucion.Object -Type 'Membresia' -Status 'OK'
        } catch {
            Write-Warning "Error membresia $($resolucion.Group) <- $($resolucion.Target) : $($_.Exception.Message)"
            Add-Result -Object $resolucion.Object -Type 'Membresia' -Status 'Error' -Message $_.Exception.Message
        }
    }

    # Informe de resultados de la importacion
    $selloTiempo = Get-Date -Format 'yyyyMMdd_HHmmss'
    $rutaInforme = Join-Path $script:CacheDir "resultado_$selloTiempo.csv"
    if ($script:Results.Count -gt 0) {
        $script:Results | Export-Csv -Path $rutaInforme -NoTypeInformation -Encoding UTF8
    } else {
        Write-Warning "No se registro ningun objeto: no se genero informe."
    }

    $resumen = Get-ResultSummary -Results $script:Results
    $totalOk      = $resumen.OK
    $totalError   = $resumen.Error
    $totalOmitido = $resumen.Omitido

    Write-Host "`n[EXITO] Construccion completada en $($script:TargetSuffix)" -ForegroundColor Green
    Write-Host "   Objetos OK: $totalOk | Omitidos: $totalOmitido | Errores: $totalError" -ForegroundColor $(if ($totalError -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "   Informe: $rutaInforme" -ForegroundColor Cyan
    if ($totalError -gt 0) {
        Write-Host "   Revise el informe: hay objetos en estado Error que deben corregirse." -ForegroundColor Yellow
    }
}

# =====================================================================
# BUCLE PRINCIPAL DEL MENU INTERACTIVO
# Solo se ejecuta cuando el archivo se lanza directamente. Al cargarlo con
# dot-sourcing (por ejemplo desde Pester) no se toca Active Directory ni
# se muestra el menu.
# =====================================================================
if ($MyInvocation.InvocationName -ne '.') {
    $erroresArranque = @(Test-MigrationPrerequisites)
    if ($erroresArranque.Count -gt 0) {
        Write-Host "[ERROR] No se cumplen los requisitos de ejecucion:" -ForegroundColor Red
        foreach ($mensajeArranque in $erroresArranque) {
            Write-Host "        - $mensajeArranque" -ForegroundColor Red
        }
        return
    }

    if (-not (Initialize-MigrationEnvironment)) { return }

    do {
        Show-Header
        Write-Host "1. Migracion Completa Automatica (Extraer Remoto + Importar Local)"
        Write-Host "2. Solo Extraer datos del Dominio Remoto (Guardar en Cache)"
        Write-Host "3. Solo Importar al Dominio Local (Desde Cache existente)"
        Write-Host "4. Salir"

        $opcion = Read-Host "`nSeleccione una opcion [1-4]"

        switch ($opcion) {
            "1" {
                if (Get-SourceConnection) {
                    Export-RemoteData
                    Write-Host "`nPresione Enter para iniciar la importacion local inmediata..."
                    Read-Host
                    Import-LocalData
                }
                pause
            }
            "2" {
                if (Get-SourceConnection) {
                    Export-RemoteData
                }
                pause
            }
            "3" {
                Import-LocalData
                pause
            }
            "4" {
                Write-Host "`nSaliendo..." -ForegroundColor Yellow
                break
            }
            default {
                Write-Host "`nOpcion invalida." -ForegroundColor Red
                Start-Sleep -Seconds 2
            }
        }
    } while ($opcion -ne "4")
}
