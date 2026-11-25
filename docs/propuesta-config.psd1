# PROPUESTA de configuración externa — NO IMPLEMENTADA en la v2.0
# El script actual es interactivo y no lee este archivo.
# Se conserva como diseño para la refactorización v2.1/v3.

# Configuración de ejemplo — AD Object Migrator
# Copia este archivo a config.psd1 (que está en .gitignore) y ajusta los valores.

@{
    Source = @{
        Server = 'dc1.origen.local'
        BaseDN = 'OU=Empresa,DC=origen,DC=local'
    }

    Target = @{
        Server    = 'dc1.destino.local'
        BaseDN    = 'OU=Empresa,DC=destino,DC=local'
        UPNSuffix = 'destino.local'
    }

    Options = @{
        # Las cuentas se crean deshabilitadas y se habilitan al final
        CreateDisabled        = $true

        # Obliga a cambiar la contraseña inicial en el próximo inicio de sesión
        ChangePasswordAtLogon = $true

        # Qué hacer si el sAMAccountName ya existe en destino
        # 'Suffix' | 'Skip' | 'Fail'
        ConflictPolicy        = 'Suffix'

        # Reintentos por objeto antes de marcarlo como error
        MaxRetries            = 3

        ReportPath            = './output'
        LogPath               = './logs'
    }

    # Traducción de ámbitos de grupo del origen al destino
    GroupScopes = @{
        'Global'      = 'Global'
        'Universal'   = 'Universal'
        'DomainLocal' = 'DomainLocal'
    }
}
