# Offline Pester 5 tests. No network and no tenant.
# Invoke-GraphRestMethod is the real wrapper. Invoke-RestMethod is mocked, including gettenantcreditbalance().
$ErrorActionPreference = 'Stop'

BeforeAll {
. (Join-Path $PSScriptRoot '../Installation/Services/WorkIQService.ps1')
. (Join-Path $PSScriptRoot '../Installation/Services/LicensingService.ps1')

$script:graphBaseUrl = 'https://graph.invalid/v1.0'
$script:headers = @{ Authorization = 'Bearer offline-test' }
$script:logs = @()
$script:restCalls = @()

function Write-InstallLogAction {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('Info', 'Success', 'Warning', 'Error')][string]$Level = 'Info'
    )
    $script:logs += [PSCustomObject]@{ Message = $Message; Level = $Level }
}

function Invoke-RestMethod {
    param(
        $Uri,
        $Headers,
        $Method = 'Get',
        $ContentType,
        $Body,
        $InFile,
        $MaximumRetryCount,
        $RetryIntervalSec
    )
    $script:restCalls += [string]$Uri
    if ($Uri -like '*/copilot/costmanagement/gettenantcreditbalance()*') {
        if ($script:creditCallThrows) { throw 'beta gettenantcreditbalance() failed' }
        return $script:creditBalance
    }
    if ($Uri -like '*/copilot/costmanagement/spendingPolicies*') {
        return @{ value = @() }
    }
    if ($Uri -eq "$script:graphBaseUrl/subscribedSkus" -and $Method -eq 'Get') {
        return @{ value = @($script:fakeSkus) }
    }
    if ($Uri.StartsWith("$script:graphBaseUrl/users?") -and $Method -eq 'Get') {
        if ($Uri -notmatch "userPrincipalName eq '([^']+)'") { throw "Unexpected user query: $Uri" }
        $upn = $Matches[1]
        return @{ value = @($script:fakeUsers.Values | Where-Object { $_.userPrincipalName -eq $upn }) }
    }
    if ($Uri -match ('^' + [regex]::Escape($script:graphBaseUrl) + '/users/([^/?]+)(.*)$')) {
        $userId = $Matches[1]
        $suffix = $Matches[2]
        $user = $script:fakeUsers[$userId]
        if (-not $user) { throw "Unknown test user: $userId" }
        if ($Method -eq 'Get' -and $suffix.StartsWith('?')) {
            if ($script:assignmentPosted -and ($script:hideAssignments -or $script:staleReads -gt 0)) {
                if ($script:staleReads -gt 0) { $script:staleReads-- }
                return @{ assignedLicenses = @() }
            }
            return $user
        }
        if ($Method -eq 'Post' -and $suffix -eq '/assignLicense') {
            $payload = $Body | ConvertFrom-Json
            $script:requests += $payload
            $ids = @($payload.addLicenses | ForEach-Object { $_.skuId })
            foreach ($id in $ids) {
                $sku = $script:fakeSkus | Where-Object { $_.skuId -eq $id } | Select-Object -First 1
                if (-not $sku -or $sku.capabilityStatus -ne 'Enabled' -or $sku.consumedUnits -ge $sku.prepaidUnits.enabled) {
                    throw "SKU unavailable: $id"
                }
                $sku.consumedUnits++
                $user.assignedLicenses += [PSCustomObject]@{ skuId = $id; disabledPlans = @() }
            }
            $script:assignmentPosted = $true
            return @{}
        }
    }
    throw "Unexpected offline Graph request: $Method $Uri"
}

function Reset-LicenseState {
    $script:settings = Get-Content (Join-Path $PSScriptRoot '../Configuration/settings.json') -Raw | ConvertFrom-Json
    $script:settings.Users = @()
    $script:config = @{ Settings = @{ InstallDemoUsers = $true; InstallDynamicsContent = $false; TenantPrefix = 'demo' } }
    $script:fakeSkus = @()
    $script:fakeUsers = @{}
    $script:requests = @()
    $script:logs = @()
    $script:restCalls = @()
    $script:staleReads = 0
    $script:hideAssignments = $false
    $script:assignmentPosted = $false
    $script:creditCallThrows = $false
    $script:creditBalance = $null
    $script:copilotLicenseRequirementNoticeWritten = $false
}

