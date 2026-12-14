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
Read-only check that Entra ID manager, department and license data is ready for Agent 365 Business Analytics.
url: Introduction to Agent 365 Business Analytics (Frontier) - https://learn.microsoft.com/microsoft-agent-365/business-analytics/introduction
#>
<#
.SYNOPSIS
Check whether Entra ID data is ready for Agent 365 Business Analytics (Frontier preview).
.DESCRIPTION
Business Analytics gives default access from the manager hierarchy in Entra ID: leaders in the top three layers
get tenant-level access, and managers whose teams meet the minimum team size (10) see their own organization.
Department feeds the Organization attribute. This script reports:
  - Copilot licenses assigned (the app needs at least 50) and whether an Agent 365 subscription exists
  - Manager coverage, missing or stale managers, reporting loops and hierarchy roots
  - Everyone in the top three layers of the largest reporting tree (tenant-level access)
  - Managers whose team meets the minimum team size (access to their own organization)
  - Department coverage, small groups and naming variants
It writes a console scorecard and CSV files. It changes nothing.
The results apply only while Entra ID is the org data source. Org data uploaded through the Microsoft 365 admin
center replaces Entra ID; check that file instead.
Spending policies, billing and consumption-insight settings are also prerequisites; this script can't read them.
Availability in US Government clouds isn't confirmed for Business Analytics.
Uses the Microsoft Graph beta endpoint, which Microsoft does not support for production use.
.PARAMETER TopLeaderUpn
UPN of the top leader(s), who may have no manager. Default: the root of the largest reporting tree.
.PARAMETER CopilotPlanName
Service plan that marks a user as Copilot licensed. Default M365_COPILOT_APPS (in the Microsoft 365 Copilot product).
.PARAMETER SkipLicenseCheck
Skip the Copilot license count (no LicenseAssignment.Read.All needed).
.PARAMETER VivaMinTeamSize
Minimum team size in Viva Insights Manager settings (lowest allowed and default is 5). Teams below it get no manager insights.
.PARAMETER MinTeamSize
Minimum team size for manager access. Business Analytics documents 10; lowest allowed here is 5.
.PARAMETER MinGroupSize
Minimum group size used to flag small departments.
.PARAMETER Environment
Global, USGov or USGovDoD. If empty, the script lists the clouds and asks.
.NOTES
Module: Microsoft.Graph.Authentication
Graph scopes (delegated): User.Read.All
                          LicenseAssignment.Read.All (not needed with -SkipLicenseCheck)
Entra role: Directory Readers
API pages checked: List users, List manager, List subscribedSkus. The Learn pages returned the v1.0 permission
tables; the beta scopes are assumed to match.
.EXAMPLE
.\Test-VivaOrgDataReadiness.ps1 -Environment Global
.EXAMPLE
.\Test-VivaOrgDataReadiness.ps1 -Environment Global -TopLeaderUpn "<CEO UPN>"
#>
#Requires -Modules Microsoft.Graph.Authentication

param(
    [string[]]$TopLeaderUpn = @(),
    [string]$CopilotPlanName = "M365_COPILOT_APPS",
    [switch]$SkipLicenseCheck,
    [ValidateRange(5, 10000)][int]$VivaMinTeamSize = 5,
    [ValidateRange(5, 10000)][int]$MinTeamSize = 10,
    [ValidateRange(5, 10000)][int]$MinGroupSize = 10,
    [ValidateSet("Global", "USGov", "USGovDoD")][string]$Environment,
    [string]$OutputFolder = (Join-Path (Get-Location) ("BusinessAnalyticsReadiness_{0:yyyyMMdd_HHmmss}" -f (Get-Date)))
)

$ErrorActionPreference = "Stop"

