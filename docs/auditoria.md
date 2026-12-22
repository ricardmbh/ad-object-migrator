# Auditoría técnica — AD Migration Studio

> Revisión estática de `src/AD-Migration-Studio.ps1` (574 líneas en el momento de la revisión) y, en su momento, del ejecutable `src/AD-Migration-Studio-latest.exe` (49.152 bytes).
> Las referencias del tipo «línea 111» apuntan a ese archivo revisado, no al actual: en la v2.4 el script tiene 1193 líneas (910 en la v2.3.2, 663 en la v2.3.1) tras el refactor y las funciones añadidas.
> El `.exe` **ya no está en el repositorio**: se retiró a una carpeta local y `*.exe` está en `.gitignore`.
> **No se ejecutó contra Active Directory**: no había dominio disponible. Los hallazgos de lógica están verificados por lectura y pruebas con mocks; los de comportamiento deben confirmarse en un laboratorio.
> Tras la v2.5.0 el script tiene 1458 líneas (1193 en la v2.4) y la suite Pester 143 pruebas.

---

## Estado de corrección — v2.4

Parches aplicados (0 errores de parseo y 0 errores de PSScriptAnalyzer tras cada cambio):

| Hallazgo | Estado |
|---|---|
| §1 Datos reales en `examples/` | **Mitigado**: bloqueados en `.gitignore`, muestras sintéticas en `examples/synthetic/`, FQDN real fuera del script |
| §2 Política de contraseñas del dominio desactivada | **Corregido**: ambas llamadas a `Set-ADDefaultDomainPasswordPolicy` eliminadas |
| §3 Contraseña inicial en claro | **Corregido**: `Read-Host -AsSecureString` |
| §3 Requisitos de contraseña no visibles / validación rígida | **Corregido (v2.2)**: se leen la política del dominio y las PSO, se muestran los requisitos antes de pedirla y se valida con esa política |
| §4 Sin informe ni log | **Corregido (v2.1/v2.4)**: informe CSV por objeto y transcript de sesión con `Start-Transcript` |
| §5 Errores silenciados | **Corregido**: `Add-Result` registra cada objeto; informe CSV `resultado_*.csv` al final |
| §5 Membresías de equipos contadas como error | **Corregido (v2.2)**: cuentas de equipo y objetos no creados → `Omitido` con motivo |
| §6.1 SAM saneado vs membresías con SAM original | **Corregido**: mapa `SAM origen → SAM destino` |
| §6.2 DN de contacto reconstruido con el nombre original | **Corregido**: mapa `DN origen / nombre → DN real creado` |
| §M3 CN de usuario sin sanear y con colisiones | **Corregido (v2.2)**: CN saneado; si el CN ya existe en la OU destino, se omite y se reporta |
| Referencias al dominio anterior en nombres, SAM y correos | **Corregido (v2.3)**: mapa de etiquetas FQDN con límite de palabra, conservación de mayúsculas e idempotencia |
| §8 M1 `Get-ADDomain` se ejecuta al cargar el script | **Corregido (v2.3.2)**: se mueve a `Initialize-MigrationEnvironment`; el archivo se puede cargar fuera de un dominio |
| §9 Versión escrita a mano en el banner | **Corregido (v2.3.2)**: `$script:StudioVersion`, con test que impide duplicarla |
| §9 Lógica no testeable | **Mitigado (v2.3.2/v2.4)**: funciones puras con parámetros y 100 pruebas Pester sobre lógica pura, importación con mocks y extracción remota simulada; la interfaz sigue usando `Write-Host` |
| §11 P3 Tests Pester + PSScriptAnalyzer en CI | **Hecho (v2.3.2)**: `tests/` y `.github/workflows/ci.yml` |
| §7 Cuentas de servicio y privilegiadas | **Pendiente** (P1) |
| §8–§9 Medio y bajo | **Parcial**: `-WhatIf`/`SupportsShouldProcess` y transcript hechos en v2.4; resto pendiente (P2) |
| §13.1 SAM de grupo truncado a 256 | **Corregido (v2.4)**: límite 20 con aviso en el informe |
| §13.2 Colisión de SAM truncado | **Corregido (v2.4)**: `Resolve-UniqueSamAccountName` con sufijos `-2`, `-3`... y espacio de SAM compartido |
| §13.3 Contactos con RDN sin sanear | **Corregido (v2.4)**: `Convert-SafeCommonName` en contactos |
| §13.4 Nombre de OU frente al RDN | **Corregido (v2.4)**: nombre desde `Get-RdnValue`, DN real de `-PassThru` |
| §4–§5 Simulación, transcript y rollback | **Implementado (v2.4)**: `-WhatIf`, `sesion_*.log`, `rollback_*.csv` con los límites documentados en el README |
| Extracción de objetos de Exchange/IIS y cuentas de servicio | **Corregido (v2.5)**: `Export-RemoteData` excluye contenedores/grupos de Exchange, `IIS_WPG`, cuentas `IUSR_*`/`IWAM_*`, `exch*` y buzones de sistema (§14) |
| Grupos integrados como miembros con nombres localizados | **Corregido (v2.5)**: mapeo por RID del SID en destino (`Get-GrupoIntegradoKey`, `Resolve-GrupoIntegradoDestino`) |
| Membresías que apuntan a un CN/contacto inexistente o CN duplicado en la OU | **Corregido (v2.5)**: reserva de CN por OU (`$cnUsados`) y comprobación en destino sin limitar a contactos (§14) |

