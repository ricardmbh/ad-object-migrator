# Arquitectura — AD Migration Studio

> **Nota:** este documento describe el diseño objetivo de la herramienta. Para el comportamiento exacto de la versión actual (v2.5.0) consulta el [`README`](../README.md) y la [`auditoría`](auditoria.md). La simulación (`-WhatIf`), el transcript y el rollback ya están implementados; siguen siendo propuesta la contraseña por usuario, la configuración externa (`config.psd1`), `manager` y la GUI.

## 1. Alcance

Migrar la estructura organizativa de un bosque de Active Directory a otro:

```
Bosque origen (origen.local)          Bosque destino (destino.local)
├── OU=Empresa                        ├── OU=Empresa
│   ├── OU=Usuarios                   │   ├── OU=Usuarios
│   │   ├── Usuario A                 │   │   ├── Usuario A  (nuevo SID)
│   │   └── Usuario B                 │   │   └── Usuario B
│   ├── OU=Grupos                     │   ├── OU=Grupos
│   └── OU=Contactos                  │   └── OU=Contactos
```

**Principio rector:** el objeto migrado es **nuevo** en el destino. Conserva atributos y ubicación lógica, **no** el SID, la contraseña ni el historial de seguridad. Todo lo que dependa del SID (permisos NTFS, perfiles, SIDHistory) queda fuera de esta herramienta.

## 2. Escenario soportado

| Escenario | Estado |
|---|---|
| Bosque distinto, con trust | Probado |
| Bosque distinto, sin trust | Probado |
| Mismo bosque, dominio distinto | **No probado** |

En el mismo bosque cambian las reglas: los grupos universales son visibles en todo el bosque, el trust es implícito y el ámbito de los grupos globales está limitado a su dominio. Por eso no se declara soportado hasta tener una batería de pruebas propia.

## 3. Flujo de ejecución

```
config.psd1
    │
    ▼
[1] Inventario ──► objetos clasificados (OU, usuario, contacto, grupo)
    │
    ▼
[2] Mapeo ──────► DN destino, sAMAccountName, UPN, colisiones
    │
    ▼
[3] Creación ───► OU (padres→hijos) → contactos → usuarios (deshabilitados) → grupos
    │
    ▼
[4] Enlace ─────► manager, memberOf, primaryGroup
    │
    ▼
[5] Verificación ► conteos + muestra de atributos + resolución de referencias
    │
    ▼
[6] Informe ────► CSV por objeto · log · lista de DNs para rollback
```

### Por qué dos pasadas

Un usuario puede tener como `manager` a alguien que todavía no existe, y un grupo puede contener miembros que se crean después. La creación en una sola pasada obliga a ordenar el grafo y falla con referencias circulares (típicas en grupos anidados). La segunda pasada elimina el problema: primero existen todos los objetos, después se enlazan.

## 4. Decisiones de diseño

| Decisión | Alternativa descartada | Motivo |
|---|---|---|
| **PowerShell + módulo ActiveDirectory** | C# con `System.DirectoryServices` | Menor coste de mantenimiento, legible por cualquier administrador, sin compilación |
| **Contraseña por defecto + cambio obligatorio** | Exportación de contraseñas (ADMT/PES) | La exportación exige el servicio PES y permisos elevados en el origen; no siempre es viable |
| **Dos pasadas** | Ordenación topológica del grafo | Más simple y robusta ante ciclos |
| **Configuración en `.psd1`** | Parámetros sueltos por línea de comandos | Reproducible, versionable y auditable |
| **Objetos creados deshabilitados** | Crear habilitados | Evita inicios de sesión con contraseña por defecto antes de validar |
| **CSV de salida** | Solo log de consola | Permite revisión por terceros y rollback selectivo |

## 5. Mapeo de atributos

| Origen | Destino | Nota |
|---|---|---|
| `distinguishedName` | DN con sufijo destino | Se preserva la ruta relativa de OU |
| `sAMAccountName` | Igual, o con sufijo si colisiona | Registrado en el informe |
| `userPrincipalName` | `sAMAccountName@destino` | Requiere sufijo UPN alternativo si el origen usaba otro |
| `givenName`, `sn`, `displayName`, `mail`, `telephoneNumber`, `title`, `department`, `company` | Iguales | Copia directa |
| `memberOf` | Reconstruido en la segunda pasada | Por DN traducido |
| `manager` | Enlace en la segunda pasada | Puede apuntar a un objeto creado después |
| `objectClass=contact` | `New-ADObject -Type contact` | Conserva `mail` y `proxyAddresses` |
| `groupType` | `-GroupScope` + `-GroupCategory` | Global/Universal/Local de dominio; seguridad/distribución |
| `primaryGroupID` | Ajuste posterior | `Domain Users` no se puede quitar como grupo primario |

## 6. Validaciones previas (dry-run)

1. Ambos dominios resolubles y accesibles por LDAP.
2. Desfase de reloj menor a 5 minutos.
3. El DN raíz de destino existe y hay permiso de creación.
4. Colisiones de `sAMAccountName` y de `userPrincipalName` en destino.
5. Usuarios sin atributos obligatorios (`sAMAccountName`, `objectSid` legible).
6. Grupos con miembros fuera del DN raíz inventariado (se reportan como externos).
7. Conteo esperado por tipo: OU, usuarios, contactos, grupos.

## 7. Seguridad

