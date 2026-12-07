<#
=============================================================================
 AD MIGRATION STUDIO (Suite Centralizada Todo-en-Uno)
 Ejecutar en el Servidor/PC del NUEVO dominio.
=============================================================================
#>
#Requires -Modules ActiveDirectory
#Requires -RunAsAdministrator

[CmdletBinding()]
param ()

# Variables globales de configuracion
$Global:CacheDir = "C:\AD_Migration_Cache"
$Global:TargetDomain = Get-ADDomain
$Global:TargetDomainDN = $Global:TargetDomain.DistinguishedName
$Global:TargetSuffix   = $Global:TargetDomain.DNSRoot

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

# Mapa de etiquetas del dominio: origen -> destino (ej. origen -> destino).
# Se construye comparando ambos FQDN etiqueta por etiqueta.
$Global:TextMap = [ordered]@{}

function Initialize-TextMap {
    param(
        [string]$OldFQDN,
        [string]$NewFQDN
    )
    $Global:TextMap = [ordered]@{}
    if ([string]::IsNullOrWhiteSpace($OldFQDN) -or [string]::IsNullOrWhiteSpace($NewFQDN)) { return }

    $viejo = $OldFQDN.ToLowerInvariant().Split('.')
    $nuevo = $NewFQDN.ToLowerInvariant().Split('.')
    $total = [Math]::Min($viejo.Count, $nuevo.Count)

    if ($viejo.Count -ne $nuevo.Count) {
        Write-Warning "Origen y destino tienen distinta cantidad de etiquetas DNS ($($viejo.Count) vs $($nuevo.Count)). Revise el mapeo generado antes de importar."
    }

    for ($i = 0; $i -lt $total; $i++) {
        if ($viejo[$i] -and $viejo[$i] -ne $nuevo[$i]) {
            $Global:TextMap[$viejo[$i]] = $nuevo[$i]
        }
    }
    if ($Global:TextMap.Count -gt 0) {
        $pares = $Global:TextMap.GetEnumerator() | ForEach-Object { "$($_.Key) -> $($_.Value)" }
        Write-Host "[MAPEO] Etiquetas de dominio: $($pares -join ', ')" -ForegroundColor DarkCyan
    }
}