Lo que estos parches **no** resuelven: las cuentas se siguen creando habilitadas con una contraseña compartida (mitigado por el cambio obligatorio), no hay prueba contra un dominio real y el rollback no revierte membresías añadidas a grupos preexistentes ni cambios externos.

---

## 0. Resumen ejecutivo

| Aspecto | Resultado |
|---|---|
| Sintaxis PowerShell | **Correcta** (0 errores de parseo) |
| Módulos externos | Solo `ActiveDirectory` (RSAT) |
| Interfaz | Menú de consola interactivo (4 opciones) |
| Ejecutable | `.exe` sin firma digital que embebe el mismo script |
| Escala probada (laboratorio) | Datos sintéticos: 13 OU, entre 5 y 7 contactos, 10-11 grupos, 12 usuarios y 21-23 membresías según la fase |
| Documentación vs código | **6 discrepancias importantes** (ver §4) |
| Hallazgos de seguridad | 1 crítico de datos, 2 críticos de operación, 4 altos |

**Veredicto:** el script funciona y resuelve el problema real (migrar estructura entre bosques), pero **no es publicable tal como está**: contiene datos personales reales, debilita temporalmente la política de contraseñas del dominio y no deja rastro de lo que hizo.

---

## 1. Crítico — datos reales dentro del repositorio

**Estado: resuelto (25/11/2026).** La exportación real se sacó del repositorio y quedó guardada en una carpeta local; `examples/` solo contiene ya las muestras ficticias de `examples/synthetic/`. Se conserva el hallazgo original como registro histórico.

`examples/` no contenía ejemplos: contenía **una exportación real** del dominio.

| Archivo | Contenido |
|---|---|
| `1_OUs.csv` | Estructura organizativa real |
| `2_Contactos.csv` | Nombres, correos y cargos de personas |
| `3_Grupos.csv` | Grupos y descripciones internas |
| `4_Usuarios.csv` | Nombres, correos, teléfonos, departamentos |
| `5_Membresias.csv` | Pertenencia de personas a grupos |
| `metadata.xml` | FQDN y DN del dominio origen |

**Riesgo:** publicar esto en GitHub expone datos personales de numerosas personas y la topología interna de la organización. En España o México eso entra de lleno en el RGPD/LFPDPPP; en cualquier país es un incidente de privacidad.

