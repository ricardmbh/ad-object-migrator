# Auditoría técnica — AD Migration Studio v2.3

> Revisión estática de `src/AD-Migration-Studio.ps1` (574 líneas en el momento de la revisión) y, en su momento, del ejecutable `src/AD-Migration-Studio-latest.exe` (49.152 bytes).
> Las referencias del tipo «línea 111» apuntan a ese archivo revisado, no al actual: en la v2.3.2 el script tiene 910 líneas (663 en la v2.3.1) tras el refactor descrito en §13.
> El `.exe` **ya no está en el repositorio**: se retiró a una carpeta local y `*.exe` está en `.gitignore`.
> **No se ejecutó contra Active Directory**: no había dominio disponible. Los hallazgos de lógica están verificados por lectura; los de comportamiento deben confirmarse en un laboratorio.

---

## Estado de corrección — v2.3

Parches aplicados (0 errores de parseo tras cada cambio):

| Hallazgo | Estado |
|---|---|
| §1 Datos reales en `examples/` | **Mitigado**: bloqueados en `.gitignore`, muestras sintéticas en `examples/synthetic/`, FQDN real fuera del script |
| §2 Política de contraseñas del dominio desactivada | **Corregido**: ambas llamadas a `Set-ADDefaultDomainPasswordPolicy` eliminadas |
| §3 Contraseña inicial en claro | **Corregido**: `Read-Host -AsSecureString` |
| §3 Requisitos de contraseña no visibles / validación rígida | **Corregido (v2.2)**: se leen la política del dominio y las PSO, se muestran los requisitos antes de pedirla y se valida con esa política |
| §5 Errores silenciados | **Corregido**: `Add-Result` registra cada objeto; informe CSV `resultado_*.csv` al final |
| §5 Membresías de equipos contadas como error | **Corregido (v2.2)**: cuentas de equipo y objetos no creados → `Omitido` con motivo |
| §6.1 SAM saneado vs membresías con SAM original | **Corregido**: mapa `SAM origen → SAM destino` |
| §6.2 DN de contacto reconstruido con el nombre original | **Corregido**: mapa `DN origen / nombre → DN real creado` |
| §M3 CN de usuario sin sanear y con colisiones | **Corregido (v2.2)**: CN saneado; si el CN ya existe en la OU destino, se omite y se reporta |
| Referencias al dominio anterior en nombres, SAM y correos | **Corregido (v2.3)**: mapa de etiquetas FQDN con límite de palabra, conservación de mayúsculas e idempotencia |
| §8 M1 `Get-ADDomain` se ejecuta al cargar el script | **Corregido (v2.3.2)**: se mueve a `Initialize-MigrationEnvironment`; el archivo se puede cargar fuera de un dominio |
| §9 Versión escrita a mano en el banner | **Corregido (v2.3.2)**: `$script:StudioVersion`, con test que impide duplicarla |
| §9 Lógica no testeable | **Mitigado (v2.3.2)**: funciones puras con parámetros y 65 pruebas Pester; la interfaz sigue usando `Write-Host` |
| §11 P3 Tests Pester + PSScriptAnalyzer en CI | **Hecho (v2.3.2)**: `tests/` y `.github/workflows/ci.yml` |
| §7 Cuentas de servicio y privilegiadas | **Pendiente** (P1) |
| §8–§9 Medio y bajo | **Pendiente** (P2) |
| §13 Hallazgos nuevos de la v2.3.2 | **Detectados y documentados**; pendientes de v2.4 |

Lo que estos parches **no** resuelven: las cuentas se siguen creando habilitadas con una contraseña compartida (mitigado por el cambio obligatorio), siguen sin existir `-WhatIf`, rollback ni log de sesión, y los cuatro hallazgos de §13 siguen abiertos.

---

## 0. Resumen ejecutivo

| Aspecto | Resultado |
|---|---|
| Sintaxis PowerShell | **Correcta** (0 errores de parseo) |
| Módulos externos | Solo `ActiveDirectory` (RSAT) |
| Interfaz | Menú de consola interactivo (4 opciones) |
| Ejecutable | `.exe` sin firma digital que embebe el mismo script |
| Escala probada | Cientos de OU y grupos, cientos de usuarios, miles de contactos y más de mil membresías |
| Documentación vs código | **6 discrepancias importantes** (ver §4) |
| Hallazgos de seguridad | 1 crítico de datos, 2 críticos de operación, 4 altos |

**Veredicto:** el script funciona y resuelve el problema real (migrar estructura entre bosques), pero **no es publicable tal como está**: contiene datos personales reales, debilita temporalmente la política de contraseñas del dominio y no deja rastro de lo que hizo.

---

## 1. Crítico — datos reales dentro del repositorio

**Estado: resuelto (25/11/2026).** La exportación real se sacó del repositorio y quedó guardada en una carpeta local; `examples/` solo contiene ya las muestras ficticias de `examples/synthetic/`. Se conserva el hallazgo original como registro histórico.

`examples/` no contenía ejemplos: contenía **una exportación real** del dominio.

| Archivo | Registros | Contenido |
|---|---|---|
| `1_OUs.csv` | cientos | Estructura organizativa real |
| `2_Contactos.csv` | miles | Nombres, correos y cargos de personas |
| `3_Grupos.csv` | ~centenar | Grupos y descripciones internas |
| `4_Usuarios.csv` | ~centenar | Nombres, correos, teléfonos, departamentos |
| `5_Membresias.csv` | más de mil | Pertenencia de personas a grupos |
| `metadata.xml` | — | FQDN y DN del dominio origen |

