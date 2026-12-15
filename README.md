# AD Migration Studio

[![CI](https://github.com/ricardmbh/ad-object-migrator/actions/workflows/ci.yml/badge.svg)](https://github.com/ricardmbh/ad-object-migrator/actions/workflows/ci.yml)

**Herramienta en PowerShell para migrar la estructura de un bosque de Active Directory a otro.**

> English summary: a PowerShell tool that exports OUs, contacts, users, security/distribution groups and group memberships from a source AD forest, then recreates them in a target forest through an interactive console menu. Accounts get an administrator-defined initial password with change-at-next-logon enforced.

- **Versión:** 2.3.2 (menú interactivo de consola)
- **Estado:** funcional; usada en una migración real entre bosques distintos
- **Escala probada:** cientos de unidades organizativas y grupos, miles de contactos y más de mil membresías
- **Pruebas:** 65 pruebas Pester sobre la lógica pura, sin dominio ni módulo `ActiveDirectory`
- **Autor:** Ricard Miguel Barzaga Herrera
- **Licencia:** MIT

> Proyecto personal. No contiene datos, nombres ni configuraciones de ninguna organización. Las muestras incluidas en `examples/synthetic/` son ficticias; cualquier caché con datos reales queda **excluida** por `.gitignore` y no forma parte del repositorio.

---

## Qué hace

1. **Extrae** del dominio origen, con credenciales remotas, a una caché local:
   - Unidades organizativas
   - Contactos (nombre, correo, cargo, descripción)
   - Grupos (nombre, SAM, ámbito, categoría, correo, descripción)
   - Usuarios (nombre, SAM, correo, departamento, puesto, teléfono, estado)
   - Membresías (grupo, miembro, tipo de objeto)
2. **Importa** en el dominio destino:
   - Recrea la jerarquía de OU de padres a hijos
   - Crea contactos, grupos y usuarios en su OU correspondiente
   - Aplica una **contraseña inicial** definida por el administrador con **cambio obligatorio en el próximo inicio de sesión**
   - Restaura las membresías, incluidas las de contactos y grupos anidados
3. **Filtra** lo que no debe migrarse: controladores de dominio, `CN=Builtin`, objetos críticos del sistema, SIDs `-500`, `-501`, `-502`, `DnsAdmins`, `DnsUpdateProxy` y cuentas integradas conocidas.

## Demo

La herramienta necesita un dominio real, así que aquí hay dos materiales distintos y conviene no
confundirlos: las **capturas** son de una ejecución real, con el dominio tapado; el **informe**
es sintético, creado a mano para mostrar los tres estados posibles.

### Capturas

Menú principal:

![Menú principal de la herramienta](docs/img/menu.png)

Los requisitos de contraseña se leen de la política del dominio destino y se muestran **antes**
de pedirla:

![Requisitos de contraseña mostrados antes de solicitarla](docs/img/requisitos.png)

Resumen al terminar la importación:

![Resumen final de la importación](docs/img/resumen.png)

> Las barras negras tapan el nombre del dominio y las etiquetas internas; todo lo demás es la
> salida literal de la herramienta.

### Informe de ejemplo

Extracto de [`examples/synthetic/resultado_20261125_093000.csv`](examples/synthetic/resultado_20261125_093000.csv),
con datos ficticios (los mensajes largos van abreviados):

| Object | Type | Status | Message |
|---|---|---|---|
| `OU=Soporte,OU=Usuarios,OU=Empresa,DC=destino,DC=local` | OU | `OK` | |
| `Proveedor Ejemplo` | Contacto | `OK` | |
| `GG-Soporte` | Grupo | `OK` | |
| `GD-All-Users` | Grupo | `Omitido` | Ya existia en destino |
| `usuario.uno` | Usuario | `OK` | |
| `usuario.cuatro` | Usuario | `Omitido` | CN ya existe en la OU destino y no corresponde a este sAMAccountName; revisar manualmente |
| `usuario.tres` | Usuario | `Error` | La contrasena no cumple los requisitos de la politica del dominio |
| `GG-Soporte <- usuario.uno` | Membresia | `OK` | |
| `GG-Soporte <- PC-CONTABILIDAD$` | Membresia | `Omitido` | Cuenta de equipo: no se migran equipos |

El texto va tal cual lo escribe la herramienta: ASCII puro, sin acentos, porque así se evitan
problemas de codificación entre consolas y versiones de PowerShell.

### Cómo leer el informe

- `OK` — el objeto se creó o la membresía se añadió.
- `Omitido` — no era aplicable o ya existía; el motivo va en la columna `Message`.
- `Error` — fallo real que hay que corregir antes de repetir la importación.

## Referencias al dominio anterior

El script **no deja etiquetas del dominio origen** en los objetos del destino. Compara ambos FQDN etiqueta por etiqueta y construye un mapa automático:

```
origen.ejemplo.local  ->  destino.ejemplo.local
origen   -> destino
(ejemplo y local no cambian)
```

Se aplica a:

- Nombres de OU, grupos, contactos y usuarios (CN y `displayName`).
- `sAMAccountName` de usuarios y grupos que contengan una etiqueta antigua.
- `mail` (también dominios padres como `@origen.ejemplo.local`).
- `description`, `department`, `title`, `givenName`, `sn`.
- DN destino, incluida la parte de nombres (`OU=ORIGEN` → `OU=DESTINO`).
- UPN: siempre se reconstruye con el sufijo destino.

Reglas del reemplazo:

- **Límite de palabra**: `origen` se sustituye en `DC=origen`, `OU=ORIGEN` o `iusr_bdc_origen`, pero **no** dentro de `origenes` ni de `destino`.
- **Conserva mayúsculas**: `ORIGEN` → `DESTINO`, `Origen` → `Destino`.
- **Idempotente**: ejecutarlo dos veces no vuelve a sustituir lo ya sustituido.

Para un caso con etiquetas no alineadas posicionalmente, se puede ajustar el mapa en `Initialize-TextMap`.

## Requisitos

- Windows PowerShell 5.1
- Módulo `ActiveDirectory` (RSAT). Se comprueba al arrancar: si falta, la herramienta lo indica y no llega a mostrar el menú (antes fallaba al cargar el archivo)
- Ejecutar en un equipo del **dominio destino** (la escritura usa el DC predeterminado)
- Credenciales de administrador del dominio **origen**
- Privilegios delegados en el destino: crear OU, contactos, grupos y usuarios. **No se modifica la política de contraseñas del dominio**, así que no se requieren permisos de nivel de dominio.
- DNS y hora sincronizados entre bosques

## Uso

```powershell
# Opción A: script
.\src\AD-Migration-Studio.ps1

# Opción B: ejecutable
# No hay binario publicado todavía: el .exe se genera aparte con PS2EXE,
# no se firma y no se versiona en el repositorio.
```

Menú:

```
1. Migración completa automática (extraer + importar)
2. Solo extraer datos del dominio remoto (guardar en caché)
3. Solo importar al dominio local (desde caché existente)
4. Salir
```

**Flujo recomendado:** opción **2**, revisar los CSV, y después opción **3**. La opción 1 encadena ambas sin revisión intermedia.

La caché se guarda en `C:\AD_Migration_Cache`:

| Archivo | Columnas |
|---|---|
| `1_OUs.csv` | Name, DistinguishedName |
| `2_Contactos.csv` | Name, DisplayName, GivenName, Surname, Mail, Description, TargetOU |
| `3_Grupos.csv` | Name, SamAccountName, GroupScope, GroupCategory, Description, Mail, TargetOU |
| `4_Usuarios.csv` | Name, DisplayName, GivenName, Surname, SamAccountName, Mail, Department, Title, Description, OfficePhone, Enabled, TargetOU |
| `5_Membresias.csv` | GroupSam, MemberSam, MemberClass, MemberDistinguishedName |
| `metadata.xml` | OldDomainFQDN, OldDomainDN |
| `resultado_AAAAMMDD_HHMMSS.csv` | Object, Type, Status, Message (informe de la importación) |

## Tests

La lógica que no toca Active Directory está separada en funciones puras, así que se prueba **sin dominio y sin el módulo `ActiveDirectory`**:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester -Path .\tests -Output Detailed"
```

- **65 pruebas Pester 5.7.1**: traducción de etiquetas del dominio (límite de palabra, mayúsculas, idempotencia), saneado y truncado de `sAMAccountName` y de CN, rutas de OU, requisitos y validación de la contraseña inicial, resolución de membresías (usuarios, grupos anidados, contactos, cuentas de equipo) y resumen del informe.
- **Integración** con las muestras de `examples/synthetic/`: OUs sin etiquetas del origen, SAM válidos y únicos, usuario deshabilitado, todas las membresías resueltas e informe con los tres estados.
- Dos pruebas fijan **a propósito** fallos conocidos pendientes de la v2.4 (colisión de SAM al truncar a 20 caracteres y límite real de `sAMAccountName` en grupos). Ver `docs/auditoria.md` §13.

Para probar sin ejecutar el menú, el script se carga con dot-sourcing y no tiene efectos secundarios:

```powershell
. .\src\AD-Migration-Studio.ps1   # no muestra el menú ni lee el dominio
```

Integración continua: [`.github/workflows/ci.yml`](.github/workflows/ci.yml) ejecuta **PSScriptAnalyzer (solo errores)** y **Pester** en `windows-latest` en cada push y en cada pull request. El análisis estático se limita a errores porque la herramienta es de consola y usa `Write-Host` y `Clear-Host` de forma deliberada; los avisos de estilo se revisan a mano.

## Qué no hace

| Limitación | Nota |
|---|---|
| Migración de perfiles de usuario | El perfil se crea nuevo en cada equipo |
| Contraseñas originales | Se sustituyen por la contraseña inicial |
| Cuentas de equipo | No se migran equipos; sus membresías se reportan como `Omitido` |
| SIDHistory | Los permisos NTFS del origen no aplican |
| Buzones de Exchange | Solo se migran grupos de distribución |
| `manager`, `proxyAddresses`, `primaryGroupID`, `extensionAttribute*` | No se copian |
| Cuentas gMSA/MSA y de servicio | Se migran como cuentas normales: debe tratarse aparte |
| Log de sesión | Hay informe CSV por objeto; no hay `Start-Transcript` |
| Modo simulación y rollback | No implementados |
| Dominios del mismo bosque | No probado |

## Seguridad

- **Los CSV de la caché contienen datos personales.** Restringe las ACL de `C:\AD_Migration_Cache` y bórrala al terminar la migración.
- La contraseña inicial se lee con `Read-Host -AsSecureString` (no se muestra en pantalla). Antes de pedirla, la herramienta **lee la política real del dominio destino** (`Get-ADDefaultDomainPasswordPolicy` y las PSO) y muestra los requisitos: longitud mínima y complejidad.
- Se valida localmente antes de crear nada: longitud según la política del dominio y, si la complejidad está activa, al menos 3 de 4 categorías. Aun así, Active Directory puede rechazar una contraseña por contener partes del nombre de la cuenta: en ese caso el informe lo indica por usuario.
- La contraseña es **compartida** por todas las cuentas, que se crean habilitadas. Se mitiga con el cambio obligatorio en el próximo inicio de sesión, pero existe una ventana de riesgo: para producción conviene habilitar las cuentas por lotes o generar una contraseña por usuario.
- La herramienta **no modifica** la política de contraseñas del dominio.
- Cada objeto se registra en el informe CSV con estado `OK`, `Omitido` o `Error`; las membresías de cuentas de equipo o de objetos no creados se marcan como `Omitido` con el motivo, y los errores reales quedan como `Error`.
- Si generas un `.exe` con PS2EXE, no estará firmado: SmartScreen y algunos antivirus lo marcarán como sospechoso.

## Documentación

- [`docs/arquitectura.md`](docs/arquitectura.md) — diseño y flujo
- [`docs/auditoria.md`](docs/auditoria.md) — revisión técnica y hallazgos
- [`docs/roadmap.md`](docs/roadmap.md) — siguientes versiones
- [`tests/`](tests/) — pruebas Pester de la lógica pura
- [`.github/workflows/ci.yml`](.github/workflows/ci.yml) — integración continua
- [`CHANGELOG.md`](CHANGELOG.md) — historial de versiones

## Roadmap

- **v2.1 (aplicada)** — informe CSV de resultados, contraseña con `-AsSecureString`, eliminación del cambio de política, mapas SAM/DN para membresías
- **v2.2 (aplicada)** — requisitos de contraseña visibles y leídos de la política del dominio, CN saneado y sin colisiones, membresías de equipos/objetos no creados clasificadas como `Omitido`
- **v2.3 (aplicada)** — sustitución de etiquetas del dominio antiguo en nombres, SAM, correos, descripciones y DNs, con límite de palabra e idempotencia
- **v2.3.1 (aplicada)** — comprobación de credenciales canceladas y de OU destino inexistente antes de crear cada usuario
- **v2.3.2 (aplicada)** — funciones puras con parámetros, carga sin dominio (dot-sourcing sin menú), comprobaciones de requisitos en tiempo de ejecución, versión en variable única, 65 pruebas Pester y CI con PSScriptAnalyzer
- **v2.4** — `Start-Transcript`, `-WhatIf`, rollback con registro de DN creados
- **v3.0** — GUI WPF para administradores noveles
- **v3.1** — migración de perfiles de usuario

## Licencia

MIT — ver [`LICENSE`](LICENSE).
