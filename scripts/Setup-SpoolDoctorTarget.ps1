[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$UserName = 'spooldoctor',

    [Parameter()]
    [SecureString]$Password,

    [Parameter()]
    [switch]$Undo,

    [Parameter()]
    [switch]$RemoveUser,

    [Parameter()]
    [switch]$ResetTokenFilter
)

Set-StrictMode -Version Latest

$script:SpoolDoctorFirewallRuleName = 'WinRM HTTP (SpoolDoctor - Rede Local)'
$script:SpoolDoctorTokenFilterPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
$script:SpoolDoctorTokenFilterName = 'LocalAccountTokenFilterPolicy'
$script:SpoolDoctorAdminsSid = 'S-1-5-32-544'

function Test-TargetSetupAdministrator {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    if ($null -eq $identity) {
        return $false
    }

    $principal = New-Object -TypeName System.Security.Principal.WindowsPrincipal -ArgumentList $identity
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-ValidTargetUserName {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$UserName
    )

    if ([string]::IsNullOrWhiteSpace($UserName)) {
        return $false
    }

    if ($UserName.Trim() -ne $UserName) {
        return $false
    }

    if ($UserName.Length -gt 20) {
        return $false
    }

    if ($UserName -match '["/\\\[\]:;\|=,\+\*\?<>@]') {
        return $false
    }

    return $true
}

function Compare-TargetSetupSecureString {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()]
        [SecureString]$First,

        [Parameter()]
        [SecureString]$Second
    )

    if ($null -eq $First -or $null -eq $Second) {
        return $false
    }

    if ($First.Length -ne $Second.Length) {
        return $false
    }

    $ptrFirst = [IntPtr]::Zero
    $ptrSecond = [IntPtr]::Zero
    try {
        $ptrFirst = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($First)
        $ptrSecond = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Second)

        for ($i = 0; $i -lt $First.Length; $i++) {
            $offset = $i * 2
            $charFirst = [System.Runtime.InteropServices.Marshal]::ReadInt16($ptrFirst, $offset)
            $charSecond = [System.Runtime.InteropServices.Marshal]::ReadInt16($ptrSecond, $offset)
            if ($charFirst -ne $charSecond) {
                return $false
            }
        }

        return $true
    }
    finally {
        if ($ptrFirst -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptrFirst)
        }
        if ($ptrSecond -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptrSecond)
        }
    }
}

function Read-TargetSetupPromptSecureString {
    [CmdletBinding()]
    [OutputType([SecureString])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Prompt
    )

    return (Read-Host -Prompt $Prompt -AsSecureString)
}

function Read-TargetSetupPassword {
    [CmdletBinding()]
    [OutputType([SecureString])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$UserName
    )

    $first = Read-TargetSetupPromptSecureString -Prompt "Informe a senha para a conta local '$UserName'"
    if ($null -eq $first -or $first.Length -eq 0) {
        throw 'A senha não pode ser vazia.'
    }

    $second = Read-TargetSetupPromptSecureString -Prompt "Confirme a senha para a conta local '$UserName'"
    if (-not (Compare-TargetSetupSecureString -First $first -Second $second)) {
        throw 'As senhas informadas não conferem.'
    }

    return $first
}

function Enable-TargetSetupPSRemoting {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Habilitar WinRM via Enable-PSRemoting')) {
        Enable-PSRemoting -SkipNetworkProfileCheck -Force -ErrorAction Stop
    }
}

function Get-TargetSetupFirewallRule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$DisplayName
    )

    # SilentlyContinue justificado: Get-NetFirewallRule lança erro quando a regra ainda não existe; retornar $null preserva a checagem idempotente.
    return (Get-NetFirewallRule -DisplayName $DisplayName -ErrorAction SilentlyContinue)
}

function New-TargetSetupFirewallRule {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$DisplayName
    )

    if ($PSCmdlet.ShouldProcess($DisplayName, 'Criar regra de firewall TCP 5985 (LocalSubnet)')) {
        $null = New-NetFirewallRule -DisplayName $DisplayName -Direction Inbound -Protocol TCP -LocalPort 5985 -RemoteAddress LocalSubnet -Action Allow -Profile Any -ErrorAction Stop
    }
}