**Acciones (completadas el 25/11/2026):**
1. ✅ Exportación real sacada del repositorio y guardada en una carpeta local.
2. ✅ `examples/` solo contiene `examples/synthetic/` con datos inventados.
3. ✅ El repositorio git se inicializó el 25/11/2026 **sin commits ni remoto**: no hay historial que purgar. `.gitignore` mantiene `examples/*.csv` y `examples/*.xml` como segunda barrera.

**Además:** el FQDN real aparecía en el propio script (texto del `Read-Host`) y en `metadata.xml`; ambos corregidos.

---

## 2. Crítico — política de contraseñas del dominio desactivada

**Líneas 242 y 294:**

```powershell
Set-ADDefaultDomainPasswordPolicy -Identity $Global:TargetSuffix -ComplexityEnabled $false -ErrorAction SilentlyContinue
...
Set-ADDefaultDomainPasswordPolicy -Identity $Global:TargetSuffix -ComplexityEnabled $true -ErrorAction SilentlyContinue
```

Problemas:

1. **Si el script falla entre ambas líneas** (Ctrl+C, cierre de consola, excepción no controlada), el dominio queda **sin requisitos de complejidad** de forma indefinida. Es un cambio de seguridad global y silencioso.
2. Requiere **Domain Admin** o permisos sobre la política de dominio, lo que contradice la premisa de "permisos delegados".
3. `-ErrorAction SilentlyContinue` oculta que el cambio no se aplicó, y entonces cada `New-ADUser` fallará por contraseña débil con un error genérico.

**Corrección recomendada (una de dos):**

- **A (preferida):** no tocar la política. Exigir una contraseña inicial que ya cumpla la política del destino (12+ caracteres, mayúscula, minúscula, dígito y símbolo) y validarla antes de empezar.
- **B:** mantener el cambio pero dentro de `try { ... } finally { restaurar }`, registrando el estado previo y restaurándolo aunque se interrumpa.

---

## 3. Crítico — contraseña inicial en claro y compartida

**Líneas 144-145:**

```powershell
$passPlana = Read-Host "Defina la contrasenia inicial..."
$passSecure = ConvertTo-SecureString $passPlana -AsPlainText -Force
```

- `Read-Host` **muestra lo que se escribe**: cualquiera que mire la pantalla (o una grabación de sesión remota) ve la contraseña de todos los usuarios.
- Esa misma contraseña se aplica a **todas** las cuentas y las cuentas se crean **habilitadas** (línea 271). Entre la creación y el primer inicio de sesión de cada persona hay una ventana en la que muchas cuentas comparten una credencial conocida.
- `ChangePasswordAtLogon = $true` mitiga, pero no elimina la ventana.

**Corrección recomendada:**

```powershell
$passSecure = Read-Host "Contraseña inicial" -AsSecureString
```

Y además: crear las cuentas **deshabilitadas**, habilitarlas por lotes cuando la persona vaya a usarlas, o generar una contraseña aleatoria por usuario y entregarla de forma individual.

---

## 4. Discrepancias entre la documentación y el código

La documentación se escribió antes de ver el código. Esto es lo que **realmente** hace:

| README/arquitectura decía | El código hace |
|---|---|
| Genera informe CSV y log | Solo `Write-Host` y `Write-Warning`. **No hay informe ni log** |
| Modo simulación (`-WhatIf`) | **No existe** ningún modo simulación |
| Rollback de objetos creados | **No existe**; no se registran los DN creados |
| Cuentas creadas deshabilitadas y habilitadas al final | Se crean **habilitadas** (`Enabled = $true`) y se deshabilitan solo si el origen estaba deshabilitado |
| Permisos delegados, sin Domain Admin | `Set-ADDefaultDomainPasswordPolicy` exige privilegios de dominio |
| Configuración en `.psd1` | El script es **interactivo**; no lee `config.psd1` |
| Migra `manager` y relaciones jerárquicas | **No** migra `manager` |
| v0.1 | El banner dice **v2.0** |

