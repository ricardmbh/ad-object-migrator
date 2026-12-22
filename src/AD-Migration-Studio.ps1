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

 La importacion admite -WhatIf (simulacion sin escrituras), guarda un
 transcript de sesion y revierte los objetos creados si se aborta.
=============================================================================
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param ()

# ---------------------------------------------------------------------
# Estado del script. Nunca $Global: para no ensuciar la sesion del usuario
# cuando el archivo se carga desde los tests.
# ---------------------------------------------------------------------
$script:CacheDir       = "C:\AD_Migration_Cache"
$script:StudioVersion  = '2.5.0'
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
        [ValidateSet('OK','Error','Omitido','Simulado')][string]$Status,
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
        OK       = @($lista | Where-Object { $_.Status -eq 'OK' }).Count
        Error    = @($lista | Where-Object { $_.Status -eq 'Error' }).Count
        Omitido  = @($lista | Where-Object { $_.Status -eq 'Omitido' }).Count
        Simulado = @($lista | Where-Object { $_.Status -eq 'Simulado' }).Count
    }
}

# Grupos predeterminados del dominio (RID fijo en el SID): ya existen en el
# destino con el mismo nombre/SAM, a menudo de mas de 20 caracteres, y no deben
# migrarse ni recrearse truncados.
function Test-GrupoPredeterminadoDominio {
    param([string]$Sid)
    if ([string]::IsNullOrWhiteSpace($Sid)) { return $false }
    return [bool]($Sid -match '-(498|512|513|514|515|516|517|518|519|520|521|522|525|526|527|553|571|572)$')
}

# Clave estable de un grupo integrado a partir de su SID:
#   - dominio (S-1-5-21-...-RID) -> 'domain:RID' (p. ej. domain:513)
#   - integrado local (S-1-5-32-RID) -> 'builtin:RID' (p. ej. builtin:544)
# Solo se aceptan RIDs de grupos que existen por defecto en cualquier dominio.
# Devuelve $null si el SID no corresponde a un grupo integrado conocido.
function Get-GrupoIntegradoKey {
    param([string]$Sid)
    if ([string]::IsNullOrWhiteSpace($Sid)) { return $null }
    $sidLimpio = $Sid.Trim()

    if ($sidLimpio -match '^S-1-5-32-(\d+)$') {
        return "builtin:$($matches[1])"
    }
    if ($sidLimpio -match '^S-1-5-21-\d+-\d+-\d+-(\d+)$') {
        $rid = $matches[1]
        if ($rid -in @('498','512','513','514','515','516','517','518','519','520','521','522','525','526','527','553','571','572')) {
            return "domain:$rid"
        }
    }
    return $null
}

# Rutas de objetos de sistema de Exchange: contenedor de sistema (Exchange
# 5.5/2003) y OU de grupos de seguridad (Exchange 2007+). Sus objetos no se migran.
function Test-RutaExchangeSistema {
    param([string]$DistinguishedName)
    if ([string]::IsNullOrWhiteSpace($DistinguishedName)) { return $false }
    return [bool]($DistinguishedName -match '(^|,)(CN=Microsoft Exchange System Objects|OU=Microsoft Exchange Security Groups)(,|$)')
}

# Cuentas anonimas o de proceso de IIS: nombres reservados por Windows.
function Test-CuentaIIS {
    param([string]$SamAccountName)
    if ([string]::IsNullOrWhiteSpace($SamAccountName)) { return $false }
    return [bool]($SamAccountName.Trim() -match '^(IUSR|IWAM)(_|$)')
}

# Cuentas de servicio de Exchange (conocidas por nombre/SAM) o bajo su contenedor de sistema.
function Test-CuentaExchange {
    param(
        [string]$SamAccountName,
        [string]$Name,
        [string]$DisplayName,
        [string]$DistinguishedName
    )
    if (Test-RutaExchangeSistema -DistinguishedName $DistinguishedName) { return $true }
    $sam  = ([string]$SamAccountName).Trim()
    $nom  = ([string]$Name).Trim()
    $disp = ([string]$DisplayName).Trim()
    if ($sam -match '^exch(ange|service)') { return $true }
    if ($nom -match '^(Exchange(\s|$)|SystemMailbox|HealthMailbox|DiscoverySearchMailbox)') { return $true }
    if ($disp -match '^(Exchange(\s|$)|SystemMailbox|HealthMailbox|DiscoverySearchMailbox)') { return $true }
    return $false
}

# Grupos de seguridad estandar de Exchange (incluidos los heredados de Exchange 5.5/2003).
function Test-GrupoExchange {
    param(
        [string]$Name,
        [string]$SamAccountName
    )
    $nombres = @(
        'exchange domain servers',
        'exchange enterprise servers',
        'exchange services',
        'exchange install domain servers',
        'exchange servers',
        'exchange trusted subsystem',
        'exchange windows permissions',
        'exchange organization administrators',
        'exchange recipient administrators',
        'exchange view-only administrators',
        'exchange public folder administrators',
        'exchange recovery management'
    )
    $nombre = if ([string]::IsNullOrWhiteSpace($Name)) { '' } else { $Name.Trim().ToLowerInvariant() }
    if ($nombres -contains $nombre) { return $true }
    $sam = if ([string]::IsNullOrWhiteSpace($SamAccountName)) { '' } else { $SamAccountName.Trim().ToLowerInvariant() }
    if ($nombres -contains $sam) { return $true }
    # AD limita el sAMAccountName de grupo a 20 caracteres: aceptar el nombre de la
    # lista truncado por ese limite (p. ej. 'Exchange Domain Serv').
    if ($sam.Length -eq 20) {
        foreach ($candidato in $nombres) {
            if ($candidato.Length -gt 20 -and $candidato.StartsWith($sam, [System.StringComparison]::Ordinal)) { return $true }
        }
    }
    return $false
}

