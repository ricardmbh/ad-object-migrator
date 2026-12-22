# Roadmap

## v2.5 — Exclusiones de Exchange/IIS, grupos integrados por SID y CN únicos — **hecho (2026-12-21)**

Entregado en la v2.5.0 (publicada como release el 22/12/2026):

- **Hecho**: la extracción omite los objetos de sistema de Exchange
  (`CN=Microsoft Exchange System Objects`, `OU=Microsoft Exchange Security Groups`), los grupos de
  Exchange estándar, `IIS_WPG`, las cuentas `IUSR_*`/`IWAM_*`, las cuentas de servicio Exchange
  (`exchserviceacc`, `exch*`, `Exchange ...`) y los buzones de sistema (`SystemMailbox*`,
  `HealthMailbox*`, `DiscoverySearchMailbox*`). Las membresías de los grupos excluidos tampoco se
  exportan.
- **Hecho**: `5_Membresias.csv` incluye `MemberSid`; las membresías cuyo miembro es un grupo
  integrado del dominio o local se resuelven en destino por su SID real y no por el nombre visible,
  de modo que los nombres localizados no rompen la importación.
- **Hecho**: control de CN duplicados entre contactos, grupos y usuarios dentro de la misma OU
  destino y frente a objetos de otra clase que ya ocupan el CN; el segundo objeto queda `Omitido`
  con motivo.
- La suite Pester pasó de 100 a **143 pruebas**; PSScriptAnalyzer con 0 errores.
- **Hecho (21/12/2026)**: prueba de extremo a extremo en el laboratorio aislado `origen.test` /
  `destino.test` con datos sintéticos: fase base (extracción 13/5/10/12/21, simulación 60
  `Simulado` + 1 `Omitido`, rollback 40/40, importación 60 `OK` + 1 `Omitido`, 0 `Error`) y fase
  enriquecida con `GG-Integrados` (2 integrados resueltos por SID), colisión de CN entre
  contactos y señuelos Exchange/IIS excluidos (extracción 13/7/11/12/23, simulación 64 `Simulado`
  + 2 `Omitido`, rollback 42/42, importación 64 `OK` + 2 `Omitido`, 0 `Error`). El mapeo
  `builtin:RID` queda cubierto por Pester (AD rechaza anidar un grupo `Builtin` en DomainLocal).

## v2.4 — Simulación, rollback y log de sesión — **hecho (2026-12-15)**

Entregado en la v2.4.0:

- **Hecho**: `[CmdletBinding(SupportsShouldProcess)]` y `-WhatIf` en los siete puntos de escritura
  (`New-ADOrganizationalUnit`, `New-ADObject`, `New-ADGroup`, `Set-ADGroup`, `New-ADUser`,
  `Disable-ADAccount`, `Add-ADGroupMember`), con informe `simulacion_*.csv` y estado `Simulado`.
- **Hecho**: `Start-Transcript` con marca de tiempo (`sesion_*.log`), guardado junto al informe.
- **Hecho**: rollback con los DN creados y borrado en orden inverso si la importación se aborta
  (`rollback_*.csv`). Límite: no quita miembros añadidos a grupos preexistentes.
- **Hecho**: los cuatro hallazgos de `docs/auditoria.md` §13 cerrados (límite de SAM de grupo,
  colisión al truncar, escape del RDN de contactos y nombre de OU frente al RDN calculado).
- **Hecho (16/12/2026)**: seis arreglos detectados en el laboratorio (`-WhatIf` sobre OUs
  simuladas, membresías de contactos al extraer y al importar, `TargetOU` con comas escapadas,
  rollback de OUs protegidas y exclusión de grupos predeterminados del dominio).
- La suite Pester pasó de 65 a **100 pruebas** con mocks de los cmdlets de AD
  (`tests/ADStubs.ps1`), sin dominio.

Siguiente entrega: **v3.0**. La prueba de extremo a extremo en el laboratorio aislado con datos
sintéticos quedó completada el 16/12/2026 (ver `CHANGELOG.md`).

## v3.0 — Interfaz gráfica para administradores noveles

**Objetivo:** que una persona sin experiencia en PowerShell pueda ejecutar una migración guiada.

Opciones evaluadas:

| Opción | Ventaja | Inconveniente |
|---|---|---|
| **WPF + XAML** (recomendada) | Nativo en Windows, sin dependencias, se puede cargar desde PowerShell | Más código de UI |
| WinForms | Más simple de generar | Aspecto anticuado |
| Pode / web local | Multiplataforma, informe en navegador | Requiere módulo externo y puerto abierto |
| Terminal.Gui | Rápido de escribir | Sigue siendo consola |