- La contraseña inicial viaja como `SecureString` y se convierte a texto solo en el momento de `Set-ADAccountPassword`.
- El log nunca registra contraseñas, hashes ni valores de `unicodePwd`.
- Se recomienda delegación mínima sobre la OU raíz de destino, no pertenencia a *Domain Admins*.
- El rollback elimina únicamente los DNs registrados como creados por la herramienta; nunca borra por patrón.

## 8. Limitaciones conocidas

- No migra SIDHistory: los permisos NTFS del origen no aplican al objeto nuevo.
- No migra contraseñas: se sustituyen por la contraseña inicial.
- No migra perfiles: el usuario tendrá un perfil nuevo en cada equipo (ver roadmap).
- No migra GPO, ACL de recursos compartidos, BitLocker ni certificados.
- Los grupos con miembros fuera del árbol inventariado quedan incompletos y se reportan.

## 9. Referencias

- Microsoft Learn: `New-ADUser`, `New-ADGroup`, `New-ADOrganizationalUnit`, `Add-ADGroupMember`.
- ADMT (Active Directory Migration Tool) — para comparar alcance y limitaciones.
- USMT (User State Migration Tool) — enfoque alternativo para la migración de perfiles.

## 10. Estructura del código (v2.5.0)

El proyecto mantiene la restricción de producto **un único `.ps1`**, sin módulos externos ni
compilación. Para poderlo probar sin dominio, el archivo se organiza en tres capas:

| Capa | Contenido | Depende de AD |
|---|---|---|
| **Entrada** | Bloque final con la guarda `$MyInvocation.InvocationName -ne '.'`, `Test-MigrationPrerequisites`, `Initialize-MigrationEnvironment` y el menú; `[CmdletBinding(SupportsShouldProcess)]` y `-WhatIf` | Sí |
| **E/S de directorio** | `Get-SourceConnection`, `Export-RemoteData`, `Import-LocalData` (crean objetos, escriben informes, transcript y rollback), `Invoke-MigrationRollback` | Sí (probadas con mocks en Pester) |
| **Lógica pura** | `Initialize-TextMap`, `Convert-DomainText`, `Convert-SafeSamAccountName`, `Resolve-UniqueSamAccountName`, `Convert-SafeCommonName`, `Convert-DistinguishedPath`, `Get-RdnValue`, `Get-ParentContainerPath`, `Test-OUEnSimulacion`, `Test-GrupoPredeterminadoDominio`, `Get-GrupoIntegradoKey`, `Test-RutaExchangeSistema`, `Test-CuentaIIS`, `Test-CuentaExchange`, `Test-GrupoExchange`, `Test-GrupoIIS`, `Resolve-ContactTargetOu`, `Resolve-PasswordRequirements`, `Test-InitialPassword`, `Resolve-MembershipTarget`, `Get-ResultSummary` | **No** (salvo `Resolve-GrupoIntegradoDestino`, que consulta `Get-ADGroup`/`Get-ADDomain` en destino y se prueba con mocks) |

Reglas que hacen posible la capa pura:

- Nada de `$Global:`: el estado vive en `$script:` y el mapa de etiquetas se pasa por parámetro
  (`-Map`), con el mapa del script como valor predeterminado.
- Los requisitos (`#Requires`) se comprueban en tiempo de ejecución, no al cargar el archivo.
- `Get-ADDomain` se ejecuta solo en `Initialize-MigrationEnvironment`, nunca al importar el archivo.
- La importación pasa por `ShouldProcess` en los siete puntos de escritura y registra cada DN
  creado para poder revertirlo; los archivos locales (informe, transcript, rollback, caché) se
  escriben con `-WhatIf:$false` para que la simulación no los suprima.

Con eso, `tests/AD-Migration-Studio.Tests.ps1` carga el script con dot-sourcing y prueba la capa
pura y la importación con mocks de AD (`tests/ADStubs.ps1`) **sin dominio y sin el módulo
`ActiveDirectory`**: 143 pruebas. La integración continua ejecuta esa suite y PSScriptAnalyzer en
`windows-latest`.

### Exclusiones y reglas de membresía (v2.5.0)

- **Extracción** (`Export-RemoteData`): no se exportan los objetos bajo
  `CN=Microsoft Exchange System Objects` ni `OU=Microsoft Exchange Security Groups`, los grupos de
  Exchange estándar, `IIS_WPG`, las cuentas `IUSR_*`/`IWAM_*`, las cuentas `exch*`/`Exchange ...`
  ni los buzones de sistema (`SystemMailbox*`, `HealthMailbox*`, `DiscoverySearchMailbox*`).
- **Grupos integrados**: `Get-GrupoIntegradoKey` clasifica el `MemberSid` de cada membresía en
  `domain:RID` (grupos predeterminados del dominio) o `builtin:RID` (`S-1-5-32-RID`);
  `Resolve-GrupoIntegradoDestino` busca ese SID en el destino con `Get-ADGroup -Identity`, y el
  resultado se pasa a `Resolve-MembershipTarget` como `-BuiltinMap`. El mapa se calcula una vez
  por importación.
- **CN únicos**: `Import-LocalData` mantiene `$cnUsados` con claves `OU|CN` en minúsculas. Un CN
  repetido dentro de la misma importación, o ya ocupado en destino por un objeto que no es el que
  se está importando, deja el objeto como `Omitido` con un mensaje para revisión manual.
