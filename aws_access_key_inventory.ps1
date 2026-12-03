<#
.SYNOPSIS
    AWS アカウント内の全 IAM ユーザーのアクセスキーを一覧化する。

.DESCRIPTION
    IAM ユーザーごとにアクセスキーを取得し、作成日・経過日数・ローテーション期限・
    最終使用日などを出力する。IAM アクセスキー自体には有効期限がないため、
    「期限」は作成日 + MaxAgeDays で算出した社内ルール上の期限を表す。
    ルートユーザーのアクセスキーは IAM API で列挙できないため、
    get-account-summary で有無のみチェックする。

    必要な権限: iam:ListUsers, iam:ListAccessKeys, iam:GetAccessKeyLastUsed,
               iam:GetAccountSummary

.PARAMETER MaxAgeDays
    ローテーション期限（日数）。既定値は 90。

.PARAMETER OutputCsv
    CSV の出力先。既定値はカレントディレクトリの access-keys-<アカウントID>-<日付>.csv。

.PARAMETER Profile
    使用する AWS CLI プロファイル名（省略時は既定の認証情報）。

.EXAMPLE
    ./aws_access_key_inventory.ps1
    ./aws_access_key_inventory.ps1 -MaxAgeDays 180 -Profile prod-admin
#>
[CmdletBinding()]
param(
    [int]$MaxAgeDays = 90,
    [string]$OutputCsv,
    [string]$Profile
)

$ErrorActionPreference = 'Stop'

function Invoke-AwsCli {
    param([Parameter(Mandatory)][string[]]$Arguments)

    $allArgs = @($Arguments) + @('--output', 'json')
    if ($Profile) { $allArgs += @('--profile', $Profile) }

    $out = & aws @allArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "aws $($Arguments -join ' ') が失敗しました: $out"
    }
    if (-not $out) { return $null }
    return ($out -join "`n") | ConvertFrom-Json
}

if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    throw 'AWS CLI が見つかりません。インストールして PATH を通してください。'
}

$accountId = (Invoke-AwsCli @('sts', 'get-caller-identity')).Account
$now = Get-Date
Write-Host "対象アカウント: $accountId / ローテーション期限: $MaxAgeDays 日"

if (-not $OutputCsv) {
    $OutputCsv = "access-keys-$accountId-$($now.ToString('yyyyMMdd')).csv"
}

# --- ルートユーザーのアクセスキー有無 ---
$summary = Invoke-AwsCli @('iam', 'get-account-summary')
$rootKeys = [int]$summary.SummaryMap.AccountAccessKeysPresent
if ($rootKeys -gt 0) {
    Write-Warning "ルートユーザーにアクセスキーが存在します（$rootKeys 個）。削除を検討してください。"
} else {
    Write-Host 'ルートユーザーのアクセスキー: なし'
}

# --- IAM ユーザーのアクセスキー（CLI が自動でページングする） ---
$users = Invoke-AwsCli @('iam', 'list-users', '--query', 'Users[].UserName')
if (-not $users) { $users = @() }
Write-Host "IAM ユーザー数: $(@($users).Count)"

$result = foreach ($u in $users) {
    $keys = Invoke-AwsCli @('iam', 'list-access-keys', '--user-name', $u)
    foreach ($k in $keys.AccessKeyMetadata) {
        $created = ([datetime]$k.CreateDate).ToLocalTime()
        $ageDays = [int][math]::Floor(($now - $created).TotalDays)

        $lastUsedInfo = (Invoke-AwsCli @('iam', 'get-access-key-last-used', '--access-key-id', $k.AccessKeyId)).AccessKeyLastUsed
        $lastUsed = if ($lastUsedInfo.LastUsedDate) {
            ([datetime]$lastUsedInfo.LastUsedDate).ToLocalTime().ToString('yyyy-MM-dd HH:mm')
        } else { '未使用' }

        [pscustomobject]@{
            UserName        = $u
            AccessKeyId     = $k.AccessKeyId
            Status          = $k.Status
            CreateDate      = $created.ToString('yyyy-MM-dd HH:mm')
            AgeDays         = $ageDays
            RotationDueDate = $created.AddDays($MaxAgeDays).ToString('yyyy-MM-dd')
            Expired         = $ageDays -gt $MaxAgeDays
            LastUsedDate    = $lastUsed
            LastUsedService = $lastUsedInfo.ServiceName
            LastUsedRegion  = $lastUsedInfo.Region
        }
    }
}

$result = @($result | Sort-Object AgeDays -Descending)

if ($result.Count -eq 0) {
    Write-Host 'IAM ユーザーのアクセスキーはありません。'
    return
}

$result | Format-Table -AutoSize
$result | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding UTF8

$expired = @($result | Where-Object Expired).Count
Write-Host "アクセスキー合計: $($result.Count) / 期限超過: $expired"
Write-Host "CSV を出力しました: $OutputCsv"
