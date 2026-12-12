Describe 'SpoolDoctor - Build-TargetSetupCmd.ps1' {
    BeforeAll {
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        $script:builderScriptPath = Join-Path -Path $repoRoot -ChildPath 'scripts\Build-TargetSetupCmd.ps1'
        $script:sourceSetupPath = Join-Path -Path $repoRoot -ChildPath 'scripts\Setup-SpoolDoctorTarget.ps1'

        if (Test-Path -LiteralPath $script:builderScriptPath -PathType Leaf) {
            . $script:builderScriptPath
        }
    }

    It 'possui sintaxe válida, SupportsShouldProcess, parâmetros esperados e sem Write-Host ou Invoke-Expression' {
        Test-Path -LiteralPath $script:builderScriptPath -PathType Leaf | Should -BeTrue

        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:builderScriptPath, [ref]$tokens, [ref]$parseErrors)
        $ast | Should -Not -BeNullOrEmpty
        $parseErrors.Count | Should -Be 0

        $cmdInfo = Get-Command -Name $script:builderScriptPath -ErrorAction Stop
        $cmdInfo.Parameters.Keys | Should -Contain 'SourcePath'
        $cmdInfo.Parameters.Keys | Should -Contain 'OutputPath'
        $cmdInfo.Parameters.Keys | Should -Contain 'WhatIf'
        $cmdInfo.Parameters.Keys | Should -Contain 'Confirm'

        $commandNames = @(
            $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                ForEach-Object { $_.GetCommandName() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                Select-Object -Unique
        )
        $commandNames | Should -Not -Contain 'Write-Host'
        $commandNames | Should -Not -Contain 'Invoke-Expression'
        $commandNames | Should -Not -Contain 'iex'
    }

    It 'gera arquivo .cmd portátil sem BOM, com UAC anti-loop, limpeza em %TEMP%, pause e sem Invoke-Expression' {
        $outCmd = Join-Path -Path 'TestDrive:\' -ChildPath 'dist\Configurar-PC-Remoto.cmd'

        $result = & {
            Set-StrictMode -Version Latest
            Invoke-BuildTargetSetupCmd -SourcePath $script:sourceSetupPath -OutputPath $outCmd -Confirm:$false
        }

        $result.PSObject.TypeNames | Should -Contain 'SpoolDoctor.TargetSetupCmdBuildResult'
        $result.Action | Should -Be 'Built'
        $result.PayloadBytes | Should -BeGreaterThan 0
        $result.OutputBytes | Should -BeGreaterThan 0
        Test-Path -LiteralPath $outCmd -PathType Leaf | Should -BeTrue

        $physicalCmd = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($outCmd)
        $cmdBytes = [System.IO.File]::ReadAllBytes($physicalCmd)
        $hasUtf8Bom = ($cmdBytes.Length -ge 3 -and $cmdBytes[0] -eq 0xEF -and $cmdBytes[1] -eq 0xBB -and $cmdBytes[2] -eq 0xBF)
        $hasUtf8Bom | Should -BeFalse

        $cmdRaw = [System.IO.File]::ReadAllText($physicalCmd, [System.Text.Encoding]::ASCII)
        ($cmdRaw -match '(?<!\r)\n') | Should -BeFalse

        $cmdRaw | Should -Match 'net session'
        $cmdRaw | Should -Match '--elevated'
        $cmdRaw | Should -Match '-Verb RunAs'
        $cmdRaw | Should -Match '-File "%SD_TEMP_PS1%"'
        $cmdRaw | Should -Match 'del /f /q "%SD_TEMP_PS1%"'
        $cmdRaw | Should -Match '(?m)^pause\r?$'
        $cmdRaw | Should -Match ':: === SPOOLDOCTOR_PAYLOAD_BASE64_BEGIN ==='
        $cmdRaw | Should -Match ':: === SPOOLDOCTOR_PAYLOAD_BASE64_END ==='
        $cmdRaw | Should -Not -Match 'Invoke-Expression'
        $cmdRaw | Should -Not -Match '\biex\b'
    }

    It 'extrai o payload em .ps1 válido com UTF-8 BOM, CRLF, param(...) no topo e zero Invoke-Expression' {
        $outCmd = Join-Path -Path 'TestDrive:\' -ChildPath 'dist-extract\Configurar-PC-Remoto.cmd'
        $null = Invoke-BuildTargetSetupCmd -SourcePath $script:sourceSetupPath -OutputPath $outCmd -Confirm:$false

        $extractedViaHelper = Join-Path -Path 'TestDrive:\' -ChildPath 'extracted-helper.ps1'
        $null = Expand-TargetSetupCmdPayload -CmdPath $outCmd -DestinationPath $extractedViaHelper -Confirm:$false

        $extractedViaCmdLine = Join-Path -Path 'TestDrive:\' -ChildPath 'extracted-cmdline.ps1'
        $physicalCmd = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($outCmd)
        $physicalCmdExtractDest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($extractedViaCmdLine)

        $cmdLines = [System.IO.File]::ReadAllLines($physicalCmd, [System.Text.Encoding]::ASCII)
        $extractorLine = $cmdLines | Where-Object { $_ -like '*FromBase64String*' } | Select-Object -First 1
        $extractorLine | Should -Not -BeNullOrEmpty

        $prevCmdPath = $env:SD_CMD_PATH
        $prevTempPs1 = $env:SD_TEMP_PS1
        try {
            $env:SD_CMD_PATH = $physicalCmd
            $env:SD_TEMP_PS1 = $physicalCmdExtractDest
            & cmd.exe /c $extractorLine
            $LASTEXITCODE | Should -Be 0
        }
        finally {
            $env:SD_CMD_PATH = $prevCmdPath
            $env:SD_TEMP_PS1 = $prevTempPs1
        }

        $expectedSourceText = [System.IO.File]::ReadAllText($script:sourceSetupPath, [System.Text.Encoding]::UTF8) -replace "`r?`n", "`r`n"

        foreach ($extractedPath in @($extractedViaHelper, $extractedViaCmdLine)) {
            Test-Path -LiteralPath $extractedPath -PathType Leaf | Should -BeTrue
            $physicalExtracted = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($extractedPath)

            $bytes = [System.IO.File]::ReadAllBytes($physicalExtracted)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue

            $extractedText = [System.IO.File]::ReadAllText($physicalExtracted, [System.Text.Encoding]::UTF8)
            ($extractedText -match '(?<!\r)\n') | Should -BeFalse
            $extractedText | Should -Be $expectedSourceText

            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($physicalExtracted, [ref]$tokens, [ref]$parseErrors)
            $ast | Should -Not -BeNullOrEmpty
            $parseErrors.Count | Should -Be 0

            $ast.ParamBlock | Should -Not -BeNullOrEmpty
            $paramNames = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $paramNames | Should -Contain 'UserName'
            $paramNames | Should -Contain 'Password'
            $paramNames | Should -Contain 'Undo'
            $paramNames | Should -Contain 'RemoveUser'
            $paramNames | Should -Contain 'ResetTokenFilter'

            $commandNames = @(
                $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                    ForEach-Object { $_.GetCommandName() } |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                    Select-Object -Unique
            )
            $commandNames | Should -Not -Contain 'Invoke-Expression'
            $commandNames | Should -Not -Contain 'iex'
        }
    }

    It 'respeita -WhatIf sem criar pasta ou arquivo .cmd' {
        $whatIfCmd = Join-Path -Path 'TestDrive:\' -ChildPath 'whatif-dist\Configurar-PC-Remoto.cmd'

        $sim = Invoke-BuildTargetSetupCmd -SourcePath $script:sourceSetupPath -OutputPath $whatIfCmd -WhatIf

        $sim.Action | Should -Be 'Simulated'
        Test-Path -LiteralPath $whatIfCmd | Should -BeFalse
        Test-Path -LiteralPath (Split-Path -Path $whatIfCmd -Parent) | Should -BeFalse
    }

    It 'lança erro explícito quando -SourcePath não existe' {
        $missingSource = Join-Path -Path 'TestDrive:\' -ChildPath 'nao-existe.ps1'
        $outCmd = Join-Path -Path 'TestDrive:\' -ChildPath 'out.cmd'

        {
            Invoke-BuildTargetSetupCmd -SourcePath $missingSource -OutputPath $outCmd -Confirm:$false
        } | Should -Throw '*não encontrado*'
    }
}