# Grupo de trabajo de IIS 6 (IIS_WPG): solo tiene sentido en el servidor que
# hospeda IIS; sus cuentas (IUSR/IWAM) tampoco se migran.
function Test-GrupoIIS {
    param([string]$Name, [string]$SamAccountName)
    foreach ($candidato in @($Name, $SamAccountName)) {
        if ([string]::IsNullOrWhiteSpace($candidato)) { continue }
        if ($candidato.Trim() -ieq 'IIS_WPG') { return $true }
    }
    return $false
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
# traduce y aplica el mismo limite de 20 caracteres de sAMAccountName.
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
        $limite = 20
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

# Devuelve un sAMAccountName libre a partir de uno base. Si el base ya esta en
# -Used (clave en minusculas o tabla hash), prueba sufijos -2, -3... sin pasar
# de MaxLength. Renamed indica si hubo que desambiguar.
function Resolve-UniqueSamAccountName {
    param(
        [string]$Sam,
        [System.Collections.IDictionary]$Used,
        [int]$MaxLength = 20
    )
    $base = [string]$Sam
    if ($base.Length -gt $MaxLength) { $base = $base.Substring(0, $MaxLength) }
    if ($null -eq $Used -or -not $Used.Contains($base)) {
        return [pscustomobject]@{ Sam = $base; Renamed = $false }
    }
    for ($n = 2; $n -lt 10000; $n++) {
        $sufijo = "-$n"
        $largoPrefijo = [Math]::Min($base.Length, [Math]::Max(1, $MaxLength - $sufijo.Length))
        $candidato = $base.Substring(0, $largoPrefijo) + $sufijo
        if (-not $Used.Contains($candidato)) {
            return [pscustomobject]@{ Sam = $candidato; Renamed = $true }
        }
    }
    throw "No se pudo generar un sAMAccountName unico para '$Sam'"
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

# Valor de un RDN (la parte tras el primer '='), desescapando las secuencias
# RFC 4514: \c literales y \XX en bytes UTF-8. Se detiene en la coma o el '+'
# sin escapar que cierran el primer RDN.
function Get-RdnValue {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    $inicio = $Path.IndexOf('=')
    if ($inicio -lt 1) { return $null }

    $sb = New-Object System.Text.StringBuilder
    $bytes = New-Object System.Collections.Generic.List[byte]
    $j = $inicio + 1
    while ($j -lt $Path.Length) {
        $c = $Path[$j]
        if ($c -eq '\') {
            if ($j + 1 -ge $Path.Length) { break }
            $siguiente = [string]$Path[$j + 1]
            if ($j + 2 -lt $Path.Length -and $siguiente -match '^[0-9A-Fa-f]$' -and ([string]$Path[$j + 2]) -match '^[0-9A-Fa-f]$') {
                $hex = $siguiente + [string]$Path[$j + 2]
                $bytes.Add([Convert]::ToByte($hex, 16))
                $j += 3
                continue
            }
            if ($bytes.Count -gt 0) {
                [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($bytes.ToArray()))
                $bytes.Clear()
            }
            [void]$sb.Append($siguiente)
            $j += 2
            continue
        }
        if ($c -eq ',' -or $c -eq '+') { break }
        if ($bytes.Count -gt 0) {
            [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($bytes.ToArray()))
            $bytes.Clear()
        }
        [void]$sb.Append($c)
        $j++
    }
    if ($bytes.Count -gt 0) {
        [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($bytes.ToArray()))
    }
    return $sb.ToString()
}

# Contenedor padre de una OU a partir de su DN: quita el primer RDN, respetando
# las comas escapadas (por ejemplo 'OU=Perez\, Juan,OU=Empresa,DC=...').
function Get-ParentContainerPath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    $i = 0
    while ($i -lt $Path.Length) {
        if ($Path[$i] -eq '\') { $i += 2; continue }
        if ($Path[$i] -eq ',') { return $Path.Substring($i + 1) }
        $i++
    }
    return $Path
}

# Indica si una ruta de destino (o alguno de sus contenedores padre) corresponde
# a una OU simulada con -WhatIf que no existe en el dominio destino.
function Test-OUEnSimulacion {
    param(
        [string]$Path,
        [System.Collections.IDictionary]$Simuladas
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or $null -eq $Simuladas) { return $false }
    $actual = $Path
    while (-not [string]::IsNullOrWhiteSpace($actual)) {
        if ($Simuladas.Contains($actual.ToLowerInvariant())) { return $true }
        $padre = Get-ParentContainerPath -Path $actual
        if ([string]::IsNullOrEmpty($padre) -or $padre -eq $actual) { break }
        $actual = $padre
    }
    return $false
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
        [string]$MemberSid = '',
        [System.Collections.IDictionary]$UserMap,
        [System.Collections.IDictionary]$GroupMap,
        [System.Collections.IDictionary]$ContactMap,
        [System.Collections.IDictionary]$BuiltinMap = $null,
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
        } else {
            # Grupos integrados (Domain Users, Domain Computers, Administradores...):
            # existen en todo dominio destino; se mapean por el RID de su SID para
            # no depender del idioma ni del nombre localizado.
            $claveIntegrado = Get-GrupoIntegradoKey -Sid $MemberSid
            if ($claveIntegrado -and $BuiltinMap -and $BuiltinMap.Contains($claveIntegrado)) {
                $miembroDestino = [string]$BuiltinMap[$claveIntegrado]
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

# Busca en el dominio destino el grupo que corresponde a una clave de grupo
# integrado ('domain:RID' o 'builtin:RID') usando el SID real. Devuelve su
# sAMAccountName (o su DN si no trae SAM) o $null si no se puede resolver.
function Resolve-GrupoIntegradoDestino {
    param([string]$Key)
    if ($Key -notmatch '^(domain|builtin):(\d+)$') { return $null }
    $tipo = $matches[1]
    $rid = $matches[2]

    if ($tipo -eq 'builtin') {
        $identidad = "S-1-5-32-$rid"
    } else {
        $dominioSid = $null
        if ($script:TargetDomain -and $script:TargetDomain.DomainSID) {
            $dominioSid = [string]$script:TargetDomain.DomainSID
        }
        if ([string]::IsNullOrWhiteSpace($dominioSid)) {
            try {
                $dominio = Get-ADDomain -ErrorAction Stop
                if ($dominio -and $dominio.DomainSID) { $dominioSid = [string]$dominio.DomainSID }
            } catch { $dominioSid = $null }
        }
        if ([string]::IsNullOrWhiteSpace($dominioSid)) { return $null }
        $identidad = "$dominioSid-$rid"
    }

    try {
        $grupo = @(Get-ADGroup -Identity $identidad -ErrorAction Stop)[0]
    } catch { return $null }
    if (-not $grupo) { return $null }
    if (-not [string]::IsNullOrWhiteSpace([string]$grupo.SamAccountName)) {
        return ([string]$grupo.SamAccountName).Trim()
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$grupo.DistinguishedName)) {
        return [string]$grupo.DistinguishedName
    }
    return $null
}

# ---------------------------------------------------------------------
# Consola
# ---------------------------------------------------------------------
function Show-Header {
    Clear-Host
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ("        ACTIVE DIRECTORY MIGRATION STUDIO v{0}          " -f $script:StudioVersion) -ForegroundColor Cyan
    Write-Host "   Dominio Local (Destino): $($script:TargetSuffix)" -ForegroundColor Green
    if ($WhatIfPreference) {
        Write-Host "   [SIMULACION -WhatIf] No se escribira nada en el dominio" -ForegroundColor Yellow
    }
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
    Where-Object { $_.DistinguishedName -notmatch "OU=Domain Controllers" -and -not (Test-RutaExchangeSistema -DistinguishedName $_.DistinguishedName) } |
    Select-Object @{N="Name"; E={[string]$_.Name}}, @{N="DistinguishedName"; E={[string]$_.DistinguishedName}} |
    Export-Csv -Path "$script:CacheDir\1_OUs.csv" -NoTypeInformation -Encoding UTF8 -WhatIf:$false

    # 2. Contactos
    Write-Host "2/5 Extrayendo Contactos remotos..." -ForegroundColor Yellow
    Get-ADObject -Filter 'ObjectClass -eq "contact"' -Server $script:SourceServer -Credential $script:SourceCred -Properties Name, DisplayName, GivenName, Sn, Mail, Description |
    Where-Object { -not (Test-RutaExchangeSistema -DistinguishedName $_.DistinguishedName) } |
    Select-Object `
        @{N="Name"; E={[string]$_.Name}}, `
        @{N="DisplayName"; E={[string]$_.DisplayName}}, `
        @{N="GivenName"; E={[string]$_.GivenName}}, `
        @{N="Surname"; E={[string]$_.Sn}}, `
        @{N="Mail"; E={[string]$_.Mail}}, `
        @{N="Description"; E={[string]($_.Description -join " ")}}, `
        @{N="TargetOU"; E={[string](Get-ParentContainerPath -Path $_.DistinguishedName)}} |
    Export-Csv -Path "$script:CacheDir\2_Contactos.csv" -NoTypeInformation -Encoding UTF8 -WhatIf:$false

    # 3. Grupos
    # Se excluyen los grupos predeterminados del dominio, los de Builtin, los de
    # Exchange y los que cuelgan del contenedor de sistema de Exchange.
    Write-Host "3/5 Extrayendo Grupos remotos..." -ForegroundColor Yellow
    Get-ADGroup -Filter * -Server $script:SourceServer -Credential $script:SourceCred -Properties Description, Mail |
    Where-Object { $_.IsCriticalSystemObject -ne $true -and $_.SamAccountName -notmatch "DnsAdmins|DnsUpdateProxy" -and $_.DistinguishedName -notmatch "CN=Builtin" -and -not (Test-GrupoPredeterminadoDominio -Sid ([string]$_.SID.Value)) -and -not (Test-RutaExchangeSistema -DistinguishedName $_.DistinguishedName) -and -not (Test-GrupoExchange -Name $_.Name -SamAccountName $_.SamAccountName) -and -not (Test-GrupoIIS -Name $_.Name -SamAccountName $_.SamAccountName) } |
    Select-Object `
        @{N="Name"; E={[string]$_.Name}}, `
        @{N="SamAccountName"; E={[string]$_.SamAccountName}}, `
        @{N="GroupScope"; E={[string]$_.GroupScope}}, `
        @{N="GroupCategory"; E={[string]$_.GroupCategory}}, `
        @{N="Description"; E={[string]($_.Description -join " ")}}, `
        @{N="Mail"; E={[string]$_.Mail}}, `
        @{N="TargetOU"; E={[string](Get-ParentContainerPath -Path $_.DistinguishedName)}} |
    Export-Csv -Path "$script:CacheDir\3_Grupos.csv" -NoTypeInformation -Encoding UTF8 -WhatIf:$false

    # 4. Usuarios
    Write-Host "4/5 Extrayendo Usuarios remotos..." -ForegroundColor Yellow
    Get-ADUser -Filter * -Server $script:SourceServer -Credential $script:SourceCred -Properties DisplayName, GivenName, Surname, SamAccountName, Mail, Department, Title, Description, Enabled, telephoneNumber |
    Where-Object { $_.IsCriticalSystemObject -ne $true -and $_.SID.Value -notmatch "-500$|-501$|-502$" -and $_.SamAccountName -notin @('Administrator', 'Administrador', 'Guest', 'Invitado', 'krbtgt', 'DefaultAccount') -and -not (Test-CuentaIIS -SamAccountName $_.SamAccountName) -and -not (Test-CuentaExchange -SamAccountName $_.SamAccountName -Name $_.Name -DisplayName $_.DisplayName -DistinguishedName $_.DistinguishedName) } |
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
        @{N="TargetOU"; E={[string](Get-ParentContainerPath -Path $_.DistinguishedName)}} |
    Export-Csv -Path "$script:CacheDir\4_Usuarios.csv" -NoTypeInformation -Encoding UTF8 -WhatIf:$false

    # 5. Membresias
    # Se lee el atributo Member del grupo y se resuelve cada DN con Get-ADObject:
    # Get-ADGroupMember no devuelve los contactos aunque sean miembros validos.
    Write-Host "5/5 Extrayendo Membresias remotas..." -ForegroundColor Yellow
    $gruposRemotos = Get-ADGroup -Filter * -Server $script:SourceServer -Credential $script:SourceCred -Properties Member | Where-Object { $_.IsCriticalSystemObject -ne $true -and $_.SamAccountName -notmatch "DnsAdmins|DnsUpdateProxy" -and $_.DistinguishedName -notmatch "CN=Builtin" -and -not (Test-GrupoPredeterminadoDominio -Sid ([string]$_.SID.Value)) -and -not (Test-RutaExchangeSistema -DistinguishedName $_.DistinguishedName) -and -not (Test-GrupoExchange -Name $_.Name -SamAccountName $_.SamAccountName) -and -not (Test-GrupoIIS -Name $_.Name -SamAccountName $_.SamAccountName) }
    $membresias = @(
        foreach ($g in $gruposRemotos) {
            foreach ($miembroDn in @($g.Member)) {
                if ([string]::IsNullOrWhiteSpace([string]$miembroDn)) { continue }
                $objetoMiembro = $null
                try {
                    $objetoMiembro = Get-ADObject -Identity ([string]$miembroDn) -Server $script:SourceServer -Credential $script:SourceCred -Properties SamAccountName, ObjectSid -ErrorAction Stop
                } catch {
                    $objetoMiembro = $null
                }
                if ($null -eq $objetoMiembro) { continue }
                $sidMiembro = ''
                if ($objetoMiembro.ObjectSid) { $sidMiembro = [string]$objetoMiembro.ObjectSid }
                [pscustomobject]@{
                    GroupSam                = [string]$g.SamAccountName
                    MemberSam               = [string]$objetoMiembro.SamAccountName
                    MemberClass             = [string]$objetoMiembro.ObjectClass
                    MemberDistinguishedName = [string]$objetoMiembro.DistinguishedName
                    MemberSid               = $sidMiembro
                }
            }
        }
    )
    if ($membresias.Count -eq 0) {
        Set-Content -Path "$script:CacheDir\5_Membresias.csv" -Value '"GroupSam","MemberSam","MemberClass","MemberDistinguishedName","MemberSid"' -Encoding UTF8
    } else {
        $membresias | Export-Csv -Path "$script:CacheDir\5_Membresias.csv" -NoTypeInformation -Encoding UTF8 -WhatIf:$false
    }

    # Guardar metadatos de conexion para la importacion
    [PSCustomObject]@{
        OldDomainFQDN = $script:SourceDomainFQDN
        OldDomainDN   = $script:SourceDomainDN
    } | Export-Clixml -Path "$script:CacheDir\metadata.xml"

    Write-Host "`n[EXITO] Extraccion finalizada y guardada en cache local: $script:CacheDir" -ForegroundColor Green
}

# Revierte los objetos creados en una importacion abortada. Recibe la lista en
# orden de creacion y los elimina en orden inverso con Remove-ADObject.
# Devuelve un resultado por objeto (Object/Type/Status/Message): Status
# 'Rollback' si se elimino, 'Error' si fallo y 'Simulado' con -WhatIf.
function Invoke-MigrationRollback {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [object[]]$Created
    )
    $resultados = @()
    $lista = @($Created)
    for ($i = $lista.Count - 1; $i -ge 0; $i--) {
        $objeto = $lista[$i]
        $dn = [string]$objeto.DistinguishedName
        $tipo = [string]$objeto.Type
        if ([string]::IsNullOrWhiteSpace($dn)) { continue }

        if ($PSCmdlet.ShouldProcess($dn, "Eliminar $tipo creado (rollback)")) {
            try {
                # Las OU creadas por la importacion nacen protegidas contra borrado
                # accidental; se desactiva la proteccion solo en ellas antes de borrar.
                if ($tipo -eq 'OU') {
                    Set-ADOrganizationalUnit -Identity $dn -ProtectedFromAccidentalDeletion $false -Confirm:$false -ErrorAction Stop
                }
                Remove-ADObject -Identity $dn -Recursive -Confirm:$false -ErrorAction Stop
                Write-Host "   [ROLLBACK] $tipo eliminado: $dn" -ForegroundColor Yellow
                $resultados += [pscustomobject]@{ Object = $dn; Type = $tipo; Status = 'Rollback'; Message = '' }
            } catch {
                Write-Warning "No se pudo eliminar $dn : $($_.Exception.Message)"
                $resultados += [pscustomobject]@{ Object = $dn; Type = $tipo; Status = 'Error'; Message = $_.Exception.Message }
            }
        } else {
            $resultados += [pscustomobject]@{ Object = $dn; Type = $tipo; Status = 'Simulado'; Message = '' }
        }
    }
    return $resultados
}

function Import-LocalData {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$CacheDir = $script:CacheDir
    )

    $archivoOUs = Join-Path $CacheDir '1_OUs.csv'
    if (-not (Test-Path $archivoOUs)) {
        Write-Host "`n[ERROR] No hay datos en cache. Ejecute primero la opcion de extraccion." -ForegroundColor Red
        return
    }

    $esSimulacion = [bool]$WhatIfPreference
    $selloTiempo = Get-Date -Format 'yyyyMMdd_HHmmss'
    $rutaLog = Join-Path $CacheDir "sesion_$selloTiempo.log"
    $transcriptIniciado = $false

    try {
        # Log completo de la sesion de importacion, junto al informe
        try {
            Start-Transcript -Path $rutaLog -Force -WhatIf:$false | Out-Null
            $transcriptIniciado = $true
        } catch {
            Write-Warning "No se pudo iniciar el transcript de sesion: $($_.Exception.Message)"
        }

        # Leer metadatos del dominio viejo
        if (Test-Path (Join-Path $CacheDir 'metadata.xml')) {
            $meta = Import-Clixml -Path (Join-Path $CacheDir 'metadata.xml')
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

        if ($esSimulacion) {
            Write-Host "  - [SIMULACION] No se solicita contrasena inicial: no se creara ningun objeto." -ForegroundColor DarkYellow
            # SecureString vacia: en simulacion no se llama a New-ADUser
            $passSecure = New-Object System.Security.SecureString
        } else {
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
        }

        if ($esSimulacion) {
            Write-Host "`n=== SIMULACION (-WhatIf) DE CONSTRUCCION EN DOMINIO LOCAL: $($script:TargetSuffix) ===" -ForegroundColor Cyan
        } else {
            Write-Host "`n=== CONSTRUYENDO ENTORNO EN DOMINIO LOCAL: $($script:TargetSuffix) ===" -ForegroundColor Cyan
        }
        Write-Host "    Log de sesion: $rutaLog" -ForegroundColor Gray

        # Reiniciar el registro de resultados de esta ejecucion
        $script:Results.Clear()

        # Mapas origen -> destino para resolver membresias sin ambiguedad
        $mapUsuarios  = @{}
        $mapGrupos    = @{}
        $mapContactos = @{}
        # sAMAccountName ya reservados en esta importacion (grupos y usuarios comparten espacio)
        $samsUsados = @{}
        # CN ya reservados en esta importacion (contactos, grupos y usuarios comparten el espacio de nombres de la OU)
        $cnUsados = @{}
        # OUs que en -WhatIf no se crean en destino (para no consultarlas alli)
        $ousSimuladas = @{}

        # Objetos creados en orden, para poder revertirlos si la importacion se aborta
        $creados = New-Object System.Collections.Generic.List[object]
        $importCompletado = $false
        $rollbackHecho = $false

        try {
            # 1. OUs
            Write-Host "`n[1/5] Recreando Unidades Organizativas..." -ForegroundColor Yellow
            $csvOUs = Import-Csv -Path (Join-Path $CacheDir '1_OUs.csv') -Encoding UTF8
            $ousOrdenadas = $csvOUs | Sort-Object { $_.DistinguishedName.Length }

            foreach ($ou in $ousOrdenadas) {
                $nuevaRuta = Convert-DistinguishedPath -Path $ou.DistinguishedName -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN
                $parentPath = Get-ParentContainerPath -Path $nuevaRuta
                # El nombre sale del RDN del DN calculado: una sola fuente de verdad
                $nombreOU = Get-RdnValue -Path $nuevaRuta
                if ([string]::IsNullOrWhiteSpace($nombreOU)) {
                    $nombreOU = Convert-DomainText -Text ([string]$ou.Name).Trim()
                }

                if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$nuevaRuta'" -ErrorAction SilentlyContinue)) {
                    if ($PSCmdlet.ShouldProcess($nuevaRuta, 'Crear OU')) {
                        try {
                            $nuevaOU = New-ADOrganizationalUnit -Name $nombreOU -Path $parentPath -PassThru -Confirm:$false -ErrorAction Stop
                            $dnOU = if ($nuevaOU -and $nuevaOU.DistinguishedName) { [string]$nuevaOU.DistinguishedName } else { $nuevaRuta }
                            $creados.Add([pscustomobject]@{ DistinguishedName = $dnOU; Type = 'OU'; Name = $nombreOU })
                            Write-Host "   [OU CREADA] $nombreOU" -ForegroundColor Green
                            Add-Result -Object $dnOU -Type 'OU' -Status 'OK'
                        } catch {
                            Write-Warning "Fallo creando OU $nombreOU : $($_.Exception.Message)"
                            Add-Result -Object $nuevaRuta -Type 'OU' -Status 'Error' -Message $_.Exception.Message
                        }
                    } else {
                        Write-Host "   [OU SIMULADA] $nombreOU" -ForegroundColor DarkYellow
                        $ousSimuladas[$nuevaRuta.ToLowerInvariant()] = $true
                        Add-Result -Object $nuevaRuta -Type 'OU' -Status 'Simulado'
                    }
                } else {
                    Add-Result -Object $nuevaRuta -Type 'OU' -Status 'Omitido' -Message 'Ya existia en destino'
                }
            }

            # 2. Contactos
            Write-Host "`n[2/5] Creando Contactos..." -ForegroundColor Yellow
            $rutaContactos = Join-Path $CacheDir '2_Contactos.csv'
            if (Test-Path $rutaContactos) {
                $contactos = Import-Csv -Path $rutaContactos -Encoding UTF8
                foreach ($c in $contactos) {
                    if ([string]::IsNullOrWhiteSpace($c.Name)) { continue }

                    $rutaBruta = Convert-DistinguishedPath -Path $c.TargetOU -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN
                    $targetOU = Resolve-ContactTargetOu -Path $rutaBruta

                    $nombreContacto = Convert-DomainText -Text ([string]$c.Name)
                    # Mismo saneado que los usuarios: quita ', + \ " < > ; =' y espacios repetidos
                    $nombreSeguroRDN = Convert-SafeCommonName -DisplayName $nombreContacto -Fallback $nombreContacto
                    $nombreFiltro = $nombreSeguroRDN -replace "'", "''"
                    $claveCnContacto = "$($targetOU.ToLowerInvariant())|$($nombreSeguroRDN.ToLowerInvariant())"

                    $existe = $null
                    if (-not $cnUsados.ContainsKey($claveCnContacto) -and -not (Test-OUEnSimulacion -Path $targetOU -Simuladas $ousSimuladas)) {
                        try {
                            $existe = Get-ADObject -Filter "Name -eq '$nombreFiltro'" -SearchBase $targetOU -ErrorAction Stop
                        } catch { $existe = $null }
                    }

                    $clavesContacto = @(
                        ([string]$c.Name).ToLower(),
                        $nombreContacto.ToLower(),
                        $nombreSeguroRDN.ToLower(),
                        ("CN=$($c.Name),$($c.TargetOU)").ToLower()
                    )

                    if ($cnUsados.ContainsKey($claveCnContacto)) {
                        Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'Omitido' -Message "CN '$nombreSeguroRDN' ya reservado por otro objeto de esta importacion en '$targetOU'; revisar manualmente"
                    } elseif ($existe) {
                        $objetoExistente = @($existe)[0]
                        $claseExistente = ([string]$objetoExistente.ObjectClass).ToLowerInvariant()
                        if ($claseExistente -match '^contact') {
                            # Ya existe el contacto: registrar su DN para que las membresias puedan resolverlo
                            $dnExistente = [string]$objetoExistente.DistinguishedName
                            foreach ($clave in $clavesContacto) { $mapContactos[$clave] = $dnExistente }
                            Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'Omitido' -Message 'Ya existia en destino'
                        } else {
                            # El CN lo ocupa otro objeto (usuario, grupo u OU): no se duplica
                            Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'Omitido' -Message "CN '$nombreSeguroRDN' ya existe en '$targetOU' y no corresponde a este contacto; revisar manualmente"
                        }
                    } else {
                        $dnContacto = "CN=$nombreSeguroRDN,$targetOU"
                        if ($PSCmdlet.ShouldProcess($dnContacto, "Crear contacto en $targetOU")) {
                            try {
                                $mailNuevo = if ($c.Mail) { Convert-DomainText -Text $c.Mail } else { $null }
                                $displayContacto = if ($c.DisplayName) { Convert-DomainText -Text $c.DisplayName } else { $nombreContacto }
                                $attr = @{ displayName = $displayContacto }
                                if ($c.GivenName)   { $attr["givenName"] = Convert-DomainText -Text $c.GivenName }
                                if ($c.Surname)     { $attr["sn"] = Convert-DomainText -Text $c.Surname }
                                if ($mailNuevo)     { $attr["mail"] = $mailNuevo }
                                if ($c.Description) { $attr["description"] = Convert-DomainText -Text $c.Description }

                                $nuevoContacto = New-ADObject -Name $nombreSeguroRDN -Type contact -Path $targetOU -OtherAttributes $attr -PassThru -Confirm:$false -ErrorAction Stop
                                Write-Host "   [CONTACTO] $nombreSeguroRDN" -ForegroundColor Green

                                # Mapa: nombre origen y DN origen -> DN real creado
                                $dnCreado = if ($nuevoContacto -and $nuevoContacto.DistinguishedName) { [string]$nuevoContacto.DistinguishedName } else { $dnContacto }
                                $creados.Add([pscustomobject]@{ DistinguishedName = $dnCreado; Type = 'Contacto'; Name = $nombreSeguroRDN })
                                foreach ($clave in $clavesContacto) { $mapContactos[$clave] = $dnCreado }
                                $cnUsados[$claveCnContacto] = $true
                                Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'OK'
                            } catch {
                                Write-Warning "Error contacto '$nombreContacto': $($_.Exception.Message)"
                                Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'Error' -Message $_.Exception.Message
                            }
                        } else {
                            Write-Host "   [CONTACTO SIMULADO] $nombreSeguroRDN" -ForegroundColor DarkYellow
                            foreach ($clave in $clavesContacto) { $mapContactos[$clave] = $dnContacto }
                            $cnUsados[$claveCnContacto] = $true
                            Add-Result -Object $nombreContacto -Type 'Contacto' -Status 'Simulado'
                        }
                    }
                }
            }

            # 3. Grupos
            Write-Host "`n[3/5] Creando Grupos..." -ForegroundColor Yellow
            $grupos = Import-Csv -Path (Join-Path $CacheDir '3_Grupos.csv') -Encoding UTF8
            foreach ($g in $grupos) {
                if ([string]::IsNullOrWhiteSpace($g.Name)) { continue }
                $samOrigen = [string]$g.SamAccountName
                $resultadoSam = Convert-SafeSamAccountName -Sam $samOrigen -Name $g.Name -Mode 'Group'
                $samBase = $resultadoSam.Sam
                $avisosSam = @()
                if ($resultadoSam.Truncated) {
                    $avisosSam += "SAM de grupo traducido y truncado de $($resultadoSam.OriginalLength) a 20 caracteres"
                }

                $sam = $samBase
                $renombrado = $false
                if ($samsUsados.ContainsKey($samBase.ToLower())) {
                    $sam = (Resolve-UniqueSamAccountName -Sam $samBase -Used $samsUsados).Sam
                    $renombrado = $true
                }
                $grupoExistente = Get-ADGroup -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue
                while ($grupoExistente -and $renombrado) {
                    # El candidato desambiguado ya existe en destino: reservarlo y probar el siguiente
                    $samsUsados[$sam.ToLower()] = $true
                    $sam = (Resolve-UniqueSamAccountName -Sam $samBase -Used $samsUsados).Sam
                    $grupoExistente = Get-ADGroup -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue
                }
                if ($renombrado) {
                    $avisosSam += "SAM '$samBase' en colision; renombrado a '$sam'"
                }
                $avisoSam = ($avisosSam -join '; ')

                $targetOU = Convert-DistinguishedPath -Path $g.TargetOU -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN
                $mailNuevo = if ($g.Mail) { Convert-DomainText -Text $g.Mail } else { $null }
                $nombreGrupo = Convert-DomainText -Text $g.Name.Trim()
                $nombreFiltro = $nombreGrupo -replace "'", "''"
                $claveCnGrupo = "$($targetOU.ToLowerInvariant())|$($nombreGrupo.ToLowerInvariant())"

                $cnOcupado = $null
                if (-not $grupoExistente -and -not $cnUsados.ContainsKey($claveCnGrupo) -and -not (Test-OUEnSimulacion -Path $targetOU -Simuladas $ousSimuladas)) {
                    try {
                        $cnOcupado = Get-ADObject -Filter "Name -eq '$nombreFiltro'" -SearchBase $targetOU -ErrorAction Stop
                    } catch {
                        Add-Result -Object $sam -Type 'Grupo' -Status 'Error' -Message "OU destino no accesible o inexistente: $targetOU"
                        continue
                    }
                }

                if ($grupoExistente) {
                    $samExistente = [string](@($grupoExistente)[0].SamAccountName)
                    $samsUsados[$samExistente.ToLower()] = $true
                    $mapGrupos[$samOrigen.ToLower()] = $samExistente
                    if ($sam.ToLower() -ne $samOrigen.ToLower()) { $mapGrupos[$sam.ToLower()] = $samExistente }
                    Add-Result -Object $sam -Type 'Grupo' -Status 'Omitido' -Message 'Ya existia en destino'
                } elseif ($cnUsados.ContainsKey($claveCnGrupo)) {
                    Add-Result -Object $sam -Type 'Grupo' -Status 'Omitido' -Message "CN '$nombreGrupo' ya reservado por otro objeto de esta importacion en '$targetOU'; revisar manualmente"
                } elseif ($cnOcupado) {
                    Add-Result -Object $sam -Type 'Grupo' -Status 'Omitido' -Message "CN '$nombreGrupo' ya existe en '$targetOU' y no corresponde a este grupo; revisar manualmente"
                } else {
                    $dnGrupo = "CN=$nombreGrupo,$targetOU"
                    if ($PSCmdlet.ShouldProcess($dnGrupo, "Crear grupo $sam en $targetOU")) {
                        try {
                            $params = @{
                                Name           = $nombreGrupo
                                SamAccountName = $sam
                                GroupScope     = $g.GroupScope
                                GroupCategory  = $g.GroupCategory
                                Path           = $targetOU
                            }
                            if (-not [string]::IsNullOrWhiteSpace($g.Description)) { $params["Description"] = Convert-DomainText -Text $g.Description.Trim() }

                            $nuevoGrupo = New-ADGroup @params -PassThru -Confirm:$false -ErrorAction Stop
                            $dnCreado = if ($nuevoGrupo -and $nuevoGrupo.DistinguishedName) { [string]$nuevoGrupo.DistinguishedName } else { $dnGrupo }
                            $creados.Add([pscustomobject]@{ DistinguishedName = $dnCreado; Type = 'Grupo'; Name = $sam })
                            $samsUsados[$sam.ToLower()] = $true
                            $cnUsados[$claveCnGrupo] = $true
                            if ($mailNuevo) {
                                if ($PSCmdlet.ShouldProcess($dnCreado, "Asignar mail al grupo $sam")) {
                                    Set-ADGroup -Identity $dnCreado -Add @{mail=$mailNuevo.Trim()} -Confirm:$false -ErrorAction SilentlyContinue
                                }
                            }
                            Write-Host "   [GRUPO] $sam" -ForegroundColor Green

                            # Mapa: SAM origen -> SAM real; tambien por SAM saneado
                            $mapGrupos[$samOrigen.ToLower()] = $sam
                            $mapGrupos[$sam.ToLower()] = $sam
                            if ($avisoSam) { Add-Result -Object $sam -Type 'Grupo' -Status 'OK' -Message $avisoSam }
                            else { Add-Result -Object $sam -Type 'Grupo' -Status 'OK' }
                        } catch {
                            Write-Warning "Error grupo $sam : $($_.Exception.Message)"
                            Add-Result -Object $sam -Type 'Grupo' -Status 'Error' -Message $_.Exception.Message
                        }
                    } else {
                        Write-Host "   [GRUPO SIMULADO] $sam" -ForegroundColor DarkYellow
                        $samsUsados[$sam.ToLower()] = $true
                        $cnUsados[$claveCnGrupo] = $true
                        $mapGrupos[$samOrigen.ToLower()] = $sam
                        $mapGrupos[$sam.ToLower()] = $sam
                        if ($avisoSam) { Add-Result -Object $sam -Type 'Grupo' -Status 'Simulado' -Message $avisoSam }
                        else { Add-Result -Object $sam -Type 'Grupo' -Status 'Simulado' }
                    }
                }
            }

            # 4. Usuarios
            # NOTA: no se desactiva la complejidad de contrasenas del dominio.
            # La contrasena inicial se valida al inicio (min. 12 caracteres, 3 de 4 categorias).
            Write-Host "`n[4/5] Creando y Configurando Usuarios..." -ForegroundColor Yellow

            $usuarios = Import-Csv -Path (Join-Path $CacheDir '4_Usuarios.csv') -Encoding UTF8
            foreach ($u in $usuarios) {
                if ([string]::IsNullOrWhiteSpace($u.SamAccountName)) { continue }

                $samOrigen = [string]$u.SamAccountName
                $resultadoSam = Convert-SafeSamAccountName -Sam $samOrigen -Mode 'User'
                $samBase = $resultadoSam.Sam
                $avisosSam = @()
                if ($resultadoSam.Truncated) {
                    $avisosSam += "SAM traducido y truncado de $($resultadoSam.OriginalLength) a 20 caracteres"
                }

                $sam = $samBase
                $renombrado = $false
                if ($samsUsados.ContainsKey($samBase.ToLower())) {
                    $sam = (Resolve-UniqueSamAccountName -Sam $samBase -Used $samsUsados).Sam
                    $renombrado = $true
                }
                $usuarioExistente = Get-ADUser -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue
                while ($usuarioExistente -and $renombrado) {
                    $samsUsados[$sam.ToLower()] = $true
                    $sam = (Resolve-UniqueSamAccountName -Sam $samBase -Used $samsUsados).Sam
                    $usuarioExistente = Get-ADUser -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue
                }
                if ($renombrado) {
                    $avisosSam += "SAM '$samBase' en colision; renombrado a '$sam'"
                }
                $avisoSam = ($avisosSam -join '; ')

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
                $claveCnUsuario = "$($targetOU.ToLowerInvariant())|$($cnBase.ToLowerInvariant())"

                # Get-ADObject falla al resolver -SearchBase si la OU destino no existe, y ese error no lo
                # silencia -ErrorAction (salta antes de aplicar el filtro): se captura para no romper la consola.
                $cnOcupado = $null
                if (-not $usuarioExistente -and -not $cnUsados.ContainsKey($claveCnUsuario) -and -not (Test-OUEnSimulacion -Path $targetOU -Simuladas $ousSimuladas)) {
                    try {
                        $cnOcupado = Get-ADObject -Filter "Name -eq '$cnFiltro'" -SearchBase $targetOU -ErrorAction Stop
                    } catch {
                        Add-Result -Object $sam -Type 'Usuario' -Status 'Error' -Message "OU destino no accesible o inexistente: $targetOU"
                        continue
                    }
                }

                if ($usuarioExistente) {
                    $samExistente = [string](@($usuarioExistente)[0].SamAccountName)
                    $samsUsados[$samExistente.ToLower()] = $true
                    $mapUsuarios[$samOrigen.ToLower()] = $samExistente
                    $mapUsuarios[$sam.ToLower()] = $samExistente
                    Add-Result -Object $sam -Type 'Usuario' -Status 'Omitido' -Message 'Ya existia en destino'
                } elseif ($cnUsados.ContainsKey($claveCnUsuario)) {
                    Add-Result -Object $sam -Type 'Usuario' -Status 'Omitido' -Message "CN '$cnBase' ya reservado por otro objeto de esta importacion en '$targetOU'; revisar manualmente"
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

                        if ($PSCmdlet.ShouldProcess($upnNuevo, "Crear usuario $sam en $targetOU")) {
                            $nuevoUsuario = New-ADUser @params -PassThru -Confirm:$false -ErrorAction Stop
                            $dnCreado = if ($nuevoUsuario -and $nuevoUsuario.DistinguishedName) { [string]$nuevoUsuario.DistinguishedName } else { "CN=$cnBase,$targetOU" }
                            $creados.Add([pscustomobject]@{ DistinguishedName = $dnCreado; Type = 'Usuario'; Name = $sam })
                            $samsUsados[$sam.ToLower()] = $true
                            $cnUsados[$claveCnUsuario] = $true

                            if ($u.Enabled -eq "False") {
                                if ($PSCmdlet.ShouldProcess($dnCreado, "Deshabilitar usuario $sam")) {
                                    Disable-ADAccount -Identity $dnCreado -Confirm:$false
                                    Write-Host "   [USUARIO (DESHABILITADO)] $sam" -ForegroundColor DarkGray
                                } else {
                                    Write-Host "   [USUARIO (ACTIVO, sin deshabilitar)] $sam" -ForegroundColor DarkYellow
                                }
                            } else {
                                Write-Host "   [USUARIO (ACTIVO)] $sam" -ForegroundColor Green
                            }

                            # Mapa: SAM origen -> SAM real, para resolver las membresias
                            $mapUsuarios[$samOrigen.ToLower()] = $sam
                            $mapUsuarios[$sam.ToLower()] = $sam
                            if ($avisoSam) { Add-Result -Object $sam -Type 'Usuario' -Status 'OK' -Message $avisoSam }
                            else { Add-Result -Object $sam -Type 'Usuario' -Status 'OK' }
                        } else {
                            Write-Host "   [USUARIO SIMULADO] $sam" -ForegroundColor DarkYellow
                            $samsUsados[$sam.ToLower()] = $true
                            $cnUsados[$claveCnUsuario] = $true
                            $mapUsuarios[$samOrigen.ToLower()] = $sam
                            $mapUsuarios[$sam.ToLower()] = $sam
                            if ($avisoSam) { Add-Result -Object $sam -Type 'Usuario' -Status 'Simulado' -Message $avisoSam }
                            else { Add-Result -Object $sam -Type 'Usuario' -Status 'Simulado' }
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
            $membresias = Import-Csv -Path (Join-Path $CacheDir '5_Membresias.csv') -Encoding UTF8
            # Grupos integrados del destino que aparezcan como miembro: se resuelven por
            # el RID de su SID una sola vez por ejecucion (nombres localizados incluidos).
            $mapIntegrados = @{}
            foreach ($m in $membresias) {
                $claveIntegrado = Get-GrupoIntegradoKey -Sid ([string]$m.MemberSid)
                if (-not $claveIntegrado -or $mapIntegrados.ContainsKey($claveIntegrado)) { continue }
                $destinoIntegrado = Resolve-GrupoIntegradoDestino -Key $claveIntegrado
                if (-not [string]::IsNullOrWhiteSpace($destinoIntegrado)) {
                    $mapIntegrados[$claveIntegrado] = $destinoIntegrado
                }
            }
            foreach ($m in $membresias) {
                if ([string]::IsNullOrWhiteSpace($m.GroupSam)) {
                    Add-Result -Object '(grupo vacio)' -Type 'Membresia' -Status 'Omitido' -Message 'GroupSam vacio en el CSV'
                    continue
                }

                $resolucion = Resolve-MembershipTarget -GroupSam $m.GroupSam -MemberSam $m.MemberSam -MemberClass $m.MemberClass `
                    -MemberDn $m.MemberDistinguishedName -MemberSid ([string]$m.MemberSid) -UserMap $mapUsuarios -GroupMap $mapGrupos -ContactMap $mapContactos `
                    -BuiltinMap $mapIntegrados -OldDomainDN $oldDomainDN -NewDomainDN $script:TargetDomainDN

                if ([string]::IsNullOrWhiteSpace($resolucion.Target)) {
                    Add-Result -Object $resolucion.Object -Type 'Membresia' -Status $resolucion.Status -Message $resolucion.Message
                    continue
                }

                if ($PSCmdlet.ShouldProcess($resolucion.Group, "Agregar miembro $($resolucion.Target) al grupo $($resolucion.Group)")) {
                    try {
                        if (([string]$m.MemberClass).ToLowerInvariant() -match 'contact') {
                            # Add-ADGroupMember no resuelve contactos por DN; Set-ADGroup con el
                            # atributo member si los agrega.
                            Set-ADGroup -Identity $resolucion.Group -Add @{ member = $resolucion.Target } -Confirm:$false -ErrorAction Stop
                        } else {
                            Add-ADGroupMember -Identity $resolucion.Group -Members $resolucion.Target -Confirm:$false -ErrorAction Stop
                        }
                        Add-Result -Object $resolucion.Object -Type 'Membresia' -Status 'OK'
                    } catch {
                        Write-Warning "Error membresia $($resolucion.Group) <- $($resolucion.Target) : $($_.Exception.Message)"
                        Add-Result -Object $resolucion.Object -Type 'Membresia' -Status 'Error' -Message $_.Exception.Message
                    }
                } else {
                    Write-Host "   [MEMBRESIA SIMULADA] $($resolucion.Object)" -ForegroundColor DarkYellow
                    Add-Result -Object $resolucion.Object -Type 'Membresia' -Status 'Simulado'
                }
            }

            $importCompletado = $true
        } catch {
            Write-Host "`n[ERROR] Importacion abortada: $($_.Exception.Message)" -ForegroundColor Red
        } finally {
            if (-not $importCompletado -and -not $esSimulacion -and -not $rollbackHecho -and $creados.Count -gt 0) {
                $rollbackHecho = $true
                Write-Host "`n[ROLLBACK] Revirtiendo $($creados.Count) objeto(s) creado(s) en orden inverso..." -ForegroundColor Yellow
                $resRollback = @(Invoke-MigrationRollback -Created $creados)
                $rutaRollback = Join-Path $CacheDir "rollback_$selloTiempo.csv"
                if ($resRollback.Count -gt 0) {
                    $resRollback | Export-Csv -Path $rutaRollback -NoTypeInformation -Encoding UTF8 -WhatIf:$false
                }
                $rollbackOk = @($resRollback | Where-Object { $_.Status -eq 'Rollback' }).Count
                $rollbackError = @($resRollback | Where-Object { $_.Status -eq 'Error' }).Count
                Write-Host "   Rollback: $rollbackOk eliminado(s), $rollbackError fallo(s). Informe: $rutaRollback" -ForegroundColor $(if ($rollbackError -gt 0) { 'Red' } else { 'Yellow' })
            }
        }

        if (-not $importCompletado) { return }

        # Informe de resultados de la importacion (o de la simulacion)
        $prefijoInforme = if ($esSimulacion) { 'simulacion' } else { 'resultado' }
        $rutaInforme = Join-Path $CacheDir "$($prefijoInforme)_$selloTiempo.csv"
        if ($script:Results.Count -gt 0) {
            $script:Results | Export-Csv -Path $rutaInforme -NoTypeInformation -Encoding UTF8 -WhatIf:$false
        } else {
            Write-Warning "No se registro ningun objeto: no se genero informe."
        }

        $resumen = Get-ResultSummary -Results $script:Results
        $totalOk      = $resumen.OK
        $totalError   = $resumen.Error
        $totalOmitido = $resumen.Omitido
        $totalSimulado = $resumen.Simulado

        if ($esSimulacion) {
            Write-Host "`n[SIMULACION] No se ha modificado el dominio $($script:TargetSuffix) (-WhatIf)." -ForegroundColor Yellow
            Write-Host "   Objetos simulados: $totalSimulado | Ya existentes: $totalOmitido | Errores: $totalError" -ForegroundColor $(if ($totalError -gt 0) { 'Yellow' } else { 'Green' })
            Write-Host "   Informe de simulacion: $rutaInforme" -ForegroundColor Cyan
        } else {
            Write-Host "`n[EXITO] Construccion completada en $($script:TargetSuffix)" -ForegroundColor Green
            Write-Host "   Objetos OK: $totalOk | Omitidos: $totalOmitido | Errores: $totalError" -ForegroundColor $(if ($totalError -gt 0) { 'Yellow' } else { 'Green' })
            Write-Host "   Informe: $rutaInforme" -ForegroundColor Cyan
            if ($totalError -gt 0) {
                Write-Host "   Revise el informe: hay objetos en estado Error que deben corregirse." -ForegroundColor Yellow
            }
        }
        Write-Host "   Log de sesion: $rutaLog" -ForegroundColor Cyan
    } finally {
        if ($transcriptIniciado) {
            try { Stop-Transcript | Out-Null } catch { }
        }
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