Flujo de la GUI propuesto:

```
[1] Conexión        origen + destino + credenciales
[2] Inventario      árbol de OUs con casillas de selección
[3] Mapeo           tabla editable (origen → destino), conflictos en rojo
[4] Simulación      resumen: X OU, Y usuarios, Z grupos, N conflictos
[5] Ejecución       barra de progreso + log en vivo
[6] Informe         CSV + botón "abrir carpeta"
```

Reglas: nada se ejecuta sin pasar por la pantalla de simulación; la contraseña inicial se pide en la pantalla 4 y nunca se muestra.

## v3.1 — Migración de perfiles de usuario

**Problema:** al iniciar sesión con la cuenta nueva, Windows crea un perfil nuevo porque el SID cambió. Los datos del perfil anterior siguen en disco (`C:\Users\<usuario>.<dominio>`), pero no están en la sesión nueva: escritorio, documentos, favoritos, firmas de Outlook, configuración de aplicaciones.

### Opciones técnicas

| Enfoque | Cómo funciona | Riesgo |
|---|---|---|
| **A. Reapuntar el perfil** | Cambiar `ProfileImagePath` en `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\<SID nuevo>` y reasignar ACL al SID nuevo con `icacls` | Rápido y transparente; si se hace mal, el perfil queda inaccesible |
| **B. USMT** | `scanstate` en el equipo antes y `loadstate /mu:<cuenta_vieja>:<cuenta_nueva>` después | Más lento, requiere ADK; es el método soportado por Microsoft |
| **C. Copia selectiva** | `robocopy` de Documentos, Escritorio, Descargas, perfiles de navegador y `.pst/.ost`, más importación de claves de registro concretas | Lo más seguro; no conserva todo |
| **D. SIDHistory** | El objeto nuevo conserva el SID antiguo y el perfil coincide solo | Requiere trust y privilegios altos; no siempre disponible |

**Decisión propuesta:** implementar **C como predeterminado** (seguro, reversible) y **A como opción avanzada** con copia de seguridad previa del registro y del perfil.

### Requisitos de la implementación

- Ejecutarse con la sesión del usuario cerrada.
- Crear un punto de restauración o copia del perfil antes de tocar ACL.
- Verificar el SID destino en `Win32_UserProfile` antes de escribir.
- Informe por equipo: perfil origen, perfil destino, tamaño, resultado.
- Idempotencia: si el perfil ya está migrado, no repetir.

## v3.2 — Dominios del mismo bosque

Cambios necesarios:

- Detección automática de si origen y destino comparten bosque.
- Gestión de grupos universales y de su ámbito.
- Comprobación de que el grupo primario existe en el dominio destino.
- Pruebas con al menos dos dominios hijos y un dominio raíz.

## v3.3 — Calidad

- ~~Pruebas **Pester** para mapeo de DN, colisiones y construcción de membresías~~ — **hecho en
  la v2.3.2** (`tests/` con 65 pruebas de la lógica pura, ampliadas a 100 en la v2.4, incluidas
  importación con mocks de AD, `-WhatIf`, rollback y extracción remota simulada).
- ~~**PSScriptAnalyzer** en CI (GitHub Actions, runner Windows)~~ — **hecho en la v2.3.2**:
  `.github/workflows/ci.yml`, limitado a `-Severity Error`.
- Pruebas de integración contra un dominio de laboratorio dentro de la suite Pester: la suite
  automática sigue usando mocks; la validación real se hizo en el laboratorio aislado
  `origen.test` / `destino.test`.
- Publicación en PowerShell Gallery.
- Versionado semántico y `CHANGELOG.md` (en uso desde la v2.3.0).

## Fuera de alcance (por diseño)

- Exportación de contraseñas y SIDHistory.
- Migración de buzones de Exchange.
- GPO, ACL de recursos compartidos, BitLocker, certificados.
- Migración de equipos unidos al dominio (solo objetos de AD).

## Prioridad recomendada

1. **v3.1-C** (copia selectiva de perfiles): es el dolor real del usuario final y lo que hace que la migración se perciba como "sin pérdida".
2. **v3.0** (GUI): multiplica la adopción y es la parte más visible en un portafolio.
3. **v3.3** (pruebas): lo que convierte un script en una herramienta.
