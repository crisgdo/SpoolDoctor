[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ComputerName,

    [Parameter()]
    [switch]$PrintServer,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$AllowedComputersPath,

    [Parameter()]
    [switch]$SkipConnectivityTest,

    [Parameter()]
    [switch]$Remove
)

Set-StrictMode -Version Latest

$script:DefaultAllowedComputersPath = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'config\allowed-computers.txt'

function Test-TargetRegisterAdministrator {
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

function Test-TargetRegisterComputerName {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ComputerName
    )

    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        return $false
    }

    if ($ComputerName.Trim() -ne $ComputerName) {
        return $false
    }

    if ($ComputerName.Length -gt 255) {
        return $false
    }

    if ($ComputerName -notmatch '^[A-Za-z0-9\-\.]+$') {
        return $false
    }

    if ($ComputerName.StartsWith('.') -or $ComputerName.EndsWith('.') -or $ComputerName.Contains('..')) {
        return $false
    }

    # Exige ao menos uma letra para bloquear IPs literais (ex.: 192.168.1.10 ou 127.0.0.1).
    if ($ComputerName -notmatch '[A-Za-z]') {
        return $false
    }

    $labels = $ComputerName.Split('.')
    foreach ($label in $labels) {
        if ([string]::IsNullOrEmpty($label) -or $label.Length -gt 63) {
            return $false
        }

        if ($label.StartsWith('-') -or $label.EndsWith('-')) {
            return $false
        }
    }

    return $true
}

function Get-TargetRegisterWinRMStatus {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $service = Get-Service -Name 'WinRM' -ErrorAction Stop
    return $service.Status.ToString()
}

function Start-TargetRegisterWinRMService {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if ($PSCmdlet.ShouldProcess('WinRM', 'Iniciar serviço WinRM local')) {
        Start-Service -Name 'WinRM' -ErrorAction Stop
    }
}

function Get-TargetRegisterTrustedHostList {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $item = Get-Item -Path 'WSMan:\localhost\Client\TrustedHosts' -ErrorAction Stop
    if ($null -eq $item -or $null -eq $item.Value) {
        return ''
    }

    return [string]$item.Value
}

function Set-TargetRegisterTrustedHostList {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    if ($PSCmdlet.ShouldProcess('WSMan:\localhost\Client\TrustedHosts', "Atualizar TrustedHosts para '$Value'")) {
        Set-Item -Path 'WSMan:\localhost\Client\TrustedHosts' -Value $Value -Force -ErrorAction Stop
    }
}

function Update-TargetRegisterAllowList {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName,

        [Parameter()]
        [switch]$PrintServer,

        [Parameter()]
        [switch]$Remove
    )

    $existingLines = if (Test-Path -LiteralPath $Path -PathType Leaf) {
        @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)
    }
    else {
        @()
    }

    $outputLines = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $desiredEntry = if ($PrintServer) { "$ComputerName|PrintServer" } else { $ComputerName }

    $status = 'AlreadyPresent'
    $found = $false
    $changed = $false

    foreach ($rawLine in $existingLines) {
        $lineText = if ($null -eq $rawLine) { '' } else { [string]$rawLine }
        $trimmed = $lineText.Trim()

        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith('#')) {
            $outputLines.Add($lineText)
            continue
        }

        $parts = $trimmed.Split('|')
        $entryHost = $parts[0].Trim()
        $isSameHost = [string]::Equals($entryHost, $ComputerName, [System.StringComparison]::OrdinalIgnoreCase)

        if (-not $isSameHost) {
            $outputLines.Add($lineText)
            continue
        }

        $found = $true
        if ($Remove) {
            $changed = $true
            $status = 'Removed'
            continue
        }

        if ($trimmed -eq $desiredEntry) {
            $outputLines.Add($lineText)
            $status = 'AlreadyPresent'
        }
        else {
            $outputLines.Add($desiredEntry)
            $changed = $true
            $status = 'Updated'
        }
    }

    if ($Remove -and -not $found) {
        return 'NotFound'
    }

    if (-not $Remove -and -not $found) {
        $outputLines.Add($desiredEntry)
        $changed = $true
        $status = 'Added'
    }

    if (-not $changed) {
        return $status
    }

    if (-not $PSCmdlet.ShouldProcess($Path, "Atualizar allow-list para '$ComputerName'")) {
        return 'Simulated'
    }

    $resolvedWritePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $parentDir = Split-Path -Path $resolvedWritePath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir -PathType Container)) {
        $null = New-Item -Path $parentDir -ItemType Directory -Force -ErrorAction Stop
    }

    $utf8NoBom = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
    $content = if ($outputLines.Count -gt 0) {
        ($outputLines.ToArray() -join "`r`n") + "`r`n"
    }
    else {
        ''
    }
    [System.IO.File]::WriteAllText($resolvedWritePath, $content, $utf8NoBom)

    return $status
}

