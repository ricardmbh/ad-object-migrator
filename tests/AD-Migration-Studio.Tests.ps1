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
    . (Join-Path $PSScriptRoot 'ADStubs.ps1')

    $script:ExamplesDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'examples\synthetic'
    $script:Mapa        = Initialize-TextMap -OldFQDN 'origen.local' -NewFQDN 'destino.local' -WarningAction SilentlyContinue

    # Dominio destino simulado para las pruebas de Import-LocalData
    $script:TargetDomainDN = 'DC=destino,DC=local'
    $script:TargetSuffix   = 'destino.local'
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

        It 'deja la colision al resolver con Resolve-UniqueSamAccountName' {
            # Dos cuentas cuyos 20 primeros caracteres coinciden producen el mismo SAM base.
            # Import-LocalData lo desambigua con Resolve-UniqueSamAccountName antes de crear.
            $a = Convert-SafeSamAccountName -Sam 'nombredeusuariomuylargoA' -Mode 'User' -Map $script:mapa
            $b = Convert-SafeSamAccountName -Sam 'nombredeusuariomuylargoB' -Mode 'User' -Map $script:mapa
            $a.Truncated | Should -BeTrue
            $a.Sam | Should -Be $b.Sam
            $usados = @{ $a.Sam.ToLower() = $true }
            $r = Resolve-UniqueSamAccountName -Sam $b.Sam -Used $usados
            $r.Renamed | Should -BeTrue
            $r.Sam | Should -Be 'nombredeusuariomuy-2'
            $r.Sam.Length | Should -Be 20
        }
    }

    Context 'grupos' {
        It 'mantiene el SAM del grupo traducido' {
            (Convert-SafeSamAccountName -Sam 'gg-soporte-origen' -Name 'GG-Soporte Origen' -Mode 'Group' -Map $script:mapa).Sam | Should -Be 'gg-soporte-destino'
        }

        It 'deriva el SAM del nombre si viene vacio' {
            (Convert-SafeSamAccountName -Sam '' -Name 'Equipo de Soporte/Turno' -Mode 'Group' -Map $script:mapa).Sam | Should -Be 'Equipo de SoporteTur'
        }

        It 'ignora el valor heredado de ADPropertyValueCollection' {
            (Convert-SafeSamAccountName -Sam 'System.Collections.ArrayList+ADPropertyValueCollection' -Name 'DL-Avisos' -Mode 'Group' -Map $script:mapa).Sam | Should -Be 'DL-Avisos'
        }

        It 'trunca el SAM de grupo a 20 caracteres y lo informa' {
            $r = Convert-SafeSamAccountName -Sam 'gg-soporte-corporativo-largo' -Name 'x' -Mode 'Group' -Map $script:mapa
            $r.Sam.Length | Should -Be 20
            $r.Sam | Should -Be 'gg-soporte-corporati'
            $r.Truncated | Should -BeTrue
            $r.OriginalLength | Should -Be 28
        }
    }
}

