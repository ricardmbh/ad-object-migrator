# Changelog

Formato basado en [Keep a Changelog](https://keepachangelog.com/es-ES/1.1.0/).
El proyecto usa [versionado semántico](https://semver.org/lang/es/) `MAJOR.MINOR.PATCH`.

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

- El ejecutable deja de versionarse en el repositorio (`.gitignore` + `.gitattributes`); se
  distribuirá como Release.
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