function Add-TestSku($Name, $Id, $Enabled = 5, $Consumed = 0, $Status = 'Enabled') {
    $script:fakeSkus += [PSCustomObject]@{
        skuPartNumber = $Name; skuId = $Id; capabilityStatus = $Status
        prepaidUnits = [PSCustomObject]@{ enabled = $Enabled }; consumedUnits = $Consumed
    }
}

function Add-TestUser($Id, [string[]]$SkuIds = @()) {
    $user = [PSCustomObject]@{
        id = $Id; userPrincipalName = "$Id@demo.invalid"; usageLocation = 'IT'
        assignedLicenses = @($SkuIds | ForEach-Object { [PSCustomObject]@{ skuId = $_; disabledPlans = @() } })
    }
    $script:fakeUsers[$Id] = $user
    $script:settings.Users += [PSCustomObject]@{ Email = $user.userPrincipalName; UsageLocation = 'IT' }
}

function Get-AssignedSkuIds {
    @($script:requests | ForEach-Object { $_.addLicenses } | ForEach-Object { $_.skuId } | Sort-Object)
}

function Get-LogMessages {
    @($script:logs | ForEach-Object { $_.Message })
}

function Set-NoCreditBalance {
    $script:creditCallThrows = $false
    $script:creditBalance = [PSCustomObject]@{
        billingMethodBalances = @(
            [PSCustomObject]@{ billingMethod = 'prepaidCredits'; purchasedQuantity = 0; consumedQuantity = 0 }
        )
    }
}

function Set-PaygCreditBalance {
    $script:creditCallThrows = $false
    $script:creditBalance = [PSCustomObject]@{
        billingMethodBalances = @(
            [PSCustomObject]@{ billingMethod = 'prepaidCredits'; purchasedQuantity = 0; consumedQuantity = 0 },
            [PSCustomObject]@{ billingMethod = 'payAsYouGo'; purchasedQuantity = 0; consumedQuantity = 2 }
        )
    }
}

$script:copilotOptOutNotice = 'Copilot license requirement disabled by config; Copilot seats will not be checked or assigned.'
$script:creditContinueWarning = 'Copilot credit pre-check failed (or could not run); continuing because RequireCopilotCredits=false.'
}