Describe 'Convert-SafeCommonName' {
    It 'sustituye la coma por espacio' {
        Convert-SafeCommonName -DisplayName 'Perez, Juan' -Fallback 'jperez' | Should -Be 'Perez Juan'
    }

    It 'sanea los caracteres especiales de un RDN de contacto' {
        Convert-SafeCommonName -DisplayName 'Proveedor+Ejemplo, S.A. <Test>' -Fallback 'x' | Should -Be 'Proveedor Ejemplo S.A. Test'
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

    It 'respeta las comas escapadas dentro del primer RDN' {
        Get-ParentContainerPath -Path 'OU=Perez\, Juan,OU=Empresa,DC=destino,DC=local' |
            Should -Be 'OU=Empresa,DC=destino,DC=local'
    }

    It 'respeta comas y signos escapados en el CN de un contacto' {
        Get-ParentContainerPath -Path 'CN=Proveedor\+Ejemplo\, S.A. (ORIGEN),OU=Contactos,OU=Empresa,DC=origen,DC=test' |
            Should -Be 'OU=Contactos,OU=Empresa,DC=origen,DC=test'
    }
}

Describe 'Test-OUEnSimulacion' {
    BeforeAll {
        $script:Simuladas = @{
            'ou=empresa,dc=destino,dc=local' = $true
            'ou=soporte,ou=usuarios,ou=empresa,dc=destino,dc=local' = $true
        }
    }

    It 'detecta la propia OU simulada' {
        Test-OUEnSimulacion -Path 'OU=Soporte,OU=Usuarios,OU=Empresa,DC=destino,DC=local' -Simuladas $script:Simuladas | Should -BeTrue
    }

    It 'detecta una ruta hija de una OU simulada aunque no figure ella misma' {
        Test-OUEnSimulacion -Path 'OU=Inexistente,OU=Empresa,DC=destino,DC=local' -Simuladas $script:Simuladas | Should -BeTrue
    }

    It 'no considera simuladas las rutas que no cuelgan de una OU simulada' {
        Test-OUEnSimulacion -Path 'CN=Users,DC=destino,DC=local' -Simuladas $script:Simuladas | Should -BeFalse
        Test-OUEnSimulacion -Path 'DC=destino,DC=local' -Simuladas $script:Simuladas | Should -BeFalse
    }

    It 'devuelve falso con ruta vacia o sin OUs simuladas' {
        Test-OUEnSimulacion -Path '' -Simuladas $script:Simuladas | Should -BeFalse
        Test-OUEnSimulacion -Path 'OU=Empresa,DC=destino,DC=local' -Simuladas @{} | Should -BeFalse
        Test-OUEnSimulacion -Path 'OU=Empresa,DC=destino,DC=local' -Simuladas $null | Should -BeFalse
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
        $r.Simulado | Should -Be 0
    }

    It 'cuenta los objetos simulados de -WhatIf' {
        $resultados = @(
            [pscustomobject]@{ Status = 'Simulado' },
            [pscustomobject]@{ Status = 'Simulado' },
            [pscustomobject]@{ Status = 'Omitido' }
        )
        $r = Get-ResultSummary -Results $resultados
        $r.Simulado | Should -Be 2
        $r.Omitido | Should -Be 1
        $r.OK | Should -Be 0
    }

    It 'devuelve ceros con una lista vacia' {
        $r = Get-ResultSummary -Results @()
        $r.OK | Should -Be 0
        $r.Omitido | Should -Be 0
        $r.Error | Should -Be 0
    }
}

Describe 'Test-GrupoPredeterminadoDominio' {
    It 'reconoce los RIDs de los grupos predeterminados del dominio' {
        foreach ($rid in 498,512,513,514,515,516,517,518,519,520,521,522,525,526,527,553,571,572) {
            Test-GrupoPredeterminadoDominio -Sid "S-1-5-21-1-2-3-$rid" | Should -BeTrue
        }
    }

    It 'no confunde grupos normales ni grupos integrados' {
        Test-GrupoPredeterminadoDominio -Sid 'S-1-5-21-1-2-3-1101' | Should -BeFalse
        Test-GrupoPredeterminadoDominio -Sid 'S-1-5-21-1-2-3-1520' | Should -BeFalse
        Test-GrupoPredeterminadoDominio -Sid 'S-1-5-32-544' | Should -BeFalse
    }

    It 'trata un SID vacio o nulo como no predeterminado' {
        Test-GrupoPredeterminadoDominio -Sid '' | Should -BeFalse
        Test-GrupoPredeterminadoDominio -Sid $null | Should -BeFalse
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
                           'Resolve-MembershipTarget','Get-ResultSummary','Test-GrupoPredeterminadoDominio',
                           'Test-OUEnSimulacion') {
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
        $script:StudioVersion | Should -Be '2.4.0'
    }

    It 'no repite la version escrita a mano en la cabecera' {
        (Get-Content -Path $script:SourcePath -Raw) | Should -Not -Match 'STUDIO v\d+\.\d+\.\d+'
        (Get-Content -Path $script:SourcePath -Raw) | Should -Match 'StudioVersion'
    }
}

Describe 'Resolve-UniqueSamAccountName' {
    It 'devuelve el SAM base si esta libre' {
        $r = Resolve-UniqueSamAccountName -Sam 'usuario.uno' -Used @{}
        $r.Sam | Should -Be 'usuario.uno'
        $r.Renamed | Should -BeFalse
    }

    It 'anade sufijo -2 si el base esta ocupado y respeta 20 caracteres' {
        $usados = @{ 'nombredeusuariomuyla' = $true }
        $r = Resolve-UniqueSamAccountName -Sam 'nombredeusuariomuyla' -Used $usados
        $r.Renamed | Should -BeTrue
        $r.Sam | Should -Be 'nombredeusuariomuy-2'
        $r.Sam.Length | Should -Be 20
    }

    It 'anade -3 si -2 tambien esta ocupado' {
        $usados = @{ 'nombredeusuariomuyla' = $true; 'nombredeusuariomuy-2' = $true }
        $r = Resolve-UniqueSamAccountName -Sam 'nombredeusuariomuyla' -Used $usados
        $r.Renamed | Should -BeTrue
        $r.Sam | Should -Be 'nombredeusuariomuy-3'
    }

    It 'compara sin distinguir mayusculas y no falla con SAM cortos' {
        $r = Resolve-UniqueSamAccountName -Sam 'JPerez' -Used @{ 'jperez' = $true }
        $r.Renamed | Should -BeTrue
        $r.Sam | Should -Be 'JPerez-2'
    }

    It 'respeta MaxLength al anadir el sufijo' {
        $usados = @{ 'abcdefghij' = $true }
        $r = Resolve-UniqueSamAccountName -Sam 'abcdefghij' -MaxLength 10 -Used $usados
        $r.Sam | Should -Be 'abcdefgh-2'
        $r.Sam.Length | Should -Be 10
    }

    It 'trunca el base si supera MaxLength' {
        $r = Resolve-UniqueSamAccountName -Sam '12345678901234567890extra' -Used @{} -MaxLength 20
        $r.Sam | Should -Be '12345678901234567890'
        $r.Renamed | Should -BeFalse
    }
}

Describe 'Get-RdnValue' {
    It 'devuelve el valor simple del primer RDN' {
        Get-RdnValue -Path 'OU=Soporte,DC=destino,DC=local' | Should -Be 'Soporte'
    }

    It 'desescapa comas y otros caracteres especiales' {
        Get-RdnValue -Path 'OU=Perez\, Juan,OU=Empresa,DC=destino' | Should -Be 'Perez, Juan'
        Get-RdnValue -Path 'OU=A\+B\=C\\D,DC=destino' | Should -Be 'A+B=C\D'
        Get-RdnValue -Path 'OU=\ Soporte\ ,DC=destino' | Should -Be ' Soporte '
    }

    It 'desescapa bytes hexadecimales UTF-8' {
        Get-RdnValue -Path 'OU=Pe\C3\B1a,DC=destino' | Should -Be ("Pe" + [char]0x00F1 + "a")
    }

    It 'se detiene en el + de un RDN multivaluado' {
        Get-RdnValue -Path 'OU=Soporte+CN=Extra,DC=destino' | Should -Be 'Soporte'
    }

    It 'devuelve nulo si la ruta no tiene RDN' {
        Get-RdnValue -Path 'sin igual' | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-MigrationRollback' {
    BeforeEach {
        $script:Borrados = New-Object System.Collections.ArrayList
        $script:ProteccionesQuitadas = New-Object System.Collections.ArrayList
        $script:EventosRollback = New-Object System.Collections.ArrayList
        Mock Set-ADOrganizationalUnit {
            param($Identity, $ProtectedFromAccidentalDeletion)
            [void]$script:ProteccionesQuitadas.Add("$Identity|$ProtectedFromAccidentalDeletion")
            [void]$script:EventosRollback.Add("Set:$Identity")
        }
        Mock Remove-ADObject {
            param($Identity)
            [void]$script:Borrados.Add($Identity)
            [void]$script:EventosRollback.Add("Remove:$Identity")
        }
    }

    It 'elimina en orden inverso al de creacion' {
        $creados = @(
            [pscustomobject]@{ DistinguishedName = 'OU=A,DC=destino'; Type = 'OU' },
            [pscustomobject]@{ DistinguishedName = 'CN=Uno,OU=A,DC=destino'; Type = 'Usuario' },
            [pscustomobject]@{ DistinguishedName = 'CN=Dos,OU=A,DC=destino'; Type = 'Usuario' }
        )
        $r = @(Invoke-MigrationRollback -Created $creados)
        $r.Count | Should -Be 3
        @($r | Where-Object { $_.Status -ne 'Rollback' }).Count | Should -Be 0
        $script:Borrados.Count | Should -Be 3
        $script:Borrados[0] | Should -Be 'CN=Dos,OU=A,DC=destino'
        $script:Borrados[1] | Should -Be 'CN=Uno,OU=A,DC=destino'
        $script:Borrados[2] | Should -Be 'OU=A,DC=destino'
        Should -Invoke Remove-ADObject -Times 3 -Exactly
    }

    It 'desactiva la proteccion de las OUs creadas antes de eliminarlas y solo de las OUs' {
        $creados = @(
            [pscustomobject]@{ DistinguishedName = 'OU=A,DC=destino'; Type = 'OU' },
            [pscustomobject]@{ DistinguishedName = 'CN=Uno,OU=A,DC=destino'; Type = 'Usuario' },
            [pscustomobject]@{ DistinguishedName = 'OU=B,DC=destino'; Type = 'OU' }
        )
        $r = @(Invoke-MigrationRollback -Created $creados)
        @($r | Where-Object { $_.Status -ne 'Rollback' }).Count | Should -Be 0
        $script:ProteccionesQuitadas.Count | Should -Be 2
        $script:ProteccionesQuitadas | Should -Contain 'OU=A,DC=destino|False'
        $script:ProteccionesQuitadas | Should -Contain 'OU=B,DC=destino|False'
        @($script:ProteccionesQuitadas | Where-Object { $_ -like 'CN=*' }).Count | Should -Be 0
        ($script:EventosRollback -join ' > ') | Should -Be 'Set:OU=B,DC=destino > Remove:OU=B,DC=destino > Remove:CN=Uno,OU=A,DC=destino > Set:OU=A,DC=destino > Remove:OU=A,DC=destino'
    }

    It 'continua con el resto si uno falla y lo marca como Error' {
        Mock Remove-ADObject { param($Identity) if ($Identity -like 'CN=Uno*') { throw 'no se pudo borrar' } }
        $creados = @(
            [pscustomobject]@{ DistinguishedName = 'OU=A,DC=destino'; Type = 'OU' },
            [pscustomobject]@{ DistinguishedName = 'CN=Uno,OU=A,DC=destino'; Type = 'Usuario' }
        )
        $r = @(Invoke-MigrationRollback -Created $creados)
        ($r | Where-Object { $_.Object -like 'CN=Uno*' }).Status | Should -Be 'Error'
        ($r | Where-Object { $_.Object -like 'OU=A*' }).Status | Should -Be 'Rollback'
        Should -Invoke Remove-ADObject -Times 2 -Exactly
    }

    It 'con -WhatIf no borra nada y lo marca como Simulado' {
        $creados = @([pscustomobject]@{ DistinguishedName = 'OU=A,DC=destino'; Type = 'OU' })
        $r = @(Invoke-MigrationRollback -Created $creados -WhatIf)
        $r[0].Status | Should -Be 'Simulado'
        Should -Invoke Remove-ADObject -Times 0 -Exactly
        Should -Invoke Set-ADOrganizationalUnit -Times 0 -Exactly
    }
}

Describe 'Import-LocalData (simulacion, transcript y rollback)' {
    BeforeAll {
        function script:New-CachePrueba {
            param([string]$Nombre, [hashtable]$Contenido)
            $dir = Join-Path $TestDrive $Nombre
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            foreach ($archivo in $Contenido.Keys) {
                Set-Content -Path (Join-Path $dir $archivo) -Value $Contenido[$archivo] -Encoding UTF8
            }
            [PSCustomObject]@{ OldDomainFQDN = 'origen.local'; OldDomainDN = 'DC=origen,DC=local' } |
                Export-Clixml -Path (Join-Path $dir 'metadata.xml')
            return $dir
        }

        $script:CacheEjemplos = Join-Path $TestDrive 'cache-ejemplos'
        New-Item -ItemType Directory -Path $script:CacheEjemplos -Force | Out-Null
        foreach ($archivo in '1_OUs.csv','2_Contactos.csv','3_Grupos.csv','4_Usuarios.csv','5_Membresias.csv','metadata.xml') {
            Copy-Item -Path (Join-Path $script:ExamplesDir $archivo) -Destination (Join-Path $script:CacheEjemplos $archivo)
        }
        $script:PassSegura = ConvertTo-SecureString 'Destino2026#Red' -AsPlainText -Force
    }

    BeforeEach {
        $script:AdCalls = @{
            NewOU      = New-Object System.Collections.ArrayList
            NewContact = New-Object System.Collections.ArrayList
            NewGroup   = New-Object System.Collections.ArrayList
            SetGroup   = New-Object System.Collections.ArrayList
            NewUser    = New-Object System.Collections.ArrayList
            Disable    = New-Object System.Collections.ArrayList
            AddMember  = New-Object System.Collections.ArrayList
            ProtectOU  = New-Object System.Collections.ArrayList
            Removed    = New-Object System.Collections.ArrayList
        }
        Mock Start-Transcript { }
        Mock Stop-Transcript { }
        Mock Read-Host { $script:PassSegura }
        Mock Get-ADDefaultDomainPasswordPolicy { [pscustomobject]@{ MinPasswordLength = 12; ComplexityEnabled = $true } }
        Mock Get-ADFineGrainedPasswordPolicy { @() }
        Mock Get-ADOrganizationalUnit { $null }
        Mock Get-ADObject { $null }
        Mock Get-ADGroup { $null }
        Mock Get-ADUser { $null }
        Mock New-ADOrganizationalUnit {
            param($Name, $Path)
            [void]$script:AdCalls.NewOU.Add("$Name|$Path")
            [pscustomobject]@{ DistinguishedName = "OU=$Name,$Path" }
        }
        Mock New-ADObject {
            param($Name, $Path)
            [void]$script:AdCalls.NewContact.Add("$Name|$Path")
            [pscustomobject]@{ DistinguishedName = "CN=$Name,$Path" }
        }
        Mock New-ADGroup {
            param($Name, $SamAccountName, $Path)
            [void]$script:AdCalls.NewGroup.Add($SamAccountName)
            [pscustomobject]@{ DistinguishedName = "CN=$Name,$Path"; SamAccountName = $SamAccountName }
        }
        Mock Set-ADGroup {
            param($Identity, $Add)
            if ($Add.ContainsKey('mail'))   { [void]$script:AdCalls.SetGroup.Add("$Identity|mail|$($Add.mail)") }
            if ($Add.ContainsKey('member')) { [void]$script:AdCalls.SetGroup.Add("$Identity|member|$($Add.member)") }
        }
        Mock New-ADUser {
            param($Name, $SamAccountName, $Path)
            [void]$script:AdCalls.NewUser.Add($SamAccountName)
            [pscustomobject]@{ DistinguishedName = "CN=$Name,$Path"; SamAccountName = $SamAccountName }
        }
        Mock Disable-ADAccount { param($Identity) [void]$script:AdCalls.Disable.Add($Identity) }
        Mock Add-ADGroupMember { param($Identity, $Members) [void]$script:AdCalls.AddMember.Add("$Identity|$Members") }
        Mock Set-ADOrganizationalUnit {
            param($Identity, $ProtectedFromAccidentalDeletion)
            [void]$script:AdCalls.ProtectOU.Add("$Identity|$ProtectedFromAccidentalDeletion")
        }
        Mock Remove-ADObject { param($Identity) [void]$script:AdCalls.Removed.Add($Identity) }
    }

    It 'con -WhatIf no escribe nada, no pide contrasena y genera informe de simulacion' {
        # En un dominio vacio, consultar una OU simulada inexistente lanza este error.
        Mock Get-ADObject {
            param($Filter, $SearchBase)
            if ($SearchBase) { throw 'No se encuentra el objeto de directorio' }
            return $null
        }

        Import-LocalData -CacheDir $script:CacheEjemplos -WhatIf

        $script:AdCalls.NewOU.Count | Should -Be 0
        $script:AdCalls.NewContact.Count | Should -Be 0
        $script:AdCalls.NewGroup.Count | Should -Be 0
        $script:AdCalls.SetGroup.Count | Should -Be 0
        $script:AdCalls.NewUser.Count | Should -Be 0
        $script:AdCalls.Disable.Count | Should -Be 0
        $script:AdCalls.AddMember.Count | Should -Be 0
        Should -Invoke New-ADUser -Times 0 -Exactly
        Should -Invoke New-ADOrganizationalUnit -Times 0 -Exactly
        Should -Invoke New-ADObject -Times 0 -Exactly
        Should -Invoke New-ADGroup -Times 0 -Exactly
        Should -Invoke Set-ADGroup -Times 0 -Exactly
        Should -Invoke Disable-ADAccount -Times 0 -Exactly
        Should -Invoke Add-ADGroupMember -Times 0 -Exactly
        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Get-ADObject -Times 0 -Exactly
        Should -Invoke Start-Transcript -Times 1 -Exactly
        Should -Invoke Stop-Transcript -Times 1 -Exactly

        $informes = @(Get-ChildItem -Path $script:CacheEjemplos -Filter 'simulacion_*.csv')
        $informes.Count | Should -Be 1
        $filas = Import-Csv -Path $informes[0].FullName -Encoding UTF8
        $filas.Count | Should -Be 17
        @($filas | Where-Object { $_.Status -ne 'Simulado' }).Count | Should -Be 0
        @($filas | Where-Object { $_.Status -eq 'Error' }).Count | Should -Be 0
        @(Get-ChildItem -Path $script:CacheEjemplos -Filter 'resultado_*.csv').Count | Should -Be 0
    }

    It 'crea los objetos, aplica propiedades y escribe informe y transcript' {
        Import-LocalData -CacheDir $script:CacheEjemplos

        $script:AdCalls.NewOU.Count | Should -Be 5
        $script:AdCalls.NewContact.Count | Should -Be 2
        $script:AdCalls.NewGroup.Count | Should -Be 3
        $script:AdCalls.SetGroup.Count | Should -Be 2
        $script:AdCalls.NewUser.Count | Should -Be 3
        $script:AdCalls.Disable.Count | Should -Be 1
        $script:AdCalls.AddMember.Count | Should -Be 3
        $script:AdCalls.ProtectOU.Count | Should -Be 0
        Should -Invoke Start-Transcript -Times 1 -Exactly -ParameterFilter { $Path -match 'sesion_\d{8}_\d{6}\.log$' }
        Should -Invoke Stop-Transcript -Times 1 -Exactly
        $script:AdCalls.SetGroup[0] | Should -Match 'todos@destino\.example$'
        # El contacto se agrega con Set-ADGroup (member), no con Add-ADGroupMember.
        $script:AdCalls.SetGroup | Should -Contain 'gd-all-users|member|CN=Proveedor Ejemplo,OU=Contactos,OU=Empresa,DC=destino,DC=local'
        @($script:AdCalls.AddMember | Where-Object { $_ -match 'Proveedor Ejemplo' }).Count | Should -Be 0

        $informes = @(Get-ChildItem -Path $script:CacheEjemplos -Filter 'resultado_*.csv')
        $informes.Count | Should -BeGreaterOrEqual 1
        $ultimo = $informes | Sort-Object LastWriteTime | Select-Object -Last 1
        $filas = Import-Csv -Path $ultimo.FullName -Encoding UTF8
        $filas.Count | Should -Be 17
        @($filas | Where-Object { $_.Status -ne 'OK' }).Count | Should -Be 0
    }

    It 'revierte en orden inverso y deja informe de rollback si la importacion se aborta' {
        # Cache sin 5_Membresias.csv: Import-Csv falla despues de crear los 13 objetos previos
        $dirRollback = Join-Path $TestDrive 'cache-rollback'
        New-Item -ItemType Directory -Path $dirRollback -Force | Out-Null
        foreach ($archivo in '1_OUs.csv','2_Contactos.csv','3_Grupos.csv','4_Usuarios.csv','metadata.xml') {
            Copy-Item -Path (Join-Path $script:ExamplesDir $archivo) -Destination (Join-Path $dirRollback $archivo)
        }

        Import-LocalData -CacheDir $dirRollback

        $script:AdCalls.NewOU.Count | Should -Be 5
        $script:AdCalls.NewContact.Count | Should -Be 2
        $script:AdCalls.NewGroup.Count | Should -Be 3
        $script:AdCalls.NewUser.Count | Should -Be 3
        $script:AdCalls.Removed.Count | Should -Be 13
        $script:AdCalls.Removed[0] | Should -BeLike 'CN=Usuario Tres*'
        $script:AdCalls.Removed[12] | Should -Be 'OU=Empresa,DC=destino,DC=local'
        # Las 5 OUs creadas se desprotegen antes de borrarlas en el rollback.
        $script:AdCalls.ProtectOU.Count | Should -Be 5
        @($script:AdCalls.ProtectOU | Where-Object { $_ -notlike '*,DC=destino,DC=local|False' }).Count | Should -Be 0
        Should -Invoke Stop-Transcript -Times 1 -Exactly

        $rollbacks = @(Get-ChildItem -Path $dirRollback -Filter 'rollback_*.csv')
        $rollbacks.Count | Should -Be 1
        $filas = Import-Csv -Path $rollbacks[0].FullName -Encoding UTF8
        $filas.Count | Should -Be 13
        @($filas | Where-Object { $_.Status -ne 'Rollback' }).Count | Should -Be 0
    }

    It 'desambigua dos SAM truncados en colision y asigna cada membresia a su cuenta' {
        $dir = New-CachePrueba -Nombre 'cache-colision' -Contenido @{
            '1_OUs.csv' = @'
"Name","DistinguishedName"
"Empresa","OU=Empresa,DC=destino,DC=local"
'@
            '2_Contactos.csv' = '"Name","DisplayName","GivenName","Surname","Mail","Description","TargetOU"'
            '3_Grupos.csv' = @'
"Name","SamAccountName","GroupScope","GroupCategory","Description","Mail","TargetOU"
"GG-Soporte","gg-soporte","Global","Security","Equipo","","OU=Empresa,DC=destino,DC=local"
'@
            '4_Usuarios.csv' = @'
"Name","DisplayName","GivenName","Surname","SamAccountName","Mail","Department","Title","Description","OfficePhone","Enabled","TargetOU"
"Usuario A","Usuario A","Usuario","A","nombredeusuariomuylargoA","","","","","","True","OU=Empresa,DC=destino,DC=local"
"Usuario B","Usuario B","Usuario","B","nombredeusuariomuylargoB","","","","","","True","OU=Empresa,DC=destino,DC=local"
'@
            '5_Membresias.csv' = @'
"GroupSam","MemberSam","MemberClass","MemberDistinguishedName"
"gg-soporte","nombredeusuariomuylargoA","user","CN=Usuario A,OU=Empresa,DC=destino,DC=local"
"gg-soporte","nombredeusuariomuylargoB","user","CN=Usuario B,OU=Empresa,DC=destino,DC=local"
'@
        }

        Import-LocalData -CacheDir $dir

        $script:AdCalls.NewUser.Count | Should -Be 2
        $script:AdCalls.NewUser[0] | Should -Be 'nombredeusuariomuyla'
        $script:AdCalls.NewUser[1] | Should -Be 'nombredeusuariomuy-2'
        $script:AdCalls.AddMember.Count | Should -Be 2
        $script:AdCalls.AddMember | Should -Contain 'gg-soporte|nombredeusuariomuyla'
        $script:AdCalls.AddMember | Should -Contain 'gg-soporte|nombredeusuariomuy-2'

        $informe = Get-ChildItem -Path $dir -Filter 'resultado_*.csv' | Select-Object -First 1
        $filas = Import-Csv -Path $informe.FullName -Encoding UTF8
        $usuarioB = $filas | Where-Object { $_.Type -eq 'Usuario' -and $_.Object -eq 'nombredeusuariomuy-2' }
        $usuarioB.Status | Should -Be 'OK'
        $usuarioB.Message | Should -Match 'colision'
        $usuarioB.Message | Should -Match 'renombrado'
    }

    It 'deriva el nombre de la OU del RDN y sanea los contactos con caracteres especiales' {
        $dir = New-CachePrueba -Nombre 'cache-especiales' -Contenido @{
            '1_OUs.csv' = @'
"Name","DistinguishedName"
"Nombre CSV distinto","OU=Perez\, Juan,DC=destino,DC=local"
"Hijo","OU=Hijo,OU=Perez\, Juan,DC=destino,DC=local"
'@
            '2_Contactos.csv' = @'
"Name","DisplayName","GivenName","Surname","Mail","Description","TargetOU"
"Proveedor+Ejemplo, S.A.","Proveedor+Ejemplo, S.A.","","","","","OU=Perez\, Juan,DC=destino,DC=local"
'@
            '3_Grupos.csv' = '"Name","SamAccountName","GroupScope","GroupCategory","Description","Mail","TargetOU"'
            '4_Usuarios.csv' = '"Name","DisplayName","GivenName","Surname","SamAccountName","Mail","Department","Title","Description","OfficePhone","Enabled","TargetOU"'
            '5_Membresias.csv' = '"GroupSam","MemberSam","MemberClass","MemberDistinguishedName"'
        }

        Import-LocalData -CacheDir $dir

        $script:AdCalls.NewOU.Count | Should -Be 2
        $script:AdCalls.NewOU | Should -Contain 'Perez, Juan|DC=destino,DC=local'
        $script:AdCalls.NewOU | Should -Contain 'Hijo|OU=Perez\, Juan,DC=destino,DC=local'
        $script:AdCalls.NewContact.Count | Should -Be 1
        $script:AdCalls.NewContact[0] | Should -Be 'Proveedor Ejemplo S.A.|OU=Perez\, Juan,DC=destino,DC=local'
    }
}

Describe 'Export-RemoteData' {
    BeforeEach {
        $script:CacheDir = Join-Path $TestDrive ("extraccion-" + [guid]::NewGuid().ToString('N'))
        $script:SourceServer = 'dc1.origen.test'
        $script:SourceCred = [pscustomobject]@{ UserName = 'ORIGEN\Administrador' }
        $script:SourceDomainFQDN = 'origen.test'
        $script:SourceDomainDN = 'DC=origen,DC=test'

        $script:ContactoComa = [pscustomobject]@{
            Name              = 'Proveedor+Ejemplo, S.A. (ORIGEN)'
            DisplayName       = 'Proveedor+Ejemplo, S.A. (ORIGEN)'
            GivenName         = 'Ana'
            Sn                = 'Ejemplo'
            Mail              = 'ana@proveedor.example'
            Description       = @('Proveedor externo')
            DistinguishedName = 'CN=Proveedor\+Ejemplo\, S.A. (ORIGEN),OU=Contactos,OU=Empresa,DC=origen,DC=test'
            ObjectClass       = 'contact'
        }
        $script:GruposExport = @(
            [pscustomobject]@{
                Name = 'GG-Soporte'; SamAccountName = 'gg-soporte'; GroupScope = 'Global'; GroupCategory = 'Security'
                Description = @('Soporte'); Mail = ''
                DistinguishedName = 'CN=GG-Soporte,OU=Grupos,OU=Empresa,DC=origen,DC=test'
                IsCriticalSystemObject = $false
                SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1101' }
                Member = @('CN=Usuario Uno,OU=Soporte,OU=Usuarios,OU=Empresa,DC=origen,DC=test')
            },
            [pscustomobject]@{
                Name = 'DL-Avisos'; SamAccountName = 'dl-avisos'; GroupScope = 'DomainLocal'; GroupCategory = 'Distribution'
                Description = @('Avisos'); Mail = ''
                DistinguishedName = 'CN=DL-Avisos,OU=Grupos,OU=Empresa,DC=origen,DC=test'
                IsCriticalSystemObject = $false
                SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1102' }
                Member = @(
                    'CN=Usuario Uno,OU=Soporte,OU=Usuarios,OU=Empresa,DC=origen,DC=test',
                    'CN=Soporte Externo,OU=Contactos,OU=Empresa,DC=origen,DC=test'
                )
            },
            [pscustomobject]@{
                Name = 'Administradores de empresas'; SamAccountName = 'Administradores de empresas'; GroupScope = 'Universal'; GroupCategory = 'Security'
                Description = @(); Mail = ''
                DistinguishedName = 'CN=Administradores de empresas,CN=Users,DC=origen,DC=test'
                IsCriticalSystemObject = $false
                SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-519' }
                Member = @()
            }
        )
        $script:MiembrosPorDn = @{
            'CN=Usuario Uno,OU=Soporte,OU=Usuarios,OU=Empresa,DC=origen,DC=test' = [pscustomobject]@{
                SamAccountName = 'usuario.uno'; ObjectClass = 'user'
                DistinguishedName = 'CN=Usuario Uno,OU=Soporte,OU=Usuarios,OU=Empresa,DC=origen,DC=test'
            }
            'CN=Soporte Externo,OU=Contactos,OU=Empresa,DC=origen,DC=test' = [pscustomobject]@{
                SamAccountName = $null; ObjectClass = 'contact'
                DistinguishedName = 'CN=Soporte Externo,OU=Contactos,OU=Empresa,DC=origen,DC=test'
            }
        }

        Mock Get-ADOrganizationalUnit {
            return @(
                [pscustomobject]@{ Name = 'Empresa'; DistinguishedName = 'OU=Empresa,DC=origen,DC=test' },
                [pscustomobject]@{ Name = 'Domain Controllers'; DistinguishedName = 'OU=Domain Controllers,DC=origen,DC=test' }
            )
        }
        Mock Get-ADObject {
            param($Filter, $Identity, $SearchBase, $Properties, $Server, $Credential)
            if ($Identity) { return $script:MiembrosPorDn[[string]$Identity] }
            if ($Filter -match 'contact') { return $script:ContactoComa }
            return $null
        }
        Mock Get-ADGroup { return $script:GruposExport }
        Mock Get-ADUser {
            return @([pscustomobject]@{
                Name = 'Usuario Uno'; DisplayName = 'Usuario Uno'; GivenName = 'Usuario'; Surname = 'Uno'
                SamAccountName = 'usuario.uno'; Mail = ''; Department = ''; Title = ''; Description = @('')
                telephoneNumber = ''; Enabled = $true; IsCriticalSystemObject = $false
                SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1101' }
                DistinguishedName = 'CN=Usuario Uno,OU=Soporte,OU=Usuarios,OU=Empresa,DC=origen,DC=test'
            })
        }
        Mock Get-ADGroupMember { throw 'Get-ADGroupMember no debe usarse en la extraccion' }
    }

    It 'extrae las membresias de contactos leyendo el atributo Member' {
        Export-RemoteData

        $filas = Import-Csv -Path (Join-Path $script:CacheDir '5_Membresias.csv') -Encoding UTF8
        $filas.Count | Should -Be 3
        $contacto = @($filas | Where-Object { $_.MemberClass -eq 'contact' })
        $contacto.Count | Should -Be 1
        $contacto[0].GroupSam | Should -Be 'dl-avisos'
        $contacto[0].MemberDistinguishedName | Should -Be 'CN=Soporte Externo,OU=Contactos,OU=Empresa,DC=origen,DC=test'
        @($filas | Where-Object { $_.GroupSam -eq 'dl-avisos' -and $_.MemberClass -eq 'user' }).Count | Should -Be 1
        Should -Invoke Get-ADGroupMember -Times 0 -Exactly
    }

    It 'extrae TargetOU del contacto con coma escapada sin cortar el CN' {
        Export-RemoteData

        $filas = @(Import-Csv -Path (Join-Path $script:CacheDir '2_Contactos.csv') -Encoding UTF8)
        $filas.Count | Should -Be 1
        $filas[0].TargetOU | Should -Be 'OU=Contactos,OU=Empresa,DC=origen,DC=test'
    }

    It 'excluye los grupos predeterminados del dominio de grupos y membresias' {
        Export-RemoteData

        $grupos = Import-Csv -Path (Join-Path $script:CacheDir '3_Grupos.csv') -Encoding UTF8
        $grupos.Count | Should -Be 2
        @($grupos | Where-Object { $_.Name -like 'Administradores*' }).Count | Should -Be 0
        $membresias = Import-Csv -Path (Join-Path $script:CacheDir '5_Membresias.csv') -Encoding UTF8
        @($membresias | Where-Object { $_.GroupSam -like 'Administradores*' }).Count | Should -Be 0
    }

    It 'excluye Domain Controllers de las OUs extraidas' {
        Export-RemoteData

        $ous = @(Import-Csv -Path (Join-Path $script:CacheDir '1_OUs.csv') -Encoding UTF8)
        $ous.Count | Should -Be 1
        $ous[0].Name | Should -Be 'Empresa'
    }
}
