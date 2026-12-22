# Caso de estudio — AD Migration Studio

> Migración asistida de la estructura de Active Directory entre bosques distintos con
> PowerShell, pruebas automatizadas y foco en la trazabilidad.
>
> Repositorio: <https://github.com/ricardmbh/ad-object-migrator> · Licencia MIT

## Resumen en una frase

Convertí una tarea administrativa manual, repetitiva y fácil de equivocar —recrear en un bosque
nuevo las OU, contactos, grupos, usuarios y membresías de otro bosque— en una herramienta de
consola guiada por menú que **extrae, simula, importa con registro completo y puede revertir** lo
que acaba de crear.

## El problema

Cuando una organización cambia de bosque de Active Directory, los permisos NTFS, los perfiles y
los SID no viajan. Lo que sí se puede reconstruir es la **estructura lógica**: qué OU existen, qué
contactos hay, qué grupos y usuarios hay en cada una y quién pertenece a qué.

Hacerlo a mano con la consola de AD es lento y propenso a errores silenciosos:

- nombres con caracteres especiales que rompen los DN;
- `sAMAccountName` que chocan entre sí al truncarse a 20 caracteres;
- grupos que ya existen en el destino con otro nombre (por idioma) pero mismo SID;
- contactos que son miembros de grupos de distribución y los cmdlets habituales no devuelven;
- una OU protegida contra borrado accidental que bloquea la marcha atrás;
- y, sobre todo, ninguna forma sencilla de saber **qué se creó, qué se omitió y por qué**.

## La solución

**AD Migration Studio** es un único script de PowerShell (`src/AD-Migration-Studio.ps1`) que se
ejecuta en un equipo del dominio destino:

1. **Extrae** del dominio origen a una caché local en CSV: OUs, contactos, grupos, usuarios y
   membresías.
2. **Simula** la importación con `-WhatIf`: no escribe nada, no pide contraseña y deja un informe
   con cada objeto que se habría creado (`Simulado`), el que ya existía (`Omitido`) o el que
   fallaría (`Error`).
3. **Importa** en el dominio destino: recrea la jerarquía de OU, crea los objetos con su
   contraseña inicial y cambio obligatorio en el próximo inicio de sesión, restaura las
   membresías y escribe un **informe CSV por objeto** y un **transcript de la sesión**.
4. **Revierte** automáticamente los objetos creados si la importación se aborta (rollback en orden
   inverso; desactiva antes la protección de las OU creadas).

```
Bosque origen (ejemplo sintético)          Bosque destino
origen.test                               destino.test
  ├── OU=Empresa                            ├── OU=Empresa
  │   ├── OU=Usuarios                       │   ├── OU=Usuarios
  │   │   └── Usuario Uno      ──extraer──► │   │   └── Usuario Uno (SID nuevo)
  │   ├── OU=Grupos                         │   ├── OU=Grupos
  │   └── OU=Contactos                      │   └── OU=Contactos
  └── …                                     └── …
                           caché CSV en el equipo → simulación → importación → informe
```

## Decisiones de diseño

| Decisión | Por qué |
|---|---|
| **Un único `.ps1` sin dependencias externas** | Solo requiere el módulo `ActiveDirectory` de RSAT. Se copia, se lee y se audita; no hay binarios propios. |
| **Lógica separada en funciones puras** | Las reglas de traducción, saneado, colisiones y membresías se prueban con parámetros, sin dominio ni módulo AD. |
| **Dos pasadas de creación** | Primero existen todos los objetos; después se enlazan las membresías. Evita depender del orden cuando hay grupos anidados o referencias cruzadas. |
| **El informe es un producto de primera clase** | Cada objeto termina en `OK`, `Omitido`, `Simulado` o `Error`, con el motivo. Se puede revisar en Excel y comparar con la ejecución siguiente. |
| **La contraseña no se escribe en ningún archivo** | Se pide con `Read-Host -AsSecureString`, se valida contra la política real del dominio destino (incluidas las PSO) y se aplica con cambio obligatorio. El script no modifica la política del dominio. |
| **Los objetos se crean habilitados** | Es el estado más simple y el que se validó. El riesgo de la contraseña compartida se mitiga con el cambio obligatorio; para más adelante queda documentada la contraseña por usuario. |
| **`-WhatIf` y rollback desde el inicio** | Un administrador debe poder ver el efecto antes de escribir y deshacer lo que la herramienta creó si algo se corta. |

## Los casos difíciles que resuelve

Estas son las reglas que más pruebas y ajustes exigieron. Los ejemplos usan datos ficticios
(`origen.test` → `destino.test`).

### 1. Etiquetas del dominio anterior

Si el bosque origen es `origen.ejemplo.local`, las etiquetas `origen` y `ejemplo`/`local` no deben
quedar dentro de un objeto del destino: nombres, `sAMAccountName`, correos, descripciones, `title`
o `department`. El mapa se construye etiqueta por etiqueta y se aplica con **límite de palabra**
(`OU=ORIGEN` se traduce; `origenes` no), conservando mayúsculas y de forma idempotente.

### 2. `sAMAccountName` de 20 caracteres y colisiones

Active Directory limita el `sAMAccountName` a 20 caracteres. Dos cuentas con nombres largos
pueden quedar con el mismo prefijo. La herramienta trunca con aviso y desambigua con sufijos
`-2`, `-3`… registrando el cambio en el informe. El mapa origen→destino apunta al SAM final para
que las membresías vayan a la cuenta correcta.

### 3. Contactos con comas y caracteres especiales

