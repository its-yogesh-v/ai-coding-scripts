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
    if ($null -eq $window.used_percent) { return $prefix + 'Unavailable' }
    $suffix = ''
    if ($window.resets_at) {
        $reset = [DateTimeOffset]::FromUnixTimeSeconds($window.resets_at).ToLocalTime()
        $delta = $reset - $now
        if ($delta.TotalSeconds -le 0) { return $prefix + 'Reset passed    Waiting for fresh usage' }
        $until = if ($delta.Days) { '{0}d {1}h' -f $delta.Days,$delta.Hours }
                 elseif ($delta.Hours) { '{0}h {1}m' -f $delta.Hours,$delta.Minutes }
                 else { '{0}m' -f [math]::Ceiling($delta.TotalMinutes) }
        $suffix = '     resets ' + $reset.ToString('ddd dd MMM HH:mm')
        if ($width -ge 78) { $suffix += '    in ' + $until }
    }
    $left = [math]::Min(100.0,[math]::Max(0.0,100.0 - $window.used_percent))
    $size = [math]::Max(5,[math]::Min(20,$width - $suffix.Length - 26))
    $full = [int][math]::Floor($size * $left / 100)
    if ($left -gt 0 -and !$full) { $full = 1 }
    $bar = ([string][char]0x2588 * $full) + ([string][char]0x2591 * ($size - $full))
    return $prefix + $bar + ('   {0,3:0}% left' -f $left) + $suffix
}

if (!$Once) { Clear-Host }
$sample = $null
do {
    $latest = Read-CodexLimits
    if ($latest) { $sample = $latest }
    $width = if ($Once) { 100 } else { $Host.UI.RawUI.WindowSize.Width }
    $now = [DateTimeOffset]::Now
    $rows = if ($sample) {
        foreach ($window in @($sample.payload.rate_limits.primary,$sample.payload.rate_limits.secondary)) {
            $label = switch ($window.window_minutes) {
                300 { '5h' }
                10080 { 'Week' }
                default { if ($window.window_minutes) { "$($window.window_minutes)m" } }
            }
            if ($label) { Format-CodexWindow $window $label $now $width }
        }
    }
    if (!$rows) { $rows = '  Waiting for Codex usage data. Send a prompt in Codex.' }
    if ($Once) { $rows; break }
    $rows = @($rows)
    for ($i = 0; $i -lt 2; $i++) {
        $row = [string]$rows[$i]
        $color = 'Gray'
        if ($row -match '(\d+)% left') {
            $color = if ([int]$Matches[1] -le 15) { 'Red' } elseif ([int]$Matches[1] -le 40) { 'Yellow' } else { 'Green' }
        }
        [Console]::SetCursorPosition(0,$i)
        Write-Host $row.PadRight($width-1).Substring(0,$width-1) -NoNewline -ForegroundColor $color
    }
    Start-Sleep -Seconds 10
} while ($true)
