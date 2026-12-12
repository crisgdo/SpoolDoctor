[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$SourcePath = (Join-Path -Path $PSScriptRoot -ChildPath 'Setup-SpoolDoctorTarget.ps1'),

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath = (Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'dist\Configurar-PC-Remoto.cmd')
)

Set-StrictMode -Version Latest

$script:PayloadBeginMarker = ':: === SPOOLDOCTOR_PAYLOAD_BASE64_BEGIN ==='
$script:PayloadEndMarker = ':: === SPOOLDOCTOR_PAYLOAD_BASE64_END ==='

function ConvertTo-TargetSetupPayloadBase64 {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SourcePath
    )

    $resolvedSource = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SourcePath)
    if (-not (Test-Path -LiteralPath $resolvedSource -PathType Leaf)) {
        throw "Arquivo fonte não encontrado: '$SourcePath'."
    }

    $sourceText = [System.IO.File]::ReadAllText($resolvedSource, [System.Text.Encoding]::UTF8)
    $normalizedText = $sourceText -replace "`r?`n", "`r`n"

    $utf8Bom = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $true
    $preamble = $utf8Bom.GetPreamble()
    $bodyBytes = $utf8Bom.GetBytes($normalizedText)

    $payloadBytes = New-Object -TypeName 'byte[]' -ArgumentList ($preamble.Length + $bodyBytes.Length)
    [System.Buffer]::BlockCopy($preamble, 0, $payloadBytes, 0, $preamble.Length)
    [System.Buffer]::BlockCopy($bodyBytes, 0, $payloadBytes, $preamble.Length, $bodyBytes.Length)

    $base64 = [System.Convert]::ToBase64String($payloadBytes)
    $lines = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $chunkSize = 76
    for ($offset = 0; $offset -lt $base64.Length; $offset += $chunkSize) {
        $len = [Math]::Min($chunkSize, $base64.Length - $offset)
        $lines.Add((':: {0}' -f $base64.Substring($offset, $len)))
    }

    return [PSCustomObject]@{
        ByteLength = $payloadBytes.Length
        Lines      = $lines.ToArray()
    }
}