Describe 'Copilot license requirement' {
    BeforeEach { Reset-LicenseState }

    It 'fails closed when the key is omitted and only Office is available' {
        $script:settings.Licenses.Office = @('SPE_E5')
        $script:settings.Licenses.Copilot = @('Microsoft_365_Copilot')
        Add-TestSku 'SPE_E5' 'e5'
        Add-TestUser 'new-user'
        (Test-License-PreRequisites -Settings $script:settings) | Should -BeFalse
        (Get-LogMessages) -join ' ' | Should -Match 'Missing categories: Copilot'
        $thrown = $null
        try { Set-LicenseForUser -UserId 'new-user' } catch { $thrown = $_.Exception.Message }
        $thrown | Should -Match 'Missing categories: Copilot'
        $script:requests.Count | Should -Be 0
        (Get-LogMessages) | Should -Not -Contain $script:copilotOptOutNotice
    }

    It 'keeps the requirement on when the config value is the string false' {
        $parsed = '{"Settings":{"RequireCopilotLicense":"false"}}' | ConvertFrom-Json
        # "false" -eq $false in PowerShell, so the raw comparison would turn the requirement off.
        ($parsed.Settings.RequireCopilotLicense -ne $false) | Should -BeFalse
        (Test-ConfigRequirementEnabled $parsed.Settings.RequireCopilotLicense) | Should -BeTrue
        (Test-ConfigRequirementEnabled $null) | Should -BeTrue
        (Test-ConfigRequirementEnabled $false) | Should -BeFalse
        $script:config.Settings.RequireCopilotLicense = 'false'
        $script:settings.Licenses.Office = @('SPE_E5')
        $script:settings.Licenses.Copilot = @('Microsoft_365_Copilot')
        Add-TestSku 'SPE_E5' 'e5'
        Add-TestUser 'new-user'
        (Test-License-PreRequisites -Settings $script:settings) | Should -BeFalse
        (Get-LogMessages) -join ' ' | Should -Match 'Missing categories: Copilot'
    }

    It 'passes and assigns only SPE_E5 when the requirement is false' {
        $script:config.Settings.RequireCopilotLicense = $false
        $script:settings.Licenses.Office = @('SPE_E5')
        $script:settings.Licenses.Copilot = @('Microsoft_365_Copilot')
        Add-TestSku 'SPE_E5' 'e5'
        Add-TestUser 'new-user'
        (Test-License-PreRequisites -Settings $script:settings) | Should -BeTrue
        Set-LicenseForUser -UserId 'new-user'
        (Get-AssignedSkuIds) | Should -Be @('e5')
        @($script:logs | Where-Object Message -eq $script:copilotOptOutNotice).Count | Should -Be 1
    }

    It 'does not assign a free Copilot seat when the requirement is false' {
        $script:config.Settings.RequireCopilotLicense = $false
        $script:settings.Licenses.Office = @('SPE_E5')
        $script:settings.Licenses.Copilot = @('Microsoft_365_Copilot')
        Add-TestSku 'SPE_E5' 'e5'
        Add-TestSku 'Microsoft_365_Copilot' 'copilot'
        Add-TestUser 'new-user'
        (Test-License-PreRequisites -Settings $script:settings) | Should -BeTrue
        Set-LicenseForUser -UserId 'new-user'
        (Get-AssignedSkuIds) | Should -Be @('e5')
    }

    It 'accepts DEVELOPERPACK_E5 alone and counts Teams as covered' {
        $office = @((Get-Content (Join-Path $PSScriptRoot '../Configuration/settings.json') -Raw | ConvertFrom-Json).Licenses.Office)
        $office | Should -Contain 'DEVELOPERPACK_E5'
        Test-NoTeamsSku -SkuPartNumber 'DEVELOPERPACK_E5' | Should -BeFalse
        $script:config.Settings.RequireCopilotLicense = $false
        $script:settings.Licenses.Office = @('DEVELOPERPACK_E5')
        $script:settings.Licenses.Copilot = @('Microsoft_365_Copilot')
        Add-TestSku 'DEVELOPERPACK_E5' 'devpack'
        Add-TestUser 'new-user'
        (Test-License-PreRequisites -Settings $script:settings) | Should -BeTrue
        Set-LicenseForUser -UserId 'new-user'
        (Get-AssignedSkuIds) | Should -Be @('devpack')
        $coverage = Get-LicenseCoverage -Settings $script:settings -AvailableSkus $script:fakeSkus -AssignedSkuIds @('devpack') -RequireCopilot $false
        $coverage.HasTeams | Should -BeTrue
        $coverage.HasOffice | Should -BeTrue
        @($coverage.MissingCategories).Count | Should -Be 0
    }

    It 'still fails on Office when Copilot is not required and no Office SKU exists' {
        $script:config.Settings.RequireCopilotLicense = $false
        $script:settings.Licenses.Office = @('SPE_E5')
        $script:settings.Licenses.Copilot = @('Microsoft_365_Copilot')
        Add-TestSku 'Microsoft_365_Copilot' 'copilot'
        Add-TestUser 'new-user'
        (Test-License-PreRequisites -Settings $script:settings) | Should -BeFalse
        (Get-LogMessages) -join ' ' | Should -Match 'Missing categories: Office'
        (Get-LogMessages) -join ' ' | Should -Not -Match 'Missing categories: Office, Copilot'
        $thrown = $null
        try { Set-LicenseForUser -UserId 'new-user' } catch { $thrown = $_.Exception.Message }
        $thrown | Should -Match 'Missing categories: Office'
        $thrown | Should -Not -Match 'Copilot'
        $script:requests.Count | Should -Be 0
    }

    It 'still assigns E7 once when the Copilot requirement is left at its default' {
        $script:settings.Licenses.Office = @('MICROSOFT_365_E7')
        $script:settings.Licenses.Copilot = @('MICROSOFT_365_E7')
        Add-TestSku 'MICROSOFT_365_E7' 'e7' 1
        Add-TestUser 'new-user'
        Set-LicenseForUser -UserId 'new-user'
        $script:requests.Count | Should -Be 1
        (Get-AssignedSkuIds) | Should -Be @('e7')
        (Get-LogMessages) | Should -Not -Contain $script:copilotOptOutNotice
    }

    It 'logs the Copilot opt-out once for several users' {
        $script:config.Settings.RequireCopilotLicense = $false
        $script:settings.Licenses.Office = @('SPE_E5')
        Add-TestSku 'SPE_E5' 'e5' 2
        Add-TestUser 'first-user'
        Add-TestUser 'second-user'
        (Test-License-PreRequisites -Settings $script:settings) | Should -BeTrue
        Set-LicenseForUser -UserId 'first-user'
        Set-LicenseForUser -UserId 'second-user'
        @($script:logs | Where-Object Message -eq $script:copilotOptOutNotice).Count | Should -Be 1
    }
}