$coverageTarget = 0.95      # ManagerId validity threshold in Viva Insights
$lowQuality = 0.30          # below this an attribute is low quality
$minCopilotLicenses = 50    # Business Analytics prerequisite
$topLayers = 3              # leaders in the top three layers get tenant-level access
$flatShare = 0.05           # script heuristic: top layers above this share of users suggests a flat or incomplete hierarchy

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
        # Warning = license in its grace period, still active
        $hasCopilot = [bool]($planId -and ($User.assignedPlans |
            Where-Object { $_.servicePlanId -eq $planId -and $_.capabilityStatus -in "Enabled", "Warning" }))

        $User | Select-Object id, userPrincipalName, displayName, department, mail, jobTitle, accountEnabled, userType,
            @{ n = "Synced"; e = { [bool]$_.onPremisesSyncEnabled } },
            @{ n = "ManagerId"; e = { $_.manager.id } },
            @{ n = "ManagerType"; e = { $_.manager.'@odata.type' } },
            @{ n = "Employee"; e = { [bool]$enabledMember } },
            @{ n = "HasCopilot"; e = { $hasCopilot } }
    }
}

# Walks up each manager chain once. Records the root (top user's id, LOOP or BROKEN) and the level (root = 1).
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
        if (-not $keys) { return }

        $base = $null
        if (-not $current) { $end = $keys[-1]; $base = 0 }
        elseif ($rootOf.ContainsKey($current)) { $end = $rootOf[$current]; $base = $level[$current] }
        elseif ($path.Contains($current)) {
            foreach ($k in $keys[[array]::IndexOf($keys, $current)..($keys.Count - 1)]) { $inLoop[$k] = $true }
            $end = "LOOP"
        }
        else { $end = "BROKEN" }

        [array]::Reverse($keys)   # top of the chain first, so levels count down from the root
        foreach ($k in $keys) {
            $rootOf[$k] = $end
            if ($null -ne $base) { $base++; $level[$k] = $base }
        }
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
            if ($User.HasCopilot) { $teamCopilot[$current]++ }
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
        @{ n = "HasCopilot"; e = { $_.HasCopilot } },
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
            if (-not $isTop) { New-Issue $User High "Missing manager" "No manager set; this user starts a separate reporting tree." "Set the manager. $where" }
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
            elseif ($rootOf[$User.id] -eq "LOOP") { New-Issue $User Medium "Chain leads into loop" "A manager above this user is in a loop or is their own manager." "Fix that manager higher up." }
        }
        if ($rootOf[$User.id] -eq "BROKEN") { New-Issue $User Medium "Broken chain" "The chain ends at a manager that is not a user." "Fix that manager." }

        if ([string]::IsNullOrWhiteSpace($User.department)) {
            New-Issue $User Medium "Missing department" "Organization filter will be blank for this user." "Populate Department. $where"
        }
        elseif ($User.department -ne $User.department.Trim()) {
            New-Issue $User Low "Department whitespace" "Leading or trailing spaces create a separate value." "Trim Department. $where"
        }

        if ([string]::IsNullOrWhiteSpace($User.mail)) {
            New-Issue $User Medium "No mail address" "Domain and TimeZone come from the mailbox." "Confirm an Exchange Online mailbox."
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
$Environment = Select-Cloud   # an invalid answer fails the ValidateSet and stops here
$graph = (Get-MgEnvironment -Name $Environment).GraphEndpoint

# User.ReadBasic.All is lower in the List users table, but it doesn't return department, accountEnabled,
# assignedPlans or onPremisesSyncEnabled, and List manager needs User.Read.All.
$scopes = @(
    "User.Read.All"
    if (-not $SkipLicenseCheck) { "LicenseAssignment.Read.All" }
)
Connect-MgGraph -Environment $Environment -Scopes $scopes -NoWelcome

# ---------- Read ----------
$planId = $null
$agent365 = $null
if (-not $SkipLicenseCheck) {
    $skus = @("$graph/beta/subscribedSkus" | Get-GraphCollection)
    $planId = $skus | ForEach-Object servicePlans |
        Where-Object servicePlanName -eq $CopilotPlanName | Select-Object -ExpandProperty servicePlanId -First 1
    # Agent 365 isn't needed to open the app, but is needed to see data on third-party agents
    $agent365 = $skus | Where-Object skuPartNumber -eq "AGENT_365" | Select-Object -First 1
    if (-not $planId) { Write-Check WARN "Copilot plan" "'$CopilotPlanName' isn't in any subscription. Copilot licenses count as 0." }
}

Write-Host "Reading users and managers..." -ForegroundColor Cyan
$select = "id,userPrincipalName,displayName,accountEnabled,userType,department,mail,jobTitle,assignedPlans,onPremisesSyncEnabled"
$users = @("$graph/beta/users?`$select=$select&`$expand=manager(`$select=id)&`$top=999" | Get-GraphCollection | Select-User)

$byId = @{}
$users | ForEach-Object { $byId[$_.id] = $_ }
$employees = @($users | Where-Object Employee)
if (-not $employees) { throw "No enabled member accounts found." }

# ---------- Analyze ----------
$rootOf = @{}; $inLoop = @{}; $level = @{}
$employees | Resolve-Chain

$directs = @{}; $teamTotal = @{}; $teamCopilot = @{}
$employees | Add-TeamCount

$rootGroups = @($employees | ForEach-Object { $rootOf[$_.id] } | Where-Object { $_ -and $_ -ne "LOOP" -and $_ -ne "BROKEN" } |
    Group-Object -NoElement | Sort-Object Count -Descending)
$mainRoot = if ($rootGroups) { $rootGroups[0].Name }

$autoTop = -not $TopLeaderUpn -and $mainRoot
if ($autoTop) { $TopLeaderUpn = @($byId[$mainRoot].userPrincipalName) }
$TopLeaderUpn | Where-Object { $users.userPrincipalName -notcontains $_ } |
    ForEach-Object { Write-Check WARN "Top leader" "'$_' wasn't found. Check the UPN." }

$roots = @($rootGroups | Select-Object @{ n = "RootUserPrincipalName"; e = { $byId[$_.Name].userPrincipalName } },
    @{ n = "RootDisplayName"; e = { $byId[$_.Name].displayName } },
    @{ n = "RootJobTitle"; e = { $byId[$_.Name].jobTitle } },
    @{ n = "UsersInTree"; e = { $_.Count } },
    @{ n = "ShareOfUsers"; e = { [math]::Round($_.Count / $employees.Count, 4) } },
    @{ n = "LargestTree"; e = { $_.Name -eq $mainRoot } },
    @{ n = "IsDesignatedTopLeader"; e = { $TopLeaderUpn -contains $byId[$_.Name].userPrincipalName } })

# Top three layers of the largest tree (CEO, direct reports, next level): tenant-level access by default.
$leaders = @($employees | Where-Object { $mainRoot -and $rootOf[$_.id] -eq $mainRoot -and $level.ContainsKey($_.id) -and $level[$_.id] -le $topLayers } |
    Sort-Object @{ e = { $level[$_.id] } }, @{ e = { [int]$teamTotal[$_.id] }; Descending = $true } |
    Select-Object @{ n = "Level"; e = { $level[$_.id] } }, userPrincipalName, displayName, jobTitle, department,
        @{ n = "DirectReports"; e = { [int]$directs[$_.id] } },
        @{ n = "TeamSize"; e = { [int]$teamTotal[$_.id] } },
        @{ n = "ShareOfUsers"; e = { [math]::Round([int]$teamTotal[$_.id] / $employees.Count, 4) } },
        @{ n = "MeetsVivaMinTeam"; e = { [int]$teamTotal[$_.id] -ge $VivaMinTeamSize } },
        @{ n = "MeetsMinTeamSize"; e = { [int]$teamTotal[$_.id] -ge $MinTeamSize } },
        @{ n = "HasCopilot"; e = { $_.HasCopilot } })

$issues = @($employees | Get-UserIssue)

# -CaseSensitive so "Sales" and "sales" stay separate and show up as variants
$departments = @($employees | Where-Object { -not [string]::IsNullOrWhiteSpace($_.department) } |
    Group-Object department -CaseSensitive -NoElement | Sort-Object Count -Descending |
    Select-Object @{ n = "Department"; e = { $_.Name } }, @{ n = "Users"; e = { $_.Count } },
        @{ n = "BelowMinGroupSize"; e = { $_.Count -lt $MinGroupSize } })

$variants = @($departments | Group-Object { ($_.Department.Trim() -replace "\s+", " ").ToLowerInvariant() } |
    Where-Object Count -gt 1 |
    Select-Object @{ n = "NormalizedValue"; e = { $_.Name } },
        @{ n = "Variants"; e = { ($_.Group | ForEach-Object { "'$($_.Department)' ($($_.Users))" }) -join "; " } })

# TeamSize counts everyone under the manager (manager included); CopilotTeamSize counts licensed people only.
$managers = @($directs.Keys | Where-Object { $byId[$_].accountEnabled } |
    Select-Object @{ n = "ManagerUserPrincipalName"; e = { $byId[$_].userPrincipalName } },
        @{ n = "ManagerDisplayName"; e = { $byId[$_].displayName } },
        @{ n = "DirectReports"; e = { $directs[$_] } },
        @{ n = "TeamSize"; e = { [int]$teamTotal[$_] } },
        @{ n = "CopilotTeamSize"; e = { [int]$teamCopilot[$_] } },
        @{ n = "MeetsVivaMinTeam"; e = { [int]$teamTotal[$_] -ge $VivaMinTeamSize } },
        @{ n = "MeetsMinTeamSize"; e = { [int]$teamTotal[$_] -ge $MinTeamSize } },
        @{ n = "ManagerHasCopilot"; e = { $byId[$_].HasCopilot } } |
    Sort-Object TeamSize -Descending)

# ---------- Scorecard ----------
$needManager = @($employees | Where-Object { $TopLeaderUpn -notcontains $_.userPrincipalName })
$populated = @($needManager | Where-Object ManagerId).Count
$valid = @($needManager | Where-Object { $_.ManagerId -and $_.ManagerId -ne $_.id -and $byId.ContainsKey($_.ManagerId) -and $byId[$_.ManagerId].accountEnabled }).Count
$managerCoverage = if ($needManager) { $valid / $needManager.Count } else { 0 }
$populatedCoverage = if ($needManager) { $populated / $needManager.Count } else { 0 }
$departmentCoverage = @($employees | Where-Object { -not [string]::IsNullOrWhiteSpace($_.department) }).Count / $employees.Count
$withMail = @($employees | Where-Object { -not [string]::IsNullOrWhiteSpace($_.mail) }).Count
$missing = @($issues | Where-Object Check -eq "Missing manager").Count
$stale = @($issues | Where-Object Check -in "Self as manager", "Manager not a user", "Disabled manager", "Guest manager").Count
$loops = @($issues | Where-Object Check -eq "Reporting loop").Count
$otherRoots = @($roots | Where-Object { -not $_.IsDesignatedTopLeader }).Count
$mainShare = if ($rootGroups) { $rootGroups[0].Count / $employees.Count } else { 0 }
$copilotUsers = @($employees | Where-Object HasCopilot).Count
$eligibleAll = @($managers | Where-Object MeetsMinTeamSize).Count
$underViva = @($managers | Where-Object { -not $_.MeetsVivaMinTeam }).Count
$underBA = @($managers | Where-Object { -not $_.MeetsMinTeamSize }).Count
$eligible = @($managers | Where-Object { $_.MeetsMinTeamSize -and -not ($_.ManagerUserPrincipalName -in $leaders.userPrincipalName) }).Count
# Assumption, not documented for Business Analytics: people with fewer than MinTeamSize - 1 reports
# (team smaller than the minimum) don't get leader access, the same way small teams are excluded for managers.
$leaderQualified = @($leaders | Where-Object MeetsMinTeamSize).Count
$leaderShare = $leaderQualified / $employees.Count
$depth = (@($employees | Where-Object { $level.ContainsKey($_.id) } | Group-Object { [math]::Min($level[$_.id], 6) } | Sort-Object { [int]$_.Name } |
    ForEach-Object { "L{0}{1}={2}" -f $_.Name, $(if ($_.Name -eq "6") { "+" } else { "" }), $_.Count })) -join ", "

Write-Host "`n===== Agent 365 Business Analytics org data readiness (Entra ID source) =====" -ForegroundColor Cyan
Write-Check $(if ($Environment -eq "Global") { "PASS" } else { "WARN" }) "Cloud" "$Environment (US Government cloud availability isn't confirmed)"
if (-not $SkipLicenseCheck) {
    Write-Check $(if ($copilotUsers -ge $minCopilotLicenses) { "PASS" } else { "FAIL" }) "Copilot licenses" "$copilotUsers enabled users have $CopilotPlanName (at least $minCopilotLicenses needed)"
    Write-Check $(if ($agent365) { "PASS" } else { "INFO" }) "Agent 365 subscription" $(if ($agent365) { "$($agent365.consumedUnits) assigned" } else { "None found; needed only to see data on third-party agents" })
}
Write-Check INFO "Single reporting line" ("{0:P1} of {1} enabled members report up to {2}" -f $mainShare, $employees.Count, $(if ($mainRoot) { $byId[$mainRoot].userPrincipalName } else { "nobody" }))
Write-Check $(if ($autoTop) { "INFO" } elseif ($otherRoots) { "WARN" } else { "PASS" }) "Hierarchy roots" ("{0} trees; {1} not a designated top leader{2}" -f $roots.Count, $otherRoots, $(if ($autoTop) { " (top leader assumed from the largest tree; use -TopLeaderUpn to set it)" } else { "" }))
Write-Check $(if ($managerCoverage -ge $coverageTarget) { "PASS" } else { "FAIL" }) "ManagerId coverage" ("{0:P1} valid and active; {1:P1} populated; target {2:P0}" -f $managerCoverage, $populatedCoverage, $coverageTarget)
Write-Check $(if ($missing) { "WARN" } else { "PASS" }) "Missing managers" $missing
Write-Check $(if ($stale) { "FAIL" } else { "PASS" }) "Disabled, guest, self or non-user managers" $stale
Write-Check $(if ($loops) { "FAIL" } else { "PASS" }) "Users inside a reporting loop" $loops
Write-Check INFO "Hierarchy depth" "$depth"
Write-Check $(if ($leaderShare -le $flatShare) { "PASS" } else { "WARN" }) "Tenant-level access (top $topLayers layers)" ("{0} of {1} people have a team of at least {2} ({3:P1} of users); above {4:P0} suggests a flat or incomplete hierarchy. Check TopThreeLayers.csv" -f $leaderQualified, $leaders.Count, $MinTeamSize, $leaderShare, $flatShare)
Write-Check $(if ($underViva) { "WARN" } else { "PASS" }) "Managers under $VivaMinTeamSize (Viva Insights)" "$underViva of $($managers.Count) managers have a team smaller than $VivaMinTeamSize (manager included); they get no manager insights in Viva Insights"
Write-Check $(if ($underBA) { "WARN" } else { "PASS" }) "Managers under $MinTeamSize (Business Analytics)" ("{0} of {1} managers have a team smaller than {2}; {3} of them are between {4} and {5}, so they qualify in Viva Insights but not in Business Analytics" -f $underBA, $managers.Count, $MinTeamSize, ($underBA - $underViva), $VivaMinTeamSize, ($MinTeamSize - 1))
Write-Check INFO "Manager access (own organization)" "$eligibleAll managers have a team of at least $MinTeamSize (manager included); $eligible of them sit below the top $topLayers layers"
Write-Check $(if ($departmentCoverage -ge $coverageTarget) { "PASS" } elseif ($departmentCoverage -ge $lowQuality) { "WARN" } else { "FAIL" }) "Department (Organization)" ("{0:P1}; {1} values; {2} under {3} people; {4} case/space variants" -f $departmentCoverage, $departments.Count, @($departments | Where-Object BelowMinGroupSize).Count, $MinGroupSize, $variants.Count)
Write-Check INFO "Other attributes" "Job function, level, country and similar come only from an org data upload; partitions and filters can use them"
Write-Check $(if ($withMail -eq $employees.Count) { "PASS" } else { "WARN" }) "Mail address" "$withMail of $($employees.Count)"
Write-Check INFO "Not checked" "Spending policies, billing in the Microsoft 365 admin center, and consumption insights for leaders"

# ---------- Export ----------
# Windows PowerShell 5.1 adds a type header unless told not to; PowerShell 7 warns that the switch is obsolete.
if ($PSVersionTable.PSVersion.Major -lt 6) { $PSDefaultParameterValues["Export-Csv:NoTypeInformation"] = $true }
$null = New-Item -ItemType Directory -Path $OutputFolder -Force
$rank = @{ High = 0; Medium = 1; Low = 2; Info = 3 }
$issues | Sort-Object @{ e = { $rank[$_.Severity] } }, Check, userPrincipalName |
    Export-Csv (Join-Path $OutputFolder "UserIssues.csv") -Encoding UTF8
$roots | Export-Csv (Join-Path $OutputFolder "HierarchyRoots.csv") -Encoding UTF8
$leaders | Export-Csv (Join-Path $OutputFolder "TopThreeLayers.csv") -Encoding UTF8
$departments | Export-Csv (Join-Path $OutputFolder "DepartmentStats.csv") -Encoding UTF8
$variants | Export-Csv (Join-Path $OutputFolder "DepartmentVariants.csv") -Encoding UTF8
$managers | Export-Csv (Join-Path $OutputFolder "ManagerTeamSizes.csv") -Encoding UTF8
Get-Date | Select-Object @{ n = "RunDate"; e = { $_.ToString("s") } },
    @{ n = "Cloud"; e = { $Environment } },
    @{ n = "EnabledMembers"; e = { $employees.Count } },
    @{ n = "CopilotLicensedUsers"; e = { if ($SkipLicenseCheck) { "skipped" } else { $copilotUsers } } },
    @{ n = "LargestTreeShare"; e = { [math]::Round($mainShare, 4) } },
    @{ n = "ManagerCoverage"; e = { [math]::Round($managerCoverage, 4) } },
    @{ n = "ManagerPopulated"; e = { [math]::Round($populatedCoverage, 4) } },
    @{ n = "MissingManagers"; e = { $missing } },
    @{ n = "StaleManagers"; e = { $stale } },
    @{ n = "UsersInLoops"; e = { $loops } },
    @{ n = "HierarchyRoots"; e = { $roots.Count } },
    @{ n = "TopThreeLayers"; e = { $leaders.Count } },
    @{ n = "TopThreeLayersMeetingMinTeam"; e = { $leaderQualified } },
    @{ n = "Agent365Assigned"; e = { if ($agent365) { $agent365.consumedUnits } else { 0 } } },
    @{ n = "DepartmentCoverage"; e = { [math]::Round($departmentCoverage, 4) } },
    @{ n = "UniqueDepartments"; e = { $departments.Count } },
    @{ n = "DepartmentVariants"; e = { $variants.Count } },
    @{ n = "UsersWithMail"; e = { $withMail } },
    @{ n = "Managers"; e = { $managers.Count } },
    @{ n = "ManagersUnderVivaMinTeam"; e = { $underViva } },
    @{ n = "ManagersUnderMinTeam"; e = { $underBA } },
    @{ n = "ManagersMeetingMinTeam"; e = { $eligibleAll } },
    @{ n = "VivaMinTeamSize"; e = { $VivaMinTeamSize } },
    @{ n = "MinTeamSize"; e = { $MinTeamSize } } |
    Export-Csv (Join-Path $OutputFolder "Summary.csv") -Encoding UTF8

Write-Host "`nReports saved to: $OutputFolder" -ForegroundColor Cyan