# Sustituye etiquetas del dominio antiguo por las nuevas en cualquier texto.
# Respeta limites de palabra (no toca 'origenes' ni 'destino'), conserva mayusculas
# y es idempotente: ejecutarlo dos veces no cambia el resultado.
function Convert-DomainText {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }

    $resultado = $Text
    $ini = '(?<![A-Za-z0-9])'
    $fin = '(?![A-Za-z0-9])'

    foreach ($clave in @($Global:TextMap.Keys)) {
        $valor = [string]$Global:TextMap[$clave]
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

function Show-Header {
    Clear-Host
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "        ACTIVE DIRECTORY MIGRATION STUDIO v2.3.1          " -ForegroundColor Cyan
    Write-Host "   Dominio Local (Destino): $($Global:TargetSuffix)" -ForegroundColor Green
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
        if ($test.DNSRoot -eq $Global:TargetSuffix) {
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
    if (-not (Test-Path $Global:CacheDir)) {
        New-Item -ItemType Directory -Path $Global:CacheDir -Force | Out-Null
    }

    Write-Host "`n=== INICIANDO EXTRACCION REMOTA DESDE $($script:SourceDomainFQDN) ===" -ForegroundColor Cyan

    # 1. OUs
    Write-Host "1/5 Extrayendo Unidades Organizativas remotas..." -ForegroundColor Yellow
    Get-ADOrganizationalUnit -Filter * -Server $script:SourceServer -Credential $script:SourceCred | 
    Where-Object { $_.DistinguishedName -notmatch "OU=Domain Controllers" } | 
    Select-Object @{N="Name"; E={[string]$_.Name}}, @{N="DistinguishedName"; E={[string]$_.DistinguishedName}} | 
    Export-Csv -Path "$Global:CacheDir\1_OUs.csv" -NoTypeInformation -Encoding UTF8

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
    Export-Csv -Path "$Global:CacheDir\2_Contactos.csv" -NoTypeInformation -Encoding UTF8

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
    Export-Csv -Path "$Global:CacheDir\3_Grupos.csv" -NoTypeInformation -Encoding UTF8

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
    Export-Csv -Path "$Global:CacheDir\4_Usuarios.csv" -NoTypeInformation -Encoding UTF8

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
    $membresias | Export-Csv -Path "$Global:CacheDir\5_Membresias.csv" -NoTypeInformation -Encoding UTF8

    # Guardar metadatos de conexion para la importacion
    [PSCustomObject]@{
        OldDomainFQDN = $script:SourceDomainFQDN
        OldDomainDN   = $script:SourceDomainDN
    } | Export-Clixml -Path "$Global:CacheDir\metadata.xml"

    Write-Host "`n[EXITO] Extraccion finalizada y guardada en cache local: $Global:CacheDir" -ForegroundColor Green
}

function Import-LocalData {
    if (-not (Test-Path "$Global:CacheDir\1_OUs.csv")) {
        Write-Host "`n[ERROR] No hay datos en cache. Ejecute primero la opcion de extraccion." -ForegroundColor Red
        return
    }

    # Leer metadatos del dominio viejo
    if (Test-Path "$Global:CacheDir\metadata.xml") {
        $meta = Import-Clixml -Path "$Global:CacheDir\metadata.xml"
        $oldDomainDN = $meta.OldDomainDN
        $oldDomainFQDN = $meta.OldDomainFQDN
    } else {
        $oldDomainFQDN = Read-Host "`nIngrese el FQDN del dominio viejo"
        $oldDomainDN = ($oldDomainFQDN.Split('.') | ForEach-Object { "DC=$_" }) -join ','
    }

    # Mapa de sustitucion de etiquetas del dominio antiguo en nombres, correos y descripciones
    Initialize-TextMap -OldFQDN $oldDomainFQDN -NewFQDN $Global:TargetSuffix

    # Contrasena inicial: se lee sin mostrarla en pantalla y se valida antes de empezar.
    # No se modifica la politica de contrasenas del dominio.
    # Politica real del dominio destino (solo lectura)
    $minLongitud = 12
    $requiereComplejidad = $true
    try {
        $politicaDominio = Get-ADDefaultDomainPasswordPolicy -Identity $Global:TargetSuffix -ErrorAction Stop
        if ($politicaDominio.MinPasswordLength -gt 0) { $minLongitud = [int]$politicaDominio.MinPasswordLength }
        $requiereComplejidad = [bool]$politicaDominio.ComplexityEnabled
    } catch {
        Write-Warning "No se pudo leer la politica de contrasenas del dominio: $($_.Exception.Message). Se usan valores por defecto."
    }

    # Politicas granulares (PSO): avisar con la longitud mas exigente
    $politicasPSO = @()
    try {
        $politicasPSO = @(Get-ADFineGrainedPasswordPolicy -Filter * -ErrorAction Stop)
        foreach ($pso in $politicasPSO) {
            if ($pso.MinPasswordLength -gt $minLongitud) { $minLongitud = [int]$pso.MinPasswordLength }
        }
    } catch { }

    if ($minLongitud -lt 12) { $minLongitud = 12 }  # suelo de seguridad propio

    Write-Host "`nRequisitos de la contrasena inicial en '$($Global:TargetSuffix)':" -ForegroundColor Cyan
    Write-Host "  - Longitud minima: $minLongitud caracteres"
    if ($requiereComplejidad) {
        Write-Host "  - Complejidad: al menos 3 de 4 categorias (minuscula, mayuscula, digito, simbolo)"
        Write-Host "  - No puede contener el nombre de la organizacion ni partes del nombre de las cuentas"
    }
    if ($politicasPSO.Count -gt 0) {
        Write-Host "  - Hay $($politicasPSO.Count) politica(s) granular(es) (PSO); se exige la longitud mas alta." -ForegroundColor DarkYellow
    }
    Write-Host "  - Cada usuario debera cambiarla en su primer inicio de sesion." -ForegroundColor Gray

    $passSecure = Read-Host "`nDefina la contrasenia inicial para los usuarios migrados" -AsSecureString

    # Validacion local antes de crear nada
    $passCheck = [System.Net.NetworkCredential]::new('', $passSecure).Password
    $categorias = 0
    if ($passCheck -cmatch '[a-z]')            { $categorias++ }
    if ($passCheck -cmatch '[A-Z]')            { $categorias++ }
    if ($passCheck -match '\d')                { $categorias++ }
    if ($passCheck -match '[^a-zA-Z0-9]')      { $categorias++ }

    $fallosPolitica = @()
    if ($passCheck.Length -lt $minLongitud) { $fallosPolitica += "longitud $($passCheck.Length) (minimo $minLongitud)" }
    if ($requiereComplejidad -and $categorias -lt 3) { $fallosPolitica += "$categorias de 4 categorias (minimo 3)" }
    if ($fallosPolitica.Count -gt 0) {
        Write-Host "[ERROR] La contrasena inicial no cumple la politica del dominio: $($fallosPolitica -join '; ')." -ForegroundColor Red
        Write-Host "        No se ha creado ningun objeto." -ForegroundColor Red
        $passCheck = $null
        return
    }
    $passCheck = $null

    Write-Host "`n=== CONSTRUYENDO ENTORNO EN DOMINIO LOCAL: $($Global:TargetSuffix) ===" -ForegroundColor Cyan

    # Reiniciar el registro de resultados de esta ejecucion
    $script:Results.Clear()

    # Mapas origen -> destino para resolver membresias sin ambiguedad
    $mapUsuarios  = @{}
    $mapGrupos    = @{}
    $mapContactos = @{}

    # 1. OUs
    Write-Host "`n[1/5] Recreando Unidades Organizativas..." -ForegroundColor Yellow
    $csvOUs = Import-Csv -Path "$Global:CacheDir\1_OUs.csv" -Encoding UTF8
    $ousOrdenadas = $csvOUs | Sort-Object { $_.DistinguishedName.Length }

    foreach ($ou in $ousOrdenadas) {
        $nuevaRuta = Convert-DomainText ($ou.DistinguishedName -replace [regex]::Escape($oldDomainDN), $Global:TargetDomainDN)
        $parentPath = $nuevaRuta -replace '^OU=[^,]+,',''
        $nombreOU = Convert-DomainText $ou.Name.Trim()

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
    if (Test-Path "$Global:CacheDir\2_Contactos.csv") {
        $contactos = Import-Csv -Path "$Global:CacheDir\2_Contactos.csv" -Encoding UTF8
        foreach ($c in $contactos) {
            if ([string]::IsNullOrWhiteSpace($c.Name)) { continue }

            $rutaBruta = Convert-DomainText ($c.TargetOU -replace [regex]::Escape($oldDomainDN), $Global:TargetDomainDN)
            $targetOU = if ($rutaBruta -match '((?:OU|CN)=.+)$') { $matches[1] } else { $rutaBruta }

            $nombreContacto = Convert-DomainText ([string]$c.Name)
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
                    $mailNuevo = if ($c.Mail) { Convert-DomainText $c.Mail } else { $null }
                    $displayContacto = if ($c.DisplayName) { Convert-DomainText $c.DisplayName } else { $nombreContacto }
                    $attr = @{ displayName = $displayContacto }
                    if ($c.GivenName)   { $attr["givenName"] = Convert-DomainText $c.GivenName }
                    if ($c.Surname)     { $attr["sn"] = Convert-DomainText $c.Surname }
                    if ($mailNuevo)     { $attr["mail"] = $mailNuevo }
                    if ($c.Description) { $attr["description"] = Convert-DomainText $c.Description }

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
    $grupos = Import-Csv -Path "$Global:CacheDir\3_Grupos.csv" -Encoding UTF8
    foreach ($g in $grupos) {
        if ([string]::IsNullOrWhiteSpace($g.Name)) { continue }
        $sam = if ($g.SamAccountName -and $g.SamAccountName -notmatch "ADPropertyValueCollection") { 
            $g.SamAccountName.Trim() 
        } else { 
            ($g.Name -replace '["/\\\[\]:;|=,+*?<>@]', '').Trim() 
        }
        $samOrigen = [string]$g.SamAccountName
        $sam = Convert-DomainText $sam
        if ($sam.Length -gt 256) { $sam = $sam.Substring(0, 256) }

        $targetOU = Convert-DomainText ($g.TargetOU -replace [regex]::Escape($oldDomainDN), $Global:TargetDomainDN)
        $mailNuevo = if ($g.Mail) { Convert-DomainText $g.Mail } else { $null }
        $nombreGrupo = Convert-DomainText $g.Name.Trim()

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
                if (-not [string]::IsNullOrWhiteSpace($g.Description)) { $params["Description"] = Convert-DomainText $g.Description.Trim() }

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

    $usuarios = Import-Csv -Path "$Global:CacheDir\4_Usuarios.csv" -Encoding UTF8
    foreach ($u in $usuarios) {
        if ([string]::IsNullOrWhiteSpace($u.SamAccountName)) { continue }
        
        $samOrigen = [string]$u.SamAccountName
        $sam = Convert-DomainText ([string]$u.SamAccountName)
        $sam = ($sam -replace '["/\\\[\]:;|=,+*?<>@ ]', '').ToLower().Trim()
        $avisoSam = ''
        if ($sam.Length -gt 20) {
            $avisoSam = "SAM traducido y truncado de $($sam.Length) a 20 caracteres"
            $sam = $sam.Substring(0, 20)
        }

        $targetOU = Convert-DomainText ($u.TargetOU -replace [regex]::Escape($oldDomainDN), $Global:TargetDomainDN)
        $upnNuevo = "$sam@$($Global:TargetSuffix)"
        $mailNuevo = if ($u.Mail) { Convert-DomainText $u.Mail } else { "$sam@$($Global:TargetSuffix)" }

        $displayName = if (-not [string]::IsNullOrWhiteSpace($u.DisplayName)) { 
            $u.DisplayName.Trim() 
        } elseif ($u.GivenName -or $u.Surname) { 
            "$($u.GivenName) $($u.Surname)".Trim() 
        } else { $sam }
        $displayName = Convert-DomainText $displayName

        # CN saneado y sin colisiones dentro de la OU destino (New-ADUser usa -Name como CN)
        $cnBase = ($displayName -replace '[,+\\"<>;=]', ' ').Trim() -replace '\s+', ' '
        if ([string]::IsNullOrWhiteSpace($cnBase)) { $cnBase = $sam }
        if ($cnBase.Length -gt 64) { $cnBase = $cnBase.Substring(0, 64).Trim() }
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
                if (-not [string]::IsNullOrWhiteSpace($u.GivenName))   { $params["GivenName"]   = Convert-DomainText $u.GivenName.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Surname))     { $params["Surname"]     = Convert-DomainText $u.Surname.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Department))  { $params["Department"]  = Convert-DomainText $u.Department.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Title))       { $params["Title"]       = Convert-DomainText $u.Title.Trim() }
                if (-not [string]::IsNullOrWhiteSpace($u.Description)) { $params["Description"] = Convert-DomainText $u.Description.Trim() }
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
    $membresias = Import-Csv -Path "$Global:CacheDir\5_Membresias.csv" -Encoding UTF8
    foreach ($m in $membresias) {
        if ([string]::IsNullOrWhiteSpace($m.GroupSam)) {
            Add-Result -Object '(grupo vacio)' -Type 'Membresia' -Status 'Omitido' -Message 'GroupSam vacio en el CSV'
            continue
        }

        # Grupo destino: usar el SAM real creado (puede haber cambiado al sanearse)
        $grupoDestino = if ($mapGrupos.ContainsKey($m.GroupSam.ToLower())) { $mapGrupos[$m.GroupSam.ToLower()] } else { $m.GroupSam }

        $clase = ([string]$m.MemberClass).ToLower()
        $miembroDestino = $null

        if ($clase -match 'contact') {
            # Contactos: resolver por DN origen, por CN o por nombre saneado; si no, traducir el DN
            $dnOrigen = ([string]$m.MemberDistinguishedName).ToLower()
            if ($dnOrigen -and $mapContactos.ContainsKey($dnOrigen)) {
                $miembroDestino = $mapContactos[$dnOrigen]
            } else {
                $cnCrudo = if ($m.MemberDistinguishedName -match '^CN=((?:[^,\\]|\\.)+),') { $matches[1] } else { '' }
                $cnPlano = $cnCrudo -replace '\\(.)', '$1'
                $cnSaneado = ($cnPlano -replace ',', ' -').Trim()
                $cnPlano = Convert-DomainText $cnPlano
                $cnSaneado = Convert-DomainText $cnSaneado
                if ($cnPlano -and $mapContactos.ContainsKey($cnPlano.ToLower())) {
                    $miembroDestino = $mapContactos[$cnPlano.ToLower()]
                } elseif ($cnSaneado -and $mapContactos.ContainsKey($cnSaneado.ToLower())) {
                    $miembroDestino = $mapContactos[$cnSaneado.ToLower()]
                } elseif (-not [string]::IsNullOrWhiteSpace($m.MemberDistinguishedName)) {
                    $miembroDestino = Convert-DomainText ($m.MemberDistinguishedName -replace [regex]::Escape($oldDomainDN), $Global:TargetDomainDN)
                }
            }
        } else {
            # Usuarios y grupos: resolver SAM origen -> SAM destino
            $samMiembro = [string]$m.MemberSam
            if ([string]::IsNullOrWhiteSpace($samMiembro)) {
                Add-Result -Object "$grupoDestino <- (sin SAM)" -Type 'Membresia' -Status 'Error' -Message 'Miembro sin SamAccountName'
                continue
            }
            if ($mapUsuarios.ContainsKey($samMiembro.ToLower())) {
                $miembroDestino = $mapUsuarios[$samMiembro.ToLower()]
            } elseif ($mapGrupos.ContainsKey($samMiembro.ToLower())) {
                $miembroDestino = $mapGrupos[$samMiembro.ToLower()]
            } elseif ($samMiembro.EndsWith('$')) {
                # Cuentas de equipo: esta herramienta no migra equipos
                Add-Result -Object "$grupoDestino <- $samMiembro" -Type 'Membresia' -Status 'Omitido' -Message 'Cuenta de equipo: no se migran equipos'
                continue
            } else {
                Add-Result -Object "$grupoDestino <- $samMiembro" -Type 'Membresia' -Status 'Omitido' -Message 'Miembro no creado o excluido en origen (cuenta de servicio, cuenta integrada o creacion fallida)'
                continue
            }
        }

        if ([string]::IsNullOrWhiteSpace($miembroDestino)) {
            Add-Result -Object "$grupoDestino <- $($m.MemberSam)$($m.MemberDistinguishedName)" -Type 'Membresia' -Status 'Omitido' -Message 'El objeto del miembro no se creo en destino (ver el error de Contacto/Usuario correspondiente)'
            continue
        }

        try {
            Add-ADGroupMember -Identity $grupoDestino -Members $miembroDestino -ErrorAction Stop
            Add-Result -Object "$grupoDestino <- $miembroDestino" -Type 'Membresia' -Status 'OK'
        } catch {
            Write-Warning "Error membresia $grupoDestino <- $miembroDestino : $($_.Exception.Message)"
            Add-Result -Object "$grupoDestino <- $miembroDestino" -Type 'Membresia' -Status 'Error' -Message $_.Exception.Message
        }
    }

    # Informe de resultados de la importacion
    $selloTiempo = Get-Date -Format 'yyyyMMdd_HHmmss'
    $rutaInforme = Join-Path $Global:CacheDir "resultado_$selloTiempo.csv"
    if ($script:Results.Count -gt 0) {
        $script:Results | Export-Csv -Path $rutaInforme -NoTypeInformation -Encoding UTF8
    } else {
        Write-Warning "No se registro ningun objeto: no se genero informe."
    }

    $totalOk     = @($script:Results | Where-Object { $_.Status -eq 'OK' }).Count
    $totalError  = @($script:Results | Where-Object { $_.Status -eq 'Error' }).Count
    $totalOmitido = @($script:Results | Where-Object { $_.Status -eq 'Omitido' }).Count

    Write-Host "`n[EXITO] Construccion completada en $($Global:TargetSuffix)" -ForegroundColor Green
    Write-Host "   Objetos OK: $totalOk | Omitidos: $totalOmitido | Errores: $totalError" -ForegroundColor $(if ($totalError -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "   Informe: $rutaInforme" -ForegroundColor Cyan
    if ($totalError -gt 0) {
        Write-Host "   Revise el informe: hay objetos en estado Error que deben corregirse." -ForegroundColor Yellow
    }
}

# =====================================================================
# BUCLE PRINCIPAL DEL MENU INTERACTIVO
# =====================================================================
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
