<#PSScriptInfo
.VERSION 2026.12
.GUID 967badac-d807-4f5d-af39-fe8807bf70c8
.AUTHOR Chad Cox
    https://blogs.technet.microsoft.com/chadcox/
    https://github.com/chadmcox
.COMPANYNAME
.COPYRIGHT This Sample Code is provided for the purpose of illustration only and is not
intended to be used in a production environment.  THIS SAMPLE CODE AND ANY
RELATED INFORMATION ARE PROVIDED "AS IS" WITHOUT WARRANTY OF ANY KIND, EITHER
EXPRESSED OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE IMPLIED WARRANTIES OF
MERCHANTABILITY AND/OR FITNESS FOR A PARTICULAR PURPOSE.  We grant You a
nonexclusive, royalty-free right to use and modify the Sample Code and to
reproduce and distribute the object code form of the Sample Code, provided
that You agree: (i) to not use Our name, logo, or trademarks to market Your
software product in which the Sample Code is embedded; (ii) to include a valid
copyright notice on Your software product in which the Sample Code is embedded;
and (iii) to indemnify, hold harmless, and defend Us and Our suppliers from and
against any claims or lawsuits, including attorneys` fees, that arise or result
from the use or distribution of the Sample Code..
.description
Read-only check of the Entra ID organizational data that Viva Insights reads by default.
url: Organizational data in Viva Insights - https://learn.microsoft.com/viva/insights/advanced/admin/org-data-overview
#>
<#
.SYNOPSIS
Check whether Entra ID user data (manager, department, mail) is ready for Viva Insights and the Copilot Dashboard.
.DESCRIPTION
Reports manager coverage, stale or missing managers, reporting loops, hierarchy roots, department quality,
mail gaps and manager team sizes. Writes a console scorecard and CSV files.
The results apply only when Viva Insights sources organizational data from Entra ID. If org data was uploaded
(Microsoft 365 admin center or Viva Insights .csv), check that upload instead.
Uses the Microsoft Graph beta endpoint, which Microsoft does not support for production use.
.PARAMETER TopLeaderUpn
UPN of the top leader(s). They are allowed to have no manager.
.PARAMETER ScopeGroupId
Limit measured users to the transitive members of this group.
.PARAMETER ServicePlanName
Service plan that marks a user as measured. Default is the Viva Insights plan, which is also in Copilot licenses.
.PARAMETER AnyLicense
Count any licensed user as measured and skip the service plan lookup (no LicenseAssignment.Read.All needed).
.PARAMETER MinTeamSize
Minimum team size from Viva Insights Manager settings (lowest allowed is 5).
.PARAMETER MinGroupSize
Minimum group size for department reporting. The Copilot Dashboard default is 10.
.NOTES
Module: Microsoft.Graph.Authentication
Graph scopes (delegated): User.Read.All
                          LicenseAssignment.Read.All (not needed with -AnyLicense)
                          GroupMember.ReadBasic.All (only with -ScopeGroupId; hidden-membership groups also need Member.Read.Hidden)
Entra role: Directory Readers
.EXAMPLE
.\Test-VivaOrgDataReadiness.ps1 -TopLeaderUpn "<CEO UPN>" -Environment Global
.EXAMPLE
.\Test-VivaOrgDataReadiness.ps1 -TopLeaderUpn "<CEO UPN>" -ScopeGroupId "<group object ID>" -MinTeamSize 10
#>
#Requires -Modules Microsoft.Graph.Authentication

param(
    [string[]]$TopLeaderUpn = @(),
    [string]$ScopeGroupId,
    [string]$ServicePlanName = "WORKPLACE_ANALYTICS_INSIGHTS_USER",
    [switch]$AnyLicense,
    [ValidateRange(5, 10000)][int]$MinTeamSize = 5,
    [ValidateRange(5, 10000)][int]$MinGroupSize = 10,
    [ValidateSet("Global", "USGov", "USGovDoD")][string]$Environment,
    [string]$OutputFolder = (Join-Path (Get-Location) ("VivaOrgDataReport_{0:yyyyMMdd_HHmmss}" -f (Get-Date))),
    [switch]$SkipConnect
)

$ErrorActionPreference = "Stop"

$coverageTarget = 0.95   # ManagerId validity threshold
$lowQuality = 0.30       # below this an attribute is low quality

function Select-Cloud {
    if ($Environment) { return $Environment }
    Get-MgEnvironment | Where-Object Name -in "Global", "USGov", "USGovDoD" |
        Format-Table Name, GraphEndpoint | Out-Host
    $answer = Read-Host "Cloud name (Enter = Global; GCC uses Global)"
    if ($answer) { $answer } else { "Global" }
}

function Get-GraphCollection {
    param([Parameter(Mandatory, ValueFromPipeline)][string]$Uri)
    process {
        $next = $Uri
        do {
            $page = Invoke-MgGraphRequest -Method GET -Uri $next -OutputType PSObject
            $page.value
            $next = $page.'@odata.nextLink'
        } while ($next)
    }
}

function Select-User {
    param([Parameter(ValueFromPipeline)]$User)
    process {
        $enabledMember = $User.accountEnabled -and $User.userType -ne "Guest"
        $hasPlan = if ($AnyLicense) { @($User.assignedLicenses).Count -gt 0 }
                   else { [bool]($User.assignedPlans | Where-Object { $_.servicePlanId -eq $planId -and $_.capabilityStatus -eq "Enabled" }) }
        $inScope = -not $ScopeGroupId -or $scopeIds.ContainsKey($User.id)

        $User | Select-Object id, userPrincipalName, displayName, department, mail, jobTitle, accountEnabled, userType,
            @{ n = "Synced"; e = { [bool]$_.onPremisesSyncEnabled } },
            @{ n = "ManagerId"; e = { $_.manager.id } },
            @{ n = "ManagerType"; e = { $_.manager.'@odata.type' } },
            @{ n = "Employee"; e = { [bool]$enabledMember } },
            @{ n = "HasPlan"; e = { [bool]$hasPlan } },
            @{ n = "Measured"; e = { [bool]($enabledMember -and $hasPlan -and $inScope) } }
    }
}

# Walks up each manager chain once. Root is the top user's id, LOOP or BROKEN.
function Resolve-Chain {
    param([Parameter(ValueFromPipeline)]$User)
    process {
        $path = [ordered]@{}
        $current = $User.id
        while ($current -and $byId.ContainsKey($current) -and -not $rootOf.ContainsKey($current) -and -not $path.Contains($current)) {
            $path[$current] = $true
            $current = $byId[$current].ManagerId
        }
        $keys = @($path.Keys)
        $end = if (-not $current) { $keys[-1] }
               elseif ($rootOf.ContainsKey($current)) { $rootOf[$current] }
               elseif ($path.Contains($current)) {
                   $keys[[array]::IndexOf($keys, $current)..($keys.Count - 1)] | ForEach-Object { $inLoop[$_] = $true }
                   "LOOP"
               }
               else { "BROKEN" }
        $keys | ForEach-Object { $rootOf[$_] = $end }
    }
}

# Adds each employee to the team of every manager above them.
function Add-TeamCount {
    param([Parameter(ValueFromPipeline)]$User)
    process {
        if ($inLoop[$User.id]) { return }
        if ($User.ManagerId -and $byId.ContainsKey($User.ManagerId)) { $directs[$User.ManagerId]++ }
        $current = $User.id
        while ($current -and $byId.ContainsKey($current) -and -not $inLoop[$current]) {
            $teamTotal[$current]++
            if ($User.Measured) { $teamMeasured[$current]++ }
            # the chain stops counting above a disabled or guest manager
            if ($current -ne $User.id -and -not $byId[$current].Employee) { break }
            $current = $byId[$current].ManagerId
        }
    }
}

function New-Issue {
    param($User, [string]$Severity, [string]$Check, [string]$Detail, [string]$Fix)
    $User | Select-Object @{ n = "Severity"; e = { $Severity } },
        @{ n = "Check"; e = { $Check } },
        userPrincipalName, displayName, department,
        @{ n = "ManagerUpn"; e = { if ($_.ManagerId) { if ($byId.ContainsKey($_.ManagerId)) { $byId[$_.ManagerId].userPrincipalName } else { $_.ManagerId } } } },
        @{ n = "SyncedFromOnPrem"; e = { $_.Synced } },
        @{ n = "Detail"; e = { $Detail } },
        @{ n = "SuggestedFix"; e = { $Fix } }
}

function Get-UserIssue {
    param([Parameter(ValueFromPipeline)]$User)
    process {
        $isTop = $TopLeaderUpn -contains $User.userPrincipalName
        $where = if ($User.Synced) { "Fix in on-premises Active Directory, then sync." } else { "Fix in Entra ID." }
        $manager = if ($User.ManagerId -and $byId.ContainsKey($User.ManagerId)) { $byId[$User.ManagerId] }

        if (-not $User.ManagerId) {
            if (-not $isTop) { New-Issue $User High "Missing manager" "No manager set." "Set the manager. $where" }
        }
        elseif ($User.ManagerId -eq $User.id) {
            New-Issue $User High "Self as manager" "User is their own manager." "Set the correct manager. $where"
        }
        elseif (-not $manager) {
            New-Issue $User High "Manager not a user" "Manager is $($User.ManagerType), not a user in this tenant." "Point to an active user. $where"
        }
        elseif (-not $manager.accountEnabled) {
            New-Issue $User High "Disabled manager" "Manager account is disabled." "Reassign to an active manager. $where"
        }
        elseif ($manager.userType -eq "Guest") {
            New-Issue $User Medium "Guest manager" "Manager is a guest account." "Use the manager's member account. $where"
        }

        if ($isTop -and $User.ManagerId) { New-Issue $User Low "Top leader has a manager" "Designated top leader has a manager." "Confirm this is intended." }

        if ($User.ManagerId -ne $User.id) {
            if ($inLoop[$User.id]) { New-Issue $User High "Reporting loop" "User is in a circular manager chain." "Correct one manager in the loop. $where" }
            elseif ($rootOf[$User.id] -eq "LOOP") { New-Issue $User Medium "Chain leads into loop" "A manager above this user is in a loop." "Fix the loop higher up." }
        }
        if ($rootOf[$User.id] -eq "BROKEN") { New-Issue $User Medium "Broken chain" "The chain ends at a manager that is not a user." "Fix that manager." }

        if ([string]::IsNullOrWhiteSpace($User.department)) {
            New-Issue $User Medium "Missing department" "Organization will be blank." "Populate Department. $where"
        }
        elseif ($User.department -ne $User.department.Trim()) {
            New-Issue $User Low "Department whitespace" "Leading or trailing spaces create a separate value." "Trim Department. $where"
        }

        if ([string]::IsNullOrWhiteSpace($User.mail)) {
            New-Issue $User Medium "No mail address" "Domain and TimeZone come from the mailbox." "Confirm an Exchange Online mailbox."
        }
        elseif ($User.mail -ne $User.userPrincipalName) {
            New-Issue $User Info "UPN differs from mail" "Mail is $($User.mail)." "No action for Entra sourcing. Check matching if you upload a .csv."
        }
    }
}

function Write-Check {
    param([string]$Status, [string]$Name, [string]$Detail)
    $color = @{ PASS = "Green"; WARN = "Yellow"; FAIL = "Red"; INFO = "Cyan" }[$Status]
    Write-Host "[$Status] " -ForegroundColor $color -NoNewline
    Write-Host "${Name}: $Detail"
}

# ---------- Connect ----------
if ($SkipConnect) { $Environment = (Get-MgContext).Environment }
else { $Environment = Select-Cloud }
$graph = (Get-MgEnvironment -Name $Environment).GraphEndpoint

if (-not $SkipConnect) {
    $scopes = @(
        "User.Read.All"
        if (-not $AnyLicense) { "LicenseAssignment.Read.All" }
        if ($ScopeGroupId) { "GroupMember.ReadBasic.All" }
    )
    Connect-MgGraph -Environment $Environment -Scopes $scopes -NoWelcome
}
$context = Get-MgContext

# ---------- Read ----------
if (-not $AnyLicense) {
    $planId = "$graph/beta/subscribedSkus" | Get-GraphCollection | ForEach-Object servicePlans |
        Where-Object servicePlanName -eq $ServicePlanName | Select-Object -ExpandProperty servicePlanId -First 1
    if (-not $planId) { throw "Service plan '$ServicePlanName' isn't in any subscription. Check -ServicePlanName or use -AnyLicense." }
}

$scopeIds = @{}
if ($ScopeGroupId) {
    "$graph/beta/groups/$ScopeGroupId/transitiveMembers?`$select=id&`$top=999" |
        Get-GraphCollection | ForEach-Object { $scopeIds[$_.id] = $true }
}

Write-Host "Reading users and managers..." -ForegroundColor Cyan
$select = "id,userPrincipalName,displayName,accountEnabled,userType,department,mail,jobTitle,assignedLicenses,assignedPlans,onPremisesSyncEnabled"
$users = @("$graph/beta/users?`$select=$select&`$expand=manager(`$select=id)&`$top=999" | Get-GraphCollection | Select-User)

$byId = @{}
$users | ForEach-Object { $byId[$_.id] = $_ }
$employees = @($users | Where-Object Employee)
$measured = @($employees | Where-Object Measured)
if (-not $measured) { throw "No measured users found. Check the service plan and -ScopeGroupId." }

$TopLeaderUpn | Where-Object { $users.userPrincipalName -notcontains $_ } |
    ForEach-Object { Write-Check WARN "Top leader" "'$_' wasn't found. Check the UPN." }

# ---------- Analyze ----------
$rootOf = @{}; $inLoop = @{}
$employees | Resolve-Chain

$directs = @{}; $teamTotal = @{}; $teamMeasured = @{}
$employees | Add-TeamCount

$issues = @($measured | Get-UserIssue)

$roots = @($measured | ForEach-Object { $rootOf[$_.id] } | Where-Object { $_ -ne "LOOP" -and $_ -ne "BROKEN" } |
    Group-Object -NoElement | Sort-Object Count -Descending |
    Select-Object @{ n = "RootUserPrincipalName"; e = { $byId[$_.Name].userPrincipalName } },
        @{ n = "RootDisplayName"; e = { $byId[$_.Name].displayName } },
        @{ n = "RootJobTitle"; e = { $byId[$_.Name].jobTitle } },
        @{ n = "MeasuredUsersInTree"; e = { $_.Count } },
        @{ n = "ShareOfMeasured"; e = { [math]::Round($_.Count / $measured.Count, 4) } },
        @{ n = "AtLeast4PercentTree"; e = { ($_.Count / $measured.Count) -ge 0.04 } },
        @{ n = "IsDesignatedTopLeader"; e = { $TopLeaderUpn -contains $byId[$_.Name].userPrincipalName } })

# -CaseSensitive so "Sales" and "sales" stay separate and show up as variants
$departments = @($measured | Where-Object { -not [string]::IsNullOrWhiteSpace($_.department) } |
    Group-Object department -CaseSensitive -NoElement | Sort-Object Count -Descending |
    Select-Object @{ n = "Department"; e = { $_.Name } }, @{ n = "MeasuredUsers"; e = { $_.Count } },
        @{ n = "BelowMinGroupSize"; e = { $_.Count -lt $MinGroupSize } })

$variants = @($departments | Group-Object { ($_.Department.Trim() -replace "\s+", " ").ToLowerInvariant() } |
    Where-Object Count -gt 1 |
    Select-Object @{ n = "NormalizedValue"; e = { $_.Name } },
        @{ n = "Variants"; e = { ($_.Group | ForEach-Object { "'$($_.Department)' ($($_.MeasuredUsers))" }) -join "; " } })

# A team counts only measured (licensed) people here, which is stricter than the Manager settings count.
$managers = @($directs.Keys | Where-Object { $byId[$_].accountEnabled } |
    Select-Object @{ n = "ManagerUserPrincipalName"; e = { $byId[$_].userPrincipalName } },
        @{ n = "ManagerDisplayName"; e = { $byId[$_].displayName } },
        @{ n = "DirectReports"; e = { $directs[$_] } },
        @{ n = "TeamSizeIncludingManager"; e = { [int]$teamTotal[$_] } },
        @{ n = "MeasuredTeamSize"; e = { [int]$teamMeasured[$_] } },
        @{ n = "MeetsMinTeamSize"; e = { [int]$teamMeasured[$_] -ge $MinTeamSize } },
        @{ n = "ManagerIsMeasured"; e = { $byId[$_].Measured } } |
    Sort-Object TeamSizeIncludingManager -Descending)

# ---------- Scorecard ----------
$needManager = @($measured | Where-Object { $TopLeaderUpn -notcontains $_.userPrincipalName })
$populated = @($needManager | Where-Object ManagerId).Count
$valid = @($needManager | Where-Object { $_.ManagerId -and $_.ManagerId -ne $_.id -and $byId.ContainsKey($_.ManagerId) -and $byId[$_.ManagerId].accountEnabled }).Count
$managerCoverage = if ($needManager) { $valid / $needManager.Count } else { 0 }
$populatedCoverage = if ($needManager) { $populated / $needManager.Count } else { 0 }
$departmentCoverage = @($measured | Where-Object { -not [string]::IsNullOrWhiteSpace($_.department) }).Count / $measured.Count
$withMail = @($measured | Where-Object { -not [string]::IsNullOrWhiteSpace($_.mail) }).Count
$missing = @($issues | Where-Object Check -eq "Missing manager").Count
$stale = @($issues | Where-Object Check -in "Self as manager", "Manager not a user", "Disabled manager", "Guest manager").Count
$loops = @($issues | Where-Object Check -eq "Reporting loop").Count
$otherRoots = @($roots | Where-Object { -not $_.IsDesignatedTopLeader }).Count
$eligible = @($managers | Where-Object { $_.MeetsMinTeamSize -and $_.ManagerIsMeasured }).Count
$planHolders = @($users | Where-Object HasPlan).Count

Write-Host "`n===== Viva Insights org data readiness (Entra ID source) =====" -ForegroundColor Cyan
Write-Check INFO "Population" "$($employees.Count) enabled members; $($measured.Count) measured"
if (-not $AnyLicense) {
    Write-Check $(if ($planHolders -ge 50) { "PASS" } else { "WARN" }) "Licenses" "$planHolders users have the plan (50 needed for Copilot Dashboard and advanced analysis)"
}
Write-Check $(if ($managerCoverage -ge $coverageTarget) { "PASS" } else { "FAIL" }) "ManagerId coverage" ("{0:P1} valid and active; {1:P1} populated; target {2:P0}" -f $managerCoverage, $populatedCoverage, $coverageTarget)
Write-Check $(if ($missing) { "WARN" } else { "PASS" }) "Missing managers" $missing
Write-Check $(if ($stale) { "FAIL" } else { "PASS" }) "Disabled, guest, self or non-user managers" $stale
Write-Check $(if ($loops) { "FAIL" } else { "PASS" }) "Users inside a reporting loop" $loops
Write-Check $(if (-not $TopLeaderUpn) { "INFO" } elseif ($otherRoots) { "WARN" } else { "PASS" }) "Hierarchy roots" "$($roots.Count) trees; $otherRoots not a designated top leader"
Write-Check $(if ($departmentCoverage -ge $coverageTarget) { "PASS" } elseif ($departmentCoverage -ge $lowQuality) { "WARN" } else { "FAIL" }) "Department coverage" ("{0:P1}; {1} values; {2} under {3} people; {4} case/space variants" -f $departmentCoverage, $departments.Count, @($departments | Where-Object BelowMinGroupSize).Count, $MinGroupSize, $variants.Count)
Write-Check $(if ($withMail -eq $measured.Count) { "PASS" } else { "WARN" }) "Mail address" "$withMail of $($measured.Count)"
Write-Check INFO "Manager eligibility" "$eligible measured managers have at least $MinTeamSize measured people (manager included)"