function Remove-TargetSetupFirewallRule {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$DisplayName
    )

    if ($PSCmdlet.ShouldProcess($DisplayName, 'Remover regra de firewall do SpoolDoctor')) {
        Remove-NetFirewallRule -DisplayName $DisplayName -ErrorAction Stop
    }
}

function Get-TargetSetupTokenFilterPolicy {
    [CmdletBinding()]
    param()

    # SilentlyContinue justificado: o valor LocalAccountTokenFilterPolicy pode não existir ainda no Registro.
    $item = Get-ItemProperty -Path $script:SpoolDoctorTokenFilterPath -Name $script:SpoolDoctorTokenFilterName -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        return $null
    }

    $prop = $item.PSObject.Properties[$script:SpoolDoctorTokenFilterName]
    if ($null -eq $prop) {
        return $null
    }

    return $prop.Value
}

function Set-TargetSetupTokenFilterPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if ($PSCmdlet.ShouldProcess($script:SpoolDoctorTokenFilterName, 'Definir LocalAccountTokenFilterPolicy = 1 (DWord)')) {
        $null = New-ItemProperty -Path $script:SpoolDoctorTokenFilterPath -Name $script:SpoolDoctorTokenFilterName -Value 1 -PropertyType DWord -Force -ErrorAction Stop
    }
}

function Remove-TargetSetupTokenFilterPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if ($PSCmdlet.ShouldProcess($script:SpoolDoctorTokenFilterName, 'Remover LocalAccountTokenFilterPolicy do Registro')) {
        Remove-ItemProperty -Path $script:SpoolDoctorTokenFilterPath -Name $script:SpoolDoctorTokenFilterName -ErrorAction Stop
    }
}

function Resolve-TargetSetupAdminGroupName {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $sid = New-Object -TypeName System.Security.Principal.SecurityIdentifier -ArgumentList $script:SpoolDoctorAdminsSid
    $account = $sid.Translate([System.Security.Principal.NTAccount])
    $parts = $account.Value.Split('\')
    return $parts[$parts.Length - 1]
}

function Get-TargetSetupLocalUser {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$UserName
    )

    # SilentlyContinue justificado: Get-LocalUser lança UserNotFoundException quando a conta ainda não foi criada.
    return (Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue)
}

function New-TargetSetupLocalUser {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$UserName,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [SecureString]$Password
    )

    if ($PSCmdlet.ShouldProcess($UserName, 'Criar conta local de gerenciamento remoto do SpoolDoctor')) {
        $null = New-LocalUser -Name $UserName -Password $Password -PasswordNeverExpires -Description 'Conta local de gerenciamento remoto do SpoolDoctor' -ErrorAction Stop
    }
}

function Set-TargetSetupLocalUserPassword {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$UserName,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [SecureString]$Password
    )

    if ($PSCmdlet.ShouldProcess($UserName, 'Atualizar senha da conta local do SpoolDoctor')) {
        Set-LocalUser -Name $UserName -Password $Password -PasswordNeverExpires $true -ErrorAction Stop
    }
}

function Remove-TargetSetupLocalUser {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$UserName
    )

    if ($PSCmdlet.ShouldProcess($UserName, 'Remover conta local do SpoolDoctor')) {
        Remove-LocalUser -Name $UserName -ErrorAction Stop
    }
}

function Get-TargetSetupLocalGroupMember {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$GroupName
    )

    return @(Get-LocalGroupMember -Group $GroupName -ErrorAction Stop)
}

function Add-TargetSetupLocalGroupMember {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$GroupName,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Member
    )

    if ($PSCmdlet.ShouldProcess("$GroupName -> $Member", 'Adicionar conta ao grupo local de Administradores')) {
        Add-LocalGroupMember -Group $GroupName -Member $Member -ErrorAction Stop
    }
}

function Restart-TargetSetupWinRMService {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if ($PSCmdlet.ShouldProcess('WinRM', 'Reiniciar serviço WinRM')) {
        Restart-Service -Name 'WinRM' -Force -ErrorAction Stop
    }
}

