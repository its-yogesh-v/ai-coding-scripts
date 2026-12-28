# Antigravity CLI (agy) status line (up to three lines) for Windows PowerShell 5.1+ and pwsh.
# Reads the session JSON on stdin. Local only: no network, no usage, no bash or jq required.
#   line 1: model · folder · git branch (* = uncommitted changes) · context used
#   line 2: quota limits left out of 100 (5-hour and weekly), like a battery, when each window resets,
#           and a warning when your current pace would run a limit out before it resets
#   line 3: effort level · plan tier · estimated cost (only shown when Antigravity sends them)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }

try { $data = $raw | ConvertFrom-Json -ErrorAction Stop } catch { exit 0 }

$esc = [char]27
$dim = "$esc[2m"; $rst = "$esc[0m"; $cyan = "$esc[36m"
$green = "$esc[32m"; $yellow = "$esc[33m"; $mag = "$esc[35m"; $red = "$esc[31m"
$sep = " $dim$([char]0x2502)$rst "
$now = [DateTimeOffset]::UtcNow

function Format-Duration([double]$seconds) {
    if ($seconds -lt 0) { $seconds = 0 }
    $s = [int][math]::Floor($seconds)
    $d = [int][math]::Floor($s / 86400)
    $h = [int][math]::Floor(($s % 86400) / 3600)
    $m = [int][math]::Floor(($s % 3600) / 60)
    if ($d -gt 0) { return '{0}d {1}h' -f $d, $h }
    if ($h -gt 0) { return '{0}h {1}m' -f $h, $m }
    return '{0}m' -f $m
}

function Format-Bar([int]$left) {
    $n = [int][math]::Floor(($left + 5) / 10)
    if ($n -lt 0) { $n = 0 }
    if ($n -gt 10) { $n = 10 }
    return ([string][char]0x2588 * $n) + ([string][char]0x2591 * (10 - $n))
}

function Get-Bucket($quota, [string[]]$preferredIds, [string]$suffix) {
    if ($null -eq $quota) { return $null }
    $props = $quota.PSObject.Properties
    foreach ($id in $preferredIds) {
        $p = $props[$id]
        if ($p -and $p.Value -and $p.Value.disabled -ne $true) { return $p.Value }
    }
    foreach ($p in $props) {
        if ($p.Name.EndsWith($suffix) -and $p.Value -and $p.Value.disabled -ne $true) { return $p.Value }
    }
    return $null
}

function Get-RemainingSeconds($bucket) {
    if ($null -eq $bucket) { return $null }
    if ($null -ne $bucket.reset_in_seconds -and ($bucket.reset_in_seconds -is [ValueType])) {
        $sec = [double]$bucket.reset_in_seconds
        if ($sec -gt 0) { return $sec }
    }
    if ($bucket.reset_time) {
        try {
            $ts = [DateTimeOffset]::Parse([string]$bucket.reset_time)
            if ($ts.ToUnixTimeSeconds() -gt 0) {
                $diff = ($ts - $now).TotalSeconds
                if ($diff -gt 0) { return $diff }
            }
        } catch { }
    }
    return $null
}

function Format-Limit([string]$label, $bucket, [double]$winSeconds, [string]$clockFmt) {
    if ($null -eq $bucket) { return '' }
    $hasFrac = ($null -ne $bucket.remaining_fraction -and ($bucket.remaining_fraction -is [ValueType]))
    $hasAmt = ($null -ne $bucket.remaining_amount -and ($bucket.remaining_amount -is [ValueType]))
    if ($hasFrac) {
        $rf = [double]$bucket.remaining_fraction
        $left = [int][math]::Floor($rf * 100.0 + 0.5)
        if ($left -lt 0) { $left = 0 }
        if ($left -gt 100) { $left = 100 }
        $col = $green
        if ($left -le 40) { $col = $yellow }
        if ($left -le 15) { $col = $red }
        $out = '{0} {1}{2} {3}/100 left{4}' -f $label, $col, (Format-Bar $left), $left, $rst
    } elseif ($hasAmt) {
        $out = '{0} {1} left' -f $label, $bucket.remaining_amount
    } else {
        return ''
    }

    $rem = Get-RemainingSeconds $bucket
    if ($null -eq $rem -or $rem -le 0) { return $out }

    $resetLocal = $now.AddSeconds($rem).ToLocalTime()
    $out += ' {0}{1} resets in {2} ({3}){4}' -f $dim, [char]0x00B7, (Format-Duration $rem), $resetLocal.ToString($clockFmt), $rst

    # Pace: wait until 5% of the window has passed before projecting exhaustion.
    if ($hasFrac) {
        $rf = [double]$bucket.remaining_fraction
        $elapsed = $winSeconds - $rem
        if ($rf -gt 0.0 -and $rf -lt 1.0 -and $elapsed -ge ($winSeconds / 20.0)) {
            $outSec = $rf * $elapsed / (1.0 - $rf)
            if ($outSec -lt $rem) {
                $outLocal = $now.AddSeconds($outSec).ToLocalTime()
                $out += ' {0}{1} runs out ~{2}{3}' -f $red, [char]0x26A0, $outLocal.ToString($clockFmt), $rst
            }
        }
    }
    return $out
}

