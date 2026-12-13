#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
.SYNOPSIS
    Offline tests of the MSGraphAPI functions used by the GPO to Intune migration (AD-GPOReport runbook).

.DESCRIPTION
    No tenant is used: Get-MgContext, Invoke-MgGraphRequest and the MSGraphAPI request functions are mocked inside the module scope.
    Covers Import-IntuneGPAnalyticsReport (-GroupPolicyObject, -GroupPolicyObjectId, -ChangedOnly, -WhatIf, pipeline),
    Get-IntuneGPAnalyticsMapping, Export-IntuneSettingTable, Get-IntunePolicy -ADMXDefinition (Administrative templates),
    Invoke-MgGraphRequestSingle (-Filter, -Select, -Expand, -Search, @odata.nextLink) and Invoke-MgGraphRequestBatch (-Hashtable, -ObjectList).

.EXAMPLE
    PS C:\> Invoke-Pester -Path .\Tests\MSGraphAPI.GPOMigration.Tests.ps1 -Output Detailed

.NOTES
    AUTHOR: Marc-Antoine ROBIN
    CREATION: 2026-12-13
    VERSION: 1.0.0
    MODIFICATIONS:
#>

BeforeAll {
    # Silent Write-Log: the module uses it when it exists, instead of its verbose fallback
    function global:Write-Log {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'RemainingArgument', Justification = 'Silent stub of Write-Log')]
        param (
            [Parameter(ValueFromRemainingArguments = $true)]
            $RemainingArgument
        )
    }
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '..\Modules\MSGraphAPI\MSGraphAPI.psd1') -Force -ErrorAction Stop

    function New-GPOReportFile {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper writing in TestDrive')]
        param ([String]$Path, [String]$Id, [String]$Domain, [String]$Name, [String]$ModifiedTime)
        $Xml = @"
<?xml version="1.0" encoding="utf-16"?>
<GPO xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns="http://www.microsoft.com/GroupPolicy/Settings">
  <Identifier>
    <Identifier xmlns="http://www.microsoft.com/GroupPolicy/Types">{$Id}</Identifier>
    <Domain xmlns="http://www.microsoft.com/GroupPolicy/Types">$Domain</Domain>
  </Identifier>
  <Name>$Name</Name>
  <CreatedTime>2020-01-01T00:00:00</CreatedTime>
  <ModifiedTime>$ModifiedTime</ModifiedTime>
  <ReadTime>2026-12-13T08:00:00.1234567Z</ReadTime>
</GPO>
"@
        Set-Content -LiteralPath $Path -Value $Xml -Encoding unicode
        Get-Item -LiteralPath $Path
    }
}

AfterAll {
    Remove-Module -Name MSGraphAPI -Force -ErrorAction Ignore
    Remove-Item -Path 'Function:\Write-Log' -Force -ErrorAction Ignore
}

