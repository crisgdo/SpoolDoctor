Describe 'SpoolDoctor - Scripts de onboarding Workgroup (scripts/)' {
    BeforeAll {
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        $script:setupScriptPath = Join-Path -Path $repoRoot -ChildPath 'scripts\Setup-SpoolDoctorTarget.ps1'
        $script:registerScriptPath = Join-Path -Path $repoRoot -ChildPath 'scripts\Register-SpoolDoctorTarget.ps1'

        if (Test-Path -LiteralPath $script:setupScriptPath -PathType Leaf) {
            . $script:setupScriptPath
        }
        if (Test-Path -LiteralPath $script:registerScriptPath -PathType Leaf) {
            . $script:registerScriptPath -ComputerName 'bootstrap.local'
        }

        function New-TestSecureString {
            param(
                [Parameter()]
                [AllowEmptyString()]
                [string]$Text = ''
            )

            $sec = New-Object -TypeName System.Security.SecureString
            foreach ($ch in $Text.ToCharArray()) {
                $sec.AppendChar($ch)
            }
            $sec.MakeReadOnly()
            return $sec
        }
    }

    Context 'Setup-SpoolDoctorTarget.ps1' {
        BeforeEach {
            Mock Test-TargetSetupAdministrator { return $true }
            Mock Enable-TargetSetupPSRemoting {}
            Mock Get-TargetSetupFirewallRule { return $null }
            Mock New-TargetSetupFirewallRule {}
            Mock Remove-TargetSetupFirewallRule {}
            Mock Get-TargetSetupTokenFilterPolicy { return $null }
            Mock Set-TargetSetupTokenFilterPolicy {}
            Mock Remove-TargetSetupTokenFilterPolicy {}
            Mock Resolve-TargetSetupAdminGroupName { return 'Administradores' }
            Mock Get-TargetSetupLocalUser { return $null }
            Mock New-TargetSetupLocalUser {}
            Mock Set-TargetSetupLocalUserPassword {}
            Mock Remove-TargetSetupLocalUser {}
            Mock Get-TargetSetupLocalGroupMember { return @() }
            Mock Add-TargetSetupLocalGroupMember {}
            Mock Restart-TargetSetupWinRMService {}
            Mock Get-TargetSetupWinRMStatus { return 'Running' }
        }

        It 'possui sintaxe válida, SupportsShouldProcess, parâmetros esperados e sem Write-Host ou senha em texto claro' {
            Test-Path -LiteralPath $script:setupScriptPath -PathType Leaf | Should -BeTrue

            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:setupScriptPath, [ref]$tokens, [ref]$parseErrors)
            $ast | Should -Not -BeNullOrEmpty
            $parseErrors.Count | Should -Be 0

            $cmdInfo = Get-Command -Name $script:setupScriptPath -ErrorAction Stop
            $cmdInfo.Parameters.Keys | Should -Contain 'UserName'
            $cmdInfo.Parameters.Keys | Should -Contain 'Password'
            $cmdInfo.Parameters.Keys | Should -Contain 'Undo'
            $cmdInfo.Parameters.Keys | Should -Contain 'RemoveUser'
            $cmdInfo.Parameters.Keys | Should -Contain 'ResetTokenFilter'
            $cmdInfo.Parameters.Keys | Should -Contain 'WhatIf'
            $cmdInfo.Parameters.Keys | Should -Contain 'Confirm'

            $commandNames = @(
                $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                    ForEach-Object { $_.GetCommandName() } |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                    Select-Object -Unique
            )
            $commandNames | Should -Not -Contain 'Write-Host'
            $commandNames | Should -Not -Contain 'ConvertTo-SecureString'
        }

        It 'recusa execução sem privilégio de Administrador antes de tocar no sistema' {
            Mock Test-TargetSetupAdministrator { return $false }
            $secPwd = New-TestSecureString -Text 'SenhaSegura#2026'

            {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Password $secPwd -Confirm:$false
            } | Should -Throw '*Administrador*'

            Should -Invoke Enable-TargetSetupPSRemoting -Times 0 -Exactly
            Should -Invoke New-TargetSetupFirewallRule -Times 0 -Exactly
            Should -Invoke Set-TargetSetupTokenFilterPolicy -Times 0 -Exactly
            Should -Invoke New-TargetSetupLocalUser -Times 0 -Exactly
            Should -Invoke Restart-TargetSetupWinRMService -Times 0 -Exactly
        }

        It 'bloqueia senha vazia via parâmetro ou prompt' {
            $emptyPwd = New-TestSecureString -Text ''
            {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Password $emptyPwd -Confirm:$false
            } | Should -Throw '*vazia*'

            Mock Read-TargetSetupPassword { return (New-TestSecureString -Text '') }
            {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Confirm:$false
            } | Should -Throw '*vazia*'
        }

        It 'solicita confirmação dupla na senha interativa e recusa quando as senhas divergem' {
            $script:promptStep = 0
            Mock Read-TargetSetupPromptSecureString {
                $script:promptStep++
                if ($script:promptStep -eq 1) {
                    return (New-TestSecureString -Text 'SenhaUm123!')
                }
                return (New-TestSecureString -Text 'SenhaDois456!')
            }

            {
                Set-StrictMode -Version Latest
                Read-TargetSetupPassword -UserName 'spooldoctor'
            } | Should -Throw '*não conferem*'

            $script:sameLenDiffStep = 0
            Mock Read-TargetSetupPromptSecureString {
                $script:sameLenDiffStep++
                if ($script:sameLenDiffStep -eq 1) {
                    return (New-TestSecureString -Text 'SenhaIgual789A')
                }
                return (New-TestSecureString -Text 'SenhaIgual789B')
            }

            {
                Set-StrictMode -Version Latest
                Read-TargetSetupPassword -UserName 'spooldoctor'
            } | Should -Throw '*não conferem*'

            $script:matchStep = 0
            Mock Read-TargetSetupPromptSecureString {
                $script:matchStep++
                return (New-TestSecureString -Text 'SenhaIgual789!')
            }

            $matchedPwd = Read-TargetSetupPassword -UserName 'spooldoctor'
            $matchedPwd | Should -BeOfType [System.Security.SecureString]
            $matchedPwd.Length | Should -Be 14
        }

        It 'resolve o nome do grupo local de Administradores pelo SID universal S-1-5-32-544 sem prefixo BUILTIN' {
            $resolvedGroup = Resolve-TargetSetupAdminGroupName
            $resolvedGroup | Should -Not -BeNullOrEmpty
            $resolvedGroup | Should -Not -Match '\\'
        }

        It 'executa fluxo feliz criando conta nova, regra de firewall, TokenFilterPolicy e reiniciando WinRM' {
            $secPwd = New-TestSecureString -Text 'SenhaForte#2026'

            $result = & {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Password $secPwd -Confirm:$false
            }

            $result.PSObject.TypeNames | Should -Contain 'SpoolDoctor.TargetSetupResult'
            $result.ComputerName | Should -Be $env:COMPUTERNAME
            $result.CredentialUser | Should -Be "$($env:COMPUTERNAME)\spooldoctor"
            $result.AdminGroup | Should -Be 'Administradores'
            $result.UserStatus | Should -Be 'Created'
            $result.FirewallRule | Should -Be 'Created'
            $result.TokenFilterPolicy | Should -Be 'Configured'
            $result.WinRMStatus | Should -Be 'Running'
            $result.Action | Should -Be 'Setup'

            Should -Invoke Enable-TargetSetupPSRemoting -Times 1 -Exactly
            Should -Invoke New-TargetSetupFirewallRule -Times 1 -Exactly -ParameterFilter {
                $DisplayName -eq 'WinRM HTTP (SpoolDoctor - Rede Local)'
            }
            Should -Invoke Set-TargetSetupTokenFilterPolicy -Times 1 -Exactly
            Should -Invoke New-TargetSetupLocalUser -Times 1 -Exactly -ParameterFilter {
                $UserName -eq 'spooldoctor'
            }
            Should -Invoke Set-TargetSetupLocalUserPassword -Times 0 -Exactly
            Should -Invoke Add-TargetSetupLocalGroupMember -Times 1 -Exactly -ParameterFilter {
                $GroupName -eq 'Administradores' -and $Member -eq 'spooldoctor'
            }
            Should -Invoke Restart-TargetSetupWinRMService -Times 1 -Exactly
        }

        It 'mantém idempotência quando regra de firewall, conta local e associação ao grupo já existem' {
            $secPwd = New-TestSecureString -Text 'SenhaAtualizada#2026'

            Mock Get-TargetSetupFirewallRule {
                return [PSCustomObject]@{ DisplayName = 'WinRM HTTP (SpoolDoctor - Rede Local)' }
            }
            Mock Get-TargetSetupLocalUser {
                return [PSCustomObject]@{ Name = 'spooldoctor' }
            }
            Mock Get-TargetSetupLocalGroupMember {
                return @([PSCustomObject]@{ Name = "$($env:COMPUTERNAME)\spooldoctor" })
            }

            $result = & {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Password $secPwd -Confirm:$false
            }

            $result.Action | Should -Be 'Setup'
            $result.FirewallRule | Should -Be 'AlreadyExists'
            $result.UserStatus | Should -Be 'Updated'
            $result.TokenFilterPolicy | Should -Be 'Configured'

            Should -Invoke New-TargetSetupFirewallRule -Times 0 -Exactly
            Should -Invoke New-TargetSetupLocalUser -Times 0 -Exactly
            Should -Invoke Set-TargetSetupLocalUserPassword -Times 1 -Exactly -ParameterFilter {
                $UserName -eq 'spooldoctor'
            }
            Should -Invoke Add-TargetSetupLocalGroupMember -Times 0 -Exactly
            Should -Invoke Restart-TargetSetupWinRMService -Times 1 -Exactly
        }

        It 'respeita -WhatIf sem chamar comandos que alteram o sistema' {
            $secPwd = New-TestSecureString -Text 'SenhaSimulada#2026'

            $result = & {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Password $secPwd -WhatIf
            }

            $result.Action | Should -Be 'Simulated'
            $result.FirewallRule | Should -Be 'Simulated'
            $result.UserStatus | Should -Be 'Simulated'
            $result.TokenFilterPolicy | Should -Be 'Simulated'

            Should -Invoke Enable-TargetSetupPSRemoting -Times 0 -Exactly
            Should -Invoke New-TargetSetupFirewallRule -Times 0 -Exactly
            Should -Invoke Set-TargetSetupTokenFilterPolicy -Times 0 -Exactly
            Should -Invoke New-TargetSetupLocalUser -Times 0 -Exactly
            Should -Invoke Set-TargetSetupLocalUserPassword -Times 0 -Exactly
            Should -Invoke Add-TargetSetupLocalGroupMember -Times 0 -Exactly
            Should -Invoke Restart-TargetSetupWinRMService -Times 0 -Exactly
        }

        It 'executa -Undo removendo apenas a regra por padrão, ou conta e TokenFilterPolicy quando solicitados, de forma idempotente' {
            Mock Get-TargetSetupFirewallRule {
                return [PSCustomObject]@{ DisplayName = 'WinRM HTTP (SpoolDoctor - Rede Local)' }
            }
            Mock Get-TargetSetupLocalUser {
                return [PSCustomObject]@{ Name = 'spooldoctor' }
            }
            Mock Get-TargetSetupTokenFilterPolicy {
                return 1
            }

            $undoDefault = & {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Undo -Confirm:$false
            }

            $undoDefault.Action | Should -Be 'Undo'
            $undoDefault.FirewallRule | Should -Be 'Removed'
            $undoDefault.UserStatus | Should -Be 'Unchanged'
            $undoDefault.TokenFilterPolicy | Should -Be 'Unchanged'
            Should -Invoke Remove-TargetSetupFirewallRule -Times 1 -Exactly
            Should -Invoke Remove-TargetSetupLocalUser -Times 0 -Exactly
            Should -Invoke Remove-TargetSetupTokenFilterPolicy -Times 0 -Exactly
            Should -Invoke Restart-TargetSetupWinRMService -Times 0 -Exactly

            $undoFull = & {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Undo -RemoveUser -ResetTokenFilter -Confirm:$false
            }

            $undoFull.Action | Should -Be 'Undo'
            $undoFull.FirewallRule | Should -Be 'Removed'
            $undoFull.UserStatus | Should -Be 'Removed'
            $undoFull.TokenFilterPolicy | Should -Be 'Removed'
            Should -Invoke Remove-TargetSetupFirewallRule -Times 2 -Exactly
            Should -Invoke Remove-TargetSetupLocalUser -Times 1 -Exactly -ParameterFilter {
                $UserName -eq 'spooldoctor'
            }
            Should -Invoke Remove-TargetSetupTokenFilterPolicy -Times 1 -Exactly
            Should -Invoke Restart-TargetSetupWinRMService -Times 1 -Exactly

            Mock Get-TargetSetupFirewallRule { return $null }
            Mock Get-TargetSetupLocalUser { return $null }
            Mock Get-TargetSetupTokenFilterPolicy { return $null }

            $undoIdempotent = & {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetSetup -Undo -RemoveUser -ResetTokenFilter -Confirm:$false
            }

            $undoIdempotent.FirewallRule | Should -Be 'NotFound'
            $undoIdempotent.UserStatus | Should -Be 'NotFound'
            $undoIdempotent.TokenFilterPolicy | Should -Be 'NotFound'
            Should -Invoke Remove-TargetSetupFirewallRule -Times 2 -Exactly
            Should -Invoke Remove-TargetSetupLocalUser -Times 1 -Exactly
            Should -Invoke Remove-TargetSetupTokenFilterPolicy -Times 1 -Exactly
        }
    }

    Context 'Register-SpoolDoctorTarget.ps1' {
        BeforeEach {
            $script:allowPath = Join-Path -Path 'TestDrive:\' -ChildPath ("reg-allowed-{0}.txt" -f [guid]::NewGuid().ToString('N'))
            @(
                '# Allow-list de teste'
                '# Comentário preservado'
                ''
                'PC-ANTIGO-01'
            ) | Set-Content -LiteralPath $script:allowPath -Encoding UTF8

            $script:currentTrustedHosts = 'PC-ANTIGO-01'

            Mock Test-TargetRegisterAdministrator { return $true }
            Mock Get-TargetRegisterWinRMStatus { return 'Running' }
            Mock Start-TargetRegisterWinRMService {}
            Mock Get-TargetRegisterTrustedHostList { return $script:currentTrustedHosts }
            Mock Set-TargetRegisterTrustedHostList {
                param([string]$Value)
                $script:currentTrustedHosts = $Value
            }
            Mock Test-TargetRegisterWSMan {
                return [PSCustomObject]@{ wsmid = 'http://schemas.dmtf.org/wbem/wsman/identity/1/wsmanidentity.xsd' }
            }
        }

        It 'possui sintaxe válida, SupportsShouldProcess, parâmetros esperados e sem Write-Host' {
            Test-Path -LiteralPath $script:registerScriptPath -PathType Leaf | Should -BeTrue

            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:registerScriptPath, [ref]$tokens, [ref]$parseErrors)
            $ast | Should -Not -BeNullOrEmpty
            $parseErrors.Count | Should -Be 0

            $cmdInfo = Get-Command -Name $script:registerScriptPath -ErrorAction Stop
            $cmdInfo.Parameters.Keys | Should -Contain 'ComputerName'
            $cmdInfo.Parameters.Keys | Should -Contain 'PrintServer'
            $cmdInfo.Parameters.Keys | Should -Contain 'AllowedComputersPath'
            $cmdInfo.Parameters.Keys | Should -Contain 'SkipConnectivityTest'
            $cmdInfo.Parameters.Keys | Should -Contain 'Remove'
            $cmdInfo.Parameters.Keys | Should -Contain 'WhatIf'
            $cmdInfo.Parameters.Keys | Should -Contain 'Confirm'

            $commandNames = @(
                $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                    ForEach-Object { $_.GetCommandName() } |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                    Select-Object -Unique
            )
            $commandNames | Should -Not -Contain 'Write-Host'
        }

        It 'recusa execução sem privilégio de Administrador' {
            Mock Test-TargetRegisterAdministrator { return $false }

            {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-FIN-01' -AllowedComputersPath $script:allowPath -Confirm:$false
            } | Should -Throw '*Administrador*'

            Should -Invoke Set-TargetRegisterTrustedHostList -Times 0 -Exactly
            Should -Invoke Test-TargetRegisterWSMan -Times 0 -Exactly
        }

        It 'bloqueia IP literal e nomes inválidos segundo RFC 1123 (<BadTarget>)' -ForEach @(
            @{ BadTarget = '192.168.1.50' }
            @{ BadTarget = '127.0.0.1' }
            @{ BadTarget = 'PC;bad' }
            @{ BadTarget = 'PC 01' }
            @{ BadTarget = '-PC01' }
            @{ BadTarget = 'PC..LOCAL' }
        ) {
            param($BadTarget)

            {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetRegistration -ComputerName $BadTarget -AllowedComputersPath $script:allowPath -Confirm:$false
            } | Should -Throw '*inválido*'

            Should -Invoke Set-TargetRegisterTrustedHostList -Times 0 -Exactly
            Should -Invoke Test-TargetRegisterWSMan -Times 0 -Exactly
        }

        It 'inicia o serviço WinRM local se estiver Stopped e adiciona ao TrustedHosts preservando hosts existentes' {
            Mock Get-TargetRegisterWinRMStatus { return 'Stopped' }
            $script:currentTrustedHosts = 'PC-ANTIGO-01, PC-ANTIGO-02'

            $result = & {
                Set-StrictMode -Version Latest
                Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-NOVO-01' -AllowedComputersPath $script:allowPath -Confirm:$false
            }

            $result.PSObject.TypeNames | Should -Contain 'SpoolDoctor.TargetRegistrationResult'
            $result.ComputerName | Should -Be 'PC-NOVO-01'
            $result.Action | Should -Be 'Register'
            $result.IsPrintServer | Should -BeFalse
            $result.TrustedHostsStatus | Should -Be 'Added'
            $result.AllowListStatus | Should -Be 'Added'
            $result.ConnectivityStatus | Should -Be 'OK'

            Should -Invoke Start-TargetRegisterWinRMService -Times 1 -Exactly
            Should -Invoke Set-TargetRegisterTrustedHostList -Times 1 -Exactly
            $script:currentTrustedHosts | Should -Be 'PC-ANTIGO-01,PC-ANTIGO-02,PC-NOVO-01'

            $lines = @(Get-Content -LiteralPath $script:allowPath -Encoding UTF8)
            $lines | Should -Contain '# Allow-list de teste'
            $lines | Should -Contain '# Comentário preservado'
            $lines | Should -Contain 'PC-ANTIGO-01'
            $lines | Should -Contain 'PC-NOVO-01'
        }

        It 'mantém idempotência em TrustedHosts (inclusive com *), e adiciona/atualiza |PrintServer em allowed-computers.txt sem duplicar' {
            $script:currentTrustedHosts = 'PC-ANTIGO-01,PC-FIN-01'

            $first = Invoke-SpoolDoctorTargetRegistration -ComputerName 'pc-fin-01' -AllowedComputersPath $script:allowPath -Confirm:$false
            $first.TrustedHostsStatus | Should -Be 'AlreadyPresent'
            $first.AllowListStatus | Should -Be 'Added'
            Should -Invoke Set-TargetRegisterTrustedHostList -Times 0 -Exactly

            # Reexecutar novamente com mesmo flag não duplica nem reescreve
            $second = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-FIN-01' -AllowedComputersPath $script:allowPath -Confirm:$false
            $second.TrustedHostsStatus | Should -Be 'AlreadyPresent'
            $second.AllowListStatus | Should -Be 'AlreadyPresent'

            # Atualizar para -PrintServer altera a linha existente sem duplicar
            $third = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-FIN-01' -PrintServer -AllowedComputersPath $script:allowPath -Confirm:$false
            $third.IsPrintServer | Should -BeTrue
            $third.AllowListStatus | Should -Be 'Updated'
            $linesPrint = @(Get-Content -LiteralPath $script:allowPath -Encoding UTF8)
            @($linesPrint | Where-Object { $_ -match '^PC-FIN-01' }).Count | Should -Be 1
            $linesPrint | Should -Contain 'PC-FIN-01|PrintServer'

            # Reverter -PrintServer atualiza de volta para PC-FIN-01
            $fourth = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-FIN-01' -AllowedComputersPath $script:allowPath -Confirm:$false
            $fourth.IsPrintServer | Should -BeFalse
            $fourth.AllowListStatus | Should -Be 'Updated'
            $linesPlain = @(Get-Content -LiteralPath $script:allowPath -Encoding UTF8)
            @($linesPlain | Where-Object { $_ -match '^PC-FIN-01' }).Count | Should -Be 1
            $linesPlain | Should -Contain 'PC-FIN-01'
            $linesPlain | Should -Not -Contain 'PC-FIN-01|PrintServer'

            # Curinga '*' em TrustedHosts é preservado
            $script:currentTrustedHosts = '*'
            $wildcardResult = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-WILDCARD' -AllowedComputersPath $script:allowPath -Confirm:$false
            $wildcardResult.TrustedHostsStatus | Should -Be 'AlreadyPresent'
            $script:currentTrustedHosts | Should -Be '*'
            Should -Invoke Set-TargetRegisterTrustedHostList -Times 0 -Exactly
        }

        It 'em modo -Remove remove apenas o hostname de TrustedHosts e allowed-computers.txt preservando comentários e demais hosts' {
            $script:currentTrustedHosts = 'PC-ANTIGO-01,PC-FIN-01,PC-OUTRO'
            @(
                '# Allow-list de teste'
                'PC-ANTIGO-01'
                'PC-FIN-01|PrintServer'
                'PC-OUTRO'
            ) | Set-Content -LiteralPath $script:allowPath -Encoding UTF8

            $removed = Invoke-SpoolDoctorTargetRegistration -ComputerName 'pc-fin-01' -AllowedComputersPath $script:allowPath -Remove -Confirm:$false

            $removed.Action | Should -Be 'Remove'
            $removed.TrustedHostsStatus | Should -Be 'Removed'
            $removed.AllowListStatus | Should -Be 'Removed'
            $removed.ConnectivityStatus | Should -Be 'Skipped'
            Should -Invoke Test-TargetRegisterWSMan -Times 0 -Exactly

            $script:currentTrustedHosts | Should -Be 'PC-ANTIGO-01,PC-OUTRO'
            $linesAfter = @(Get-Content -LiteralPath $script:allowPath -Encoding UTF8)
            $linesAfter | Should -Contain '# Allow-list de teste'
            $linesAfter | Should -Contain 'PC-ANTIGO-01'
            $linesAfter | Should -Contain 'PC-OUTRO'
            @($linesAfter | Where-Object { $_ -match 'PC-FIN-01' }).Count | Should -Be 0

            # Segunda execução de -Remove é idempotente
            $removedAgain = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-FIN-01' -AllowedComputersPath $script:allowPath -Remove -Confirm:$false
            $removedAgain.TrustedHostsStatus | Should -Be 'NotFound'
            $removedAgain.AllowListStatus | Should -Be 'NotFound'
        }

        It 'respeita -WhatIf sem alterar TrustedHosts, arquivo ou testar WinRM' {
            $beforeContent = Get-Content -LiteralPath $script:allowPath -Raw -Encoding UTF8

            $sim = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-SIM-01' -PrintServer -AllowedComputersPath $script:allowPath -WhatIf

            $sim.Action | Should -Be 'Simulated'
            $sim.TrustedHostsStatus | Should -Be 'Simulated'
            $sim.AllowListStatus | Should -Be 'Simulated'
            $sim.ConnectivityStatus | Should -Be 'Skipped'
            $script:currentTrustedHosts | Should -Be 'PC-ANTIGO-01'
            (Get-Content -LiteralPath $script:allowPath -Raw -Encoding UTF8) | Should -Be $beforeContent

            Should -Invoke Start-TargetRegisterWinRMService -Times 0 -Exactly
            Should -Invoke Set-TargetRegisterTrustedHostList -Times 0 -Exactly
            Should -Invoke Test-TargetRegisterWSMan -Times 0 -Exactly
        }

        It 'trata falha de Test-WSMan com mensagem amigável sem desfazer o registro e respeita -SkipConnectivityTest' {
            Mock Test-TargetRegisterWSMan { throw 'WinRM connection timed out.' }

            $failedConn = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-OFFLINE-01' -AllowedComputersPath $script:allowPath -Confirm:$false
            $failedConn.Action | Should -Be 'Register'
            $failedConn.TrustedHostsStatus | Should -Be 'Added'
            $failedConn.AllowListStatus | Should -Be 'Added'
            $failedConn.ConnectivityStatus | Should -Be 'Failed'
            $failedConn.ConnectivityMessage | Should -Match 'Setup-SpoolDoctorTarget\.ps1'
            $failedConn.ConnectivityMessage | Should -Match 'WinRM connection timed out\.'

            $skippedConn = Invoke-SpoolDoctorTargetRegistration -ComputerName 'PC-SKIP-01' -AllowedComputersPath $script:allowPath -SkipConnectivityTest -Confirm:$false
            $skippedConn.ConnectivityStatus | Should -Be 'Skipped'
            Should -Invoke Test-TargetRegisterWSMan -Times 1 -Exactly
        }
    }
}
