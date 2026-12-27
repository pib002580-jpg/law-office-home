# IndexNow notifier for https://pib002580-jpg.github.io/law-office-home/
# Runs on GitHub Actions (pwsh) and on Windows PowerShell 5.1. ASCII only.
param(
    [ValidateSet('auto', 'all')] [string] $Mode = 'auto',
    [string] $Before = '',
    [string] $After = '',
    [switch] $DryRun
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$Repo        = 'pib002580-jpg/law-office-home'
$SiteHost    = 'pib002580-jpg.github.io'
$BaseUrl     = 'https://pib002580-jpg.github.io/law-office-home/'
$Key         = '01e2d5769d314f9fa37925de6f306d97'
$KeyLocation = "$BaseUrl$Key.txt"
$Endpoint    = 'https://api.indexnow.org/indexnow'
$Api         = "https://api.github.com/repos/$Repo"

$Headers = @{ 'User-Agent' = 'indexnow-notify'; 'Accept' = 'application/vnd.github+json' }
if ($env:GITHUB_TOKEN) { $Headers['Authorization'] = "Bearer $env:GITHUB_TOKEN" }

function Get-Text($Url, $RequestHeaders) {
    if (-not $RequestHeaders) { $RequestHeaders = @{ 'User-Agent' = 'indexnow-notify' } }
    $r = Invoke-WebRequest -Uri $Url -Headers $RequestHeaders -UseBasicParsing
    if ($r.Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($r.Content) }
    return [string] $r.Content
}

function Get-SitemapMap($XmlText) {
    $map = @{}
    $xml = [xml] $XmlText.TrimStart([char]0xFEFF)
    foreach ($u in $xml.urlset.url) { $map[[string] $u.loc] = [string] $u.lastmod }
    return $map
}

# Repository file path -> public page URL, or $null when the file is not a page.
function ConvertTo-PageUrl($Path) {
    if ($Path -notmatch '\.html?$') { return $null }
    if ($Path -match '^(\.|_)' -or $Path -match '(^|/)(google|naver)[0-9a-f]{10,}\.html$' -or $Path -match '(^|/)404\.html$') { return $null }
    $rel = $Path -replace '(^|/)index\.html?$', '$1'
    $encoded = ($rel -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    return "$BaseUrl$encoded"
}

# Wait until GitHub Pages has published commit $Sha (or a later commit that contains it).
function Wait-Deployment($Sha) {
    for ($i = 0; $i -lt 60; $i++) {
        $list = Invoke-RestMethod -Uri "$Api/deployments?environment=github-pages&per_page=5" -Headers $Headers
        foreach ($d in $list) {
            $states = Invoke-RestMethod -Uri "$Api/deployments/$($d.id)/statuses?per_page=10" -Headers $Headers
            if (-not (@($states | ForEach-Object { $_.state }) -contains 'success')) { continue }
            if ($d.sha -eq $Sha) { return }
            $cmp = Invoke-RestMethod -Uri "$Api/compare/$Sha...$($d.sha)" -Headers $Headers
            if ($cmp.status -eq 'ahead') { return }
        }
        Write-Host "Waiting for Pages deployment of $Sha ($($i + 1)/60)"
        Start-Sleep -Seconds 15
    }
    throw "Pages deployment of $Sha did not finish within 15 minutes. Run this workflow manually later."
}

if ($Mode -eq 'auto' -and ($Before -match '^0*$' -or -not $After)) { $Mode = 'all' }
if ($After -and -not $DryRun) { Wait-Deployment $After }

$live = Get-SitemapMap (Get-Text "$($BaseUrl)sitemap.xml?v=$([DateTime]::UtcNow.Ticks)")
$targets = New-Object 'System.Collections.Generic.List[string]'
$removed = New-Object 'System.Collections.Generic.List[string]'

if ($Mode -eq 'auto') {
    try {
        $cmp = Invoke-RestMethod -Uri "$Api/compare/$Before...$After" -Headers $Headers
    } catch {
        Write-Host "Cannot compare $Before...$After, submitting every sitemap URL."
        $Mode = 'all'
    }
}

if ($Mode -eq 'auto') {
    foreach ($f in $cmp.files) {
        # A newly added key file means first-time setup: submit everything.
        if ($f.filename -eq "$Key.txt" -and $f.status -eq 'added') { $Mode = 'all' }

        $url = ConvertTo-PageUrl $f.filename
        if ($url) {
            if ($f.status -eq 'removed') { $removed.Add($url) } else { $targets.Add($url) }
        }
        if ($f.status -eq 'renamed') {
            $old = ConvertTo-PageUrl $f.previous_filename
            if ($old) { $removed.Add($old) }
        }
        if ($f.filename -eq 'sitemap.xml') {
            $raw = @{ 'User-Agent' = 'indexnow-notify'; 'Accept' = 'application/vnd.github.raw+json' }
            if ($env:GITHUB_TOKEN) { $raw['Authorization'] = "Bearer $env:GITHUB_TOKEN" }
            $previous = @{}
            if ($f.status -ne 'added') { $previous = Get-SitemapMap (Get-Text "$Api/contents/sitemap.xml?ref=$Before" $raw) }
            foreach ($loc in $live.Keys) {
                if (-not $previous.ContainsKey($loc) -or $previous[$loc] -ne $live[$loc]) { $targets.Add($loc) }
            }
            foreach ($loc in $previous.Keys) {
                if (-not $live.ContainsKey($loc)) { $removed.Add($loc) }
            }
        }
    }
}

if ($Mode -eq 'all') { foreach ($loc in $live.Keys) { $targets.Add($loc) } }

# Only pages that are really public are submitted. Removed pages are submitted so engines drop them.
$urls = New-Object 'System.Collections.Generic.List[string]'
foreach ($u in ($targets | Sort-Object -Unique)) {
    if (-not $u.StartsWith($BaseUrl)) { Write-Host "SKIP outside site: $u"; continue }
    try {
        $status = [int] (Invoke-WebRequest -Uri $u -UseBasicParsing).StatusCode
    } catch { $status = 0 }
    if ($status -eq 200) { $urls.Add($u) } else { Write-Host "SKIP not public: $u" }
}
foreach ($u in ($removed | Sort-Object -Unique)) {
    if ($u.StartsWith($BaseUrl) -and -not $urls.Contains($u)) { $urls.Add($u) }
}

if ($urls.Count -eq 0) { Write-Host 'No page changes. Nothing submitted.'; exit 0 }

Write-Host "URLs ($($urls.Count)):"
$urls | ForEach-Object { Write-Host "  $_" }

$body = @{ host = $SiteHost; key = $Key; keyLocation = $KeyLocation; urlList = @($urls) } | ConvertTo-Json -Depth 3
if ($DryRun) { Write-Host "DRY RUN, not sent:"; Write-Host $body; exit 0 }

$published = (Get-Text $KeyLocation).Trim()
if ($published -cne $Key) { throw "Key file content mismatch at $KeyLocation" }

try {
    $response = Invoke-WebRequest -Uri $Endpoint -Method Post -ContentType 'application/json; charset=utf-8' -Body $body -UseBasicParsing
    $code = [int] $response.StatusCode
} catch {
    $code = 0
    if ($_.Exception.Response) { $code = [int] $_.Exception.Response.StatusCode }
    Write-Host "IndexNow error: $($_.Exception.Message)"
}

$line = "IndexNow response: HTTP $code, $($urls.Count) URL(s)"
Write-Host $line
if ($env:GITHUB_STEP_SUMMARY) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value (@($line) + @($urls | ForEach-Object { "- $_" })) }
if ($code -ne 200 -and $code -ne 202) { exit 1 }
exit 0