# ---- line 1 -------------------------------------------------------------------------------
$model = '?'
if ($data.model) {
    if ($data.model.display_name) { $model = [string]$data.model.display_name }
    elseif ($data.model.id) { $model = [string]$data.model.id }
}

$dir = ''
if ($data.workspace) {
    if ($data.workspace.current_dir) { $dir = [string]$data.workspace.current_dir }
    elseif ($data.workspace.project_dir) { $dir = [string]$data.workspace.project_dir }
}
if (-not $dir -and $data.cwd) { $dir = [string]$data.cwd }
if (-not $dir) { $dir = (Get-Location).Path }

$folder = Split-Path -Path $dir -Leaf
if (-not $folder) { $folder = $dir }

$line1 = "$cyan$model$rst$sep$folder"

# --no-optional-locks: never take git's index lock, so this can't clash with git commands agy runs
$branch = $null
try {
    $branch = (git --no-optional-locks -C $dir symbolic-ref --short -q HEAD 2>$null)
    if (-not $branch) { $branch = (git --no-optional-locks -C $dir rev-parse --short HEAD 2>$null) }
} catch { }
if ($branch) {
    $branch = ([string]$branch).Trim()
    $dirty = ''
    try {
        $status = git --no-optional-locks -C $dir status --porcelain 2>$null | Select-Object -First 1
        if ($status) { $dirty = '*' }
    } catch { }
    $line1 += "$sep$mag$([char]0x2387) $branch$dirty$rst"
}

$ctx = $null
if ($data.context_window) {
    if ($null -ne $data.context_window.used_percentage -and ($data.context_window.used_percentage -is [ValueType])) {
        $ctx = [double]$data.context_window.used_percentage
    } elseif ($null -ne $data.context_window.remaining_percentage -and ($data.context_window.remaining_percentage -is [ValueType])) {
        $ctx = 100.0 - [double]$data.context_window.remaining_percentage
    }
}
if ($null -ne $ctx) {
    $pct = [int][math]::Floor($ctx + 0.5)
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    $col = $green
    if ($pct -ge 60) { $col = $yellow }
    if ($pct -ge 85) { $col = $red }
    $line1 += "$sep$col" + "ctx $pct%" + "$rst"
}

# ---- line 2: plan quotas ------------------------------------------------------------------
$mstr = ''
if ($data.model) { $mstr = ('{0} {1}' -f $data.model.id, $data.model.display_name).ToLowerInvariant() }
$is3p = $mstr -match 'claude|opus|sonnet|haiku|gpt|(^|[^a-z])o[134]([^0-9]|$)'
$ids5 = if ($is3p) { @('3p-5h', 'gemini-5h') } else { @('gemini-5h', '3p-5h') }
$idsw = if ($is3p) { @('3p-weekly', 'gemini-weekly') } else { @('gemini-weekly', '3p-weekly') }

$b5 = Get-Bucket $data.quota $ids5 '-5h'
$bw = Get-Bucket $data.quota $idsw '-weekly'
$five = Format-Limit '5h' $b5 18000 'HH:mm'
$week = Format-Limit 'week' $bw 604800 'ddd HH:mm'

$line2Parts = @()
if ($five) { $line2Parts += $five }
if ($week) { $line2Parts += $week }
$line2 = $line2Parts -join $sep

# ---- line 3: session details --------------------------------------------------------------
$parts = @()
if ($data.model -and $data.model.effort) { $parts += "effort $($data.model.effort)" }
if ($data.plan_tier) { $parts += [string]$data.plan_tier }
if ($data.cost -and $null -ne $data.cost.estimated -and ($data.cost.estimated -is [ValueType])) {
    $parts += ('${0:0.00}' -f [double]$data.cost.estimated)
}
$line3 = $parts -join $sep

[Console]::Out.WriteLine($line1)
if ($line2) { [Console]::Out.WriteLine($line2) }
if ($line3) { [Console]::Out.WriteLine($line3) }
exit 0