Describe 'Module' {
    It 'imports with version 1.29.0 and exports the new functions' {
        (Get-Module -Name MSGraphAPI).Version | Should -Be ([Version]'1.29.0')
        foreach ($Name in 'Export-IntuneSettingTable', 'Get-IntuneGPAnalyticsMapping', 'Import-IntuneGPAnalyticsReport') {
            Get-Command -Name $Name -Module MSGraphAPI -ErrorAction Stop | Should -Not -BeNullOrEmpty
        }
    }

    It 'has the full help of <_>' -ForEach 'Export-IntuneSettingTable', 'Get-IntuneGPAnalyticsMapping', 'Import-IntuneGPAnalyticsReport', 'Get-IntunePolicy' {
        $Help = Get-Help -Name $_ -Full
        "$($Help.Synopsis)" | Should -Not -BeNullOrEmpty
        @($Help.Examples.Example).Count | Should -BeGreaterThan 0
        [String]$Notes = $Help.alertSet.alert.Text -join "`n"
        $Notes | Should -Match 'AUTHOR: Marc-Antoine ROBIN'
        $Notes | Should -Match 'CREATION: \d{4}-\d{2}-\d{2}'
        $Notes | Should -Match 'VERSION: \d+\.\d+\.\d+'
        $Notes | Should -Match 'MODIFICATIONS:'
        [String[]]$CommonParameter = [System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
        foreach ($Parameter in (Get-Command -Name $_).Parameters.Keys.Where({ $_ -notin $CommonParameter })) {
            "$(($Help.parameters.parameter | Where-Object -Property name -EQ $Parameter).description.Text)" | Should -Not -BeNullOrEmpty -Because "-$Parameter needs a description"
        }
    }
}

Describe 'Invoke-MgGraphRequestSingle' {
    BeforeAll {
        Mock -ModuleName MSGraphAPI -CommandName Get-MgContext -MockWith { [PSCustomObject]@{ Scopes = @('Sites.ReadWrite.All') } }
    }

    It 'escapes the filter, adds select, expand and follows @odata.nextLink' {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -MockWith {
            if ($Uri -like '*page2*') {
                [PSCustomObject]@{ value = @([PSCustomObject]@{ id = '3' }) }
            }
            else {
                [PSCustomObject]@{ value = @([PSCustomObject]@{ id = '1' }, [PSCustomObject]@{ id = '2' }); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/sites/s1/lists?page2' }
            }
        }
        $Result = Invoke-MgGraphRequestSingle -Resource 'sites/s1/lists' -Filter ("displayName eq '{0}'" -f "O'Brien list".Replace("'", "''")) -Select 'id' -Expand 'fields($select=A,B)'
        $Result.id | Should -Be @('1', '2', '3')
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -Times 2 -Exactly
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -Times 1 -Exactly -ParameterFilter {
            ($Uri -like '*$select=id*') -and ($Uri -like '*$expand=fields($select=A,B)*') -and ($Uri -like '*$filter=displayName+eq+%27O%27%27Brien+list%27*')
        }
    }

    It 'escapes the values of a hashtable filter' {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -MockWith { [PSCustomObject]@{ value = @() } }
        $null = Invoke-MgGraphRequestSingle -Resource 'groups' -Filter @{ displayName = "O'Brien" }
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -Times 1 -Exactly -ParameterFilter { $Uri -like '*$filter=displayName+eq+%27O%27%27Brien%27*' }
    }

    It 'adds $search' {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -MockWith { [PSCustomObject]@{ value = @([PSCustomObject]@{ name = 'GPO'; id = 's1' }) } }
        (Invoke-MgGraphRequestSingle -Resource 'sites' -Search 'GPO' -Select Name, id).id | Should -Be 's1'
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -Times 1 -Exactly -ParameterFilter { $Uri -like '*/sites?$select=Name,id&$search="GPO"' }
    }

    It 'returns the value of a POST answer (createMigrationReport)' {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -MockWith { [PSCustomObject]@{ '@odata.context' = 'x'; value = 'report-1' } }
        Invoke-MgGraphRequestSingle -APIVersion beta -Method POST -Resource 'deviceManagement/groupPolicyMigrationReports/createMigrationReport' -Body '{}' | Should -Be 'report-1'
    }
}

Describe 'Invoke-MgGraphRequestBatch' {
    BeforeAll {
        Mock -ModuleName MSGraphAPI -CommandName Get-MgContext -MockWith { [PSCustomObject]@{ Scopes = @('Sites.ReadWrite.All') } }
        Mock -ModuleName MSGraphAPI -CommandName Write-Progress -MockWith {}
    }

    It 'sends the -Hashtable requests with their body and headers, and returns the failed items with -DoNotLogErrors' {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -MockWith {
            $Request = ($Body | ConvertFrom-Json).requests
            [PSCustomObject]@{
                responses = @(foreach ($Item in $Request) {
                        if ($Item.id -eq '1') { [PSCustomObject]@{ id = '1'; status = 404; body = [PSCustomObject]@{ error = [PSCustomObject]@{ code = 'itemNotFound'; message = 'Item not found' } } } }
                        else { [PSCustomObject]@{ id = $Item.id; status = 201; body = [PSCustomObject]@{ id = 'new' } } }
                    })
            }
        }
        [HashTable[]]$BatchRequest = @(
            @{ id = '0'; method = 'POST'; url = 'sites/s1/lists/l1/items'; body = @{ fields = @{ Title = 'x' } }; headers = @{ 'Content-Type' = 'application/json' } }
            @{ id = '1'; method = 'PATCH'; url = 'sites/s1/lists/l1/items/9/fields'; body = @{ Obsolete = $true }; headers = @{ 'Content-Type' = 'application/json' } }
        )
        $Response = Invoke-MgGraphRequestBatch -Hashtable $BatchRequest -MaxRetry 6 -DoNotLogErrors
        ($Response | Where-Object -Property id -EQ '0').status | Should -Be 201
        ($Response | Where-Object -Property id -EQ '1').body.error.message | Should -Be 'Item not found'
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -Times 1 -Exactly -ParameterFilter {
            $Sent = ($Body | ConvertFrom-Json).requests
            ($Uri -eq 'https://graph.microsoft.com/v1.0/$batch') -and ($Sent.Count -eq 2) -and
            (($Sent | Where-Object -Property id -EQ '1').url -eq '/sites/s1/lists/l1/items/9/fields') -and
            (($Sent | Where-Object -Property id -EQ '1').body.Obsolete -eq $true)
        }
    }

    It 'builds the -ObjectList urls with -Select and -Expand' {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -MockWith {
            [PSCustomObject]@{ responses = @(foreach ($Item in ($Body | ConvertFrom-Json).requests) { [PSCustomObject]@{ id = $Item.id; status = 200; body = [PSCustomObject]@{ id = $Item.id } } }) }
        }
        $Response = Invoke-MgGraphRequestBatch -APIVersion beta -Resource 'deviceManagement/groupPolicyCategories' -ObjectList ([String[]]('cat1', 'cat2')) -Select 'displayName', 'definitions' -Expand 'definitions($select=categoryPath,classType)' -DoNotLogErrors
        $Response.id | Sort-Object | Should -Be @('cat1', 'cat2')
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequest -Times 1 -Exactly -ParameterFilter {
            (($Body | ConvertFrom-Json).requests.url -contains '/deviceManagement/groupPolicyCategories/cat1?$select=displayName,definitions&$expand=definitions($select=categoryPath,classType)')
        }
    }
}

Describe 'Export-IntuneSettingTable' {
    BeforeEach {
        $Destination = Join-Path -Path $TestDrive -ChildPath ([Guid]::NewGuid().Guid)
    }

    It 'writes one row per setting and per assignment' {
        $Policy = [PSCustomObject]@{
            id = 'p1'; Name = 'Baseline'; Type = 'Administrative template'; platforms = 'Windows'; resource = 'groupPolicyConfigurations'; targeted = $true
            settings    = @(
                [PSCustomObject]@{ DefinitionId = 'def1'; Type = 'admxBacked'; SettingPath = 'Windows Components\X'; scope = 'Device'; Name = 'Server name'; Enabled = $true; Value = 'srv01'; ValueText = ''; RegistryKey = 'HKLM\Software\Policies\X'; RegistryName = 'Server'; ADMX = 'x.admx'; PolicyId = 'TurnOffX' }
                [PSCustomObject]@{ DefinitionId = 'def2'; Type = 'admxBacked'; Name = 'List'; Enabled = $true; Value = @('a', 'b') }
                [PSCustomObject]@{ DefinitionId = 'def3'; Type = 'choice'; Name = 'Object'; Enabled = $true; Value = [PSCustomObject]@{ k = 1 } }
            )
            assignments = @([PSCustomObject]@{ Action = 'Include'; TargetType = 'Group'; Target = 'G1'; TargetId = 'g1'; FilterType = 'none'; Filter = ''; MemberCount = 3 })
        }
        $File = $Policy | Export-IntuneSettingTable -Destination $Destination
        $File.Name | Should -Be @('IntuneSettings.csv', 'IntuneAssignments.csv')
        $Setting = Import-Csv -LiteralPath (Join-Path -Path $Destination -ChildPath 'IntuneSettings.csv')
        $Setting.Count | Should -Be 3
        $Setting[0].SettingRowId | Should -Be 'p1|0'
        $Setting[0].RegistryKey | Should -Be 'HKLM\Software\Policies\X'
        $Setting[0].ADMXPolicyId | Should -Be 'TurnOffX'
        $Setting[0].IsTargeted | Should -Be 'True'
        $Setting[1].Value | Should -Be "a`nb"
        $Setting[2].Value | Should -Be '{"k":1}'
        $Assignment = Import-Csv -LiteralPath (Join-Path -Path $Destination -ChildPath 'IntuneAssignments.csv')
        $Assignment.MemberCount | Should -Be '3'
    }

    It 'writes the header of an empty table' {
        $null = [PSCustomObject]@{ id = 'p1'; Name = 'Empty'; settings = @(); assignments = @() } | Export-IntuneSettingTable -Destination $Destination
        (Get-Content -LiteralPath (Join-Path -Path $Destination -ChildPath 'IntuneAssignments.csv') -TotalCount 1) | Should -Be '"PolicyId","PolicyName","Action","TargetType","Target","TargetId","FilterType","Filter","MemberCount"'
        (Get-Content -LiteralPath (Join-Path -Path $Destination -ChildPath 'IntuneSettings.csv') -TotalCount 1) | Should -BeLike '"PolicyId","PolicyName",*"SettingUri","InfoUrl"'
    }
}

Describe 'Get-IntuneGPAnalyticsMapping' {
    BeforeAll {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -MockWith {
            [PSCustomObject]@{ id = 'r1'; groupPolicyObjectId = 'gpa1'; displayName = 'GPO A'; ouDistinguishedName = 'DC=contoso,DC=com'; migrationReadiness = 'partial' }
            [PSCustomObject]@{ id = 'r2'; groupPolicyObjectId = 'gpa2'; displayName = 'GPO B'; ouDistinguishedName = 'DC=Fabrikam,DC=local'; migrationReadiness = 'complete' }
            [PSCustomObject]@{ id = 'r3'; groupPolicyObjectId = 'gpa3'; displayName = 'GPO C'; ouDistinguishedName = 'DC=contoso,DC=com'; migrationReadiness = 'none' }
        }
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestBatch -MockWith {
            foreach ($Request in $Hashtable) {
                if ($Request.url -like "*('r3')*") {
                    [PSCustomObject]@{ id = $Request.id; status = 403; body = [PSCustomObject]@{ error = [PSCustomObject]@{ message = 'Forbidden' } } }
                    continue
                }
                [PSCustomObject]@{
                    id = $Request.id; status = 200
                    body = [PSCustomObject]@{ groupPolicySettingMappings = @(
                            [PSCustomObject]@{ id = 'm1'; childIdList = @('m2', 'm3'); settingName = 'Setting1'; isMdmSupported = $true; intuneSettingDefinitionId = 'device_vendor_msft_x'; intuneSettingUriList = @('./Device/A', './Device/B') }
                        )
                    }
                }
            }
        }
    }

    It 'returns one row per mapping with the domain of the report' {
        $Row = Get-IntuneGPAnalyticsMapping -Name 'GPO A', 'GPO B'
        $Row.Count | Should -Be 2
        ($Row | Where-Object -Property GPOName -EQ 'GPO B').Domain | Should -Be 'fabrikam.local'
        $Row[0].ChildIdList | Should -Be 'm2;m3'
        $Row[0].IntuneSettingUriList | Should -Be './Device/A;./Device/B'
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestBatch -Times 1 -Exactly -ParameterFilter {
            ($Hashtable.Count -eq 2) -and ($Hashtable[0].url -eq "deviceManagement/groupPolicyMigrationReports('r1')?`$select=id&`$expand=groupPolicySettingMappings")
        }
    }

    It 'filters on the domain and reports the failed reports' {
        $Row = Get-IntuneGPAnalyticsMapping -Domain 'CONTOSO.com' -ErrorAction SilentlyContinue -ErrorVariable 'MappingError'
        $Row.GPOName | Should -Be 'GPO A'
        $MappingError.Count | Should -Be 1
        "$($MappingError[0])" | Should -BeLike '*GPO C*Forbidden*'
    }
}

Describe 'Import-IntuneGPAnalyticsReport' {
    BeforeAll {
        $Folder = Join-Path -Path $TestDrive -ChildPath 'contoso.com'
        $null = New-Item -Path $Folder -ItemType Directory
        $FileA = New-GPOReportFile -Path (Join-Path -Path $Folder -ChildPath 'A.xml') -Id '11111111-1111-1111-1111-111111111111' -Domain 'Contoso.com' -Name 'GPO A' -ModifiedTime '2026-12-01T10:00:00'
        # Same GPO id as A in the same domain, another name (duplicated GPO ids exist in production)
        $FileA2 = New-GPOReportFile -Path (Join-Path -Path $Folder -ChildPath 'A2.xml') -Id '11111111-1111-1111-1111-111111111111' -Domain 'contoso.com' -Name 'GPO A copy' -ModifiedTime '2026-12-02T10:00:00'
        $FileB = New-GPOReportFile -Path (Join-Path -Path $Folder -ChildPath 'B.xml') -Id '22222222-2222-2222-2222-222222222222' -Domain 'contoso.com' -Name 'GPO B' -ModifiedTime '2026-12-05T08:00:00'
        $FileC = New-GPOReportFile -Path (Join-Path -Path $Folder -ChildPath 'C.xml') -Id '33333333-3333-3333-3333-333333333333' -Domain 'contoso.com' -Name 'GPO C' -ModifiedTime '2026-12-06T08:00:00'
        $FileBad = Join-Path -Path $Folder -ChildPath 'Bad.xml'
        Set-Content -LiteralPath $FileBad -Value '<root />'
        # Rows of <domain>-GPOList.csv as the runbook selects them (DomainName, id, displayName)
        [PSObject[]]$GPOInScope = @(
            [PSCustomObject]@{ DomainName = 'contoso.com'; id = '{11111111-1111-1111-1111-111111111111}'; displayName = 'GPO A' }
            [PSCustomObject]@{ DomainName = 'contoso.com'; id = '22222222-2222-2222-2222-222222222222'; displayName = 'GPO B' }
            [PSCustomObject]@{ DomainName = 'contoso.com'; id = '33333333-3333-3333-3333-333333333333'; displayName = 'GPO C' }
        )
    }

    BeforeEach {
        # Existing reports: A unchanged (same modification time, DateTime as Invoke-MgGraphRequest returns it), B older (string)
        $Script:ExistingA = [DateTime]::SpecifyKind([DateTime]'2026-12-01T10:00:00', [System.DateTimeKind]::Utc)
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -MockWith {
            switch ($Method) {
                'POST' { 'new-report-id' }
                'DELETE' { }
                default {
                    [PSCustomObject]@{ id = 'ra'; displayName = 'GPO A'; ouDistinguishedName = 'DC=contoso,DC=com'; groupPolicyLastModifiedDateTime = $Script:ExistingA }
                    [PSCustomObject]@{ id = 'rb'; displayName = 'GPO B'; ouDistinguishedName = 'DC=contoso,DC=com'; groupPolicyLastModifiedDateTime = '2026-11-01T00:00:00Z' }
                }
            }
        }
    }

    It '-ChangedOnly -WhatIf: returns what the real run would do (To upload, To replace, Unchanged) and nothing is written' {
        $Result = Get-ChildItem -LiteralPath $Folder -Filter '*.xml' -File | Where-Object -Property Name -NE 'Bad.xml' | Import-IntuneGPAnalyticsReport -GroupPolicyObject $GPOInScope -ChangedOnly -WhatIf
        $Result.Count | Should -Be 3
        $Result.GPOName | Should -Not -Contain 'GPO A copy'
        ($Result | Where-Object -Property GPOName -EQ 'GPO A').Action | Should -Be 'Unchanged'
        ($Result | Where-Object -Property GPOName -EQ 'GPO A').ReportId | Should -Be 'ra'
        ($Result | Where-Object -Property GPOName -EQ 'GPO B').Action | Should -Be 'To replace'
        ($Result | Where-Object -Property GPOName -EQ 'GPO B').ReportId | Should -Be 'rb'
        ($Result | Where-Object -Property GPOName -EQ 'GPO C').Action | Should -Be 'To upload'
        ($Result | Where-Object -Property GPOName -EQ 'GPO C').ReportId | Should -Be ''
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 1 -Exactly
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 0 -Exactly -ParameterFilter { $Method -in 'POST', 'DELETE' }
    }

    It '-ChangedOnly: unchanged, replaced and uploaded; the duplicated GPO id with another name is skipped' {
        $Result = Get-ChildItem -LiteralPath $Folder -Filter '*.xml' -File | Where-Object -Property Name -NE 'Bad.xml' | Import-IntuneGPAnalyticsReport -GroupPolicyObject $GPOInScope -ChangedOnly
        $Result.Count | Should -Be 3
        $Result.GPOName | Should -Not -Contain 'GPO A copy'
        ($Result | Where-Object -Property GPOName -EQ 'GPO A').Action | Should -Be 'Unchanged'
        ($Result | Where-Object -Property GPOName -EQ 'GPO B').Action | Should -Be 'Replaced'
        ($Result | Where-Object -Property GPOName -EQ 'GPO B').ReportId | Should -Be 'new-report-id'
        ($Result | Where-Object -Property GPOName -EQ 'GPO C').Action | Should -Be 'Uploaded'
        ($Result | Where-Object -Property GPOName -EQ 'GPO C').OuDistinguishedName | Should -Be 'DC=contoso,DC=com'
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 1 -Exactly -ParameterFilter { ($Method -eq 'DELETE') -and ($Resource -eq "deviceManagement/groupPolicyMigrationReports('rb')") }
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 2 -Exactly -ParameterFilter { $Method -eq 'POST' }
        $FileCBase64 = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($FileC.FullName))
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 1 -Exactly -ParameterFilter {
            if ($Method -ne 'POST') { return $false }
            $Sent = $Body | ConvertFrom-Json
            ($APIVersion -eq 'beta') -and ($Resource -eq 'deviceManagement/groupPolicyMigrationReports/createMigrationReport') -and
            ($Sent.groupPolicyObjectFile.content -eq $FileCBase64) -and ($Sent.groupPolicyObjectFile.roleScopeTagIds -contains '0')
        }
    }

    It '-ChangedOnly: a local DateTime of the same instant is unchanged' {
        $Script:ExistingA = ([DateTime]::SpecifyKind([DateTime]'2026-12-01T10:00:00', [System.DateTimeKind]::Utc)).ToLocalTime()
        $Result = Import-IntuneGPAnalyticsReport -Path $FileA.FullName -ChangedOnly -WhatIf
        $Result.Action | Should -Be 'Unchanged'
    }

    It 'without -ChangedOnly or -Replace: every report is uploaded, the existing reports are not read' {
        $Result = Import-IntuneGPAnalyticsReport -Path $FileA.FullName, $FileB.FullName
        $Result.Action | Should -Be @('Uploaded', 'Uploaded')
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 0 -Exactly -ParameterFilter { $Method -eq 'GET' }
    }

    It '-GroupPolicyObjectId keeps every GPO with that id' {
        $Result = Import-IntuneGPAnalyticsReport -Path $FileA.FullName, $FileA2.FullName, $FileB.FullName -GroupPolicyObjectId '{11111111-1111-1111-1111-111111111111}' -WhatIf -Replace
        # WhatIf: both GPOs of that id are returned (A has a report to replace, A2 has none), B is skipped, nothing is written
        $Result.GPOName | Should -Be @('GPO A', 'GPO A copy')
        $Result.Action | Should -Be @('To replace', 'To upload')
        $Result[0].ReportId | Should -Be 'ra'
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 0 -Exactly -ParameterFilter { $Method -in 'POST', 'DELETE' }
        $Verbose = Import-IntuneGPAnalyticsReport -Path $FileA.FullName, $FileA2.FullName, $FileB.FullName -GroupPolicyObjectId '11111111-1111-1111-1111-111111111111' -WhatIf -Verbose 4>&1
        ($Verbose | Where-Object { "$_" -like '*Skipping*' }).Count | Should -Be 1
    }

    It 'an empty -GroupPolicyObject uploads nothing' {
        Import-IntuneGPAnalyticsReport -Path $FileA.FullName -GroupPolicyObject @() | Should -BeNullOrEmpty
        Should -Invoke -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -Times 0 -Exactly
    }

    It 'refuses -GroupPolicyObject and -GroupPolicyObjectId together, and rows without DisplayName' {
        { Import-IntuneGPAnalyticsReport -Path $FileA.FullName -GroupPolicyObject $GPOInScope -GroupPolicyObjectId '11111111-1111-1111-1111-111111111111' } | Should -Throw '*not both*'
        { Import-IntuneGPAnalyticsReport -Path $FileA.FullName -GroupPolicyObject ([PSCustomObject]@{ DomainName = 'contoso.com'; Id = '11111111-1111-1111-1111-111111111111' }) } | Should -Throw '*DisplayName*'
    }

    It 'reports a file that is not a GPO report and goes on' {
        $Result = Import-IntuneGPAnalyticsReport -Path $FileBad, $FileC.FullName -ErrorAction SilentlyContinue -ErrorVariable 'ImportError'
        $Result.GPOName | Should -Be 'GPO C'
        # -ErrorVariable also gets the errors caught inside the function: count only the reported ones
        $Reported = $ImportError | Where-Object -Property FullyQualifiedErrorId -Like '*,Import-IntuneGPAnalyticsReport'
        @($Reported).Count | Should -Be 1
        "$($Reported)" | Should -BeLike '*Bad.xml*not a GPO xml report*'
    }

    It 'returns Failed when the upload fails' {
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -ParameterFilter { $Method -eq 'POST' } -MockWith { throw 'Request failed after 3 retries' }
        $Result = Import-IntuneGPAnalyticsReport -Path $FileC.FullName -ErrorAction SilentlyContinue -ErrorVariable 'ImportError'
        $Result.Action | Should -Be 'Failed'
        @($ImportError | Where-Object -Property FullyQualifiedErrorId -Like '*,Import-IntuneGPAnalyticsReport').Count | Should -Be 1
    }
}

Describe 'Get-IntunePolicy -ADMXDefinition' {
    BeforeAll {
        Mock -ModuleName MSGraphAPI -CommandName Get-MgContext -MockWith { [PSCustomObject]@{ Scopes = @('DeviceManagementManagedDevices.Read.All', 'DeviceManagementConfiguration.Read.All') } }
        Mock -ModuleName MSGraphAPI -CommandName Start-Sleep -MockWith {}
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestSingle -MockWith {
            switch ($Resource) {
                'deviceManagement/groupPolicyConfigurations' { [PSCustomObject]@{ id = 'adm1' } }
                'users/$count' { 10 }
            }
        }
        $Context = 'https://graph.microsoft.com/beta/$metadata#deviceManagement/groupPolicyConfigurations(''adm1'')/definitionValues(''{0}'')/presentationValues'
        Mock -ModuleName MSGraphAPI -CommandName Invoke-MgGraphRequestBatch -MockWith {
            if ($null -ne $ObjectList) { return }
            if ($Hashtable[0].id -eq 'adm1_dv1') {
                # Presentation values of dv1 only (a single presentation value, not fetched before 1.29.0)
                [PSCustomObject]@{
                    id = 'adm1_dv1'; status = 200
                    body = [PSCustomObject]@{ value = @(
                            [PSCustomObject]@{ '@odata.type' = '#microsoft.graph.groupPolicyPresentationValueText'; value = 'srv01'; presentation = [PSCustomObject]@{ '@odata.type' = '#microsoft.graph.groupPolicyPresentationTextBox'; label = 'Server name:' } }
                        )
                    }
                }
                return
            }
            [PSCustomObject]@{ id = 'ADMX_policy_adm1'; status = 200; body = [PSCustomObject]@{ '@odata.context' = 'https://graph.microsoft.com/beta/$metadata#deviceManagement/groupPolicyConfigurations/$entity'; id = 'adm1'; displayName = 'Baseline'; roleScopeTagIds = @('0') } }
            [PSCustomObject]@{
                id = 'ADMX_settings_adm1'; status = 200
                body = [PSCustomObject]@{ value = @(
                        [PSCustomObject]@{ id = 'dv1'; enabled = $true; 'presentationValues@odata.context' = ($Context -f 'dv1'); definition = [PSCustomObject]@{ id = 'def1'; displayName = 'Configure X'; classType = 'machine'; categoryPath = '\Windows Components\X'; groupPolicyCategoryId = 'cat1'; policyType = 'admxIngested' } }
                        [PSCustomObject]@{ id = 'dv2'; enabled = $false; definition = [PSCustomObject]@{ id = 'def2'; displayName = 'Turn off Y'; classType = 'user'; categoryPath = '\Windows Components\X'; groupPolicyCategoryId = 'cat1'; policyType = 'admxBacked' } }
                    )
                }
            }
        }
        [PSObject[]]$ADMXDefinition = @(
            [PSCustomObject]@{ Type = 'policy'; ADMX = 'x.admx'; Name = 'ConfigureX'; ParentCategory = 'Windows Components\X'; DisplayName = 'Configure X'; Class = 'Computer'; RegistryKey = 'HKLM\Software\Policies\X'; ValueName = 'Enabled' }
            [PSCustomObject]@{ Type = 'textBox'; ADMX = 'x.admx'; Name = 'ConfigureX'; Label = 'Server name'; RegistryKey = 'HKLM\Software\Policies\X'; ValueName = 'Server' }
            [PSCustomObject]@{ Type = 'policy'; ADMX = 'x.admx'; Name = 'TurnOffY_Machine'; ParentCategory = 'Windows Components\X'; DisplayName = 'Turn off Y'; Class = 'Computer'; RegistryKey = 'HKLM\Software\Policies\Y'; ValueName = 'Off' }
            [PSCustomObject]@{ Type = 'policy'; ADMX = 'x.admx'; Name = 'TurnOffY_User'; ParentCategory = 'Windows Components\X'; DisplayName = 'Turn off Y'; Class = 'User'; RegistryKey = 'HKCU\Software\Policies\Y'; ValueName = 'Off' }
        )
    }

    It 'fills the registry key, admx and definition id of the Administrative templates settings' {
        $Policy = Get-IntunePolicy -Platform Windows -ADMXDefinition $ADMXDefinition
        $Policy.Name | Should -Be 'Baseline'
        $Policy.resource | Should -Be 'groupPolicyConfigurations'
        $Setting = $Policy.settings
        $Setting.Count | Should -Be 2
        $Text = $Setting | Where-Object -Property Name -EQ 'Server name:'
        $Text.Value | Should -Be 'srv01'
        $Text.DefinitionId | Should -Be 'def1'
        $Text.RegistryKey | Should -Be 'HKLM\Software\Policies\X'
        $Text.RegistryName | Should -Be 'Server'
        $Text.ADMX | Should -Be 'x.admx'
        $Text.PolicyId | Should -Be 'ConfigureX'
        # User class wins for a user setting
        $UserSetting = $Setting | Where-Object -Property DefinitionId -EQ 'def2'
        $UserSetting.RegistryKey | Should -Be 'HKCU\Software\Policies\Y'
        $UserSetting.PolicyId | Should -Be 'TurnOffY_User'
    }

    It 'gives the columns Export-IntuneSettingTable reads' {
        $Destination = Join-Path -Path $TestDrive -ChildPath 'Intune'
        $null = Get-IntunePolicy -Platform Windows -ADMXDefinition $ADMXDefinition | Export-IntuneSettingTable -Destination $Destination
        $Row = Import-Csv -LiteralPath (Join-Path -Path $Destination -ChildPath 'IntuneSettings.csv') | Where-Object -Property DefinitionId -EQ 'def1'
        $Row.PolicyType | Should -Be 'Administrative template'
        $Row.Platform | Should -Be 'Windows'
        $Row.IsTargeted | Should -Be 'N/A'
        $Row.SettingPath | Should -Be 'Windows Components\X'
        $Row.RegistryName | Should -Be 'Server'
        $Row.ADMXPolicyId | Should -Be 'ConfigureX'
    }
}