# ---------- Export ----------
$null = New-Item -ItemType Directory -Path $OutputFolder -Force
$rank = @{ High = 0; Medium = 1; Low = 2; Info = 3 }
$issues | Sort-Object @{ e = { $rank[$_.Severity] } }, Check, userPrincipalName |
    Export-Csv (Join-Path $OutputFolder "UserIssues.csv") -NoTypeInformation -Encoding UTF8
$roots | Export-Csv (Join-Path $OutputFolder "HierarchyRoots.csv") -NoTypeInformation -Encoding UTF8
$departments | Export-Csv (Join-Path $OutputFolder "DepartmentStats.csv") -NoTypeInformation -Encoding UTF8
$variants | Export-Csv (Join-Path $OutputFolder "DepartmentVariants.csv") -NoTypeInformation -Encoding UTF8
$managers | Export-Csv (Join-Path $OutputFolder "ManagerTeamSizes.csv") -NoTypeInformation -Encoding UTF8
$context | Select-Object @{ n = "RunDate"; e = { Get-Date -Format s } }, TenantId,
    @{ n = "EnabledMembers"; e = { $employees.Count } },
    @{ n = "MeasuredUsers"; e = { $measured.Count } },
    @{ n = "ManagerCoverage"; e = { [math]::Round($managerCoverage, 4) } },
    @{ n = "ManagerPopulated"; e = { [math]::Round($populatedCoverage, 4) } },
    @{ n = "MissingManagers"; e = { $missing } },
    @{ n = "StaleManagers"; e = { $stale } },
    @{ n = "UsersInLoops"; e = { $loops } },
    @{ n = "HierarchyRoots"; e = { $roots.Count } },
    @{ n = "DepartmentCoverage"; e = { [math]::Round($departmentCoverage, 4) } },
    @{ n = "UniqueDepartments"; e = { $departments.Count } },
    @{ n = "DepartmentVariants"; e = { $variants.Count } },
    @{ n = "UsersWithMail"; e = { $withMail } },
    @{ n = "ManagersMeetingMinTeam"; e = { $eligible } },
    @{ n = "MinTeamSize"; e = { $MinTeamSize } } |
    Export-Csv (Join-Path $OutputFolder "Summary.csv") -NoTypeInformation -Encoding UTF8

Write-Host "`nReports saved to: $OutputFolder" -ForegroundColor Cyan
