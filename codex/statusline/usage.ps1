[CmdletBinding()]
param(
    [switch]$Once,
    [string]$Sessions = $(if ($env:CODEX_HOME) { Join-Path $env:CODEX_HOME 'sessions' } else { Join-Path $HOME '.codex/sessions' })
)

function Read-CodexLimits {
    # Read only recent records. Never print transcript contents.
    $files = Get-ChildItem -LiteralPath $Sessions -Filter 'rollout-*.jsonl' -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 8
    $stamp = ($files | ForEach-Object { $_.LastWriteTimeUtc.Ticks }) -join ","
    if ($stamp -eq $script:lastStamp -and $sample) { return $sample }
    $script:lastStamp = $stamp
    foreach ($file in $files) {
        $lines = @(Get-Content -LiteralPath $file.FullName -Encoding UTF8 -Tail 300 -ErrorAction SilentlyContinue)
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            if ($lines[$i] -notmatch '"rate_limits"\s*:\s*\{') { continue }
            try { $event = $lines[$i] | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            $limits = $event.payload.rate_limits
            if ($event.payload.type -ne 'token_count' -or !$limits) { continue }
            if ($limits.limit_id -and $limits.limit_id -ne 'codex') { continue }
            return $event
        }
    }
}

function Format-CodexWindow($window, $label, $now, $width) {
    $prefix = '  {0,-4}   ' -f $label
    if ($null -eq $window.used_percent -or -not ($window.used_percent -is [ValueType])) { return $prefix + 'Unavailable' }
    $maxLen = [math]::Max(20, $width - 1)
    $left = [math]::Min(100.0,[math]::Max(0.0,100.0 - [double]$window.used_percent))
    $pct = '   {0,3:0}% left' -f $left
    $resets = ''
    $clock = ''
    $pace = ''
    if ($null -ne $window.resets_at -and ($window.resets_at -is [ValueType])) {
        $epoch = [long]$window.resets_at
        if ($epoch -gt 0 -and $epoch -le 253402300799) {
            $reset = [DateTimeOffset]::FromUnixTimeSeconds($epoch).ToLocalTime()
            $delta = $reset - $now
            if ($delta.TotalSeconds -le 0) { return $prefix + 'Reset passed    Waiting for fresh usage' }
            $until = if ($delta.Days) { '{0}d {1}h' -f $delta.Days,$delta.Hours }
                     elseif ($delta.Hours) { '{0}h {1}m' -f $delta.Hours,$delta.Minutes }
                     else { '{0}m' -f [math]::Ceiling($delta.TotalMinutes) }
            $resets = '   resets in ' + $until
            $clock = ' (' + $reset.ToString('ddd dd MMM HH:mm') + ')'

            # Pace warning: wait until 5% of the window has elapsed before projecting exhaustion.
            $winSeconds = if ($window.window_minutes -is [ValueType] -and [double]$window.window_minutes -gt 0) { [double]$window.window_minutes * 60.0 } else { 0.0 }
            $remSeconds = $delta.TotalSeconds
            $used = [double]$window.used_percent
            if ($winSeconds -gt 0 -and $used -gt 0.0 -and $used -lt 100.0) {
                $elapsed = $winSeconds - $remSeconds
                if ($elapsed -ge ($winSeconds / 20.0)) {
                    $outSec = ((100.0 - $used) * $elapsed) / $used
                    if ($outSec -lt $remSeconds) {
                        $outLocal = $now.AddSeconds($outSec).ToLocalTime()
                        $clockFmt = if ($winSeconds -le 86400) { 'HH:mm' } else { 'ddd HH:mm' }
                        $pace = '  ' + [char]0x26A0 + ' runs out ~' + $outLocal.ToString($clockFmt)
                    }
                }
            }
        }
    }

    $baseLen = $prefix.Length + $pct.Length
    if ($resets -and ($baseLen + 5 + $resets.Length) -gt $maxLen) {
        $pct = ' {0,3:0}%' -f $left
        $resets = '  in ' + $until
        $baseLen = $prefix.Length + $pct.Length
    }

    $suffix = if ($pace -and $clock -and ($baseLen + 5 + $resets.Length + $clock.Length + $pace.Length) -le $maxLen) {
        $resets + $clock + $pace
    } elseif ($pace -and ($baseLen + 5 + $resets.Length + $pace.Length) -le $maxLen) {
        $resets + $pace
    } elseif ($clock -and ($baseLen + 5 + $resets.Length + $clock.Length) -le $maxLen) {
        $resets + $clock
    } else {
        $resets
    }

    $size = [math]::Max(5,[math]::Min(20,$maxLen - $baseLen - $suffix.Length))
    $full = [int][math]::Floor($size * $left / 100)
    if ($left -gt 0 -and !$full) { $full = 1 }
    $bar = ([string][char]0x2588 * $full) + ([string][char]0x2591 * ($size - $full))
    return $prefix + $bar + $pct + $suffix
}

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
if (!$Once) { Clear-Host }
$sample = $null
do {
    $latest = Read-CodexLimits
    if ($latest) { $sample = $latest }
    $width = if ($Once) { 100 } else { $Host.UI.RawUI.WindowSize.Width }
    $now = [DateTimeOffset]::Now
    $rows = if ($sample) {
        foreach ($window in @($sample.payload.rate_limits.primary,$sample.payload.rate_limits.secondary)) {
            if ($null -eq $window -or -not ($window.window_minutes -is [ValueType])) { continue }
            $mins = [int][math]::Floor([double]$window.window_minutes)
            if ($mins -le 0) { continue }
            $label = switch ($mins) {
                300 { '5h' }
                10080 { 'Week' }
                default { "${mins}m" }
            }
            Format-CodexWindow $window $label $now $width
        }
    }
    if (!$rows) { $rows = '  Waiting for Codex usage data. Send a prompt in Codex.' }
    if ($Once) { $rows; break }
    $rows = @($rows)
    $drawWidth = [math]::Max(1, $width - 1)
    for ($i = 0; $i -lt 2; $i++) {
        $row = [string]$rows[$i]
        $color = 'Gray'
        if ($row -match '(\d+)%(?: left)?') {
            $color = if ([int]$Matches[1] -le 15) { 'Red' } elseif ([int]$Matches[1] -le 40) { 'Yellow' } else { 'Green' }
        }
        [Console]::SetCursorPosition(0,$i)
        $paceIdx = $row.IndexOf([char]0x26A0)
        if ($paceIdx -ge 0 -and $paceIdx -lt $drawWidth) {
            $main = $row.Substring(0, $paceIdx)
            $warn = $row.Substring($paceIdx).PadRight([math]::Max(0, $drawWidth - $paceIdx))
            if ($warn.Length -gt ($drawWidth - $paceIdx)) { $warn = $warn.Substring(0, $drawWidth - $paceIdx) }
            Write-Host $main -NoNewline -ForegroundColor $color
            Write-Host $warn -NoNewline -ForegroundColor Red
        } else {
            Write-Host $row.PadRight($drawWidth).Substring(0,$drawWidth) -NoNewline -ForegroundColor $color
        }
    }
    Start-Sleep -Seconds 10
} while ($true)