function Format-TargetSetupCmdContent {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$PayloadLines
    )

    $headerLines = @(
        '@echo off',
        'setlocal EnableExtensions',
        'set "EXIT_CODE=0"',
        'set "SD_ELEVATED_FLAG="',
        'set "SD_CMD_PATH=%~f0"',
        'set "SD_TEMP_PS1=%TEMP%\Setup-SpoolDoctorTarget.ps1"',
        '',
        'if /i "%~1"=="--elevated" (',
        '    set "SD_ELEVATED_FLAG=1"',
        '    shift',
        ')',
        '',
        'net session >nul 2>&1',
        'if %errorlevel% neq 0 (',
        '    if defined SD_ELEVATED_FLAG (',
        '        echo [ERRO] Nao foi possivel confirmar privilegio de Administrador apos tentativa de elevacao (trava anti-loop).',
        '        echo Execute este arquivo clicando com o botao direito e escolhendo "Executar como administrador".',
        '        echo.',
        '        pause',
        '        exit /b 1',
        '    )',
        '',
        '    echo Solicitando permissao de Administrador via UAC...',
        '    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$q = [char]34; $arg = ''/c '' + $q + $q + $env:SD_CMD_PATH + $q + '' --elevated'' + $q; try { Start-Process -FilePath ''cmd.exe'' -Verb RunAs -ArgumentList $arg -ErrorAction Stop } catch { exit 1223 }"',
        '    if %errorlevel% neq 0 (',
        '        echo.',
        '        echo [AVISO] Elevacao UAC cancelada pelo usuario ou bloqueada neste computador.',
        '        echo.',
        '        pause',
        '        exit /b 1',
        '    )',
        '    exit /b 0',
        ')',
        '',
        'echo Preparando configuracao do SpoolDoctor para acesso remoto...',
        'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$lines = [System.IO.File]::ReadAllLines($env:SD_CMD_PATH, [System.Text.Encoding]::ASCII); $in = $false; $b64 = New-Object System.Text.StringBuilder; foreach ($l in $lines) { if ($l -eq '':: === SPOOLDOCTOR_PAYLOAD_BASE64_BEGIN ==='') { $in = $true; continue }; if ($l -eq '':: === SPOOLDOCTOR_PAYLOAD_BASE64_END ==='') { break }; if ($in) { $null = $b64.Append(($l -replace ''^::\s*'','''').Trim()) } }; if ($b64.Length -eq 0) { throw ''Payload nao encontrado.'' }; $bytes = [System.Convert]::FromBase64String($b64.ToString()); [System.IO.File]::WriteAllBytes($env:SD_TEMP_PS1, $bytes)"',
        'if %errorlevel% neq 0 (',
        '    set "EXIT_CODE=1"',
        '    echo [ERRO] Falha ao extrair o script temporario do SpoolDoctor.',
        '    goto :cleanup',
        ')',
        '',
        'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SD_TEMP_PS1%" %1 %2 %3 %4 %5 %6 %7 %8 %9',
        'set "EXIT_CODE=%errorlevel%"',
        '',
        ':cleanup',
        'if exist "%SD_TEMP_PS1%" del /f /q "%SD_TEMP_PS1%" >nul 2>&1',
        'echo.',
        'pause',
        'exit /b %EXIT_CODE%',
        '',
        $script:PayloadBeginMarker
    )

    $allLines = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($line in $headerLines) {
        $allLines.Add($line)
    }
    foreach ($payloadLine in $PayloadLines) {
        $allLines.Add($payloadLine)
    }
    $allLines.Add($script:PayloadEndMarker)

    return (($allLines.ToArray() -join "`r`n") + "`r`n")
}

function Expand-TargetSetupCmdPayload {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$CmdPath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$DestinationPath
    )

    $resolvedCmd = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CmdPath)
    if (-not (Test-Path -LiteralPath $resolvedCmd -PathType Leaf)) {
        throw "Arquivo .cmd não encontrado: '$CmdPath'."
    }

    $lines = [System.IO.File]::ReadAllLines($resolvedCmd, [System.Text.Encoding]::ASCII)
    $insidePayload = $false
    $builder = New-Object -TypeName System.Text.StringBuilder

    foreach ($line in $lines) {
        if ($line -eq $script:PayloadBeginMarker) {
            $insidePayload = $true
            continue
        }
        if ($line -eq $script:PayloadEndMarker) {
            break
        }
        if ($insidePayload) {
            $clean = ($line -replace '^::\s*', '').Trim()
            $null = $builder.Append($clean)
        }
    }

    if ($builder.Length -eq 0) {
        throw "Payload Base64 não encontrado no arquivo '$CmdPath'."
    }

    $payloadBytes = [System.Convert]::FromBase64String($builder.ToString())
    $resolvedDest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath)

    if ($PSCmdlet.ShouldProcess($resolvedDest, 'Extrair payload Setup-SpoolDoctorTarget.ps1')) {
        $destDir = Split-Path -Path $resolvedDest -Parent
        if (-not [string]::IsNullOrWhiteSpace($destDir) -and -not (Test-Path -LiteralPath $destDir -PathType Container)) {
            $null = New-Item -Path $destDir -ItemType Directory -Force -ErrorAction Stop
        }
        [System.IO.File]::WriteAllBytes($resolvedDest, $payloadBytes)
    }

    return $resolvedDest
}

function Invoke-BuildTargetSetupCmd {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$SourcePath = (Join-Path -Path $PSScriptRoot -ChildPath 'Setup-SpoolDoctorTarget.ps1'),

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$OutputPath = (Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'dist\Configurar-PC-Remoto.cmd')
    )

    $payload = ConvertTo-TargetSetupPayloadBase64 -SourcePath $SourcePath
    $cmdContent = Format-TargetSetupCmdContent -PayloadLines $payload.Lines

    $utf8NoBom = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
    $cmdBytes = $utf8NoBom.GetBytes($cmdContent)
    $resolvedOutput = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)

    if (-not $PSCmdlet.ShouldProcess($resolvedOutput, "Gerar arquivo único portátil '$resolvedOutput'")) {
        $simAction = if ($WhatIfPreference) { 'Simulated' } else { 'Skipped' }
        return [PSCustomObject]@{
            PSTypeName   = 'SpoolDoctor.TargetSetupCmdBuildResult'
            SourcePath   = $SourcePath
            OutputPath   = $OutputPath
            PayloadBytes = $payload.ByteLength
            OutputBytes  = $cmdBytes.Length
            Action       = $simAction
        }
    }

    $outDir = Split-Path -Path $resolvedOutput -Parent
    if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir -PathType Container)) {
        $null = New-Item -Path $outDir -ItemType Directory -Force -ErrorAction Stop
    }

    [System.IO.File]::WriteAllBytes($resolvedOutput, $cmdBytes)

    return [PSCustomObject]@{
        PSTypeName   = 'SpoolDoctor.TargetSetupCmdBuildResult'
        SourcePath   = $SourcePath
        OutputPath   = $OutputPath
        PayloadBytes = $payload.ByteLength
        OutputBytes  = $cmdBytes.Length
        Action       = 'Built'
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $buildParams = @{
        SourcePath = $SourcePath
        OutputPath = $OutputPath
    }
    if ($WhatIfPreference) {
        $buildParams['WhatIf'] = $true
    }
    if ($PSBoundParameters.ContainsKey('Confirm')) {
        $buildParams['Confirm'] = [bool]$PSBoundParameters['Confirm']
    }
    elseif ($ConfirmPreference -eq [System.Management.Automation.ConfirmImpact]::None) {
        $buildParams['Confirm'] = $false
    }

    Invoke-BuildTargetSetupCmd @buildParams
}
