# Stubs minimos de los cmdlets de ActiveDirectory para poder simularlos con
# Pester sin el modulo ni un dominio. Solo declaran los parametros que usa el
# script; los parametros comunes (-ErrorAction, -Confirm...) se aceptan igual.
# Este archivo NO termina en .Tests.ps1, asi que Pester no lo ejecuta solo.

function Get-ADDomain { param($Server, $Credential) }
function Get-ADOrganizationalUnit { param($Filter, $Server, $Credential) }
function New-ADOrganizationalUnit { param($Name, $Path, [switch]$PassThru) }
function Get-ADObject { param($Filter, $Identity, $SearchBase, $Properties, $Server, $Credential) }
function New-ADObject { param($Name, $Type, $Path, $OtherAttributes, [switch]$PassThru) }
function Get-ADGroup { param($Filter, $Identity, $Server, $Credential, $Properties) }
function New-ADGroup { param($Name, $SamAccountName, $GroupScope, $GroupCategory, $Path, $Description, [switch]$PassThru) }
function Set-ADGroup { param($Identity, $Add) }
function Get-ADUser { param($Filter, $Identity, $Server, $Credential, $Properties) }
function New-ADUser { param($Name, $SamAccountName, $UserPrincipalName, $DisplayName, $AccountPassword, $ChangePasswordAtLogon, $Path, $Enabled, $GivenName, $Surname, $Department, $Title, $Description, $OfficePhone, $EmailAddress, [switch]$PassThru) }
function Disable-ADAccount { param($Identity) }
function Add-ADGroupMember { param($Identity, $Members) }
function Get-ADGroupMember { param($Identity, $Server, $Credential) }
function Remove-ADObject { param($Identity, [switch]$Recursive) }
function Set-ADOrganizationalUnit { param($Identity, $ProtectedFromAccidentalDeletion) }
function Get-ADDefaultDomainPasswordPolicy { param($Identity) }
function Get-ADFineGrainedPasswordPolicy { param($Filter) }
