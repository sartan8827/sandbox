<#
.SYNOPSIS
    Entra ID テナント内の全アプリのクライアントシークレット（と証明書）を Azure CLI で一覧化する。

.DESCRIPTION
    Microsoft.Graph PowerShell モジュールは不要（Azure CLI のみで動作）。
    az ad app list / az ad sp list で passwordCredentials / keyCredentials を取得し、
    開始日・経過日数・有効期限・期限までの日数などを出力する。

    Graph API にはシークレットの「作成日」項目がないため、startDateTime を作成日とみなす。
    API で任意の開始日を指定して作成された場合は実際の作成日とずれる点に注意。
    正確な作成日時・作成者は Entra ID の監査ログ（Certificates and secrets management）で確認すること。

    前提: az login 済み（サブスクリプションがない場合は az login --allow-no-subscriptions）
    必要な権限: Application.Read.All 相当（ディレクトリの閲覧者ロールなど）

.PARAMETER MaxAgeDays
    ローテーション期限（日数）。開始日からの経過日数がこれを超えると RotationOverdue=True。既定値は 90。

.PARAMETER WarnDays
    有効期限が何日以内なら「期限間近」とするか。既定値は 30。

.PARAMETER IncludeCertificates
    証明書（keyCredentials）も出力に含める。

.PARAMETER SkipServicePrincipals
    サービスプリンシパル側の資格情報を取得しない（テナントが大きい場合の時間短縮用）。

.PARAMETER OutputCsv
    CSV の出力先。既定値はカレントディレクトリの app-secrets-<テナントID>-<日付>.csv。

.EXAMPLE
    az login --allow-no-subscriptions
    ./azure_app_secret_inventory.ps1
    ./azure_app_secret_inventory.ps1 -MaxAgeDays 180 -WarnDays 60 -IncludeCertificates
#>
[CmdletBinding()]
param(
    [int]$MaxAgeDays = 90,
    [int]$WarnDays = 30,
    [switch]$IncludeCertificates,
    [switch]$SkipServicePrincipals,
    [string]$OutputCsv
)

$ErrorActionPreference = 'Stop'

# 日本語のアプリ名が文字化けしないよう UTF-8 で受け取る
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:PYTHONIOENCODING = 'utf-8'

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

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI が見つかりません。インストールして PATH を通してください。'
}

try {
    $tenantId = Invoke-AzCli @('account', 'show', '--query', 'tenantId')
} catch {
    throw "Azure CLI にログインしていません。az login --allow-no-subscriptions を実行してください。`n$_"
}

$now = Get-Date
Write-Host "対象テナント: $tenantId / ローテーション期限: $MaxAgeDays 日 / 期限間近: $WarnDays 日以内"

if (-not $OutputCsv) {
    $OutputCsv = "app-secrets-$tenantId-$($now.ToString('yyyyMMdd')).csv"
}

function ConvertTo-LocalTime {
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    $dt = [datetime]$Value
    if ($dt.Kind -eq [DateTimeKind]::Unspecified) {
        $dt = [datetime]::SpecifyKind($dt, [DateTimeKind]::Utc)  # Graph は UTC で返す
    }
    return $dt.ToLocalTime()
}

function Get-CredentialRows {
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string]$ObjectType
    )

    $creds = @()
    foreach ($c in $Object.passwordCredentials) { $creds += , @('Secret', $c) }
    if ($IncludeCertificates) {
        foreach ($c in $Object.keyCredentials) { $creds += , @('Certificate', $c) }
    }

    foreach ($pair in $creds) {
        $type, $c = $pair
        $start = ConvertTo-LocalTime $c.startDateTime
        $end   = ConvertTo-LocalTime $c.endDateTime

        $ageDays      = if ($start) { [int][math]::Floor(($now - $start).TotalDays) } else { $null }
        $daysToExpiry = if ($end)   { [int][math]::Floor(($end - $now).TotalDays) }   else { $null }

        $status = if ($null -eq $end)                  { 'NoExpiry' }
                  elseif ($end -lt $now)               { 'Expired' }
                  elseif ($daysToExpiry -le $WarnDays) { 'ExpiringSoon' }
                  else                                 { 'Valid' }

        [pscustomobject]@{
            ObjectType      = $ObjectType
            DisplayName     = $Object.displayName
            AppId           = $Object.appId
            ObjectId        = $Object.id
            CredentialType  = $type
            Description     = $c.displayName
            KeyId           = $c.keyId
            Hint            = if ($type -eq 'Secret') { $c.hint } else { $null }  # シークレット値の先頭3文字
            StartDate       = if ($start) { $start.ToString('yyyy-MM-dd HH:mm') } else { $null }  # ≒ 作成日
            EndDate         = if ($end)   { $end.ToString('yyyy-MM-dd HH:mm') }   else { $null }
            AgeDays         = $ageDays
            DaysToExpiry    = $daysToExpiry
            Status          = $status
            RotationDueDate = if ($start) { $start.AddDays($MaxAgeDays).ToString('yyyy-MM-dd') } else { $null }
            RotationOverdue = ($null -ne $ageDays) -and ($ageDays -gt $MaxAgeDays) -and ($status -ne 'Expired')
        }
    }
}

# 必要な項目だけに絞って転送量を減らす（--all で全ページ取得）
$projection = '[].{id:id,appId:appId,displayName:displayName,passwordCredentials:passwordCredentials,keyCredentials:keyCredentials}'

# --- アプリの登録 ---
$apps = @(Invoke-AzCli @('ad', 'app', 'list', '--all', '--query', $projection))
Write-Host "アプリの登録数: $($apps.Count)"

$result = [System.Collections.Generic.List[object]]::new()
foreach ($a in $apps) {
    foreach ($row in Get-CredentialRows -Object $a -ObjectType 'Application') { $result.Add($row) }
}

# --- サービスプリンシパル（エンタープライズアプリケーション） ---
if (-not $SkipServicePrincipals) {
    $sps = @(Invoke-AzCli @('ad', 'sp', 'list', '--all', '--query', $projection))
    Write-Host "サービスプリンシパル数: $($sps.Count)"
    foreach ($s in $sps) {
        foreach ($row in Get-CredentialRows -Object $s -ObjectType 'ServicePrincipal') { $result.Add($row) }
    }
}

if ($result.Count -eq 0) {
    Write-Host '対象の資格情報はありません。'
    return
}

$sorted = @($result | Sort-Object @{ Expression = { if ($null -eq $_.DaysToExpiry) { [int]::MaxValue } else { $_.DaysToExpiry } } })

$sorted | Format-Table ObjectType, DisplayName, CredentialType, Description, StartDate, EndDate, AgeDays, DaysToExpiry, Status, RotationOverdue -AutoSize
$sorted | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding UTF8

$expired = @($sorted | Where-Object Status -eq 'Expired').Count
$soon    = @($sorted | Where-Object Status -eq 'ExpiringSoon').Count
$overdue = @($sorted | Where-Object RotationOverdue).Count
Write-Host "資格情報合計: $($sorted.Count) / 期限切れ: $expired / 期限間近($WarnDays 日以内): $soon / ローテーション超過($MaxAgeDays 日): $overdue"
Write-Host "CSV を出力しました: $OutputCsv"