**Conclusión:** el README ya está reescrito para reflejar el comportamiento real. El informe CSV existe desde la v2.1; la simulación (`-WhatIf`), el transcript de sesión y el rollback se implementaron en la v2.4 (ver §13 y el `CHANGELOG`).

---

## 5. Alto — errores silenciados y ausencia de trazabilidad

**Línea 308:** `} catch { }` dentro del bucle de membresías.

Cada fallo al añadir un miembro (usuario que no existe, grupo inexistente, miembro duplicado, permisos) se descarta sin mensaje. El resultado es una migración que **parece exitosa** y deja grupos incompletos.

**Línea 111:** `Get-ADGroupMember ... -ErrorAction SilentlyContinue` oculta también los grupos ilegibles o demasiado grandes.

**Corrección:** acumular resultados en una lista (`[PSCustomObject]` con objeto, acción, estado, error) y exportarla a CSV al final. Añadir `Start-Transcript` para el log completo.

```powershell
$results = [System.Collections.Generic.List[object]]::new()
...
catch {
    $results.Add([pscustomobject]@{
        Object = $m.MemberSam; Group = $m.GroupSam
        Status = 'Error'; Message = $_.Exception.Message
    })
}
```

---

## 6. Alto — dos bugs de correspondencia de nombres

### 6.1 Usuarios: el SAM se sanea y se trunca, pero las membresías usan el original

- Líneas 248-249: el `sAMAccountName` se limpia y se corta a 20 caracteres.
- Línea 303: la membresía se restaura con `$m.MemberSam`, **el valor original del CSV**.

Si un usuario tenía un SAM con caracteres no válidos o de más de 20 caracteres, la cuenta creada se llama distinto y `Add-ADGroupMember` falla (y el error se traga, ver §5).

**Corrección:** construir un diccionario `SAM_origen → SAM_destino` durante la creación y usarlo en la fase de membresías.

### 6.2 Contactos: el nombre se sanea, pero el DN se reconstruye con el nombre original

- Línea 179: se reemplazan las comas por `" -"` para el RDN del contacto.
- Líneas 305-306: para añadir el contacto a un grupo se reconstruye el DN con `MemberDistinguishedName` original.

Si el contacto tenía coma en el nombre, el DN calculado no existe.

**Corrección:** guardar el DN real devuelto por `New-ADObject` y mapear por nombre origen.

---

## 7. Alto — cuentas de servicio y privilegiadas

No hay exclusiones más allá de los SID `-500/-501/-502` y algunos nombres conocidos. Se migran con la contraseña compartida:

- Cuentas de servicio y de aplicación.
- Cuentas con delegación o con privilegios elevados.
- Cuentas `gMSA`/`MSA` (no se pueden recrear con contraseña).

**Corrección:** excluirlas por lista explícita, detectar cuentas con `servicePrincipalName` o `TrustedForDelegation`, y tratarlas en un procedimiento aparte.

---

## 8. Medio

| # | Línea | Hallazgo | Corrección |
|---|---|---|---|
| M1 | 15 | `Get-ADDomain` se ejecuta al cargar el script; falla fuera de un dominio | Moverlo dentro de una función de inicialización |
| M2 | 220 | Comprueba existencia de grupo por `SamAccountName` en todo el dominio | Comprobar por DN dentro de la OU destino |
| M3 | 264 | `New-ADUser -Name $displayName` sin sanear comas ni paréntesis | Sanear el CN igual que en contactos |
| M4 | 111 | `Get-ADGroupMember` puede fallar en grupos muy grandes (>1.500) | Paginar o usar `Get-ADGroup -Properties member` |
| M5 | 232 | `Set-ADGroup -Identity $sam` puede resolver otro grupo con el mismo SAM | Usar el DN devuelto por `New-ADGroup` |
| M6 | 14 | Caché en ruta fija `C:\AD_Migration_Cache` sin ACL restrictiva | Parámetro + `icacls` + borrado al terminar |
| M7 | 152 | Ordena OU por longitud del DN | Resolver el padre recursivamente |
| M8 | 56-117 | Cada objeto es una llamada LDAP individual (muchos contactos) | `-Properties` mínimas, procesamiento por lotes, `Write-Progress` |
| M9 | 123 | `Export-Clixml` guarda el FQDN del origen en claro | Cifrar o no persistir |
| M10 | — | No migra `manager`, `proxyAddresses`, `primaryGroupID`, `extensionAttribute*` | Documentar y priorizar |