**Riesgo:** publicar esto en GitHub expone datos personales de miles de personas y la topología interna de la organización. En España o México eso entra de lleno en el RGPD/LFPDPPP; en cualquier país es un incidente de privacidad.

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
- Esa misma contraseña se aplica a **todas** las cuentas y las cuentas se crean **habilitadas** (línea 271). Entre la creación y el primer inicio de sesión de cada persona hay una ventana en la que cientos de cuentas comparten una credencial conocida.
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

**Conclusión:** el README ya está reescrito para reflejar el comportamiento real. Tras los parches v2.1 el informe CSV ya existe; lo que sigue faltando (simulación, rollback, log de sesión) pasa a hoja de ruta, no a "características".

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
| M8 | 56-117 | Cada objeto es una llamada LDAP individual (miles de contactos) | `-Properties` mínimas, procesamiento por lotes, `Write-Progress` |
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
| **P2** | Separar lógica de UI (funciones con parámetros, sin `Read-Host` dentro) | 4 h |
| **P3** | Tests Pester + PSScriptAnalyzer en CI | **hecho en v2.3.2** |
| **P3** | GUI WPF | 2–3 días |

---

## 12. Lo que hay que decir en una entrevista

> "Desarrollé una herramienta en PowerShell para migrar la estructura de un bosque de AD a otro: cientos de unidades organizativas, cientos de usuarios y miles de membresías. Diseñé un flujo de dos fases —extracción a caché y construcción en destino— para poder revisar los datos antes de escribir. Separé la lógica que no depende del directorio y la cubrí con 65 pruebas automáticas que corren en integración continua, sin necesidad de un dominio. Sé dónde están sus límites: no migra contraseñas ni perfiles, y la versión actual todavía no tiene modo simulación ni rollback, que es lo siguiente que voy a añadir."

Eso es una respuesta de ingeniero. Y es verdad.

---

## 13. Hallazgos detectados al escribir las pruebas (v2.3.2 — pendientes de v2.4)

Ninguno se ha corregido todavía: cambiar el comportamiento a la vez que se refactoriza impide
saber después qué rompió qué. Dos están fijados por test en `tests/AD-Migration-Studio.Tests.ps1`,
así que el arreglo tendrá que actualizar la expectativa a propósito.

### 13.1 Alto — el SAM de grupo se trunca a 256 caracteres, no a 20

`Convert-SafeSamAccountName -Mode 'Group'` conserva el límite de 256 caracteres que tenía el
script. El límite real de `sAMAccountName` es **20** para usuarios y también para grupos, y
`New-ADGroup` falla si se excede. El fallo se reporta como `Error` en el informe, pero se
descubre objeto a objeto, en plena importación.

- Test que lo fija: `no trunca el SAM de grupo a 20 (pendiente v2.4: el limite real de AD es 20)`.
- Corrección propuesta: límite 20 en ambos modos, aviso en el informe y comprobación de colisión
  dentro de la OU destino.

### 13.2 Alto — truncar el SAM de usuario a 20 puede asignar membresías a la cuenta equivocada

Dos cuentas cuyos 20 primeros caracteres coinciden producen el mismo SAM. En la importación la
segunda se detecta como «ya existía» y, como el mapa `SAM origen → SAM destino` apunta al SAM
resultante, **sus membresías se añaden a la primera cuenta**. Es un fallo silencioso y con
permisos de por medio.

- Test que lo fija: `documenta la colision de SAM al truncar (pendiente v2.4)`.
- Corrección propuesta: al truncar, comprobar colisión contra los SAM ya usados en la OU destino
  y desambiguar (sufijo numérico o alfabético) dejando el aviso en el informe.

### 13.3 Medio — en contactos solo se escapa la coma del RDN

`$nombreSeguroRDN = ($nombreContacto -replace ',', ' -')` no escapa `+ = < > ; " \` ni los
espacios al principio o al final, que son especiales en un RDN. Los usuarios sí los sanean
(`Convert-SafeCommonName`). Un contacto con `+` o `=` puede producir un DN distinto del esperado
o fallar al crearse.

- Corrección propuesta: reutilizar el saneado del CN en los contactos o escapar el RDN con las
  reglas de RFC 4514.

### 13.4 Medio — el nombre de OU traducido puede no coincidir con el RDN del DN calculado

La OU se crea con `New-ADOrganizationalUnit -Name $nombreOU` (traducido y recortado), pero la
comprobación de existencia y el informe usan `$nuevaRuta`, calculada por separado a partir del
DN de origen. Si el saneado cambia el nombre, el DN real no es el que se comprueba ni el que
queda en el informe.

- Corrección propuesta: derivar `-Name` del RDN de `$nuevaRuta` (una sola fuente de verdad) o
  usar el DN devuelto por `New-ADOrganizationalUnit`.

### 13.5 Estado de la suite

`tests/AD-Migration-Studio.Tests.ps1` — **65 pruebas, 0 fallos**, sin dominio y sin módulo
`ActiveDirectory`. Cobertura por función: `Initialize-TextMap`, `Convert-DomainText`,
`Convert-SafeSamAccountName`, `Convert-SafeCommonName`, `Convert-DistinguishedPath`,
`Get-ParentContainerPath`, `Resolve-ContactTargetOu`, `Resolve-PasswordRequirements`,
`Test-InitialPassword`, `Resolve-MembershipTarget` y `Get-ResultSummary`; más integración con
`examples/synthetic/` y una comprobación de que el archivo se carga sin efectos secundarios.

En integración continua (`.github/workflows/ci.yml`) se ejecutan PSScriptAnalyzer con
`-Severity Error` y la suite completa en `windows-latest`.