Describe 'Copilot credit gate' {
    BeforeEach {
        Reset-LicenseState
        (Get-Command Invoke-RestMethod).CommandType | Should -Be 'Function'
    }

    It 'stops when the key is omitted and the tenant has no credits and no pay-as-you-go' {
        $parsed = '{"Settings":{}}' | ConvertFrom-Json
        $requireCredits = $parsed.Settings.RequireCopilotCredits -ne $false
        $requireCredits | Should -BeTrue
        Set-NoCreditBalance
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$true -RequireCopilotCredits:$requireCredits
        $gate.CopilotCreditsAvailable | Should -BeFalse
        $gate.StopRun | Should -BeTrue
        $gate.CreditsAllowSiteProvisioning | Should -BeFalse
        $gate.ContinueAfterCreditFailure | Should -BeFalse
        @($script:restCalls | Where-Object { $_ -like '*gettenantcreditbalance()*' }).Count | Should -Be 1
        @($script:logs | Where-Object Level -eq 'Error').Count | Should -BeGreaterThan 0
        (Get-LogMessages) | Should -Not -Contain $script:creditContinueWarning
        $site = Get-CopilotCreditGateDecision -RequireCopilotCredits:$requireCredits -CopilotCreditsAvailable $gate.CopilotCreditsAvailable
        $site.CreditsAllowSiteProvisioning | Should -BeFalse
    }

    It 'continues and warns when the requirement is false and there are no credits' {
        Set-NoCreditBalance
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$true -RequireCopilotCredits:$false
        $gate.StopRun | Should -BeFalse
        $gate.CreditsAllowSiteProvisioning | Should -BeTrue
        $gate.ContinueAfterCreditFailure | Should -BeTrue
        (Get-LogMessages) | Should -Contain $script:creditContinueWarning
        @($script:logs | Where-Object { $_.Level -eq 'Warning' -and $_.Message -like 'No Copilot credits*' }).Count | Should -Be 1
        @($script:logs | Where-Object Level -eq 'Error').Count | Should -Be 0
        @($script:restCalls | Where-Object { $_ -like '*gettenantcreditbalance()*' }).Count | Should -Be 1
        $site = Get-CopilotCreditGateDecision -PreRequisitesMet:$true -RequireCopilotCredits:$false -CopilotCreditsAvailable $gate.CopilotCreditsAvailable
        $site.StopRun | Should -BeFalse
        $site.CreditsAllowSiteProvisioning | Should -BeTrue
    }

    It 'continues when the requirement is false and pay-as-you-go is listed' {
        Set-PaygCreditBalance
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$true -RequireCopilotCredits:$false
        $gate.CopilotCreditsAvailable | Should -BeTrue
        $gate.StopRun | Should -BeFalse
        $gate.CreditsAllowSiteProvisioning | Should -BeTrue
        $gate.ContinueAfterCreditFailure | Should -BeFalse
        (Get-LogMessages) | Should -Not -Contain $script:creditContinueWarning
        (Get-LogMessages) -join ' ' | Should -Match 'pay-as-you-go billing is enabled'
    }

    It 'continues when the requirement is true and pay-as-you-go is listed' {
        Set-PaygCreditBalance
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$true -RequireCopilotCredits:$true
        $gate.CopilotCreditsAvailable | Should -BeTrue
        $gate.StopRun | Should -BeFalse
        $gate.CreditsAllowSiteProvisioning | Should -BeTrue
        (Get-LogMessages) | Should -Not -Contain $script:creditContinueWarning
        @($script:logs | Where-Object Level -eq 'Error').Count | Should -Be 0
    }

    It 'continues with the warning when the requirement is false and the beta call throws' {
        $script:creditCallThrows = $true
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$true -RequireCopilotCredits:$false
        $gate.CopilotCreditsAvailable | Should -BeFalse
        $gate.StopRun | Should -BeFalse
        $gate.CreditsAllowSiteProvisioning | Should -BeTrue
        (Get-LogMessages) | Should -Contain $script:creditContinueWarning
        @($script:logs | Where-Object { $_.Level -eq 'Warning' -and $_.Message -like 'Failed to check Copilot credit balance*' }).Count | Should -Be 1
        @($script:logs | Where-Object Level -eq 'Error').Count | Should -Be 0
        @($script:restCalls | Where-Object { $_ -like '*gettenantcreditbalance()*' }).Count | Should -Be 1
        $site = Get-CopilotCreditGateDecision -RequireCopilotCredits:$false -CopilotCreditsAvailable $false
        $site.CreditsAllowSiteProvisioning | Should -BeTrue
        $site.StopRun | Should -BeFalse
    }

    It 'still stops when the beta call throws and the requirement is on' {
        $script:creditCallThrows = $true
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$true -RequireCopilotCredits:$true
        $gate.StopRun | Should -BeTrue
        $gate.CreditsAllowSiteProvisioning | Should -BeFalse
        @($script:logs | Where-Object { $_.Level -eq 'Error' -and $_.Message -like 'Failed to check Copilot credit balance*' }).Count | Should -Be 1
        (Get-LogMessages) | Should -Not -Contain $script:creditContinueWarning
    }

    It 'keeps a failed license check blocking even when credits are not required' {
        $decision = Get-CopilotCreditGateDecision -PreRequisitesMet:$false -RequireCopilotCredits:$false -CopilotCreditsAvailable $false
        $decision.StopRun | Should -BeTrue
        $decision.CreditsAllowSiteProvisioning | Should -BeTrue
    }

    It 'does not log the continuing warning when license prerequisites already failed' {
        Set-NoCreditBalance
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$false -RequireCopilotCredits:$false
        $gate.StopRun | Should -BeTrue
        (Get-LogMessages) | Should -Not -Contain $script:creditContinueWarning
    }

    It 'treats the string false as credits still required' {
        $parsed = '{"Settings":{"RequireCopilotCredits":"false"}}' | ConvertFrom-Json
        (Test-ConfigRequirementEnabled $parsed.Settings.RequireCopilotCredits) | Should -BeTrue
        $disabled = '{"Settings":{"RequireCopilotCredits":false}}' | ConvertFrom-Json
        (Test-ConfigRequirementEnabled $disabled.Settings.RequireCopilotCredits) | Should -BeFalse
        Set-NoCreditBalance
        $gate = Invoke-CopilotCreditPreCheck -PreRequisitesMet:$true -RequireCopilotCredits:(Test-ConfigRequirementEnabled $parsed.Settings.RequireCopilotCredits)
        $gate.StopRun | Should -BeTrue
        (Get-LogMessages) | Should -Not -Contain $script:creditContinueWarning
    }
}