function Get-TargetSetupWinRMStatus {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $service = Get-Service -Name 'WinRM' -ErrorAction Stop
    return $service.Status.ToString()
}

function Invoke-SpoolDoctorTargetSetup {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$UserName = 'spooldoctor',

        [Parameter()]
        [SecureString]$Password,

        [Parameter()]
        [switch]$Undo,

        [Parameter()]
        [switch]$RemoveUser,

        [Parameter()]
        [switch]$ResetTokenFilter
    )

    if (-not (Test-TargetSetupAdministrator)) {
        throw 'Permissão negada: execute o PowerShell como Administrador para configurar o acesso remoto do SpoolDoctor.'
    }

    if (-not (Test-ValidTargetUserName -UserName $UserName)) {
        throw "Nome de usuário inválido: '$UserName'. Informe de 1 a 20 caracteres sem caracteres especiais proibidos pelo Windows."
    }

    $localHostName = if (-not [string]::IsNullOrWhiteSpace($env:COMPUTERNAME)) {
        $env:COMPUTERNAME
    }
    else {
        [System.Environment]::MachineName
    }
    $credentialUser = "$localHostName\$UserName"

    $effectivePassword = $null
    if (-not $Undo) {
        if ($PSBoundParameters.ContainsKey('Password')) {
            if ($null -eq $Password -or $Password.Length -eq 0) {
                throw 'A senha informada em -Password não pode ser vazia.'
            }
            $effectivePassword = $Password
        }
        elseif (-not $WhatIfPreference) {
            $effectivePassword = Read-TargetSetupPassword -UserName $UserName
            if ($null -eq $effectivePassword -or $effectivePassword.Length -eq 0) {
                throw 'A senha não pode ser vazia.'
            }
        }
    }

    $shouldDescription = if ($Undo) {
        "Reverter configuração WinRM do SpoolDoctor na máquina '$localHostName'"
    }
    else {
        "Configurar acesso remoto WinRM (Workgroup) e conta '$credentialUser' na máquina '$localHostName'"
    }

    if (-not $PSCmdlet.ShouldProcess($localHostName, $shouldDescription)) {
        $simOutcome = if ($WhatIfPreference) { 'Simulated' } else { 'Skipped' }
        return [PSCustomObject]@{
            PSTypeName        = 'SpoolDoctor.TargetSetupResult'
            ComputerName      = $localHostName
            CredentialUser    = $credentialUser
            AdminGroup        = $null
            UserStatus        = $simOutcome
            FirewallRule      = $simOutcome
            TokenFilterPolicy = $simOutcome
            WinRMStatus       = (Get-TargetSetupWinRMStatus)
            Action            = $simOutcome
        }
    }

    if ($Undo) {
        $firewallStatus = 'NotFound'
        $existingRule = Get-TargetSetupFirewallRule -DisplayName $script:SpoolDoctorFirewallRuleName
        if ($null -ne $existingRule) {
            Remove-TargetSetupFirewallRule -DisplayName $script:SpoolDoctorFirewallRuleName -Confirm:$false
            $firewallStatus = 'Removed'
        }

        $userStatus = 'Unchanged'
        if ($RemoveUser) {
            $existingUser = Get-TargetSetupLocalUser -UserName $UserName
            if ($null -ne $existingUser) {
                Remove-TargetSetupLocalUser -UserName $UserName -Confirm:$false
                $userStatus = 'Removed'
            }
            else {
                $userStatus = 'NotFound'
            }
        }

        $tokenFilterStatus = 'Unchanged'
        if ($ResetTokenFilter) {
            $existingPolicy = Get-TargetSetupTokenFilterPolicy
            if ($null -ne $existingPolicy) {
                Remove-TargetSetupTokenFilterPolicy -Confirm:$false
                Restart-TargetSetupWinRMService -Confirm:$false
                $tokenFilterStatus = 'Removed'
            }
            else {
                $tokenFilterStatus = 'NotFound'
            }
        }

        return [PSCustomObject]@{
            PSTypeName        = 'SpoolDoctor.TargetSetupResult'
            ComputerName      = $localHostName
            CredentialUser    = $credentialUser
            AdminGroup        = $null
            UserStatus        = $userStatus
            FirewallRule      = $firewallStatus
            TokenFilterPolicy = $tokenFilterStatus
            WinRMStatus       = (Get-TargetSetupWinRMStatus)
            Action            = 'Undo'
        }
    }

    Enable-TargetSetupPSRemoting -Confirm:$false

    $existingRuleSetup = Get-TargetSetupFirewallRule -DisplayName $script:SpoolDoctorFirewallRuleName
    $firewallSetupStatus = 'AlreadyExists'
    if ($null -eq $existingRuleSetup) {
        New-TargetSetupFirewallRule -DisplayName $script:SpoolDoctorFirewallRuleName -Confirm:$false
        $firewallSetupStatus = 'Created'
    }

    Set-TargetSetupTokenFilterPolicy -Confirm:$false

    $adminGroupName = Resolve-TargetSetupAdminGroupName
    if ([string]::IsNullOrWhiteSpace($adminGroupName)) {
        throw 'Não foi possível resolver o nome do grupo local de Administradores pelo SID S-1-5-32-544.'
    }

    $existingLocalUser = Get-TargetSetupLocalUser -UserName $UserName
    $userSetupStatus = 'Created'
    if ($null -eq $existingLocalUser) {
        New-TargetSetupLocalUser -UserName $UserName -Password $effectivePassword -Confirm:$false
    }
    else {
        Set-TargetSetupLocalUserPassword -UserName $UserName -Password $effectivePassword -Confirm:$false
        $userSetupStatus = 'Updated'
    }

    $groupMembers = @(Get-TargetSetupLocalGroupMember -GroupName $adminGroupName | Where-Object { $null -ne $_ })
    $isAlreadyMember = $false
    foreach ($member in $groupMembers) {
        $nameProp = $member.PSObject.Properties['Name']
        if ($null -eq $nameProp -or [string]::IsNullOrWhiteSpace([string]$nameProp.Value)) {
            continue
        }

        $memberName = [string]$nameProp.Value
        if (
            [string]::Equals($memberName, $UserName, [System.StringComparison]::OrdinalIgnoreCase) -or
            $memberName.EndsWith("\$UserName", [System.StringComparison]::OrdinalIgnoreCase)
        ) {
            $isAlreadyMember = $true
            break
        }
    }

    if (-not $isAlreadyMember) {
        Add-TargetSetupLocalGroupMember -GroupName $adminGroupName -Member $UserName -Confirm:$false
    }

    Restart-TargetSetupWinRMService -Confirm:$false
    $winRMStatus = Get-TargetSetupWinRMStatus

    return [PSCustomObject]@{
        PSTypeName        = 'SpoolDoctor.TargetSetupResult'
        ComputerName      = $localHostName
        CredentialUser    = $credentialUser
        AdminGroup        = $adminGroupName
        UserStatus        = $userSetupStatus
        FirewallRule      = $firewallSetupStatus
        TokenFilterPolicy = 'Configured'
        WinRMStatus       = $winRMStatus
        Action            = 'Setup'
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $setupParams = @{
        UserName = $UserName
    }
    if ($PSBoundParameters.ContainsKey('Password')) {
        $setupParams['Password'] = $Password
    }
    if ($Undo) {
        $setupParams['Undo'] = $true
    }
    if ($RemoveUser) {
        $setupParams['RemoveUser'] = $true
    }
    if ($ResetTokenFilter) {
        $setupParams['ResetTokenFilter'] = $true
    }
    if ($WhatIfPreference) {
        $setupParams['WhatIf'] = $true
    }
    if ($PSBoundParameters.ContainsKey('Confirm')) {
        $setupParams['Confirm'] = [bool]$PSBoundParameters['Confirm']
    }
    elseif ($ConfirmPreference -eq [System.Management.Automation.ConfirmImpact]::None) {
        $setupParams['Confirm'] = $false
    }

    Invoke-SpoolDoctorTargetSetup @setupParams
}
