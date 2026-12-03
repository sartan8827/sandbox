<#
.SYNOPSIS
    Azure サブスクリプション単位でリソース一覧と作成日時（createdTime）を出力する。

.DESCRIPTION
    ARM API の Resources - List に $expand=createdTime,changedTime,provisioningState を付けて呼び出し、
    リソースごとの作成日時・最終更新日時を取得する。
    （az resource list や Resource Graph の resources テーブルには、全リソース共通の作成日時列がないため）

    Azure CLI でアクセストークンだけ取得し、REST 呼び出しは Invoke-RestMethod で行う。
    （az rest だと Windows で nextLink の '&' が cmd に解釈されて壊れるため）

    注意:
      - createdTime は ARM が記録したメタデータ。古いリソース（ARM が記録を始める前に作成されたもの）は空になる。
      - 一覧に出るのは ARM の Resources - List が返すリソースのみ。リソースグループ自体は含まない。

    前提: az login 済み
    必要な権限: 対象サブスクリプションの閲覧者（Reader）以上

.PARAMETER SubscriptionId
    対象のサブスクリプション ID（複数指定可）。省略時は az account list で見える有効（Enabled）な全サブスクリプション。

.PARAMETER ResourceGroup
    指定したリソースグループに絞り込む（省略時はサブスクリプション内の全リソース）。

.PARAMETER CreatedAfter
    指定日時以降に作成されたリソースだけを出力する（例: '2026-11-01'）。

.PARAMETER OutputCsv
    CSV の出力先。既定値はカレントディレクトリの azure-resources-<日付>.csv。

.EXAMPLE
    az login
    ./azure_resource_inventory.ps1
    ./azure_resource_inventory.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000
    ./azure_resource_inventory.ps1 -CreatedAfter 2026-11-01 -OutputCsv recent.csv
#>
[CmdletBinding()]
param(
    [string[]]$SubscriptionId,
    [string]$ResourceGroup,
    [datetime]$CreatedAfter,
    [string]$OutputCsv
)

$ErrorActionPreference = 'Stop'

# 日本語のリソース名・タグが文字化けしないよう UTF-8 で受け取る
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:PYTHONIOENCODING = 'utf-8'

$ArmEndpoint = 'https://management.azure.com'
$ApiVersion  = '2021-04-01'

function Invoke-AzCli {
    param([Parameter(Mandatory)][string[]]$Arguments)

    $allArgs = @($Arguments) + @('--output', 'json', '--only-show-errors')
    $raw = & az @allArgs 2>&1
    $exitCode = $LASTEXITCODE

    # stderr（ErrorRecord）と stdout を分ける。stderr が JSON に混ざるとパースに失敗するため
    $stderr = @($raw | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    $stdout = @($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })

    if ($exitCode -ne 0) {
        throw "az $($Arguments -join ' ') が失敗しました: $($stderr -join "`n")"
    }
    if (-not $stdout) { return $null }
    return ($stdout -join "`n") | ConvertFrom-Json
}

function Get-ArmToken {
    param([Parameter(Mandatory)][string]$Subscription)
    # トークンの有効期限（約 1 時間）対策として、サブスクリプションごとに取り直す
    return Invoke-AzCli @('account', 'get-access-token', '--resource', "$ArmEndpoint/",
                          '--subscription', $Subscription, '--query', 'accessToken')
}

function ConvertTo-LocalTimeString {
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    # ConvertFrom-Json が DateTime に変換済みの場合と文字列の場合の両方に対応
    $dto = if ($Value -is [datetime]) { [datetimeoffset]$Value } else { [datetimeoffset]::Parse($Value) }
    return $dto.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI が見つかりません。インストールして PATH を通してください。'
}

try {
    $subs = @(Invoke-AzCli @('account', 'list', '--query', "[?state=='Enabled'].{id:id,name:name}"))
} catch {
    throw "Azure CLI にログインしていません。az login を実行してください。`n$_"
}

if ($SubscriptionId) {
    $known = @{}
    foreach ($s in $subs) { $known[$s.id] = $s.name }
    $subs = foreach ($id in $SubscriptionId) {
        [pscustomobject]@{ id = $id; name = if ($known.ContainsKey($id)) { $known[$id] } else { $null } }
    }
    $subs = @($subs)
}

if ($subs.Count -eq 0) {
    throw '対象のサブスクリプションがありません。'
}

if (-not $OutputCsv) {
    $OutputCsv = "azure-resources-$((Get-Date).ToString('yyyyMMdd')).csv"
}

Write-Host "対象サブスクリプション数: $($subs.Count)"

$result = [System.Collections.Generic.List[object]]::new()

foreach ($sub in $subs) {
    Write-Host "取得中: $($sub.name) ($($sub.id))"

    try {
        $token = Get-ArmToken -Subscription $sub.id
    } catch {
        Write-Warning "トークン取得に失敗したためスキップします: $($sub.id)`n$_"
        continue
    }
    $headers = @{ Authorization = "Bearer $token" }

    $scope = "/subscriptions/$($sub.id)"
    if ($ResourceGroup) { $scope += "/resourceGroups/$ResourceGroup" }
    $uri = "$ArmEndpoint$scope/resources?api-version=$ApiVersion&`$expand=createdTime,changedTime,provisioningState"

    $count = 0
    while ($uri) {
        try {
            $resp = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers
        } catch {
            Write-Warning "リソース一覧の取得に失敗しました: $($sub.id)`n$_"
            break
        }

        foreach ($r in $resp.value) {
            # /subscriptions/<id>/resourceGroups/<rg>/providers/... からリソースグループ名を取り出す
            $rg = if ($r.id -match '/resourceGroups/([^/]+)/') { $Matches[1] } else { $null }
            $tags = if ($r.tags) { ($r.tags.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; ' } else { $null }

            $result.Add([pscustomobject]@{
                SubscriptionName  = $sub.name
                SubscriptionId    = $sub.id
                ResourceGroup     = $rg
                Name              = $r.name
                Type              = $r.type
                Location          = $r.location
                Kind              = $r.kind
                Sku               = $r.sku.name
                CreatedTime       = ConvertTo-LocalTimeString $r.createdTime
                ChangedTime       = ConvertTo-LocalTimeString $r.changedTime
                ProvisioningState = $r.provisioningState
                Tags              = $tags
                ResourceId        = $r.id
            })
            $count++
        }
        $uri = $resp.nextLink
    }
    Write-Host "  リソース数: $count"
}

$rows = $result
if ($PSBoundParameters.ContainsKey('CreatedAfter')) {
    $rows = @($rows | Where-Object { $_.CreatedTime -and ([datetime]$_.CreatedTime -ge $CreatedAfter) })
}

if (@($rows).Count -eq 0) {
    Write-Host '対象のリソースはありません。'
    return
}

# 作成日時の新しい順（作成日時が空のものは末尾）
$sorted = @($rows | Sort-Object @{ Expression = { [bool]$_.CreatedTime }; Descending = $true },
                                @{ Expression = { $_.CreatedTime }; Descending = $true })

$sorted | Format-Table SubscriptionName, ResourceGroup, Name, Type, Location, CreatedTime, ChangedTime -AutoSize
$sorted | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding UTF8

$noCreated = @($sorted | Where-Object { -not $_.CreatedTime }).Count
Write-Host "リソース合計: $($sorted.Count) / 作成日時なし: $noCreated"
Write-Host "CSV を出力しました: $OutputCsv"