Describe 'Installer fail-safe' {
    It 'wires both switches through the shared helpers' {
        $installer = Get-Content (Join-Path $PSScriptRoot '../InstallWorkIQStarterPack.ps1') -Raw
        $licensing = Get-Content (Join-Path $PSScriptRoot '../Installation/Services/LicensingService.ps1') -Raw
        $installer | Should -Match '\$requireCopilotCredits = Test-ConfigRequirementEnabled \$config\.Settings\.RequireCopilotCredits'
        $installer | Should -Match 'Test-ConfigRequirementEnabled \$config\.Settings\.RequireCopilotLicense'
        $installer | Should -Match 'Read-YesNo ''Require a Microsoft 365 Copilot license for each user\?'' -Default \$true'
        $installer | Should -Match 'Get-CopilotCreditGateDecision'
        $installer | Should -Match 'Invoke-CopilotCreditPreCheck'
        $installer | Should -Match 'Connect-WorkIQGraph .* -RequireCopilotCredits:\$requireCopilotCredits'
        $installer | Should -Not -Match '\$copilotCreditsAvailable -eq \$true'
        $installer | Should -Not -Match '\[bool\]\s*\$config\.Settings\.RequireCopilot'
        $licensing | Should -Match 'function Test-ConfigRequirementEnabled'
        $licensing | Should -Match 'Test-ConfigRequirementEnabled \$config\.Settings\.RequireCopilotLicense'
        $licensing | Should -Not -Match '\[bool\]\s*\$config\.Settings\.RequireCopilotLicense'
        $config = Get-Content (Join-Path $PSScriptRoot '../Configuration/config.json') -Raw | ConvertFrom-Json
        $config.Settings.RequireCopilotLicense | Should -BeTrue
        $config.Settings.RequireCopilotCredits | Should -BeTrue
    }
}