---

## 9. Bajo

- `param()` vacío: no acepta parámetros (`-CacheDir`, `-SourceServer`, `-WhatIf`).
- `Clear-Host` y `pause` impiden ejecución desatendida o desde ISE.
- `Write-Host` en lugar de `Write-Information`/`Write-Progress`: la lógica pura ya es testeable (v2.3.2), la interfaz no.
- ~~Versión "v2.0" escrita a mano en el banner~~ — corregido en la v2.3.2 (`$script:StudioVersion`).
- Sin `Set-StrictMode -Version Latest`.
- Sin `[CmdletBinding(SupportsShouldProcess)]`.

---

## 10. Ejecutable

- 49.152 bytes, **sin firma digital** (`NotSigned`), `FileDescription: "AD Export Tool"`, versión `0.0.0.0`.
- Embebe el script completo (contiene `New-ADUser`, `Export-RemoteData`, `AD_Migration_Cache`).
- Consecuencias: SmartScreen y antivirus lo marcarán como sospechoso; no es reproducible; impide revisión por terceros.

**Recomendación:** publicar el `.ps1` como fuente principal y, si quieres un `.exe`, generarlo con `ps2exe` en un pipeline documentado (`build.ps1`) y firmarlo.

---

## 11. Plan de corrección priorizado

| Prioridad | Tarea | Esfuerzo |
|---|---|---|
| **P0** | Sacar los datos reales del repo y sustituirlos por sintéticos | 15 min |
| **P0** | Eliminar el cambio de política de contraseñas (o `try/finally`) | 30 min |
| **P0** | `Read-Host -AsSecureString` | 5 min |
| **P1** | Informe CSV de resultados + `Start-Transcript` | 2 h |
| **P1** | Diccionario de mapeo SAM/DN para membresías | 2 h |
| **P1** | `-WhatIf` con `SupportsShouldProcess` | 2 h |
| **P2** | Rollback con registro de DN creados | 3 h |
| **P2** | Separar lógica de UI (funciones con parámetros, sin `Read-Host` dentro) | **parcial en v2.3.2/v2.4** |
| **P3** | Tests Pester + PSScriptAnalyzer en CI | **hecho en v2.3.2** (100 pruebas en v2.4) |
| **P3** | GUI WPF | 2–3 días |

Los puntos **P0** y **P1** de la tabla están cubiertos (v2.1–v2.4): el informe CSV y el
`Start-Transcript` existen, los mapas SAM/DN resuelven las membresías, y `-WhatIf` con
`SupportsShouldProcess` más el rollback se añadieron en la v2.4. La separación de UI y la GUI
siguen en la hoja de ruta.

---

## 12. Lo que hay que decir en una entrevista

> "Desarrollé una herramienta en PowerShell para migrar la estructura de un bosque de AD a otro: unidades organizativas, contactos, grupos, usuarios y membresías. Diseñé un flujo de dos fases —extracción a caché y construcción en destino— para poder revisar los datos antes de escribir, y añadí simulación con `-WhatIf`, log de sesión y rollback de los objetos creados si la importación se aborta. Separé la lógica que no depende del directorio y la cubrí con 100 pruebas automáticas que corren en integración continua, sin necesidad de un dominio, usando mocks para la importación; además la validé de extremo a extremo en un laboratorio aislado con datos sintéticos. Sé dónde están sus límites: no migra contraseñas ni perfiles, el rollback no deshace cambios en grupos preexistentes y la suite con mocks no sustituye una migración de producción."

Eso es una respuesta de ingeniero. Y es verdad.

---

