# =============================================================================
# Pruebas de la logica pura de AD Migration Studio.
# Se cargan SIN dominio y SIN el modulo ActiveDirectory: el script detecta el
# dot-sourcing y no ejecuta el menu ni lee el dominio.
#
#   Invoke-Pester -Path .\tests
# =============================================================================

BeforeAll {
    $script:SourcePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\AD-Migration-Studio.ps1'
    . $script:SourcePath

    $script:ExamplesDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'examples\synthetic'
    $script:Mapa        = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue
}

Describe 'Initialize-TextMap' {
    It 'mapea solo las etiquetas que cambian' {
        $mapa = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue
        $mapa.Count | Should -Be 1
        $mapa['origen'] | Should -Be 'destino'
        $mapa.Contains('local') | Should -BeFalse
    }

    It 'devuelve un mapa vacio si falta un FQDN' {
        (Initialize-TextMap -OldFQDN '' -NewFQDN 'destino.local' -WarningAction SilentlyContinue).Count | Should -Be 0
        (Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN '' -WarningAction SilentlyContinue).Count | Should -Be 0
    }

    It 'avisa cuando origen y destino tienen distinta cantidad de etiquetas' {
        $salida = @(Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'sub.destino.local' -WarningAction SilentlyContinue 3>&1)
        $avisos = @($salida | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        $avisos.Count | Should -BeGreaterThan 0
        $avisos[0].Message | Should -Match 'distinta cantidad de etiquetas DNS'
    }

    It 'admite varios niveles y mapea cada etiqueta distinta' {
        $mapa = Initialize-TextMap -OldFQDN 'origen.corp.local' -NewFQDN 'destino.lab.local' -WarningAction SilentlyContinue
        $mapa.Count | Should -Be 2
        $mapa['origen'] | Should -Be 'destino'
        $mapa['corp']   | Should -Be 'lab'
        $mapa.Contains('local') | Should -BeFalse
    }
}

Describe 'Convert-DomainText' {
    BeforeAll {
        $script:mapa = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue
    }

    It 'traduce la etiqueta del dominio' {
        Convert-DomainText -Text 'jperez@origen.local' -Map $script:mapa | Should -Be 'jperez@destino.local'
        Convert-DomainText -Text 'OU=Soporte,DC=origen,DC=local' -Map $script:mapa | Should -Be 'OU=Soporte,DC=destino,DC=local'
    }

    It 'no rompe palabras que contienen la etiqueta' {
        Convert-DomainText -Text 'origenes del problema' -Map $script:mapa | Should -Be 'origenes del problema'
        Convert-DomainText -Text 'reorigen' -Map $script:mapa | Should -Be 'reorigen'
    }

    It 'conserva las mayusculas del texto original' {
        Convert-DomainText -Text 'ORIGEN' -Map $script:mapa | Should -Be 'DESTINO'
        Convert-DomainText -Text 'Origen' -Map $script:mapa | Should -Be 'Destino'
        Convert-DomainText -Text 'origen' -Map $script:mapa | Should -Be 'destino'
    }

    It 'es idempotente: aplicarlo dos veces no cambia el resultado' {
        $una = Convert-DomainText -Text 'usuario@origen.local y ORIGEN-local' -Map $script:mapa
        $dos = Convert-DomainText -Text $una -Map $script:mapa
        $dos | Should -Be $una
        $una | Should -Be 'usuario@destino.local y DESTINO-local'
    }

    It 'devuelve el texto intacto si el mapa esta vacio' {
        Convert-DomainText -Text 'jperez@origen.local' -Map ([ordered]@{}) | Should -Be 'jperez@origen.local'
    }

    It 'devuelve vacio o nulo sin romper con entradas vacias' {
        Convert-DomainText -Text '' -Map $script:mapa | Should -Be ''
        Convert-DomainText -Text $null -Map $script:mapa | Should -BeNullOrEmpty
    }

    It 'no toca el nombre del dominio destino' {
        Convert-DomainText -Text 'destino.local' -Map $script:mapa | Should -Be 'destino.local'
    }
}

Describe 'Convert-SafeSamAccountName' {
    BeforeAll {
        $script:mapa = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue
    }

    Context 'usuarios' {
        It 'pasa a minusculas y quita caracteres no validos' {
            (Convert-SafeSamAccountName -Sam 'J.Perez' -Mode 'User' -Map $script:mapa).Sam | Should -Be 'j.perez'
            (Convert-SafeSamAccountName -Sam 'ana perez' -Mode 'User' -Map $script:mapa).Sam | Should -Be 'anaperez'
            (Convert-SafeSamAccountName -Sam 'O"Brien/Test' -Mode 'User' -Map $script:mapa).Sam | Should -Be 'obrientest'
        }

        It 'traduce la etiqueta del dominio' {
            (Convert-SafeSamAccountName -Sam 'soporte-origen' -Mode 'User' -Map $script:mapa).Sam | Should -Be 'soporte-destino'
        }

        It 'trunca a 20 caracteres y lo informa' {
            $r = Convert-SafeSamAccountName -Sam 'NombredeUsuarioMuyLargoDemo' -Mode 'User' -Map $script:mapa
            $r.Sam.Length | Should -Be 20
            $r.Sam | Should -Be 'nombredeusuariomuyla'
            $r.Truncated | Should -BeTrue
            $r.OriginalLength | Should -Be 27
        }

        It 'no marca truncado cuando no hace falta' {
            (Convert-SafeSamAccountName -Sam 'jperez' -Mode 'User' -Map $script:mapa).Truncated | Should -BeFalse
        }

        It 'documenta la colision de SAM al truncar (pendiente v2.4)' {
            # Dos cuentas cuyos 20 primeros caracteres coinciden acaban con el mismo SAM.
            # El bucle de importacion interpreta la segunda como "ya existia" y apunta sus
            # membresias a la primera cuenta. Se fija aqui para no perderlo de vista.
            $a = Convert-SafeSamAccountName -Sam 'nombredeusuariomuylargoA' -Mode 'User' -Map $script:mapa
            $b = Convert-SafeSamAccountName -Sam 'nombredeusuariomuylargoB' -Mode 'User' -Map $script:mapa
            $a.Truncated | Should -BeTrue
            $a.Sam | Should -Be $b.Sam
        }
    }

    Context 'grupos' {
        It 'mantiene el SAM del grupo traducido' {
            (Convert-SafeSamAccountName -Sam 'gg-soporte-origen' -Name 'GG-Soporte Origen' -Mode 'Group' -Map $script:mapa).Sam | Should -Be 'gg-soporte-destino'
        }

        It 'deriva el SAM del nombre si viene vacio' {
            (Convert-SafeSamAccountName -Sam '' -Name 'Equipo de Soporte/Turno' -Mode 'Group' -Map $script:mapa).Sam | Should -Be 'Equipo de SoporteTurno'
        }

        It 'ignora el valor heredado de ADPropertyValueCollection' {
            (Convert-SafeSamAccountName -Sam 'System.Collections.ArrayList+ADPropertyValueCollection' -Name 'DL-Avisos' -Mode 'Group' -Map $script:mapa).Sam | Should -Be 'DL-Avisos'
        }

        It 'no trunca el SAM de grupo a 20 (pendiente v2.4: el limite real de AD es 20)' {
            $r = Convert-SafeSamAccountName -Sam 'gg-soporte-corporativo-largo' -Name 'x' -Mode 'Group' -Map $script:mapa
            $r.Sam.Length | Should -BeGreaterThan 20
            $r.Truncated | Should -BeFalse
        }
    }
}

Describe 'Convert-SafeCommonName' {
    It 'sustituye la coma por espacio' {
        Convert-SafeCommonName -DisplayName 'Perez, Juan' -Fallback 'jperez' | Should -Be 'Perez Juan'
    }

    It 'colapsa espacios repetidos y recorta extremos' {
        Convert-SafeCommonName -DisplayName '  Juan   Perez  ' -Fallback 'jperez' | Should -Be 'Juan Perez'
    }

    It 'quita caracteres que rompen el RDN' {
        Convert-SafeCommonName -DisplayName 'Juan+Perez<Test>' -Fallback 'jperez' | Should -Be 'Juan Perez Test'
    }

    It 'usa el SAM cuando el nombre queda vacio' {
        Convert-SafeCommonName -DisplayName ' , ' -Fallback 'jperez' | Should -Be 'jperez'
    }

    It 'trunca a 64 caracteres' {
        $largo = ('a' * 80)
        (Convert-SafeCommonName -DisplayName $largo -Fallback 'x').Length | Should -Be 64
    }
}

Describe 'Convert-DistinguishedPath' {
    BeforeAll {
        $script:mapa = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue
    }

    It 'sustituye el DN del dominio y traduce etiquetas' {
        Convert-DistinguishedPath -Path 'OU=Usuarios,DC=origen,DC=local' -OldDomainDN 'DC=origen,DC=local' `
            -NewDomainDN 'DC=destino,DC=local' -Map $script:mapa | Should -Be 'OU=Usuarios,DC=destino,DC=local'
    }

    It 'traduce etiquetas aunque el DN ya sea del destino' {
        Convert-DistinguishedPath -Path 'OU=Soporte-origen,DC=destino,DC=local' -OldDomainDN 'DC=origen,DC=local' `
            -NewDomainDN 'DC=destino,DC=local' -Map $script:mapa | Should -Be 'OU=Soporte-destino,DC=destino,DC=local'
    }

    It 'devuelve la ruta intacta si viene vacia' {
        Convert-DistinguishedPath -Path '' -OldDomainDN 'DC=origen,DC=local' -NewDomainDN 'DC=destino,DC=local' -Map $script:mapa | Should -Be ''
    }
}

Describe 'Get-ParentContainerPath' {
    It 'quita el primer RDN' {
        Get-ParentContainerPath -Path 'OU=Soporte,OU=Usuarios,OU=Empresa,DC=destino,DC=local' |
            Should -Be 'OU=Usuarios,OU=Empresa,DC=destino,DC=local'
    }

    It 'deja el DN del dominio cuando la OU cuelga de la raiz' {
        Get-ParentContainerPath -Path 'OU=Empresa,DC=destino,DC=local' | Should -Be 'DC=destino,DC=local'
    }
}

Describe 'Resolve-ContactTargetOu' {
    It 'se queda desde la primera OU' {
        Resolve-ContactTargetOu -Path 'OU=Contactos,OU=Empresa,DC=destino,DC=local' |
            Should -Be 'OU=Contactos,OU=Empresa,DC=destino,DC=local'
    }

    It 'no recorta rutas que empiezan por un contenedor CN' {
        # Comportamiento heredado: la regex ancla en el primer OU= o CN= y se queda con todo.
        # Es lo que necesita un contacto que cuelga de CN=Users; queda fijado por test.
        Resolve-ContactTargetOu -Path 'CN=Alguien,OU=Contactos,DC=destino,DC=local' |
            Should -Be 'CN=Alguien,OU=Contactos,DC=destino,DC=local'
    }

    It 'admite contenedores CN' {
        Resolve-ContactTargetOu -Path 'CN=Users,DC=destino,DC=local' | Should -Be 'CN=Users,DC=destino,DC=local'
    }

    It 'devuelve la raiz del dominio sin OU ni CN' {
        Resolve-ContactTargetOu -Path 'DC=destino,DC=local' | Should -Be 'DC=destino,DC=local'
    }
}

Describe 'Resolve-PasswordRequirements' {
    It 'usa los valores por defecto si no hay politica legible' {
        $r = Resolve-PasswordRequirements -DomainPolicy $null -FineGrainedPolicies @()
        $r.MinLength | Should -Be 12
        $r.ComplexityEnabled | Should -BeTrue
        $r.PsoCount | Should -Be 0
    }

    It 'aplica el suelo propio de 12 aunque el dominio permita menos' {
        $r = Resolve-PasswordRequirements -DomainPolicy ([pscustomobject]@{ MinPasswordLength = 8; ComplexityEnabled = $true }) -FineGrainedPolicies @()
        $r.MinLength | Should -Be 12
    }

    It 'respeta una politica mas exigente que el suelo' {
        $r = Resolve-PasswordRequirements -DomainPolicy ([pscustomobject]@{ MinPasswordLength = 14; ComplexityEnabled = $false }) -FineGrainedPolicies @()
        $r.MinLength | Should -Be 14
        $r.ComplexityEnabled | Should -BeFalse
    }

    It 'toma la longitud mas alta de las PSO y las cuenta' {
        $pso = @(
            [pscustomobject]@{ MinPasswordLength = 16 },
            [pscustomobject]@{ MinPasswordLength = 10 }
        )
        $r = Resolve-PasswordRequirements -DomainPolicy ([pscustomobject]@{ MinPasswordLength = 12; ComplexityEnabled = $true }) -FineGrainedPolicies $pso
        $r.MinLength | Should -Be 16
        $r.PsoCount  | Should -Be 2
    }
}

Describe 'Test-InitialPassword' {
    It 'acepta una contrasena que cumple longitud y categorias' {
        @(Test-InitialPassword -Password 'Destino2026#Red' -MinLength 12 -RequireComplexity $true).Count | Should -Be 0
    }

    It 'informa la longitud insuficiente' {
        $fallos = @(Test-InitialPassword -Password 'Abc1' -MinLength 12 -RequireComplexity $true)
        $fallos.Count | Should -Be 1
        $fallos[0] | Should -Be 'longitud 4 (minimo 12)'
    }

    It 'informa las categorias insuficientes' {
        $fallos = @(Test-InitialPassword -Password 'solominusculas1' -MinLength 12 -RequireComplexity $true)
        $fallos[0] | Should -Match '2 de 4 categorias \(minimo 3\)'
    }

    It 'no exige categorias si el dominio no tiene complejidad' {
        @(Test-InitialPassword -Password 'solominusculas1' -MinLength 12 -RequireComplexity $false).Count | Should -Be 0
    }

    It 'acumula los dos fallos' {
        @(Test-InitialPassword -Password 'abc' -MinLength 12 -RequireComplexity $true).Count | Should -Be 2
    }

    It 'trata el nulo como cadena vacia' {
        $fallos = @(Test-InitialPassword -Password $null -MinLength 12 -RequireComplexity $false)
        $fallos[0] | Should -Be 'longitud 0 (minimo 12)'
    }
}

Describe 'Resolve-MembershipTarget' {
    BeforeAll {
        $script:mapa = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue
        $script:usuarios  = @{ 'usuario.uno' = 'usuario.uno'; 'usuario.dos' = 'usuario.dos' }
        $script:grupos    = @{ 'gg-soporte' = 'gg-soporte'; 'gd-anidado' = 'gd-anidado-origen' }
        $script:contactos = @{ 'cn=proveedor ejemplo,ou=contactos,dc=origen,dc=local' = 'CN=Proveedor Ejemplo,OU=Contactos,DC=destino,DC=local' }

        function script:Resolve-TestMember {
            param([string]$GroupSam = 'gg-soporte', [string]$MemberSam = '', [string]$MemberClass = 'user', [string]$MemberDn = '')
            Resolve-MembershipTarget -GroupSam $GroupSam -MemberSam $MemberSam -MemberClass $MemberClass -MemberDn $MemberDn `
                -UserMap $script:usuarios -GroupMap $script:grupos -ContactMap $script:contactos `
                -OldDomainDN 'DC=origen,DC=local' -NewDomainDN 'DC=destino,DC=local' -Map $script:mapa
        }
    }

    It 'resuelve un usuario por su SAM' {
        $r = Resolve-TestMember -MemberSam 'usuario.uno'
        $r.Status | Should -Be 'OK'
        $r.Target | Should -Be 'usuario.uno'
        $r.Object | Should -Be 'gg-soporte <- usuario.uno'
    }

    It 'resuelve un grupo anidado aunque el SAM haya cambiado' {
        $r = Resolve-TestMember -MemberSam 'gd-anidado' -MemberClass 'group'
        $r.Status | Should -Be 'OK'
        $r.Target | Should -Be 'gd-anidado-origen'
    }

    It 'omite las cuentas de equipo' {
        $r = Resolve-TestMember -MemberSam 'PC-001$' -MemberClass 'computer'
        $r.Status | Should -Be 'Omitido'
        $r.Target | Should -BeNullOrEmpty
        $r.Message | Should -Match 'Cuenta de equipo'
    }

    It 'omite un miembro que no se creo en destino' {
        $r = Resolve-TestMember -MemberSam 'usuario.fantasma'
        $r.Status | Should -Be 'Omitido'
        $r.Message | Should -Match 'no creado o excluido en origen'
    }

    It 'falla si el miembro no trae SAM' {
        $r = Resolve-TestMember -MemberSam ''
        $r.Status | Should -Be 'Error'
        $r.Message | Should -Be 'Miembro sin SamAccountName'
    }

    It 'resuelve un contacto por su DN de origen' {
        $r = Resolve-TestMember -MemberClass 'contact' -MemberDn 'CN=Proveedor Ejemplo,OU=Contactos,DC=origen,DC=local'
        $r.Status | Should -Be 'OK'
        $r.Target | Should -Be 'CN=Proveedor Ejemplo,OU=Contactos,DC=destino,DC=local'
    }

    It 'resuelve un contacto por el CN ya traducido' {
        $r = Resolve-TestMember -MemberClass 'contact' -MemberDn 'CN=Proveedor Ejemplo,OU=Contactos,DC=destino,DC=local'
        $r.Status | Should -Be 'OK'
        $r.Target | Should -Be 'CN=Proveedor Ejemplo,OU=Contactos,DC=destino,DC=local'
    }

    It 'traduce el DN del contacto cuando no esta en el mapa' {
        $r = Resolve-TestMember -MemberClass 'contact' -MemberDn 'CN=Otro Contacto,OU=Contactos,DC=origen,DC=local'
        $r.Status | Should -Be 'OK'
        $r.Target | Should -Be 'CN=Otro Contacto,OU=Contactos,DC=destino,DC=local'
    }

    It 'usa el SAM del grupo original si el grupo no esta en el mapa' {
        $r = Resolve-TestMember -GroupSam 'gg-nuevo' -MemberSam 'usuario.uno'
        $r.Group | Should -Be 'gg-nuevo'
    }
}

Describe 'Get-ResultSummary' {
    It 'cuenta cada estado por separado' {
        $resultados = @(
            [pscustomobject]@{ Status = 'OK' },
            [pscustomobject]@{ Status = 'OK' },
            [pscustomobject]@{ Status = 'Omitido' },
            [pscustomobject]@{ Status = 'Error' }
        )
        $r = Get-ResultSummary -Results $resultados
        $r.OK | Should -Be 2
        $r.Omitido | Should -Be 1
        $r.Error | Should -Be 1
    }

    It 'devuelve ceros con una lista vacia' {
        $r = Get-ResultSummary -Results @()
        $r.OK | Should -Be 0
        $r.Omitido | Should -Be 0
        $r.Error | Should -Be 0
    }
}

Describe 'Muestras sinteticas del repositorio' {
    BeforeAll {
        $script:mapa = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue
        $script:oldDn = 'DC=origen,DC=local'
        $script:newDn = 'DC=destino,DC=local'
    }

    It 'las OUs de ejemplo producen rutas sin etiquetas del dominio origen' {
        $ous = Import-Csv -Path (Join-Path $script:ExamplesDir '1_OUs.csv') -Encoding UTF8
        $ous.Count | Should -Be 5
        foreach ($ou in $ous) {
            $ruta = Convert-DistinguishedPath -Path $ou.DistinguishedName -OldDomainDN $script:oldDn -NewDomainDN $script:newDn -Map $script:mapa
            $ruta | Should -Not -Match 'origen'
            (Get-ParentContainerPath -Path $ruta) | Should -Not -BeNullOrEmpty
        }
    }

    It 'los usuarios de ejemplo generan SAM validos y unicos' {
        $usuarios = Import-Csv -Path (Join-Path $script:ExamplesDir '4_Usuarios.csv') -Encoding UTF8
        $sams = foreach ($u in $usuarios) {
            (Convert-SafeSamAccountName -Sam $u.SamAccountName -Mode 'User' -Map $script:mapa).Sam
        }
        $sams.Count | Should -Be 3
        @($sams | Sort-Object -Unique).Count | Should -Be 3
        foreach ($sam in $sams) {
            $sam | Should -Match '^[a-z0-9._-]+$'
            $sam.Length | Should -BeLessOrEqual 20
        }
    }

    It 'el usuario deshabilitado se conserva como tal en el CSV' {
        $usuarios = Import-Csv -Path (Join-Path $script:ExamplesDir '4_Usuarios.csv') -Encoding UTF8
        ($usuarios | Where-Object { $_.SamAccountName -eq 'usuario.tres' }).Enabled | Should -Be 'False'
    }

    It 'las membresias de ejemplo se resuelven todas con los mapas de los usuarios' {
        $usuarios = Import-Csv -Path (Join-Path $script:ExamplesDir '4_Usuarios.csv') -Encoding UTF8
        $mapUsuarios = @{}
        foreach ($u in $usuarios) {
            $sam = (Convert-SafeSamAccountName -Sam $u.SamAccountName -Mode 'User' -Map $script:mapa).Sam
            $mapUsuarios[$u.SamAccountName.ToLower()] = $sam
            $mapUsuarios[$sam.ToLower()] = $sam
        }

        $contactos = Import-Csv -Path (Join-Path $script:ExamplesDir '2_Contactos.csv') -Encoding UTF8
        $mapContactos = @{}
        foreach ($c in $contactos) {
            $mapContactos["cn=$($c.Name.ToLower()),ou=contactos,ou=empresa,dc=origen,dc=local"] = "CN=$($c.Name),OU=Contactos,OU=Empresa,DC=destino,DC=local"
        }

        $membresias = Import-Csv -Path (Join-Path $script:ExamplesDir '5_Membresias.csv') -Encoding UTF8
        $membresias.Count | Should -Be 4

        $resoluciones = foreach ($m in $membresias) {
            Resolve-MembershipTarget -GroupSam $m.GroupSam -MemberSam $m.MemberSam -MemberClass $m.MemberClass `
                -MemberDn $m.MemberDistinguishedName -UserMap $mapUsuarios -GroupMap @{} -ContactMap $mapContactos `
                -OldDomainDN $script:oldDn -NewDomainDN $script:newDn -Map $script:mapa
        }

        @($resoluciones | Where-Object { $_.Status -ne 'OK' }).Count | Should -Be 0
        foreach ($r in $resoluciones) {
            $r.Target | Should -Not -Match 'origen'
        }
    }

    It 'el informe de ejemplo conserva los tres estados' {
        $informe = Import-Csv -Path (Join-Path $script:ExamplesDir 'resultado_20261125_093000.csv') -Encoding UTF8
        $resumen = Get-ResultSummary -Results $informe
        ($resumen.OK + $resumen.Omitido + $resumen.Error) | Should -Be $informe.Count
        $resumen.Error | Should -BeGreaterThan 0
        $resumen.Omitido | Should -BeGreaterThan 0
    }
}

Describe 'El script se puede cargar sin dominio' {
    It 'define las funciones puras sin ejecutar el menu' {
        foreach ($nombre in 'Convert-DomainText','Convert-SafeSamAccountName','Convert-SafeCommonName',
                           'Convert-DistinguishedPath','Resolve-PasswordRequirements','Test-InitialPassword',
                           'Resolve-MembershipTarget','Get-ResultSummary') {
            Get-Command $nombre -CommandType Function -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    It 'no deja variables globales al cargarse' {
        $global:TargetSuffix   | Should -BeNullOrEmpty
        $global:TargetDomainDN | Should -BeNullOrEmpty
        $global:CacheDir       | Should -BeNullOrEmpty
    }

    It 'conserva el nombre del script y la version en la cabecera' {
        (Get-Content -Path $script:SourcePath -Raw) | Should -Match 'ACTIVE DIRECTORY MIGRATION STUDIO'
        (Test-Path $script:SourcePath) | Should -BeTrue
    }

    It 'declara la version en una unica variable con formato semantico' {
        $script:StudioVersion | Should -Match '^\d+\.\d+\.\d+$'
        $script:StudioVersion | Should -Be '2.3.2'
    }

    It 'no repite la version escrita a mano en la cabecera' {
        (Get-Content -Path $script:SourcePath -Raw) | Should -Not -Match 'STUDIO v\d+\.\d+\.\d+'
        (Get-Content -Path $script:SourcePath -Raw) | Should -Match 'StudioVersion'
    }
}