Describe 'Graph token Copilot cost scopes' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Installation/Services/AppRegService.ps1')
        function Get-PnPAccessToken {
            param($Scopes)
            $script:requestedScopes += ,@($Scopes)
            return 'header.payload.sig'
        }
        function ConvertFrom-AccessToken {
            param([string]$Token)
            [PSCustomObject]@{ scp = $script:fakeScp }
        }
        function Start-Sleep { param($Seconds) $script:tokenSleeps++ }
    }

    BeforeEach {
        $script:tokenSleeps = 0
        $script:requestedScopes = @()
    }

    It 'fails and names Copilot cost scopes when they are required and missing' {
        $script:fakeScp = (@($WorkIQGraphDelegatePermissions | Where-Object { $_ -notlike 'CopilotCostManagement*' }) -join ' ')
        $err = $null
        try { Get-WorkIQGraphAccessToken -RequireCopilotCredits:$true } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -Match 'CopilotCostManagement\.Read\.All'
        $err | Should -Match 'CopilotCostManagement-Policy\.Read\.All'
        $script:tokenSleeps | Should -Be 11
    }

    It 'accepts the same token when Copilot credits are not required' {
        $script:fakeScp = (@($WorkIQGraphDelegatePermissions | Where-Object { $_ -notlike 'CopilotCostManagement*' }) -join ' ')
        Get-WorkIQGraphAccessToken -RequireCopilotCredits:$false | Should -Be 'header.payload.sig'
        $script:tokenSleeps | Should -Be 0
    }

    It 'does not list Copilot cost scopes when another scope is missing and credits are not required' {
        $script:fakeScp = (@($WorkIQGraphDelegatePermissions | Where-Object { $_ -ne 'Group.ReadWrite.All' -and $_ -notlike 'CopilotCostManagement*' }) -join ' ')
        $err = $null
        try { Get-WorkIQGraphAccessToken -RequireCopilotCredits:$false } catch { $err = $_.Exception.Message }
        $err | Should -Match 'Group\.ReadWrite\.All'
        $err | Should -Not -Match 'CopilotCostManagement'
    }
}