function Test-TargetRegisterWSMan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName
    )

    return (Test-WSMan -ComputerName $ComputerName -ErrorAction Stop)
}

function Invoke-SpoolDoctorTargetRegistration {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName,

        [Parameter()]
        [switch]$PrintServer,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$AllowedComputersPath = $script:DefaultAllowedComputersPath,

        [Parameter()]
        [switch]$SkipConnectivityTest,

        [Parameter()]
        [switch]$Remove
    )

    if (-not (Test-TargetRegisterAdministrator)) {
        throw 'Permissão negada: execute o PowerShell como Administrador para registrar ou remover máquinas remotas.'
    }

    if (-not (Test-TargetRegisterComputerName -ComputerName $ComputerName)) {
        throw "Nome de máquina inválido ('$ComputerName'): informe um hostname ou FQDN válido segundo RFC 1123 (IPs literais, espaços e caracteres especiais não são permitidos)."
    }

    $targetHost = $ComputerName.Trim()
    $shouldDescription = if ($Remove) {
        "Remover '$targetHost' de TrustedHosts e da allow-list '$AllowedComputersPath'"
    }
    else {
        "Registrar '$targetHost' em TrustedHosts e na allow-list '$AllowedComputersPath'"
    }

    if (-not $PSCmdlet.ShouldProcess($targetHost, $shouldDescription)) {
        $simOutcome = if ($WhatIfPreference) { 'Simulated' } else { 'Skipped' }
        return [PSCustomObject]@{
            PSTypeName           = 'SpoolDoctor.TargetRegistrationResult'
            ComputerName         = $targetHost
            Action               = $simOutcome
            IsPrintServer        = [bool]$PrintServer
            AllowedComputersPath = $AllowedComputersPath
            TrustedHostsStatus   = $simOutcome
            AllowListStatus      = $simOutcome
            WinRMStatus          = (Get-TargetRegisterWinRMStatus)
            ConnectivityStatus   = 'Skipped'
            ConnectivityMessage  = 'Teste de conectividade WinRM ignorado em simulação/cancelamento.'
        }
    }

    $winRMStatus = Get-TargetRegisterWinRMStatus
    if (-not $Remove -and $winRMStatus -ne 'Running') {
        Start-TargetRegisterWinRMService -Confirm:$false
        $winRMStatus = Get-TargetRegisterWinRMStatus
    }

    $rawTrustedHosts = Get-TargetRegisterTrustedHostList
    $trustedTokens = New-Object -TypeName 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($rawTrustedHosts)) {
        foreach ($item in ($rawTrustedHosts -split ',')) {
            $token = $item.Trim()
            if (-not [string]::IsNullOrWhiteSpace($token)) {
                $trustedTokens.Add($token)
            }
        }
    }

    $trustedHostsStatus = 'AlreadyPresent'
    if ($Remove) {
        $remainingHosts = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $removedFromTrusted = $false
        foreach ($token in $trustedTokens) {
            if ([string]::Equals($token, $targetHost, [System.StringComparison]::OrdinalIgnoreCase)) {
                $removedFromTrusted = $true
                continue
            }
            $remainingHosts.Add($token)
        }

        if ($removedFromTrusted) {
            Set-TargetRegisterTrustedHostList -Value ($remainingHosts.ToArray() -join ',') -Confirm:$false
            $trustedHostsStatus = 'Removed'
        }
        else {
            $trustedHostsStatus = 'NotFound'
        }
    }
    else {
        $hasWildcard = $false
        $hasHost = $false
        foreach ($token in $trustedTokens) {
            if ($token -eq '*') {
                $hasWildcard = $true
                break
            }
            if ([string]::Equals($token, $targetHost, [System.StringComparison]::OrdinalIgnoreCase)) {
                $hasHost = $true
                break
            }
        }

        if ($hasWildcard -or $hasHost) {
            $trustedHostsStatus = 'AlreadyPresent'
        }
        else {
            $trustedTokens.Add($targetHost)
            Set-TargetRegisterTrustedHostList -Value ($trustedTokens.ToArray() -join ',') -Confirm:$false
            $trustedHostsStatus = 'Added'
        }
    }

    $allowListParams = @{
        Path         = $AllowedComputersPath
        ComputerName = $targetHost
        Confirm      = $false
    }
    if ($PrintServer) {
        $allowListParams['PrintServer'] = $true
    }
    if ($Remove) {
        $allowListParams['Remove'] = $true
    }
    $allowListStatus = Update-TargetRegisterAllowList @allowListParams

    $connectivityStatus = 'Skipped'
    $connectivityMessage = 'Teste de conectividade WinRM ignorado.'
    if (-not $Remove -and -not $SkipConnectivityTest) {
        try {
            $null = Test-TargetRegisterWSMan -ComputerName $targetHost
            $connectivityStatus = 'OK'
            $connectivityMessage = "WinRM respondendo normalmente na máquina '$targetHost'."
        }
        catch {
            $connectivityStatus = 'Failed'
            $connectivityMessage = "Registro concluído, mas o teste WinRM para '$targetHost' falhou: $($_.Exception.Message) Verifique se Setup-SpoolDoctorTarget.ps1 foi executado no destino e se a porta TCP 5985 está acessível."
        }
    }

    $actionResult = if ($Remove) { 'Remove' } else { 'Register' }

    return [PSCustomObject]@{
        PSTypeName           = 'SpoolDoctor.TargetRegistrationResult'
        ComputerName         = $targetHost
        Action               = $actionResult
        IsPrintServer        = [bool]$PrintServer
        AllowedComputersPath = $AllowedComputersPath
        TrustedHostsStatus   = $trustedHostsStatus
        AllowListStatus      = $allowListStatus
        WinRMStatus          = $winRMStatus
        ConnectivityStatus   = $connectivityStatus
        ConnectivityMessage  = $connectivityMessage
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $regParams = @{
        ComputerName = $ComputerName
    }
    if ($PrintServer) {
        $regParams['PrintServer'] = $true
    }
    if ($PSBoundParameters.ContainsKey('AllowedComputersPath')) {
        $regParams['AllowedComputersPath'] = $AllowedComputersPath
    }
    if ($SkipConnectivityTest) {
        $regParams['SkipConnectivityTest'] = $true
    }
    if ($Remove) {
        $regParams['Remove'] = $true
    }
    if ($WhatIfPreference) {
        $regParams['WhatIf'] = $true
    }
    if ($PSBoundParameters.ContainsKey('Confirm')) {
        $regParams['Confirm'] = [bool]$PSBoundParameters['Confirm']
    }
    elseif ($ConfirmPreference -eq [System.Management.Automation.ConfirmImpact]::None) {
        $regParams['Confirm'] = $false
    }

    Invoke-SpoolDoctorTargetRegistration @regParams
}
