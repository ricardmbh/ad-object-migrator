# Changelog

Formato basado en [Keep a Changelog](https://keepachangelog.com/es-ES/1.1.0/).
El proyecto usa [versionado semántico](https://semver.org/lang/es/) `MAJOR.MINOR.PATCH`.

## [2.4.0] - 2026-12-15

Versión de simulación, trazabilidad y rollback, más los cuatro arreglos detectados al
escribir las pruebas de la v2.3.2 y los seis arreglos detectados al validar el laboratorio
real (`origen.test` / `destino.test`).

### Añadido

- **Simulación con `-WhatIf`** (`SupportsShouldProcess` en el script, en `Import-LocalData` y en
  `Invoke-MigrationRollback`): los siete puntos de escritura pasan por `ShouldProcess`
  (`New-ADOrganizationalUnit`, `New-ADObject`, `New-ADGroup`, `Set-ADGroup`, `New-ADUser`,
  `Disable-ADAccount`, `Add-ADGroupMember`). No se solicita la contraseña inicial, no se escribe
  nada en AD y cada objeto queda con estado `Simulado` en `simulacion_AAAAMMDD_HHMMSS.csv`.
- **Transcript de sesión**: `Start-Transcript` con marca de tiempo en
  `sesion_AAAAMMDD_HHMMSS.log`, junto al informe. Si falla el transcript, se avisa y la
  importación continúa. `Stop-Transcript` se ejecuta siempre en `finally`.
- **Rollback**: se registra cada objeto creado (DN, tipo y nombre) y, si la importación real se
  aborta, se eliminan en orden inverso con `Remove-ADObject -Recursive`. En las OUs creadas se
  desactiva antes `ProtectedFromAccidentalDeletion`. El resultado se guarda en
  `rollback_AAAAMMDD_HHMMSS.csv` (`Rollback` o `Error`); si falla un borrado, se anota y se
  continúa con el resto.
- Funciones `Resolve-UniqueSamAccountName` (desambiguación de SAM con sufijos `-2`, `-3`... sin
  superar 20 caracteres), `Get-RdnValue` (valor del primer RDN con desescape RFC 4514),
  `Test-GrupoPredeterminadoDominio` (detecta por SID los grupos predeterminados del dominio) y
  `Test-OUEnSimulacion` (detecta OUs simuladas con `-WhatIf`).
- Stubs de AD en `tests/ADStubs.ps1` para probar la importación con mocks sin el módulo
  `ActiveDirectory`.

### Cambiado

- `Import-LocalData` acepta `-CacheDir` y `-WhatIf`. El informe distingue `Simulado` y los
  ficheros de log/rollback usan la misma marca de tiempo que el informe.
- `Get-ResultSummary` cuenta también `Simulado`.
- Los contactos y las OUs pasan por el mismo tipo de saneado que los usuarios
  (`Convert-SafeCommonName`); el nombre de la OU se deriva del RDN del DN calculado y se usa el
  DN devuelto por `New-ADOrganizationalUnit -PassThru` cuando existe.
- `Get-ParentContainerPath` respeta las comas escapadas del primer RDN.
- Los grupos y usuarios comparten el espacio de `sAMAccountName` durante la importación: si el
  SAM base ya está en uso, se desambigua y el aviso queda en el informe; el mapa origen→destino
  apunta al SAM final para que las membresías vayan a la cuenta correcta.
- **Tests:** 100 pruebas Pester (antes 65), incluidas simulación con `-WhatIf`, importación real
  con mocks, colisión de SAM, rollback, extracción remota simulada y helpers nuevos.

### Corregido

- **§13.1** El `sAMAccountName` de grupo se trunca a 20 caracteres (antes 256), con aviso en el
  informe.
- **§13.2** Dos cuentas cuyos 20 primeros caracteres coinciden ya no comparten SAM ni reciben
  membresías cruzadas: la segunda recibe `-2` (y así sucesivamente).
- **§13.3** Los contactos ya no dejan sin escapar `+`, `=`, `<`, `>`, `;`, `"`, `\` ni espacios
  del RDN.
- **§13.4** El nombre de la OU creada coincide con el RDN del DN calculado; el informe usa el DN
  real devuelto por AD.
- **`-WhatIf` sobre destino vacío**: las OUs simuladas se registran y no se consulta
  `Get-ADObject -SearchBase` sobre ellas. Antes, con el destino sin OUs, los usuarios quedaban
  como `Error` («OU destino no accesible o inexistente») en lugar de `Simulado`.
- **Membresías de contactos al extraer**: se lee el atributo `Member` de cada grupo y se
  resuelve cada DN con `Get-ADObject`. `Get-ADGroupMember` omite los contactos aunque sean
  miembros válidos.
- **`TargetOU` de contactos con comas escapadas**: se obtiene con `Get-ParentContainerPath` en
  lugar de un `-replace` que cortaba el CN en la coma escapada.
- **Membresías de contactos al importar**: se agregan con
  `Set-ADGroup -Add @{ member = $dn }`; `Add-ADGroupMember` no resuelve contactos por DN.
- **Rollback de OUs**: se desactiva `ProtectedFromAccidentalDeletion` solo en las OUs creadas
  por la importación antes de borrarlas; `Remove-ADObject -Recursive` fallaba con «Acceso
  denegado» en OUs protegidas.
- **Grupos predeterminados del dominio**: se excluyen de la extracción (y de sus membresías) por
  el RID de su SID. Antes se exportaban los 18 grupos de `CN=Users` y, al truncar su SAM a 20
  caracteres, la importación intentaba recrearlos como duplicados.

### Limitaciones conocidas

- El rollback no quita miembros añadidos a grupos que ya existían en destino ni deshace cambios
  externos a la herramienta.
- La suite Pester se ejecuta con mocks. La v2.4.0 se validó además de extremo a extremo
  (extracción, simulación, importación real y rollback) el 16/12/2026 en un laboratorio aislado
  con dos bosques sintéticos (`origen.test` / `destino.test`): 60 `OK`, 1 `Omitido` y 0 `Error`.
  No se ha probado en un dominio de producción con datos reales.

## [2.3.2] - 2026-12-14

Versión de mantenimiento: **sin cambios de comportamiento**. Mismos mensajes, mismos CSV,
mismo informe CSV. Lo que cambia es cómo está organizado el código y que ahora se puede
probar sin un dominio.

### Añadido

- `tests/AD-Migration-Studio.Tests.ps1`: **65 pruebas Pester 5.7.1** sobre la lógica pura
  (traducción de etiquetas del dominio, saneado y truncado de SAM y CN, rutas de OU,
  requisitos y validación de la contraseña inicial, resolución de membresías y resumen del
  informe) más integración con las muestras de `examples/synthetic/`.
- `.github/workflows/ci.yml`: PSScriptAnalyzer (solo errores) y Pester en `windows-latest`,
  en cada push y en cada pull request. Badge en el `README`.

### Cambiado

- La lógica de importación se separó en funciones puras que reciben el mapa y los datos por
  parámetro: `Convert-SafeSamAccountName`, `Convert-SafeCommonName`,
  `Convert-DistinguishedPath`, `Get-ParentContainerPath`, `Resolve-ContactTargetOu`,
  `Resolve-PasswordRequirements`, `Test-InitialPassword`, `Resolve-MembershipTarget` y
  `Get-ResultSummary`.
- El estado del script pasa de `$Global:` a `$script:`, y el mapa de etiquetas deja de ser una
  variable global oculta.
- `#Requires -Modules ActiveDirectory` y `#Requires -RunAsAdministrator` se sustituyen por
  comprobaciones en tiempo de ejecución (`Test-MigrationPrerequisites`), con mensajes claros
  en lugar de un error de carga.
- `Get-ADDomain` sale de la carga del archivo: ahora vive en `Initialize-MigrationEnvironment`
  y solo se ejecuta al lanzar el script. Cierra el hallazgo §8-M1 de la auditoría.
- El menú no se ejecuta al cargar el archivo con dot-sourcing
  (`$MyInvocation.InvocationName -ne '.'`).
- La versión deja de estar escrita a mano en el banner: `$script:StudioVersion`, con una
  prueba que impide volver a duplicarla.

### Documentado (no corregido)

Cuatro hallazgos detectados al escribir las pruebas. Dos quedan fijados por test para que no
se arreglen ni se olviden por accidente; los cuatro pasan a la v2.4 (ver `docs/auditoria.md`
§13):

- El SAM de grupo se trunca a 256 caracteres, pero el límite real de `sAMAccountName` es 20.
- El truncado del SAM de usuario a 20 no comprueba colisiones: dos cuentas pueden acabar con
  el mismo SAM y sus membresías se asignan a la primera.
- En contactos solo se escapa la coma del RDN.
- El nombre de OU traducido puede no coincidir con el RDN del DN calculado.

## [2.3.1] - 2026-12-07

### Corregido

- **Diálogo de credenciales cancelado**: si se cierra `Get-Credential` o el host no puede
  mostrarlo, la herramienta avisa de que no hay credenciales y cancela la conexión. Antes
  continuaba y fallaba más adelante con un mensaje engañoso sobre un argumento nulo.
- **OU destino inexistente**: la comprobación de CN duplicado de los usuarios ya no deja
  escapar un error en rojo de `Get-ADObject` cuando la OU del usuario no existe en el destino.
  El usuario se registra como `Error` con el motivo (`OU destino no accesible o inexistente`) y
  la importación continúa con el siguiente.
  `-ErrorAction SilentlyContinue` no silenciaba ese fallo porque se produce al resolver
  `-SearchBase`, antes de aplicar el filtro. El bloque de contactos ya lo trataba así; el de
  usuarios no.

## [2.3.0] - 2026-11-25

Primera versión publicada en GitHub.

### Añadido

- Mapa automático de etiquetas del dominio: compara los FQDN de origen y destino y sustituye
  solo las etiquetas que cambian, con límite de palabra, conservación de mayúsculas e
  idempotencia.
- La sustitución se aplica a nombres de OU, grupos, contactos y usuarios, `sAMAccountName`,
  `mail`, `displayName`, `description`, `department`, `title`, `givenName`, `sn`, DN y
  membresías.
- Muestras sintéticas en `examples/synthetic/` para documentar el formato de cada CSV sin
  datos reales.
- Documentación: `README`, `docs/arquitectura.md`, `docs/auditoria.md`, `docs/roadmap.md`,
  `docs/propuesta-config.psd1` y este `CHANGELOG`.

### Cambiado

- El ejecutable deja de versionarse en el repositorio (`.gitignore` + `.gitattributes`).
- `.gitignore` bloquea además cualquier `*.exe` y la caché de la herramienta.

### Seguridad

- El repositorio no contiene datos de directorio reales: la exportación usada en las pruebas
  se mantiene fuera del árbol de trabajo.
- No se modifica la política de contraseñas del dominio destino en ningún caso.

## [2.2.0] - 2026-11 (interno)

### Añadido

- Lectura de la política de contraseñas del dominio destino
  (`Get-ADDefaultDomainPasswordPolicy`) y de las PSO, con los requisitos mostrados **antes**
  de pedir la contraseña.
- Validación local dinámica contra esa política, además de las reglas de complejidad.

### Corregido

- CN saneado y comprobación de colisiones en la OU destino: si el nombre ya existe, el objeto
  se omite y se informa del motivo, sin duplicados.
- Las membresías de cuentas de equipo y de objetos no creados se clasifican como `Omitido`
  con motivo, no como `Error`.

## [2.1.0] - 2026-11 (interno)

### Añadido

- Informe CSV por ejecución (`resultado_AAAAMMDD_HHMMSS.csv`) con estado `OK`, `Omitido` o
  `Error` y el mensaje de cada objeto.
- Mapas de `sAMAccountName` y de DN entre origen y destino para resolver membresías.
- Contraseña inicial leída con `Read-Host -AsSecureString`.

### Eliminado

- Las llamadas a `Set-ADDefaultDomainPasswordPolicy`: la herramienta ya no desactiva ni
  restaura la complejidad de contraseñas del dominio.

### Corregido

- Los errores de membresías ya no se silencian con un `catch` vacío.