## 13. Hallazgos detectados al escribir las pruebas (v2.3.2 — corregidos en v2.4)

Los cuatro se documentaron sin corregir en la v2.3.2 para no mezclar el refactor con cambios de
comportamiento. La v2.4 los corrige y actualiza las pruebas que fijaban los dos primeros.

### 13.1 Alto — el SAM de grupo se trunca a 256 caracteres, no a 20

`Convert-SafeSamAccountName -Mode 'Group'` conservaba el límite de 256 caracteres que tenía el
script. El límite real de `sAMAccountName` es **20** para usuarios y también para grupos, y
`New-ADGroup` falla si se excede.

- **Corregido en v2.4**: límite 20 en ambos modos, aviso en el informe cuando hay truncado.
- Tests: `trunca el SAM de grupo a 20 caracteres y lo informa` y
  `deriva el SAM del nombre si viene vacio` (actualizadas a la nueva expectativa).

### 13.2 Alto — truncar el SAM de usuario a 20 puede asignar membresías a la cuenta equivocada

Dos cuentas cuyos 20 primeros caracteres coinciden producen el mismo SAM. En la importación la
segunda se detectaba como «ya existía» y, como el mapa `SAM origen → SAM destino` apuntaba al
SAM resultante, **sus membresías se añadían a la primera cuenta**.

- **Corregido en v2.4**: `Resolve-UniqueSamAccountName` desambigua con sufijos `-2`, `-3`... sin
  superar 20 caracteres; grupos y usuarios comparten el espacio de SAM usados; el aviso de
  colisión queda en el informe y el mapa origen→destino apunta al SAM final.
- Tests: `Resolve-UniqueSamAccountName` (base libre, `-2`, `-3`, mayúsculas, `MaxLength`),
  `deja la colision al resolver con Resolve-UniqueSamAccountName` y
  `desambigua dos SAM truncados en colision y asigna cada membresia a su cuenta`.

### 13.3 Medio — en contactos solo se escapa la coma del RDN