Un contacto `Proveedor, Juan` obliga a escapar la coma en el RDN (`Proveedor\, Juan`). Las
funciones de DN de la herramienta respetan las comas escapadas al calcular la OU destino y al
saneado del nombre visible. Los contactos también se agregan a grupos (leyendo el atributo
`Member` al extraer y con `Set-ADGroup` al importar), porque `Add-ADGroupMember` no resuelve
contactos por DN.

### 4. Grupos integrados con nombre localizado

`Domain Users`, `Domain Computers` o `Administrators` existen en todo dominio, pero su nombre
visible depende del idioma del servidor (`Usuarios del dominio`, `Administradores`…). La
herramienta guarda el SID de cada miembro y, cuando es un grupo integrado del dominio o de
`Builtin`, lo resuelve en el destino **por su SID** (`Get-ADGroup -Identity S-1-5-…`), no por el
nombre. Si no se puede resolver, la membresía queda `Omitido` con motivo, nunca como `Error`.

### 5. Objetos que no se deben migrar

La extracción descarta controladores de dominio, grupos de `CN=Builtin`, grupos predeterminados
del dominio (detectados por el RID de su SID), objetos críticos del sistema, cuentas de equipo y
objetos de Exchange/IIS que no tienen sentido en el bosque nuevo: contenedores de sistema y de
seguridad de Exchange, grupos estándar de Exchange, `IIS_WPG`, cuentas `IUSR_*`/`IWAM_*`,
cuentas de servicio Exchange y buzones de sistema.

### 6. Un CN por OU

En un contenedor de AD el nombre común es único entre clases. Un contacto, un grupo y un usuario
con el mismo CN en la misma OU chocarían. La importación reserva cada CN creado o simulado y
consulta el destino sin limitar la búsqueda a una sola clase; si el CN ya está ocupado por otro
objeto, el segundo se omite con un mensaje para revisión manual.

### 7. Simulación sobre un destino vacío y rollback de OU protegidas

Con `-WhatIf` no se consulta una OU que todavía no existe porque no se va a crear. Y si una
importación real se aborta, las OU creadas se desprotegen antes (`ProtectedFromAccidentalDeletion`)
y se borran en orden inverso a su creación.

## Cómo se validó

La honestidad sobre el alcance de las pruebas importa tanto como el código:

| Nivel | Qué cubre | Resultado |
|---|---|---|
| **Pruebas Pester (143)** | Lógica pura, importación y extracción con mocks de los cmdlets de AD, sin dominio ni módulo `ActiveDirectory` | 143 pasan, 0 fallos |
| **Análisis estático** | PSScriptAnalyzer (severidad Error) en local y en integración continua | 0 errores |
| **CI** | GitHub Actions en `windows-latest`: PSScriptAnalyzer + Pester en cada push y pull request | En verde |
| **Laboratorio aislado (v2.4.0, 16/12/2026)** | Dos bosques sintéticos `origen.test` / `destino.test`: extracción de 13 OU, 5 contactos, 10 grupos, 12 usuarios y 21 membresías; simulación, rollback e importación real | 60 `Simulado` + 1 `Omitido`; rollback 40/40; importación 60 `OK` + 1 `Omitido`, 0 `Error` |
| **Laboratorio aislado (v2.5.0, 21/12/2026)** | Fase base + ampliación sintética: `GG-Integrados` con 2 miembros integrados resueltos por SID, 2 contactos en colisión de CN y señuelos de Exchange/IIS excluidos | Base: extracción 13/5/10/12/21, simulación 60 `Simulado` + 1 `Omitido`, rollback 40/40, importación 60 `OK` + 1 `Omitido`, 0 `Error`. Enriquecida: extracción 13/7/11/12/23, simulación 64 `Simulado` + 2 `Omitido`, rollback 42/42, importación 64 `OK` + 2 `Omitido`, 0 `Error`; 0 señuelos y 0 CN duplicados. Límite: `builtin:RID` solo con mocks (AD no permite anidar un grupo `Builtin` en DomainLocal) |

> **Sin exagerar:** la herramienta **no se ha probado en un entorno de producción** ni con datos
> reales publicados. Las pruebas de dominio se hicieron en un laboratorio aislado con datos
> sintéticos. La versión publicada más reciente puede consultarse en la página de releases del
> repositorio.

## Qué no hace (por diseño)

- No migra contraseñas, SIDHistory, perfiles de usuario ni permisos NTFS.
- No migra GPO, ACL de recursos compartidos, certificados ni BitLocker.
- No migra equipos unidos al dominio ni buzones de Exchange.
- El rollback no quita miembros añadidos a grupos que ya existían antes de la importación.
- Dominios del mismo bosque: no probado.

## Lo que este proyecto demuestra

- **Conocimiento práctico de Active Directory**: DN y RDN escapados, límites de
  `sAMAccountName`, grupos predeterminados por RID/SID, protección contra borrado accidental,
  contactos como miembros de grupos.
- **Criterio de seguridad**: contraseña nunca en claro, respeto de la política de contraseñas,
  principio de mínimo privilegio en la documentación, `-WhatIf` antes de escribir y rollback.
- **Calidad de software en PowerShell**: funciones puras, pruebas automatizadas con mocks, Pester
  e integración continua sin necesidad de un dominio para ejecutar la suite.
- **Comunicación técnica**: informe CSV legible por cualquier administrador, documentación de
  límites y changelog con decisiones y errores corregidos.

## Enlaces

- Repositorio: <https://github.com/ricardmbh/ad-object-migrator>
- [`README`](../README.md) — qué hace, uso, caché de archivos y seguridad
- [`CHANGELOG`](../CHANGELOG.md) — historial de versiones y decisiones
- [`docs/auditoria.md`](auditoria.md) — revisión técnica y hallazgos corregidos
- [`docs/arquitectura.md`](arquitectura.md) — diseño y flujo