`$nombreSeguroRDN = ($nombreContacto -replace ',', ' -')` no escapaba `+ = < > ; " \` ni los
espacios al principio o al final, que son especiales en un RDN.

- **Corregido en v2.4**: los contactos usan `Convert-SafeCommonName` igual que los usuarios y las
  claves del mapa incluyen el nombre saneado.
- Tests: `sanea los caracteres especiales de un RDN de contacto` y
  `deriva el nombre de la OU del RDN y sanea los contactos con caracteres especiales`.

### 13.4 Medio — el nombre de OU traducido puede no coincidir con el RDN del DN calculado

La OU se creaba con `New-ADOrganizationalUnit -Name $nombreOU` (traducido y recortado), pero la
comprobación de existencia y el informe usaban `$nuevaRuta`, calculada por separado a partir del
DN de origen. Si el saneado cambiaba el nombre, el DN real no era el que se comprobaba ni el que
quedaba en el informe.

- **Corregido en v2.4**: `Get-RdnValue` extrae y desescapa el valor del primer RDN (RFC 4514,
  incluidos bytes UTF-8 en hexadecimal); `-Name` sale del RDN de `$nuevaRuta`; se usa el DN
  devuelto por `New-ADOrganizationalUnit -PassThru` (con `$nuevaRuta` como respaldo); y
  `Get-ParentContainerPath` respeta comas escapadas.
- Tests: `Get-RdnValue`, `Get-ParentContainerPath` con coma escapada y
  `deriva el nombre de la OU del RDN y sanea los contactos con caracteres especiales`.

### 13.5 Estado de la suite

`tests/AD-Migration-Studio.Tests.ps1` — **143 pruebas, 0 fallos** (100 en la v2.4; las 43 nuevas
son de la v2.5), sin dominio y sin módulo `ActiveDirectory`. Cobertura por función:
`Initialize-TextMap`, `Convert-DomainText`, `Convert-SafeSamAccountName`,
`Resolve-UniqueSamAccountName`, `Convert-SafeCommonName`, `Convert-DistinguishedPath`,
`Get-RdnValue`, `Get-ParentContainerPath`, `Test-OUEnSimulacion`,
`Test-GrupoPredeterminadoDominio`, `Get-GrupoIntegradoKey`, `Test-RutaExchangeSistema`,
`Test-CuentaIIS`, `Test-CuentaExchange`, `Test-GrupoExchange`, `Test-GrupoIIS`,
`Resolve-GrupoIntegradoDestino`, `Resolve-ContactTargetOu`, `Resolve-PasswordRequirements`,
`Test-InitialPassword`, `Resolve-MembershipTarget`, `Get-ResultSummary` e
`Invoke-MigrationRollback`; más `Import-LocalData` con mocks de los cmdlets de AD
(`tests/ADStubs.ps1`), `Export-RemoteData` simulado (incluidas las exclusiones de Exchange/IIS y
la columna `MemberSid`), integración con `examples/synthetic/` y una comprobación de que el
archivo se carga sin efectos secundarios.

Cambios de comportamiento de la v2.5.0 cubiertos por pruebas:

- **Exclusiones de extracción**: OUs, contactos, grupos, usuarios y membresías de Exchange/IIS
  (`Test-RutaExchangeSistema`, `Test-GrupoExchange`, `Test-GrupoIIS`, `Test-CuentaIIS`,
  `Test-CuentaExchange`). `Test-GrupoExchange` acepta también el sAMAccountName truncado a 20
  caracteres por AD cuando es prefijo exacto de un nombre de la lista.
- **Grupos integrados por RID**: `Get-GrupoIntegradoKey` (`domain:RID` / `builtin:RID`),
  `Resolve-GrupoIntegradoDestino` (`Get-ADGroup -Identity` con el SID del dominio o `S-1-5-32-RID`)
  y `Resolve-MembershipTarget` con `-MemberSid`/`-BuiltinMap`; si no se puede resolver el
  equivalente en destino, la membresía queda `Omitido`, no `Error`.
- **CN únicos**: colisiones dentro de la misma importación (contacto/contacto, contacto/grupo,
  grupo/usuario y viceversa) y frente a un objeto ya existente de otra clase; en `-WhatIf` se
  registran como `Omitido`/`Simulado` sin errores.
- `Import-LocalData` resuelve los grupos integrados una sola vez por ejecución (sin consultar
  `Get-ADGroup` por cada fila de membresía).

### 13.6 Hallazgos del laboratorio real (corregidos en v2.4.0, commit `57f0e3a`)

La prueba con dos bosques sintéticos (`origen.test` / `destino.test`) detectó seis problemas
reales, todos corregidos y cubiertos por pruebas:

- **`-WhatIf` con destino vacío**: las OUs simuladas se registran con `Test-OUEnSimulacion` y no
  se consulta `Get-ADObject -SearchBase` sobre ellas; antes los usuarios quedaban como `Error`.
- **Membresías de contactos al extraer**: se lee el atributo `Member` de cada grupo y se resuelve
  cada DN con `Get-ADObject`; `Get-ADGroupMember` omite los contactos.
- **`TargetOU` con comas escapadas**: se obtiene con `Get-ParentContainerPath`.
- **Membresías de contactos al importar**: se añaden con `Set-ADGroup -Add @{ member = $dn }`;
  `Add-ADGroupMember` no resuelve contactos por DN.
- **Rollback de OUs protegidas**: se desactiva `ProtectedFromAccidentalDeletion` solo en las OUs
  creadas antes de `Remove-ADObject -Recursive`.
- **Grupos predeterminados del dominio**: se excluyen de la extracción y de sus membresías por el
  RID del SID (`Test-GrupoPredeterminadoDominio`).

Validación de extremo a extremo (16/12/2026): extracción (13 OUs, 5 contactos, 10 grupos,
12 usuarios y 21 membresías), simulación (60 `Simulado`, 1 `Omitido`, 0 `Error`), rollback
controlado (40/40 objetos revertidos, 0 `Error`) e importación real (60 `OK`, 1 `Omitido`,
0 `Error`) sobre dominio destino vacío.

En integración continua (`.github/workflows/ci.yml`) se ejecutan PSScriptAnalyzer con
`-Severity Error` y la suite completa en `windows-latest`.

## 14. Hallazgos de la revisión posterior a la migración (corregidos en v2.5.0)

La revisión de una exportación real ya migrada y de sus CSV de origen detectó cuatro problemas
de lógica que la v2.4.0 no cubría. Ninguno afecta a la integridad de los datos ya migrados; se
corrigen para las siguientes ejecuciones:

- **Objetos de sistema de Exchange no migrables**: el contenedor
  `CN=Microsoft Exchange System Objects` no existe en el destino. Las cuentas de sistema
  (`SystemMailbox{...}`), las cuentas de servicio `exch*`/`Exchange ...` y los grupos de Exchange
  (heredados de 5.5/2003 o de 2007+) se exportaban y acababan como `Error` o como objetos sin
  utilidad. La v2.5 los excluye en `Export-RemoteData` (`Test-RutaExchangeSistema`,
  `Test-CuentaExchange`, `Test-GrupoExchange`).
- **Cuentas `IUSR_*`/`IWAM_*` y grupo `IIS_WPG`**: cuentas anónimas y de proceso de IIS y su
  grupo de trabajo solo tienen sentido en el servidor que hospeda IIS; se excluyen con
  `Test-CuentaIIS` y `Test-GrupoIIS`.
- **Grupos integrados como miembros con nombres localizados**: una membresía a `Domain Users`,
  `Domain Computers` (u otro grupo predeterminado) no se puede resolver por nombre si el destino
  está en otro idioma, y las cuentas de equipo se omitían antes de intentarlo. La v2.5 guarda
  `MemberSid` en `5_Membresias.csv` y mapea el grupo integrado por su RID (`domain:RID` o
  `builtin:RID`) con `Get-ADGroup -Identity <SID>` una sola vez por importación. Los grupos
  migrados con el mismo nombre tienen prioridad sobre el mapeo integrado.
- **CN duplicados en la OU destino**: dos contactos cuyo nombre saneado coincide, o un grupo o
  usuario cuyo CN ya usa otro objeto de la misma OU, provocaban errores o duplicados
  innecesarios. La v2.5 reserva cada CN creado o simulado en `$cnUsados` (clave `OU|CN`), busca
  en destino con `Get-ADObject -Filter "Name -eq '...'"` sin restringir la clase y omite el
  objeto con un mensaje para revisión manual si el CN está ocupado por otro objeto. Un contacto
  existente solo se reutiliza si la clase es `contact`.

Estado de la suite tras estos cambios: **143 pruebas Pester, 0 fallos**, PSScriptAnalyzer
`-Severity Error` con 0 errores y 0 errores de parseo. **La v2.5.0 se probó de extremo a extremo
el 21/12/2026 en un laboratorio aislado** (`origen.test` / `destino.test`, datos 100 % sintéticos):
fase base con 13 OUs, 5 contactos, 10 grupos, 12 usuarios y 21 membresías (simulación 60
`Simulado` + 1 `Omitido`, rollback 40/40, importación 60 `OK` + 1 `Omitido`, 0 `Error`) y fase
enriquecida con `GG-Integrados` (2 grupos integrados resueltos por SID/RID), 2 contactos en
colisión de CN, contenedor/OU de Exchange y grupos/cuentas señuelo de Exchange/IIS excluidos
(extracción 13/7/11/12/23, simulación 64 `Simulado` + 2 `Omitido`, rollback 42/42, importación 64
`OK` + 2 `Omitido`, 0 `Error`, 0 señuelos y 0 CN duplicados en destino). Límite: el mapeo
`builtin:RID` solo se ejercitó con mocks, porque AD rechaza anidar un grupo `Builtin` en un grupo
DomainLocal en el origen.
