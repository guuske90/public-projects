# Claude Usage Overlay
# Always-on-top mini overlay (rechtsonder) met je actuele Claude-limieten,
# zoals /usage in Claude Code die toont. Data komt van het officiele
# OAuth usage-endpoint van Anthropic; login wordt gelezen uit
# %USERPROFILE%\.claude\.credentials.json en automatisch ververst.
#
# Start zonder console-venster via "Start Claude Usage Overlay.vbs".

param(
    # 5 minuten: het usage-endpoint is bedoeld voor incidenteel gebruik, niet voor
    # continu pollen. Vaker vragen levert vooral 429's op (ook je desktop-app,
    # browser en Claude Code-sessies tellen mee in dezelfde limiet).
    [int]$IntervalSec = 300,
    [string]$MockFile = "",  # pad naar JSON-bestand met test-data (alleen voor testen)
    [string]$DumpPng = ""    # schrijft na 8s een self-render van de UI naar dit pad (debug)
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing

# --- Slechts 1 instantie tegelijk ---------------------------------------
$mutex = New-Object System.Threading.Mutex($false, 'ClaudeUsageOverlayMutex')
$mutexAcquired = $false
try { $mutexAcquired = $mutex.WaitOne(0, $false) }
catch [System.Threading.AbandonedMutexException] { $mutexAcquired = $true }  # vorige instantie gecrasht: overnemen
if (-not $mutexAcquired) { exit }

# --- Instellingen (positie) ----------------------------------------------
$SettingsDir  = Join-Path $env:LOCALAPPDATA 'ClaudeUsageOverlay'
$SettingsFile = Join-Path $SettingsDir 'settings.json'
$Settings = $null
if (Test-Path $SettingsFile) {
    try { $Settings = Get-Content $SettingsFile -Raw | ConvertFrom-Json } catch { $Settings = $null }
}

# Opgeslagen interval gebruiken, tenzij expliciet via parameter opgegeven
if (-not $PSBoundParameters.ContainsKey('IntervalSec') -and $Settings -and $Settings.PSObject.Properties['intervalSec']) {
    $IntervalSec = [int]$Settings.intervalSec
}
if ($IntervalSec -lt 60) { $IntervalSec = 60 }

function Get-ConfigJson {
    return (@{
        intervalSec  = [int]$sync.IntervalSec
        compact      = [bool]$script:Compact
        bgIdleAlpha  = [int]$script:BgIdleAlpha
        bgHoverAlpha = [int]$script:BgHoverAlpha
        showCredits  = [bool]$script:ShowCredits
        creditsInDot = [bool]$script:CreditsInDot
        overlayVisible = [bool]$script:OverlayVisible
        posResetMin = [int]$script:PosResetMin
        forecastEnabled = [bool]$script:ForecastEnabled
        forecastMode    = [string]$script:ForecastMode
        left         = $window.Left
        bottom       = $script:AnchorBottom
        userMoved    = [bool]$script:UserMoved
    } | ConvertTo-Json)
}

function Save-Settings {
    try {
        if (-not (Test-Path $SettingsDir)) { New-Item -ItemType Directory -Path $SettingsDir | Out-Null }
        Get-ConfigJson | Set-Content $SettingsFile -Encoding utf8
    } catch { }
}

# --- Cache van de laatst opgehaalde usage ------------------------------------
# Zo toont de overlay direct na een herstart cijfers, ook als de API dan
# tijdelijk weigert (429). Beter een waarde van 10 minuten oud dan een leeg paneel.
$UsageCacheFile = Join-Path $SettingsDir 'usage-cache.json'

function Save-UsageCache([string]$json) {
    try {
        if (-not (Test-Path $SettingsDir)) { New-Item -ItemType Directory -Path $SettingsDir | Out-Null }
        @{ savedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); usage = $json } |
            ConvertTo-Json -Depth 5 | Set-Content $UsageCacheFile -Encoding utf8
    } catch { }
}

function Load-UsageCache {
    try {
        if (-not (Test-Path $UsageCacheFile)) { return $null }
        $c = Get-Content $UsageCacheFile -Raw | ConvertFrom-Json
        if (-not $c.usage) { return $null }
        return @{ Json = [string]$c.usage
                  SavedAt = [DateTimeOffset]::FromUnixTimeSeconds([long]$c.savedAt).LocalDateTime }
    } catch { return $null }
}

# --- Verbruiksgeschiedenis + forecast ("Tesla-modus") ------------------------
$HistoryFile = Join-Path $SettingsDir 'history.csv'
$script:History = @{}   # key -> ArrayList van @{ T = epoch-sec; P = percentage }

function Load-History {
    if (-not (Test-Path $HistoryFile)) { return }
    $cut = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - (7 * 86400)
    $keep = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($line in [System.IO.File]::ReadAllLines($HistoryFile)) {
            $parts = $line -split ';'
            if ($parts.Count -ne 3) { continue }
            $t = 0L
            if (-not [long]::TryParse($parts[0], [ref]$t)) { continue }
            if ($t -lt $cut) { continue }
            $p = 0.0
            if (-not [double]::TryParse($parts[2], [Globalization.NumberStyles]::Float,
                    [Globalization.CultureInfo]::InvariantCulture, [ref]$p)) { continue }
            $key = $parts[1]
            if (-not $script:History.ContainsKey($key)) { $script:History[$key] = New-Object System.Collections.ArrayList }
            [void]$script:History[$key].Add(@{ T = $t; P = $p })
            $keep.Add($line)
        }
        [System.IO.File]::WriteAllLines($HistoryFile, $keep)
    } catch { }
}

function Write-ErrorLog([string]$where, $err) {
    try {
        $line = ('{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $where, $err)
        Add-Content -Path (Join-Path $SettingsDir 'error.log') -Value $line -Encoding utf8
    } catch { }
}

function Add-UsageHistory([string]$key, [double]$pct) {
    $t = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not $script:History.ContainsKey($key)) { $script:History[$key] = New-Object System.Collections.ArrayList }
    [void]$script:History[$key].Add(@{ T = $t; P = $pct })
    try {
        if (-not (Test-Path $SettingsDir)) { New-Item -ItemType Directory -Path $SettingsDir | Out-Null }
        Add-Content -Path $HistoryFile -Encoding ascii -Value ('{0};{1};{2}' -f $t, $key,
            $pct.ToString('0.##', [Globalization.CultureInfo]::InvariantCulture))
    } catch {
        Write-ErrorLog 'Add-UsageHistory' $_.Exception.Message
    }
}

function Format-Hours([double]$h) {
    if ($h -lt 1) { return ('{0}m' -f [int][Math]::Round($h * 60)) }
    if ($h -lt 24) { return ('{0:0.#}u' -f $h) }
    return ('{0}d {1}u' -f [int][Math]::Floor($h / 24), [int][Math]::Round($h % 24))
}

# Forecast op basis van het verbruikstempo. States:
#   none      - geen prognose mogelijk (geen reset-tijd of verlopen)
#   measuring - nog te weinig meetdata
#   ok        - prognose beschikbaar, reset wordt gehaald
#   risk      - limiet raakt bij dit tempo vol voor de reset
#
# Weeklimieten rekenen standaard met het gemiddelde SINDS DE RESET (dus inclusief
# nachten en pauzes). Een recent burst-venster doortrekken over dagen geeft anders
# vals alarm: vier uur intensief werken zou dan gelden als 24/7-tempo.
# De 5-uurs sessielimiet gebruikt wel het recente tempo; daar is een burst
# juist representatief voor de rest van het korte venster.
function Get-ForecastInfo([string]$key, [double]$pctNow, $resetsAt) {
    $ret = @{ State = 'none'; Basis = ''; SpanH = 0.0; RatePerHour = 0.0; ProjectedPct = -1.0
              EtaH = 0.0; Slowdown = 0; ResetH = 0.0; NeedH = 0.0 }
    if ($null -eq $resetsAt) { return $ret }
    $ret.ResetH = ($resetsAt - [DateTimeOffset]::Now).TotalHours
    if ($ret.ResetH -le 0.1) { return $ret }

    $isSession = ($key -match 'session|five_hour')
    $periodH = if ($isSession) { 5.0 } else { 168.0 }
    if ($ret.ResetH -gt $periodH) { $ret.ResetH = $periodH }
    $elapsedH = $periodH - $ret.ResetH
    $useSinceReset = (-not $isSession) -and ($script:ForecastMode -ne 'recent')

    if ($useSinceReset) {
        # Gemiddeld tempo over de hele verstreken periode; geen meetgeschiedenis nodig.
        $ret.Basis = 'gemiddelde sinds reset'
        $ret.SpanH = $elapsedH
        $ret.NeedH = $periodH * 0.1        # minstens 10% van de periode verstreken
        if ($elapsedH -lt $ret.NeedH) { $ret.State = 'measuring'; return $ret }
        $ratePerHour = $pctNow / $elapsedH
    } else {
        $ret.Basis = 'recent tempo'
        if (-not $script:History.ContainsKey($key)) { $ret.State = 'measuring'; return $ret }
        $list = $script:History[$key]
        if ($list.Count -lt 3) { $ret.State = 'measuring'; return $ret }

        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        if ($isSession) { $windowSec = 5400; $minSpanSec = 1200 }      # 1,5u venster, min 20 min
        else { $windowSec = 129600; $minSpanSec = 21600 }              # 36u venster, min 6u
        $ret.NeedH = $minSpanSec / 3600.0

        # oudste bruikbare meetpunt: binnen het venster en na de laatste reset-dip
        $old = $null
        $newerP = $pctNow
        for ($i = $list.Count - 1; $i -ge 0; $i--) {
            $s = $list[$i]
            if (($now - $s.T) -gt $windowSec) { break }
            if ($s.P -gt ($newerP + 5)) { break }   # ouder punt hoger: er zat een reset tussen
            $old = $s
            $newerP = $s.P
        }
        if ($null -eq $old) { $ret.State = 'measuring'; return $ret }
        $spanSec = $now - $old.T
        $ret.SpanH = $spanSec / 3600.0
        if ($spanSec -lt $minSpanSec) { $ret.State = 'measuring'; return $ret }
        $ratePerHour = ($pctNow - $old.P) / ($spanSec / 3600.0)
    }

    $ret.RatePerHour = $ratePerHour
    $proj = $pctNow + ($ratePerHour * $ret.ResetH)
    $ret.ProjectedPct = [Math]::Min(100.0, [Math]::Max(0.0, $proj))

    if ($ratePerHour -le 0.2) { $ret.State = 'ok'; return $ret }
    $etaH = (100.0 - $pctNow) / $ratePerHour
    if ($etaH -ge $ret.ResetH) { $ret.State = 'ok'; return $ret }

    $allowedRate = (100.0 - $pctNow) / $ret.ResetH
    $slowdown = [int][Math]::Round((1.0 - ($allowedRate / $ratePerHour)) * 100)
    if ($slowdown -lt 5) { $ret.State = 'ok'; return $ret }
    $ret.State = 'risk'; $ret.EtaH = $etaH; $ret.Slowdown = $slowdown
    return $ret
}

Load-History

# --- Gedeelde staat met achtergrond-worker -------------------------------
$sync = [hashtable]::Synchronized(@{
    IntervalSec = $IntervalSec
    MockFile    = $MockFile
    Force       = $false
    Fresh       = $false
    Json        = $null
    Error       = $null
    Updated     = $null
    LastGood    = $null
    Backoff     = 0
    Stop        = $false
})

# --- Worker: haalt usage op in een eigen runspace (UI blijft vloeiend) ---
$workerScript = {
    param($sync)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $credPath = Join-Path $env:USERPROFILE '.claude\.credentials.json'
    $tokenUri = 'https://platform.claude.com/v1/oauth/token'
    $usageUri = 'https://api.anthropic.com/api/oauth/usage'
    $clientId = '9d1c250a-e61b-44d9-88ed-5944d1962f5e'   # publieke client-id van Claude Code

    while (-not $sync.Stop) {
        $sync.Force = $false
        try {
            if ($sync.MockFile) {
                $sync.Json = Get-Content $sync.MockFile -Raw
                $sync.Error = $null
            } else {
                if (-not (Test-Path $credPath)) { throw 'NO_TOKEN' }
                $creds = Get-Content $credPath -Raw | ConvertFrom-Json
                $oauth = $creds.claudeAiOauth
                if (-not $oauth -or -not $oauth.accessToken) { throw 'NO_TOKEN' }

                # Token verversen als hij (bijna) verlopen is
                $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                if ($oauth.expiresAt -and $oauth.refreshToken -and ($oauth.expiresAt -lt ($nowMs + 120000))) {
                    $body = @{ grant_type = 'refresh_token'; refresh_token = $oauth.refreshToken; client_id = $clientId } | ConvertTo-Json
                    $resp = Invoke-RestMethod -Uri $tokenUri -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 20 `
                        -UserAgent 'claude-cli/2.1.209 (external, cli)'
                    $oauth.accessToken = $resp.access_token
                    if ($resp.refresh_token) { $oauth.refreshToken = $resp.refresh_token }
                    if ($resp.expires_in)   { $oauth.expiresAt = $nowMs + ([long]$resp.expires_in * 1000) }
                    $creds | ConvertTo-Json -Depth 15 | Set-Content $credPath -Encoding utf8
                }

                $headers = @{
                    'Authorization'  = "Bearer $($oauth.accessToken)"
                    'anthropic-beta' = 'oauth-2025-04-20'
                }
                $usage = Invoke-RestMethod -Uri $usageUri -Headers $headers -TimeoutSec 20 `
                    -UserAgent 'claude-cli/2.1.209 (external, cli)'
                $sync.Json = $usage | ConvertTo-Json -Depth 15
                $sync.Error = $null
            }
            $sync.Backoff = 0
            $sync.LastGood = Get-Date
        } catch {
            $msg = $_.Exception.Message
            if ($msg -eq 'NO_TOKEN') {
                $sync.Error = 'NO_TOKEN'
            } elseif ($msg -match '429|Too Many') {
                # rate limit: rustig aan doen en vanzelf herstellen
                $sync.Error = 'RATE_LIMIT'
                if ($sync.Backoff -lt 120) { $sync.Backoff = 120 }
                else { $sync.Backoff = [Math]::Min([int]$sync.Backoff * 2, 600) }
            } elseif ($msg -match '401|Unauthorized') {
                $sync.Error = 'Token verlopen of ongeldig (401). Log opnieuw in.'
            } else {
                $sync.Error = $msg
            }
        }

        # Servicestatus van status.claude.com (werkt ook zonder login);
        # summary.json bevat ook componenten en actuele incidenten
        try {
            $st = Invoke-RestMethod -Uri 'https://status.claude.com/api/v2/summary.json' -TimeoutSec 15
            $sync.StatusJson = $st | ConvertTo-Json -Depth 12
        } catch {
            $sync.StatusJson = $null
        }

        $sync.Updated = Get-Date
        $sync.Fresh = $true

        # Wachten tot volgend interval (of langer bij backoff), direct door bij Force/Stop
        $waitSec = [Math]::Max([int]$sync.IntervalSec, [int]$sync.Backoff)
        for ($i = 0; $i -lt $waitSec; $i++) {
            if ($sync.Force -or $sync.Stop) { break }
            Start-Sleep -Seconds 1
        }
    }
}

$runspace = [runspacefactory]::CreateRunspace()
$runspace.Open()
$worker = [powershell]::Create()
$worker.Runspace = $runspace
[void]$worker.AddScript($workerScript).AddArgument($sync)
$workerHandle = $worker.BeginInvoke()

# --- UI -------------------------------------------------------------------
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Claude usage" Width="300" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize" ShowActivated="False">
  <Border x:Name="RootBorder" CornerRadius="12" Background="#F0191A20"
          BorderBrush="#33FFFFFF" BorderThickness="1" Padding="14,11,14,9">
    <StackPanel>
      <DockPanel>
        <Button x:Name="CloseBtn" DockPanel.Dock="Right" Width="20" Height="20"
                Background="Transparent" BorderThickness="0" Foreground="#77FFFFFF"
                FontFamily="Segoe MDL2 Assets" FontSize="10" Content="&#xE711;" Cursor="Hand"/>
        <Button x:Name="CompactBtn" DockPanel.Dock="Right" Width="20" Height="20"
                Background="Transparent" BorderThickness="0" Foreground="#77FFFFFF"
                FontFamily="Segoe MDL2 Assets" FontSize="10" Content="&#xE70E;" Cursor="Hand"
                Margin="0,0,2,0"/>
        <Button x:Name="SyncBtn" DockPanel.Dock="Right" Width="20" Height="20"
                Background="Transparent" BorderThickness="0" Foreground="#77FFFFFF"
                FontFamily="Segoe MDL2 Assets" FontSize="10" Content="&#xE72C;" Cursor="Hand"
                Margin="0,0,2,0" ToolTip="Nu verversen"/>
        <Button x:Name="GearBtn" DockPanel.Dock="Right" Width="20" Height="20"
                Background="Transparent" BorderThickness="0" Foreground="#77FFFFFF"
                FontFamily="Segoe MDL2 Assets" FontSize="10" Content="&#xE713;" Cursor="Hand"
                Margin="0,0,2,0" ToolTip="Instellingen"/>
        <Ellipse x:Name="StatusDot" Width="8" Height="8" Fill="#777777" VerticalAlignment="Center"/>
        <TextBlock Text="Claude usage" Foreground="#EDEDED" FontWeight="SemiBold"
                   FontSize="13" Margin="8,0,0,0" VerticalAlignment="Center"/>
      </DockPanel>
      <StackPanel x:Name="RowsHost" Margin="0,10,0,0"/>
      <Border Height="1" Background="#22FFFFFF" Margin="0,3,0,7"/>
      <DockPanel x:Name="StatusRow">
        <Ellipse x:Name="SvcDot" Width="7" Height="7" Fill="#777777" VerticalAlignment="Center"/>
        <TextBlock x:Name="SvcText" FontSize="10.5" Foreground="#BBFFFFFF"
                   Margin="7,0,0,0" VerticalAlignment="Center" Text="Status ophalen..."/>
      </DockPanel>
      <TextBlock x:Name="FooterText" FontSize="10" Foreground="#88FFFFFF"
                 Margin="0,6,0,0" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis"
                 Text="Laden..."/>
    </StackPanel>
  </Border>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)
$RootBorder = $window.FindName('RootBorder')
$RowsHost   = $window.FindName('RowsHost')
$FooterText = $window.FindName('FooterText')
$StatusDot  = $window.FindName('StatusDot')
$CloseBtn   = $window.FindName('CloseBtn')
$CompactBtn = $window.FindName('CompactBtn')
$SyncBtn    = $window.FindName('SyncBtn')
$GearBtn    = $window.FindName('GearBtn')
$StatusRow  = $window.FindName('StatusRow')
$SvcDot     = $window.FindName('SvcDot')
$SvcText    = $window.FindName('SvcText')

# Instelbare opties (met defaults), overschreven door settings.json
$script:BgIdleAlpha  = 70    # dekking in rust (%)
$script:BgHoverAlpha = 94    # dekking bij hover (%)
$script:ShowCredits  = $true # extra usage (credits)-balk tonen
$script:CreditsInDot = $true # credits meetellen in het statusbolletje
$script:ForecastEnabled = $true          # forecast/tempo-waarschuwingen
$script:ForecastMode = 'sinceReset'      # 'sinceReset' (rustig) of 'recent' (gevoelig)
$script:OverlayVisible = $true           # paneel zichtbaar of alleen tray-icoon
$script:MaxPct = 0.0                      # hoogste limiet, voor tray-kleur
$script:PosResetMin = 0                   # positie automatisch resetten elke N min (0 = uit)
$script:NextPosReset = $null              # tijdstip van de volgende auto-reset
if ($Settings) {
    if ($Settings.PSObject.Properties['bgIdleAlpha'])  { $script:BgIdleAlpha  = [int]$Settings.bgIdleAlpha }
    if ($Settings.PSObject.Properties['bgHoverAlpha']) { $script:BgHoverAlpha = [int]$Settings.bgHoverAlpha }
    if ($Settings.PSObject.Properties['showCredits'])  { $script:ShowCredits  = [bool]$Settings.showCredits }
    if ($Settings.PSObject.Properties['creditsInDot']) { $script:CreditsInDot = [bool]$Settings.creditsInDot }
    if ($Settings.PSObject.Properties['forecastEnabled']) { $script:ForecastEnabled = [bool]$Settings.forecastEnabled }
    if ($Settings.PSObject.Properties['forecastMode'] -and $Settings.forecastMode -eq 'recent') { $script:ForecastMode = 'recent' }
    if ($Settings.PSObject.Properties['overlayVisible']) { $script:OverlayVisible = [bool]$Settings.overlayVisible }
    if ($Settings.PSObject.Properties['posResetMin']) { $script:PosResetMin = [int]$Settings.posResetMin }
}
$script:BgIdleAlpha  = [Math]::Min(100, [Math]::Max(10, $script:BgIdleAlpha))
$script:BgHoverAlpha = [Math]::Min(100, [Math]::Max(30, $script:BgHoverAlpha))

# Achtergrond: doorzichtig in rust, dekkend bij hover
function Set-BackgroundColor([Windows.Media.Color]$color) {
    $anim = New-Object Windows.Media.Animation.ColorAnimation
    $anim.To = $color
    $anim.Duration = [Windows.Duration]([TimeSpan]::FromMilliseconds(160))
    $script:BgBrush.BeginAnimation([Windows.Media.SolidColorBrush]::ColorProperty, $anim)
}

function Update-BgColors {
    $idleHex  = '{0:X2}' -f [int][Math]::Round(255.0 * $script:BgIdleAlpha / 100.0)
    $hoverHex = '{0:X2}' -f [int][Math]::Round(255.0 * $script:BgHoverAlpha / 100.0)
    $script:BgIdleColor  = [Windows.Media.Color][Windows.Media.ColorConverter]::ConvertFromString("#$idleHex" + '191A20')
    $script:BgHoverColor = [Windows.Media.Color][Windows.Media.ColorConverter]::ConvertFromString("#$hoverHex" + '191A20')
    if ($RootBorder.IsMouseOver) { Set-BackgroundColor $script:BgHoverColor }
    else { Set-BackgroundColor $script:BgIdleColor }
}

$script:BgIdleColor  = [Windows.Media.Color][Windows.Media.ColorConverter]::ConvertFromString('#B3191A20')
$script:BgHoverColor = [Windows.Media.Color][Windows.Media.ColorConverter]::ConvertFromString('#F0191A20')
$script:BgBrush = New-Object Windows.Media.SolidColorBrush($script:BgIdleColor)
$RootBorder.Background = $script:BgBrush
Update-BgColors

$RootBorder.Add_MouseEnter({ Set-BackgroundColor $script:BgHoverColor })
$RootBorder.Add_MouseLeave({ Set-BackgroundColor $script:BgIdleColor })

$script:UserMoved = $false
if ($Settings -and $Settings.PSObject.Properties['userMoved']) { $script:UserMoved = [bool]$Settings.userMoved }
$script:Rows = @()          # per balk: @{ ResetText = TextBlock; ResetsAt = DateTimeOffset of $null }
$script:AnchorBottom = 0.0  # vaste onderkant; venster groeit omhoog
$script:PkceVerifier = $null
$script:LoginUiShown = $false
$script:LastJson = $null
$script:Compact = $false
if ($Settings -and $Settings.PSObject.Properties['compact']) { $script:Compact = [bool]$Settings.compact }
$ClientId = '9d1c250a-e61b-44d9-88ed-5944d1962f5e'   # publieke client-id van Claude Code
$NormalWidth  = 300.0
$CompactWidth = 220.0

$FontFam = New-Object Windows.Media.FontFamily 'Segoe UI'

function Get-TrackWidth { return ([double]$window.Width - 32.0) }

function Set-WindowWidth([double]$w) {
    if ([Math]::Abs($window.Width - $w) -lt 0.5) { return }
    $right = $window.Left + $window.Width
    $window.Width = $w
    $window.Left = $right - $w
}

function Get-BarColor([double]$pct) {
    if ($pct -ge 90) { return '#F25757' }
    if ($pct -ge 70) { return '#F2A93B' }
    return '#57C77A'
}

function Get-FullBucketLabel([string]$key) {
    switch ($key) {
        'five_hour'            { return 'Sessie (5 uur)' }
        'seven_day'            { return 'Week - alle modellen' }
        'seven_day_fable'      { return 'Week - Fable' }
        'seven_day_sonnet'     { return 'Week - Sonnet' }
        'seven_day_opus'       { return 'Week - Opus' }
        'seven_day_oauth_apps' { return 'Week - apps' }
        'extra_usage'          { return 'Extra usage (credits)' }
        default                { return ($key -replace '_', ' ') }
    }
}

function Get-ShortBucketLabel([string]$key) {
    switch ($key) {
        'five_hour'            { return 'Sessie' }
        'seven_day'            { return 'Week' }
        'seven_day_fable'      { return 'Fable' }
        'seven_day_sonnet'     { return 'Sonnet' }
        'seven_day_opus'       { return 'Opus' }
        'seven_day_oauth_apps' { return 'Apps' }
        'extra_usage'          { return 'Credits' }
        default                { return ($key -replace '_', ' ') }
    }
}

function Convert-ResetsAt($value) {
    if ($null -eq $value) { return $null }
    try {
        if ($value -is [datetime]) { return [DateTimeOffset]$value }
        if ($value -is [long] -or $value -is [int] -or $value -is [double]) {
            return [DateTimeOffset]::FromUnixTimeSeconds([long]$value)
        }
        return [DateTimeOffset]::Parse([string]$value, [Globalization.CultureInfo]::InvariantCulture)
    } catch { return $null }
}

function Format-Countdown($resetsAt) {
    if ($null -eq $resetsAt) { return '' }
    $delta = $resetsAt - [DateTimeOffset]::Now
    if ($delta.TotalSeconds -le 0) { return 'reset bezig...' }
    if ($delta.TotalDays -ge 1) {
        return ('reset over {0}d {1}u' -f [int][math]::Floor($delta.TotalDays), $delta.Hours)
    }
    if ($delta.TotalHours -ge 1) {
        return ('reset over {0}u {1:d2}m' -f [int][math]::Floor($delta.TotalHours), $delta.Minutes)
    }
    return ('reset over {0}m' -f [int][math]::Ceiling($delta.TotalMinutes))
}

function New-TextBlock([string]$text, [double]$size, [string]$color, [string]$weight) {
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = $text; $tb.FontSize = $size; $tb.FontFamily = $FontFam
    $tb.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($color))
    if ($weight -eq 'bold') { $tb.FontWeight = [Windows.FontWeights]::SemiBold }
    return $tb
}

# Footer blijft altijd één regel (afgekapt met ...); de volledige tekst staat in
# de tooltip. In compacte weergave wordt de korte variant gebruikt.
function Set-Footer([string]$full, [string]$compact = '') {
    if ($script:Compact -and $compact) { $FooterText.Text = $compact }
    else { $FooterText.Text = $full }
    $FooterText.ToolTip = $full
}

function Show-Message([string]$text) {
    $RowsHost.Children.Clear()
    $script:Rows = @()
    $tb = New-TextBlock $text 11 '#CCCCCC' ''
    $tb.TextWrapping = 'Wrap'
    [void]$RowsHost.Children.Add($tb)
}

# --- Ingebouwde login (OAuth met PKCE, zelfde flow als Claude Code) --------
function New-Base64Url([byte[]]$bytes) {
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Start-BrowserLogin {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $vb = New-Object byte[] 32
    $rng.GetBytes($vb)
    $script:PkceVerifier = New-Base64Url $vb
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $challenge = New-Base64Url ($sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($script:PkceVerifier)))
    $redirect = [uri]::EscapeDataString('https://platform.claude.com/oauth/code/callback')
    $scope = [uri]::EscapeDataString('org:create_api_key user:profile user:inference')
    $url = 'https://claude.ai/oauth/authorize?code=true' +
           "&client_id=$ClientId" +
           '&response_type=code' +
           "&redirect_uri=$redirect" +
           "&scope=$scope" +
           "&code_challenge=$challenge" +
           '&code_challenge_method=S256' +
           "&state=$($script:PkceVerifier)"
    Start-Process $url
}

function Complete-BrowserLogin {
    $pasted = ''
    if ($script:LoginCodeBox) { $pasted = $script:LoginCodeBox.Text.Trim() }
    if (-not $script:PkceVerifier) { $script:LoginStatus.Text = 'Klik eerst op "Open login-pagina".'; return }
    if (-not $pasted) { $script:LoginStatus.Text = 'Plak eerst de code uit de browser.'; return }

    $parts = $pasted -split '#', 2
    $body = @{
        grant_type    = 'authorization_code'
        code          = $parts[0]
        client_id     = $ClientId
        redirect_uri  = 'https://platform.claude.com/oauth/code/callback'
        code_verifier = $script:PkceVerifier
    }
    if ($parts.Count -gt 1 -and $parts[1]) { $body.state = $parts[1] }

    try {
        if ($script:LoginConfirmBtn) { $script:LoginConfirmBtn.IsEnabled = $false }
        $script:LoginStatus.Text = 'Bezig met inloggen...'
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $resp = Invoke-RestMethod -Uri 'https://platform.claude.com/v1/oauth/token' -Method Post `
            -ContentType 'application/json' -Body ($body | ConvertTo-Json) -TimeoutSec 30 `
            -Headers @{ 'anthropic-beta' = 'oauth-2025-04-20' } -UserAgent 'claude-cli/2.1.209 (external, cli)'

        $credPath = Join-Path $env:USERPROFILE '.claude\.credentials.json'
        $creds = $null
        if (Test-Path $credPath) {
            try { $creds = Get-Content $credPath -Raw | ConvertFrom-Json } catch { $creds = $null }
        }
        if (-not $creds) { $creds = New-Object PSCustomObject }

        $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $oauth = [PSCustomObject]@{
            accessToken  = $resp.access_token
            refreshToken = $resp.refresh_token
            expiresAt    = $nowMs + ([long]$resp.expires_in * 1000)
            scopes       = @('user:inference', 'user:profile')
        }
        if ($creds.PSObject.Properties['claudeAiOauth']) { $creds.claudeAiOauth = $oauth }
        else { $creds | Add-Member -NotePropertyName claudeAiOauth -NotePropertyValue $oauth }

        $credDir = Split-Path $credPath
        if (-not (Test-Path $credDir)) { New-Item -ItemType Directory -Path $credDir | Out-Null }
        $creds | ConvertTo-Json -Depth 15 | Set-Content $credPath -Encoding utf8

        $script:LoginStatus.Text = 'Gelukt! Usage wordt opgehaald...'
        $script:LoginUiShown = $false
        $sync.Force = $true
    } catch {
        $status = $null
        if ($_.Exception.Response) { try { $status = [int]$_.Exception.Response.StatusCode } catch { } }
        if ($status -eq 429) {
            $script:LoginStatus.Text = 'Even te druk (429). Wacht 1-2 minuten en klik dan nogmaals op Bevestigen - dezelfde code blijft geldig.'
        } elseif ($status -eq 400 -or $status -eq 401 -or $status -eq 403) {
            $script:LoginStatus.Text = 'Code niet (meer) geldig. Haal via knop 1 een nieuwe code op en plak die opnieuw.'
        } else {
            $m = $_.Exception.Message
            if ($m.Length -gt 120) { $m = $m.Substring(0, 120) + '...' }
            $script:LoginStatus.Text = 'Mislukt: ' + $m
        }
    } finally {
        if ($script:LoginConfirmBtn) { $script:LoginConfirmBtn.IsEnabled = $true }
    }
}

function New-LoginButton([string]$text) {
    $btn = New-Object Windows.Controls.Button
    $btn.Content = $text
    $btn.FontSize = 11
    $btn.FontFamily = $FontFam
    $btn.Cursor = 'Hand'
    $btn.Padding = '8,4,8,4'
    $btn.Margin = '0,0,0,8'
    $btn.HorizontalAlignment = 'Left'
    $btn.BorderThickness = 0
    $btn.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#D97757'))
    $btn.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#FFFFFF'))
    return $btn
}

function Show-LoginUI {
    if ($script:LoginUiShown) { return }
    $script:LoginUiShown = $true
    Set-WindowWidth $NormalWidth   # login-formulier heeft de ruimte nodig
    $FooterText.Visibility = 'Visible'
    $RowsHost.Children.Clear()
    $script:Rows = @()

    $msg = New-TextBlock 'Nog niet ingelogd. Log eenmalig in met je Claude-account:' 11 '#CCCCCC' ''
    $msg.TextWrapping = 'Wrap'
    $msg.Margin = '0,0,0,8'
    [void]$RowsHost.Children.Add($msg)

    $btn1 = New-LoginButton '1. Open login-pagina'
    $btn1.Add_Click({
        try {
            Start-BrowserLogin
            $script:LoginStatus.Text = 'Browser geopend. Log in, kopieer de code en plak hem hieronder.'
        } catch {
            $script:LoginStatus.Text = 'Kon browser niet openen: ' + $_.Exception.Message
        }
    })
    [void]$RowsHost.Children.Add($btn1)

    $lbl = New-TextBlock '2. Plak hier de code uit de browser:' 11 '#CCCCCC' ''
    $lbl.Margin = '0,0,0,4'
    [void]$RowsHost.Children.Add($lbl)

    $tb = New-Object Windows.Controls.TextBox
    $tb.FontSize = 11
    $tb.FontFamily = $FontFam
    $tb.Margin = '0,0,0,8'
    $tb.Padding = '4,3,4,3'
    $tb.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#26FFFFFF'))
    $tb.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#EDEDED'))
    $tb.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#44FFFFFF'))
    $tb.CaretBrush = $tb.Foreground
    $script:LoginCodeBox = $tb
    [void]$RowsHost.Children.Add($tb)

    $btn2 = New-LoginButton '3. Bevestigen'
    $btn2.Add_Click({ Complete-BrowserLogin })
    $script:LoginConfirmBtn = $btn2
    [void]$RowsHost.Children.Add($btn2)

    $status = New-TextBlock '' 10 '#F2A93B' ''
    $status.TextWrapping = 'Wrap'
    $script:LoginStatus = $status
    [void]$RowsHost.Children.Add($status)
}

function Render-Usage([string]$json, [bool]$record = $false) {
    $data = $json | ConvertFrom-Json
    $buckets = @()

    if ($data.PSObject.Properties['limits'] -and $data.limits) {
        # Nieuw API-formaat: limits-array, incl. modelspecifieke weeklimieten (bijv. Fable)
        foreach ($lim in @($data.limits)) {
            if (-not $lim -or $null -eq $lim.percent) { continue }
            $kind = [string]$lim.kind
            $label = ($kind -replace '_', ' '); $short = $label
            if ($kind -eq 'session') { $label = 'Sessie (5 uur)'; $short = 'Sessie' }
            elseif ($kind -eq 'weekly_all') { $label = 'Week - alle modellen'; $short = 'Week' }
            $bKey = $kind
            if ($kind -eq 'weekly_scoped') {
                $name = 'model'
                if ($lim.PSObject.Properties['scope'] -and $lim.scope -and $lim.scope.model -and $lim.scope.model.display_name) {
                    $name = [string]$lim.scope.model.display_name
                }
                $label = "Week - $name"; $short = $name
                $bKey = 'weekly_' + ($name.ToLower() -replace '[^a-z0-9]', '_')
            }
            $resetsAt = $null
            if ($lim.PSObject.Properties['resets_at']) { $resetsAt = Convert-ResetsAt $lim.resets_at }
            $buckets += ,@{ Key = $bKey; Label = $label; LabelCompact = $short; Pct = [double]$lim.percent; ResetsAt = $resetsAt; Extra = $null }
        }
    } else {
        # Oud formaat: losse buckets
        $order = @('five_hour', 'seven_day', 'seven_day_sonnet', 'seven_day_opus', 'seven_day_oauth_apps')
        $keys = @()
        foreach ($key in $order) {
            $p = $data.PSObject.Properties[$key]
            if ($p -and $p.Value -and $p.Value.PSObject.Properties['utilization'] -and $null -ne $p.Value.utilization) { $keys += $key }
        }
        foreach ($p in $data.PSObject.Properties) {
            if ($p.Name -eq 'extra_usage' -or $order -contains $p.Name) { continue }
            if ($p.Value -is [PSCustomObject] -and $p.Value.PSObject.Properties['utilization'] -and $null -ne $p.Value.utilization) { $keys += $p.Name }
        }
        foreach ($key in $keys) {
            $val = $data.PSObject.Properties[$key].Value
            $resetsAt = $null
            if ($val.PSObject.Properties['resets_at']) { $resetsAt = Convert-ResetsAt $val.resets_at }
            $buckets += ,@{ Key = $key; Label = (Get-FullBucketLabel $key); LabelCompact = (Get-ShortBucketLabel $key); Pct = [double]$val.utilization; ResetsAt = $resetsAt; Extra = $null }
        }
    }

    # Credits (extra usage) als aparte balk, met bedrag als de API dat meegeeft
    if ($script:ShowCredits -and $data.PSObject.Properties['extra_usage'] -and $data.extra_usage -and
        $data.extra_usage.PSObject.Properties['utilization'] -and $null -ne $data.extra_usage.utilization) {
        $extraInfo = $null
        if ($data.PSObject.Properties['spend'] -and $data.spend -and $data.spend.used -and $data.spend.limit) {
            try {
                $usedAmt = $data.spend.used.amount_minor / [math]::Pow(10, $data.spend.used.exponent)
                $limAmt  = $data.spend.limit.amount_minor / [math]::Pow(10, $data.spend.limit.exponent)
                $extraInfo = ('{0:0.00} van {1:0.00} {2}' -f $usedAmt, $limAmt, [string]$data.spend.used.currency)
            } catch { $extraInfo = $null }
        }
        $buckets += ,@{ Key = 'extra_usage'; Label = 'Extra usage (credits)'; LabelCompact = 'Credits'; Pct = [double]$data.extra_usage.utilization; ResetsAt = $null; Extra = $extraInfo }
    }

    if ($record) {
        foreach ($b in $buckets) { Add-UsageHistory ([string]$b.Key) ([double]$b.Pct) }
    }
    $script:LastBuckets = $buckets

    $RowsHost.Children.Clear()
    $script:Rows = @()
    $script:LoginUiShown = $false
    if ($script:Compact) { Set-WindowWidth $CompactWidth } else { Set-WindowWidth $NormalWidth }
    if ($buckets.Count -eq 0) { Show-Message 'Geen limiet-gegevens in het antwoord van de API.'; return }

    if ($script:Compact) { $FooterText.Visibility = 'Collapsed' } else { $FooterText.Visibility = 'Visible' }

    $maxPct = 0.0
    if ($script:Compact) {
        # Compact: alles in 1 rij met een kolom per limiet
        $grid = New-Object Windows.Controls.Grid
        $grid.Margin = '0,0,0,4'
        for ($i = 0; $i -lt $buckets.Count; $i++) {
            [void]$grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition))
        }
        $col_i = 0
        foreach ($b in $buckets) {
            $key = [string]$b.Key
            $pct = [math]::Max(0.0, [math]::Min(100.0, [double]$b.Pct))
            if (($key -ne 'extra_usage' -or $script:CreditsInDot) -and $pct -gt $maxPct) { $maxPct = $pct }
            $resetsAt = $b.ResetsAt

            $col = New-Object Windows.Controls.StackPanel
            $col.Margin = '3,0,3,0'
            [Windows.Controls.Grid]::SetColumn($col, $col_i)

            $lbl = New-TextBlock ([string]$b.LabelCompact) 10 '#99FFFFFF' ''
            $lbl.HorizontalAlignment = 'Center'
            [void]$col.Children.Add($lbl)

            $pctTb = New-TextBlock ('{0:0}%' -f $pct) 13 (Get-BarColor $pct) 'bold'
            $pctTb.HorizontalAlignment = 'Center'
            [void]$col.Children.Add($pctTb)

            # minibalkje: vulling via star-kolommen (pct : 100-pct)
            $track = New-Object Windows.Controls.Border
            $track.Height = 4; $track.CornerRadius = 2; $track.Margin = '0,3,0,0'
            $track.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#26FFFFFF'))
            $barGrid = New-Object Windows.Controls.Grid
            $cd1 = New-Object Windows.Controls.ColumnDefinition
            $cd1.Width = New-Object Windows.GridLength([Math]::Max($pct, 0.001), ([Windows.GridUnitType]::Star))
            $cd2 = New-Object Windows.Controls.ColumnDefinition
            $cd2.Width = New-Object Windows.GridLength([Math]::Max(100.0 - $pct, 0.001), ([Windows.GridUnitType]::Star))
            [void]$barGrid.ColumnDefinitions.Add($cd1)
            [void]$barGrid.ColumnDefinitions.Add($cd2)
            if ($pct -gt 0) {
                $fill = New-Object Windows.Controls.Border
                $fill.Height = 4; $fill.CornerRadius = 2
                $fill.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString((Get-BarColor $pct)))
                [Windows.Controls.Grid]::SetColumn($fill, 0)
                [void]$barGrid.Children.Add($fill)
            }
            $track.Child = $barGrid
            [void]$col.Children.Add($track)

            # forecast: waarschuwen als de limiet voor de reset vol dreigt te raken
            $fi = $null
            if ($key -ne 'extra_usage' -and $script:ForecastEnabled) { $fi = Get-ForecastInfo $key $pct $resetsAt }
            if ($fi -and $fi.State -eq 'risk') { $lbl.Text = $lbl.Text + ' ' + [char]0x26A0 }

            # details in tooltip
            $tip = [string]$b.Label
            $cdText = Format-Countdown $resetsAt
            if ($cdText) { $tip = $tip + ' - ' + $cdText }
            if ($b.Extra) { $tip = $tip + ' - ' + $b.Extra }
            if ($fi -and $fi.State -eq 'risk') {
                $tip = $tip + [Environment]::NewLine +
                    ('Bij dit tempo vol over ~{0} - doe ~{1}% rustiger om de reset te halen' -f (Format-Hours $fi.EtaH), $fi.Slowdown)
            } elseif ($fi -and $fi.State -eq 'ok' -and $fi.ProjectedPct -ge 0) {
                $tip = $tip + [Environment]::NewLine + ('Prognose bij reset: ~{0:0}%' -f $fi.ProjectedPct)
            }
            $col.ToolTip = $tip

            [void]$grid.Children.Add($col)
            $col_i++
        }
        [void]$RowsHost.Children.Add($grid)
    } else {
        $trackWidth = Get-TrackWidth
        foreach ($b in $buckets) {
            $key = [string]$b.Key
            $pct = [math]::Max(0.0, [math]::Min(100.0, [double]$b.Pct))
            if (($key -ne 'extra_usage' -or $script:CreditsInDot) -and $pct -gt $maxPct) { $maxPct = $pct }
            $resetsAt = $b.ResetsAt

            $rowPanel = New-Object Windows.Controls.StackPanel
            $rowPanel.Margin = '0,0,0,9'

            # regel 1: label + percentage
            $head = New-Object Windows.Controls.DockPanel
            $pctTb = New-TextBlock ('{0:0}%' -f $pct) 12 (Get-BarColor $pct) 'bold'
            [Windows.Controls.DockPanel]::SetDock($pctTb, 'Right')
            [void]$head.Children.Add($pctTb)
            [void]$head.Children.Add((New-TextBlock ([string]$b.Label) 11.5 '#DDDDDD' ''))
            [void]$rowPanel.Children.Add($head)

            # regel 2: voortgangsbalk
            $track = New-Object Windows.Controls.Border
            $track.Height = 6; $track.CornerRadius = 3; $track.Margin = '0,4,0,3'
            $track.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#26FFFFFF'))
            $fill = New-Object Windows.Controls.Border
            $fill.Height = 6; $fill.CornerRadius = 3; $fill.HorizontalAlignment = 'Left'
            $w = ($pct / 100.0) * $trackWidth
            if ($pct -gt 0 -and $w -lt 6) { $w = 6 }
            $fill.Width = $w
            $fill.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString((Get-BarColor $pct)))
            $track.Child = $fill
            [void]$rowPanel.Children.Add($track)

            # regel 3: reset-countdown (bij credits: het bedrag)
            $lineText = Format-Countdown $resetsAt
            if ($b.Extra) {
                if ($lineText) { $lineText = [string]$b.Extra + ' - ' + $lineText } else { $lineText = [string]$b.Extra }
            }
            $resetTb = New-TextBlock $lineText 10 '#77FFFFFF' ''
            [void]$rowPanel.Children.Add($resetTb)
            $rowEntry = @{ ResetText = $resetTb; ResetsAt = $resetsAt; Suffix = '' }

            # regel 4: forecast (prognose op de resetregel; waarschuwing als aparte regel)
            if ($key -ne 'extra_usage' -and $script:ForecastEnabled) {
                $fi = Get-ForecastInfo $key $pct $resetsAt
                if ($fi.State -eq 'risk') {
                    $warnTb = New-TextBlock (('{0} Bij dit tempo vol over ~{1} - doe ~{2}% rustiger' -f [char]0x26A0, (Format-Hours $fi.EtaH), $fi.Slowdown)) 10 '#F2A93B' ''
                    $warnTb.TextWrapping = 'Wrap'
                    [void]$rowPanel.Children.Add($warnTb)
                } elseif ($fi.State -eq 'ok' -and $fi.ProjectedPct -ge 0) {
                    $rowEntry.Suffix = (' - prognose ~{0:0}%' -f $fi.ProjectedPct)
                    $resetTb.Text = $resetTb.Text + $rowEntry.Suffix
                }
            }
            $script:Rows += ,$rowEntry

            [void]$RowsHost.Children.Add($rowPanel)
        }
    }

    if ($maxPct -ge 90)     { $StatusDot.Fill = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#F25757')) }
    elseif ($maxPct -ge 70) { $StatusDot.Fill = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#F2A93B')) }
    else                    { $StatusDot.Fill = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#57C77A')) }

    $script:MaxPct = $maxPct
    Update-TrayIcon
}

function Get-ComponentStatusLabel([string]$s) {
    switch ($s) {
        'operational'          { return 'operationeel' }
        'degraded_performance' { return 'verminderde prestaties' }
        'partial_outage'       { return 'gedeeltelijke storing' }
        'major_outage'         { return 'grote storing' }
        'under_maintenance'    { return 'onderhoud' }
        default                { return $s }
    }
}

function Update-ServiceStatus {
    $ind = $null; $desc = ''; $tip = $null
    $nBad = 0; $nMajor = 0   # eigen telling per component; Anthropics eigen 'indicator' onderschat vaak
    if ($sync.StatusJson) {
        try {
            $st = $sync.StatusJson | ConvertFrom-Json
            $ind = [string]$st.status.indicator
            $desc = [string]$st.status.description
            $lines = New-Object System.Collections.Generic.List[string]
            $lines.Add($desc)
            if ($st.PSObject.Properties['components'] -and $st.components) {
                $lines.Add('')
                foreach ($c in $st.components) {
                    if ($c.PSObject.Properties['group'] -and $c.group) { continue }
                    $cs = [string]$c.status
                    if ($cs -eq 'major_outage') { $nMajor++; $nBad++ }
                    elseif ($cs -eq 'partial_outage' -or $cs -eq 'degraded_performance') { $nBad++ }
                    $lines.Add(('{0}: {1}' -f $c.name, (Get-ComponentStatusLabel $cs)))
                }
            }
            if ($st.PSObject.Properties['incidents'] -and $st.incidents -and @($st.incidents).Count -gt 0) {
                $lines.Add('')
                $lines.Add('Actuele incidenten:')
                foreach ($i in $st.incidents) {
                    $lines.Add(('- {0} ({1})' -f $i.name, $i.status))
                }
            }
            $lines.Add('')
            $lines.Add('Klik om status.claude.com te openen')
            $tip = ($lines -join [Environment]::NewLine)
        } catch { }
    }

    $color = '#999999'; $text = 'Claude-status: onbekend'
    if ($ind -eq 'maintenance') {
        $color = '#6BA6F5'; $text = 'Claude-status: onderhoud'
    } elseif ($nMajor -gt 0 -or $nBad -ge 3) {
        $color = '#F25757'; $text = ('Claude-status: grote storing ({0} diensten)' -f $nBad)
    } elseif ($nBad -gt 0) {
        $color = '#F27B57'; $text = ('Claude-status: storing ({0} diensten)' -f $nBad)
    } elseif ($ind -eq 'critical') {
        $color = '#F25757'; $text = 'Claude-status: grote storing'
    } elseif ($ind -eq 'major') {
        $color = '#F27B57'; $text = 'Claude-status: storing'
    } elseif ($ind -eq 'minor') {
        $color = '#F2A93B'; $text = 'Claude-status: kleine storing'
    } elseif ($ind -eq 'none') {
        $color = '#57C77A'; $text = 'Claude-status: operationeel'
    }

    $SvcDot.Fill = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($color))
    $SvcText.Text = $text
    if ($tip) { $StatusRow.ToolTip = $tip } elseif ($desc) { $StatusRow.ToolTip = $desc } else { $StatusRow.ToolTip = $null }
}

# --- Instellingenvenster ----------------------------------------------------
function Import-ConfigJson([string]$text) {
    $cfg = $text | ConvertFrom-Json   # gooit bij ongeldige JSON
    if ($cfg.PSObject.Properties['bgIdleAlpha'])  { $script:BgIdleAlpha  = [Math]::Min(100, [Math]::Max(10, [int]$cfg.bgIdleAlpha)) }
    if ($cfg.PSObject.Properties['bgHoverAlpha']) { $script:BgHoverAlpha = [Math]::Min(100, [Math]::Max(30, [int]$cfg.bgHoverAlpha)) }
    if ($cfg.PSObject.Properties['showCredits'])  { $script:ShowCredits  = [bool]$cfg.showCredits }
    if ($cfg.PSObject.Properties['creditsInDot']) { $script:CreditsInDot = [bool]$cfg.creditsInDot }
    if ($cfg.PSObject.Properties['forecastEnabled']) { $script:ForecastEnabled = [bool]$cfg.forecastEnabled }
    if ($cfg.PSObject.Properties['overlayVisible']) { $script:OverlayVisible = [bool]$cfg.overlayVisible }
    if ($cfg.PSObject.Properties['posResetMin']) { Set-PosResetInterval ([int]$cfg.posResetMin) }
    if ($cfg.PSObject.Properties['forecastMode']) {
        $script:ForecastMode = if ([string]$cfg.forecastMode -eq 'recent') { 'recent' } else { 'sinceReset' }
    }
    if ($cfg.PSObject.Properties['compact'])      { $script:Compact      = [bool]$cfg.compact }
    if ($cfg.PSObject.Properties['userMoved'])    { $script:UserMoved    = [bool]$cfg.userMoved }
    if ($cfg.PSObject.Properties['intervalSec']) {
        $v = [int]$cfg.intervalSec
        if ($v -lt 15) { $v = 15 }; if ($v -gt 3600) { $v = 3600 }
        Set-Interval $v
    }
    if ($script:UserMoved -and $cfg.PSObject.Properties['left'] -and $cfg.PSObject.Properties['bottom']) {
        $window.Left = [double]$cfg.left
        $script:AnchorBottom = [double]$cfg.bottom
        $window.Top = $script:AnchorBottom - $window.ActualHeight
    }
    Update-BgColors
    Apply-CompactMode
    if ($script:LastJson -and -not $script:LoginUiShown) { try { Render-Usage $script:LastJson } catch { } }
    Save-Settings
}

function Get-ForecastStatusText {
    if (-not $script:ForecastEnabled) { return 'Forecast staat uit.' }
    if (-not $script:LastBuckets -or $script:LastBuckets.Count -eq 0) { return 'Nog geen usage-data ontvangen.' }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($b in $script:LastBuckets) {
        if ([string]$b.Key -eq 'extra_usage') { continue }
        $fi = Get-ForecastInfo ([string]$b.Key) ([double]$b.Pct) $b.ResetsAt
        if ($fi.State -eq 'risk') {
            $out.Add(('{0}: {1} vol over ~{2} - doe ~{3}% rustiger (tempo {4:0.0}%/u, {5})' -f `
                $b.Label, [char]0x26A0, (Format-Hours $fi.EtaH), $fi.Slowdown, $fi.RatePerHour, $fi.Basis))
        } elseif ($fi.State -eq 'ok') {
            $out.Add(('{0}: prognose ~{1:0}% bij reset (tempo {2:0.0}%/u, {3})' -f `
                $b.Label, $fi.ProjectedPct, $fi.RatePerHour, $fi.Basis))
        } elseif ($fi.State -eq 'measuring') {
            $out.Add(('{0}: meten... ({1:0.0}u van {2:0.0}u nodig, {3})' -f `
                $b.Label, $fi.SpanH, $fi.NeedH, $fi.Basis))
        } else {
            $out.Add(('{0}: geen prognose mogelijk' -f $b.Label))
        }
    }
    return ($out -join [Environment]::NewLine)
}

function Sync-SettingsUI {
    if (-not $script:SettingsWin) { return }
    $script:SettingsLoading = $true
    try {
        $script:Set_SldIdle.Value = $script:BgIdleAlpha
        $script:Set_SldHover.Value = $script:BgHoverAlpha
        $script:Set_LblIdle.Text = ('{0}%' -f [int]$script:BgIdleAlpha)
        $script:Set_LblHover.Text = ('{0}%' -f [int]$script:BgHoverAlpha)
        $script:Set_ChkCompact.IsChecked = [bool]$script:Compact
        $script:Set_ChkShowCredits.IsChecked = [bool]$script:ShowCredits
        $script:Set_ChkCreditsDot.IsChecked = [bool]$script:CreditsInDot
        $script:Set_ChkForecast.IsChecked = [bool]$script:ForecastEnabled
        $script:Set_TxtForecast.Text = Get-ForecastStatusText
        foreach ($item in $script:Set_CmbForecastMode.Items) {
            if ([string]$item.Tag -eq $script:ForecastMode) { $script:Set_CmbForecastMode.SelectedItem = $item; break }
        }
        if ($script:ForecastMode -eq 'recent') {
            $script:Set_LblForecastHint.Text = 'Rekent met het tempo van de afgelopen uren. Reageert sneller, maar kan vals alarm geven als je even intensief doorwerkt.'
        } else {
            $script:Set_LblForecastHint.Text = 'Rekent met je gemiddelde sinds de reset, inclusief nachten en pauzes. Voorkomt vals alarm na een paar drukke uren.'
        }
        $cur = [int]$sync.IntervalSec
        $found = $false
        foreach ($item in $script:Set_CmbInterval.Items) {
            if ([int]$item.Tag -eq $cur) { $script:Set_CmbInterval.SelectedItem = $item; $found = $true; break }
        }
        if (-not $found) { $script:Set_CmbInterval.SelectedIndex = -1 }
        foreach ($item in $script:Set_CmbPosReset.Items) {
            if ([int]$item.Tag -eq [int]$script:PosResetMin) { $script:Set_CmbPosReset.SelectedItem = $item; break }
        }
    } finally {
        $script:SettingsLoading = $false
    }
}

function Show-SettingsWindow {
    if ($script:SettingsWin -and $script:SettingsWin.IsVisible) { [void]$script:SettingsWin.Activate(); return }
    [xml]$sxaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Claude usage - instellingen" Width="400" SizeToContent="Height"
        WindowStyle="SingleBorderWindow" ResizeMode="NoResize" Topmost="True"
        ShowInTaskbar="False" Background="#1E1F26">
  <StackPanel Margin="16,14,16,14">
    <TextBlock Text="Ververs-interval" Foreground="#DDDDDD" FontWeight="SemiBold"/>
    <ComboBox x:Name="CmbInterval" Margin="0,6,0,14" Width="200" HorizontalAlignment="Left"/>

    <TextBlock Text="Positie automatisch resetten" Foreground="#DDDDDD" FontWeight="SemiBold"/>
    <ComboBox x:Name="CmbPosReset" Margin="0,6,0,4" Width="200" HorizontalAlignment="Left"/>
    <TextBlock Foreground="#88FFFFFF" FontSize="11" TextWrapping="Wrap" Margin="0,0,0,14"
               Text="Zet het paneel periodiek terug naar rechtsonder, voor als het toch wegraakt."/>

    <TextBlock Text="Dekking in rust" Foreground="#DDDDDD" FontWeight="SemiBold"/>
    <DockPanel Margin="0,6,0,10">
      <TextBlock x:Name="LblIdle" DockPanel.Dock="Right" Foreground="#AAAAAA" Width="40" TextAlignment="Right"/>
      <Slider x:Name="SldIdle" Minimum="10" Maximum="100" TickFrequency="5" IsSnapToTickEnabled="True"/>
    </DockPanel>

    <TextBlock Text="Dekking bij hover" Foreground="#DDDDDD" FontWeight="SemiBold"/>
    <DockPanel Margin="0,6,0,14">
      <TextBlock x:Name="LblHover" DockPanel.Dock="Right" Foreground="#AAAAAA" Width="40" TextAlignment="Right"/>
      <Slider x:Name="SldHover" Minimum="30" Maximum="100" TickFrequency="5" IsSnapToTickEnabled="True"/>
    </DockPanel>

    <CheckBox x:Name="ChkCompact" Content="Compacte weergave" Foreground="#DDDDDD" Margin="0,0,0,8"/>
    <CheckBox x:Name="ChkShowCredits" Content="Extra usage (credits)-balk tonen" Foreground="#DDDDDD" Margin="0,0,0,8"/>
    <CheckBox x:Name="ChkCreditsDot" Content="Credits meetellen in het statusbolletje" Foreground="#DDDDDD" Margin="0,0,0,8"/>
    <CheckBox x:Name="ChkForecast" Content="Forecast-waarschuwingen (Tesla-modus)" Foreground="#DDDDDD" Margin="0,0,0,8"/>

    <TextBlock Text="Forecast-basis (weeklimieten)" Foreground="#DDDDDD" FontWeight="SemiBold"/>
    <ComboBox x:Name="CmbForecastMode" Margin="0,6,0,4" Width="260" HorizontalAlignment="Left"/>
    <TextBlock x:Name="LblForecastHint" Foreground="#88FFFFFF" FontSize="11" TextWrapping="Wrap" Margin="0,0,0,14" Text=""/>

    <TextBlock Text="Forecast-status" Foreground="#DDDDDD" FontWeight="SemiBold"/>
    <TextBlock x:Name="TxtForecast" Foreground="#AAAAAA" FontSize="11" TextWrapping="Wrap" Margin="0,4,0,14" Text=""/>

    <TextBlock Text="Config (JSON)" Foreground="#DDDDDD" FontWeight="SemiBold"/>
    <TextBlock Text="Kopieer de huidige config, of plak hier een (AI-gegenereerde) config en importeer."
               Foreground="#88FFFFFF" FontSize="11" TextWrapping="Wrap" Margin="0,2,0,6"/>
    <TextBox x:Name="TxtConfig" Height="130" AcceptsReturn="True" TextWrapping="Wrap"
             VerticalScrollBarVisibility="Auto" FontFamily="Consolas" FontSize="11"
             Background="#26FFFFFF" Foreground="#EDEDED" BorderBrush="#44FFFFFF"/>
    <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
      <Button x:Name="BtnCopy" Content="Huidige config kopieren" Margin="0,0,8,0" Padding="10,5"/>
      <Button x:Name="BtnImport" Content="Importeren" Padding="10,5"/>
    </StackPanel>
    <TextBlock x:Name="LblStatus" Foreground="#F2A93B" Margin="0,8,0,0" TextWrapping="Wrap" Text=""/>
  </StackPanel>
</Window>
"@
    $reader2 = New-Object System.Xml.XmlNodeReader $sxaml
    $win = [Windows.Markup.XamlReader]::Load($reader2)
    $script:SettingsWin        = $win
    $script:Set_CmbInterval    = $win.FindName('CmbInterval')
    $script:Set_SldIdle        = $win.FindName('SldIdle')
    $script:Set_LblIdle        = $win.FindName('LblIdle')
    $script:Set_SldHover       = $win.FindName('SldHover')
    $script:Set_LblHover       = $win.FindName('LblHover')
    $script:Set_ChkCompact     = $win.FindName('ChkCompact')
    $script:Set_ChkShowCredits = $win.FindName('ChkShowCredits')
    $script:Set_ChkCreditsDot  = $win.FindName('ChkCreditsDot')
    $script:Set_ChkForecast    = $win.FindName('ChkForecast')
    $script:Set_TxtForecast    = $win.FindName('TxtForecast')
    $script:Set_CmbForecastMode = $win.FindName('CmbForecastMode')
    $script:Set_LblForecastHint = $win.FindName('LblForecastHint')
    $script:Set_CmbPosReset    = $win.FindName('CmbPosReset')

    foreach ($m in @(@(0, 'Uit'), @(15, 'Elke 15 minuten'), @(30, 'Elke 30 minuten'),
                     @(60, 'Elk uur'), @(120, 'Elke 2 uur'), @(240, 'Elke 4 uur'))) {
        $item = New-Object Windows.Controls.ComboBoxItem
        $item.Content = $m[1]
        $item.Tag = $m[0]
        [void]$script:Set_CmbPosReset.Items.Add($item)
    }
    $script:Set_CmbPosReset.Add_SelectionChanged({
        if ($script:SettingsLoading) { return }
        $sel = $script:Set_CmbPosReset.SelectedItem
        if ($null -eq $sel) { return }
        Set-PosResetInterval ([int]$sel.Tag)
        Save-Settings
    })

    foreach ($m in @(@('sinceReset', 'Gemiddelde sinds reset (aanbevolen)'), @('recent', 'Recent tempo (gevoeliger)'))) {
        $item = New-Object Windows.Controls.ComboBoxItem
        $item.Content = $m[1]
        $item.Tag = $m[0]
        [void]$script:Set_CmbForecastMode.Items.Add($item)
    }
    $script:Set_CmbForecastMode.Add_SelectionChanged({
        if ($script:SettingsLoading) { return }
        $sel = $script:Set_CmbForecastMode.SelectedItem
        if (-not $sel) { return }
        $script:ForecastMode = [string]$sel.Tag
        if ($script:LastJson -and -not $script:LoginUiShown) { try { Render-Usage $script:LastJson } catch { } }
        Sync-SettingsUI
        Save-Settings
    })
    $script:Set_TxtConfig      = $win.FindName('TxtConfig')
    $script:Set_BtnCopy        = $win.FindName('BtnCopy')
    $script:Set_BtnImport      = $win.FindName('BtnImport')
    $script:Set_LblStatus      = $win.FindName('LblStatus')

    foreach ($opt in @(60, 300, 600, 1800)) {
        $item = New-Object Windows.Controls.ComboBoxItem
        $item.Content = Format-IntervalLabel $opt
        $item.Tag = $opt
        [void]$script:Set_CmbInterval.Items.Add($item)
    }

    $script:Set_CmbInterval.Add_SelectionChanged({
        if ($script:SettingsLoading) { return }
        $sel = $script:Set_CmbInterval.SelectedItem
        if ($sel) { Set-Interval ([int]$sel.Tag) }
    })
    $script:Set_SldIdle.Add_ValueChanged({
        if ($script:SettingsLoading) { return }
        $script:BgIdleAlpha = [int]$script:Set_SldIdle.Value
        $script:Set_LblIdle.Text = ('{0}%' -f $script:BgIdleAlpha)
        Update-BgColors
        Save-Settings
    })
    $script:Set_SldHover.Add_ValueChanged({
        if ($script:SettingsLoading) { return }
        $script:BgHoverAlpha = [int]$script:Set_SldHover.Value
        $script:Set_LblHover.Text = ('{0}%' -f $script:BgHoverAlpha)
        Update-BgColors
        Save-Settings
    })
    $script:Set_ChkCompact.Add_Click({
        if ($script:SettingsLoading) { return }
        $script:Compact = [bool]$script:Set_ChkCompact.IsChecked
        Apply-CompactMode
        Save-Settings
    })
    $script:Set_ChkShowCredits.Add_Click({
        if ($script:SettingsLoading) { return }
        $script:ShowCredits = [bool]$script:Set_ChkShowCredits.IsChecked
        if ($script:LastJson -and -not $script:LoginUiShown) { try { Render-Usage $script:LastJson } catch { } }
        Save-Settings
    })
    $script:Set_ChkCreditsDot.Add_Click({
        if ($script:SettingsLoading) { return }
        $script:CreditsInDot = [bool]$script:Set_ChkCreditsDot.IsChecked
        if ($script:LastJson -and -not $script:LoginUiShown) { try { Render-Usage $script:LastJson } catch { } }
        Save-Settings
    })
    $script:Set_ChkForecast.Add_Click({
        if ($script:SettingsLoading) { return }
        $script:ForecastEnabled = [bool]$script:Set_ChkForecast.IsChecked
        if ($script:LastJson -and -not $script:LoginUiShown) { try { Render-Usage $script:LastJson } catch { } }
        $script:Set_TxtForecast.Text = Get-ForecastStatusText
        Save-Settings
    })
    $script:Set_BtnCopy.Add_Click({
        try {
            $json = Get-ConfigJson
            $script:Set_TxtConfig.Text = $json
            [Windows.Clipboard]::SetText($json)
            $script:Set_LblStatus.Text = 'Huidige config staat in het tekstvak en op het klembord.'
        } catch {
            $script:Set_LblStatus.Text = 'Kopieren mislukt: ' + $_.Exception.Message
        }
    })
    $script:Set_BtnImport.Add_Click({
        try {
            if (-not $script:Set_TxtConfig.Text.Trim()) { $script:Set_LblStatus.Text = 'Plak eerst een config in het tekstvak.'; return }
            Import-ConfigJson $script:Set_TxtConfig.Text
            Sync-SettingsUI
            $script:Set_LblStatus.Text = 'Config geimporteerd en toegepast.'
        } catch {
            $m = $_.Exception.Message
            if ($m.Length -gt 140) { $m = $m.Substring(0, 140) + '...' }
            $script:Set_LblStatus.Text = 'Ongeldige config: ' + $m
        }
    })
    $win.Add_Closed({ $script:SettingsWin = $null })

    $script:Set_TxtConfig.Text = Get-ConfigJson
    Sync-SettingsUI
    $win.Show()
}

function Set-DefaultPosition {
    $wa = [Windows.SystemParameters]::WorkArea
    $script:AnchorBottom = $wa.Bottom - 16
    $window.Left = $wa.Right - $window.Width - 16
    $window.Top  = $script:AnchorBottom - $window.ActualHeight
}

# Periodieke positie-reset (het venster raakt op sommige systemen structureel zoek)
function Set-PosResetInterval([int]$min) {
    $script:PosResetMin = $min
    if ($min -gt 0) { $script:NextPosReset = (Get-Date).AddMinutes($min) }
    else { $script:NextPosReset = $null }
}

function Check-PosReset {
    if ($script:PosResetMin -le 0 -or $null -eq $script:NextPosReset) { return }
    if ((Get-Date) -lt $script:NextPosReset) { return }
    $script:NextPosReset = (Get-Date).AddMinutes($script:PosResetMin)
    $script:UserMoved = $false
    if ($window.IsVisible) {
        Set-DefaultPosition
        if ($script:Hwnd) { [VDesk.Helper]::EnsureOnCurrent($script:Hwnd) }
        $window.Topmost = $false; $window.Topmost = $true
    }
    Save-Settings
}

# Terug in beeld halen als het venster (bijv. na dock/monitorwissel) buiten het scherm valt,
# en bij een niet-verplaatst venster de onderkant op de actuele werkbalk blijven ankeren
function Ensure-OnScreen {
    $vl = [Windows.SystemParameters]::VirtualScreenLeft
    $vt = [Windows.SystemParameters]::VirtualScreenTop
    $vw = [Windows.SystemParameters]::VirtualScreenWidth
    $vh = [Windows.SystemParameters]::VirtualScreenHeight
    $w = $window.Width; $h = $window.ActualHeight
    if (($window.Left + 30) -gt ($vl + $vw) -or ($window.Left + $w - 30) -lt $vl -or
        ($window.Top + 30) -gt ($vt + $vh) -or ($window.Top + $h - 30) -lt $vt) {
        $script:UserMoved = $false
        Set-DefaultPosition
        Save-Settings
        return
    }
    if (-not $script:UserMoved) {
        $wa = [Windows.SystemParameters]::WorkArea
        if ([Math]::Abs($script:AnchorBottom - ($wa.Bottom - 16)) -gt 2 -or
            [Math]::Abs(($window.Left + $w) - ($wa.Right - 16)) -gt 2) {
            Set-DefaultPosition
        }
    }
}

# Overlay meeverhuizen naar het actieve virtuele bureaublad (Win+Ctrl+pijl)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace VDesk {
    [ComImport, Guid("a5cd92ff-29be-454c-8d04-d82879fb3f1b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IVirtualDesktopManager {
        [PreserveSig] int IsWindowOnCurrentVirtualDesktop(IntPtr topLevelWindow, out bool onCurrentDesktop);
        [PreserveSig] int GetWindowDesktopId(IntPtr topLevelWindow, out Guid desktopId);
        [PreserveSig] int MoveWindowToDesktop(IntPtr topLevelWindow, ref Guid desktopId);
    }
    public static class Helper {
        static IVirtualDesktopManager _vdm;
        static IVirtualDesktopManager Vdm {
            get {
                if (_vdm == null) {
                    _vdm = (IVirtualDesktopManager)Activator.CreateInstance(
                        Type.GetTypeFromCLSID(new Guid("aa509086-5ca9-4c25-8f95-589d3c07b48a")));
                }
                return _vdm;
            }
        }
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        public static void EnsureOnCurrent(IntPtr hwnd) {
            try {
                bool on;
                if (Vdm.IsWindowOnCurrentVirtualDesktop(hwnd, out on) != 0 || on) return;
                IntPtr fg = GetForegroundWindow();
                if (fg == IntPtr.Zero || fg == hwnd) return;
                Guid gid;
                if (Vdm.GetWindowDesktopId(fg, out gid) != 0 || gid == Guid.Empty) return;
                Vdm.MoveWindowToDesktop(hwnd, ref gid);
            } catch { }
        }
    }
}
'@

function Apply-CompactMode {
    if ($script:Compact) {
        Set-WindowWidth $CompactWidth
        $CompactBtn.Content = [string][char]0xE70D
        $CompactBtn.ToolTip = 'Volledige weergave'
    } else {
        Set-WindowWidth $NormalWidth
        $CompactBtn.Content = [string][char]0xE70E
        $CompactBtn.ToolTip = 'Compacte weergave'
    }
    if ($script:LastJson -and -not $script:LoginUiShown) {
        try { Render-Usage $script:LastJson } catch { }
    }
}

# --- Timer: verwerkt worker-resultaten + countdowns -----------------------
$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(1)
$timer.Add_Tick({
    if ($sync.Fresh) {
        $sync.Fresh = $false
        if ($sync.Error) {
            $StatusDot.Fill = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#F25757'))
            if ($sync.Error -eq 'NO_TOKEN') {
                Show-LoginUI
                Set-Footer 'Wachten op login...'
            } elseif ($sync.Error -eq 'RATE_LIMIT') {
                # tijdelijke drukte: laatste data blijft staan, geel bolletje, rustig opnieuw proberen
                $StatusDot.Fill = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#F2A93B'))
                $wait = [Math]::Max([int]$sync.IntervalSec, [int]$sync.Backoff)
                $stamp = $null
                if ($sync.LastGood) { $stamp = $sync.LastGood.ToString('HH:mm') }
                elseif ($script:CacheTime) { $stamp = $script:CacheTime.ToString('HH:mm') }
                $full = 'Usage-API even druk (429) - nieuwe poging over ~' + (Format-IntervalLabel $wait)
                if ($stamp) { $full = $full + ' - laatste data ' + $stamp }
                $short = 'API druk' + $(if ($stamp) { " - data $stamp" } else { '' })
                Set-Footer $full $short
                $FooterText.Visibility = 'Visible'
            } else {
                $errText = [string]$sync.Error
                if ($errText.Length -gt 160) { $errText = $errText.Substring(0, 160) + '...' }
                Set-Footer ('Fout: ' + $errText) 'Fout - zie tooltip'
                $FooterText.Visibility = 'Visible'   # ook tonen in compacte weergave
                Write-ErrorLog 'Worker' $errText
            }
        } elseif ($sync.Json) {
            try {
                $script:LastJson = $sync.Json
                Render-Usage $sync.Json $true
                Save-UsageCache $sync.Json
                Set-Footer ('Bijgewerkt ' + $sync.Updated.ToString('HH:mm:ss') +
                    ' - elke ' + (Format-IntervalLabel ([int]$sync.IntervalSec)))
            } catch {
                Set-Footer ('Fout bij verwerken: ' + $_.Exception.Message) 'Fout - zie tooltip'
                Write-ErrorLog 'Render' ($_.Exception.Message + ' @ ' + $_.InvocationInfo.PositionMessage)
            }
        }
        Update-ServiceStatus
    } else {
        foreach ($row in $script:Rows) {
            if ($row.ResetsAt) { $row.ResetText.Text = (Format-Countdown $row.ResetsAt) + [string]$row.Suffix }
        }
    }
    Ensure-OnScreen
    if ($script:Hwnd) { [VDesk.Helper]::EnsureOnCurrent($script:Hwnd) }
    Check-PosReset
})

# --- Vensterinteractie -----------------------------------------------------
$RootBorder.Add_MouseLeftButtonDown({
    try {
        $oldLeft = $window.Left; $oldTop = $window.Top
        $window.DragMove()
        # alleen als er echt gesleept is (niet bij een gewone klik)
        if ([Math]::Abs($window.Left - $oldLeft) -gt 2 -or [Math]::Abs($window.Top - $oldTop) -gt 2) {
            $script:UserMoved = $true
            $script:AnchorBottom = $window.Top + $window.ActualHeight
            Save-Settings
        }
    } catch { }
})

$CloseBtn.Add_Click({ Hide-Overlay })

$CompactBtn.Add_Click({
    $script:Compact = -not $script:Compact
    Apply-CompactMode
    Save-Settings
})

$SyncBtn.Add_Click({
    Set-Footer 'Verversen...'
    $sync.Force = $true
})

$GearBtn.Add_Click({ Show-SettingsWindow })

# Statusregel: klik opent de statuspagina (en blokkeert het venster-slepen)
$StatusRow.Cursor = 'Hand'
[Windows.Controls.ToolTipService]::SetShowDuration($StatusRow, 60000)
[Windows.Controls.ToolTipService]::SetInitialShowDelay($StatusRow, 250)
$StatusRow.Add_MouseLeftButtonDown({ param($s, $e) $e.Handled = $true })
$StatusRow.Add_MouseLeftButtonUp({ try { Start-Process 'https://status.claude.com' } catch { } })

function Format-IntervalLabel([int]$s) {
    if ($s -lt 60) { return "$s seconden" }
    if ($s -eq 60) { return '1 minuut' }
    return ('{0} minuten' -f [int]($s / 60))
}

function Set-Interval([int]$sec) {
    $sync.IntervalSec = $sec
    foreach ($k in @($script:IntervalItems.Keys)) {
        $script:IntervalItems[$k].IsChecked = ($k -eq $sec)
    }
    Save-Settings
    $sync.Force = $true
}

$menu = New-Object Windows.Controls.ContextMenu
$miRefresh = New-Object Windows.Controls.MenuItem; $miRefresh.Header = 'Nu verversen'
$miRefresh.Add_Click({ $sync.Force = $true })

$miInterval = New-Object Windows.Controls.MenuItem; $miInterval.Header = 'Ververs-interval'
$script:IntervalItems = @{}
foreach ($opt in @(60, 300, 600, 1800)) {
    $mi = New-Object Windows.Controls.MenuItem
    $mi.Header = Format-IntervalLabel $opt
    $mi.IsCheckable = $true
    $mi.Tag = $opt
    $mi.IsChecked = ($opt -eq $IntervalSec)
    $mi.Add_Click({ param($s, $e) Set-Interval ([int]$s.Tag) })
    $script:IntervalItems[$opt] = $mi
    [void]$miInterval.Items.Add($mi)
}

$miSettings = New-Object Windows.Controls.MenuItem; $miSettings.Header = 'Instellingen...'
$miSettings.Add_Click({ Show-SettingsWindow })
$miReset = New-Object Windows.Controls.MenuItem; $miReset.Header = 'Terug naar rechtsonder'
$miReset.Add_Click({ $script:UserMoved = $false; Set-DefaultPosition; Save-Settings })
$miStatus = New-Object Windows.Controls.MenuItem; $miStatus.Header = 'Statuspagina openen'
$miStatus.Add_Click({ try { Start-Process 'https://status.claude.com' } catch { } })
$miHide = New-Object Windows.Controls.MenuItem; $miHide.Header = 'Verbergen naar systeemvak'
$miHide.Add_Click({ Hide-Overlay })
$miExit = New-Object Windows.Controls.MenuItem; $miExit.Header = 'Afsluiten'
$miExit.Add_Click({ Exit-App })
[void]$menu.Items.Add($miRefresh)
[void]$menu.Items.Add($miInterval)
[void]$menu.Items.Add($miSettings)
[void]$menu.Items.Add($miReset)
[void]$menu.Items.Add($miStatus)
[void]$menu.Items.Add($miHide)
[void]$menu.Items.Add((New-Object Windows.Controls.Separator))
[void]$menu.Items.Add($miExit)
$RootBorder.ContextMenu = $menu

# --- Systeemvak (tray): altijd bereikbaar, ook als het paneel verborgen is ---
$script:ExitRequested = $false
$script:LastIconHandle = [IntPtr]::Zero
$script:HintShown = $false
Add-Type -Namespace TrayNative -Name Ico -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr hIcon);'

function Show-Overlay {
    $window.Show()
    Ensure-OnScreen
    if ($script:Hwnd) { [VDesk.Helper]::EnsureOnCurrent($script:Hwnd) }
    $window.Topmost = $false; $window.Topmost = $true
    if (-not $script:OverlayVisible) { $script:OverlayVisible = $true; Save-Settings }
    Update-TrayMenu
}

function Hide-Overlay {
    $window.Hide()
    if ($script:OverlayVisible) { $script:OverlayVisible = $false; Save-Settings }
    Update-TrayMenu
    if (-not $script:HintShown -and $script:NotifyIcon) {
        $script:HintShown = $true
        $script:NotifyIcon.BalloonTipTitle = 'Claude usage'
        $script:NotifyIcon.BalloonTipText = 'De overlay draait door in het systeemvak. Dubbelklik het icoon om hem terug te halen.'
        $script:NotifyIcon.ShowBalloonTip(4000)
    }
}

function Toggle-Overlay {
    if ($window.IsVisible) { Hide-Overlay } else { Show-Overlay }
}

function Exit-App {
    $script:ExitRequested = $true
    try { if ($script:NotifyIcon) { $script:NotifyIcon.Visible = $false; $script:NotifyIcon.Dispose() } } catch { }
    $window.Close()
}

function Update-TrayMenu {
    if ($script:TrayToggleItem) {
        $script:TrayToggleItem.Text = if ($window.IsVisible) { 'Paneel verbergen' } else { 'Paneel tonen' }
    }
}

function Get-TrayColor {
    if ($script:MaxPct -ge 90)     { return ([System.Drawing.Color]::FromArgb(242, 87, 87)) }
    elseif ($script:MaxPct -ge 70) { return ([System.Drawing.Color]::FromArgb(242, 169, 59)) }
    else                           { return ([System.Drawing.Color]::FromArgb(87, 199, 122)) }
}

function Update-TrayIcon {
    if (-not $script:NotifyIcon) { return }
    try {
        $pct = [int][Math]::Round([double]$script:MaxPct)
        $bmp = New-Object System.Drawing.Bitmap 32, 32
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)
        $brush = New-Object System.Drawing.SolidBrush (Get-TrayColor)
        $g.FillEllipse($brush, 0, 0, 31, 31)
        $txt = "$pct"
        $fs = if ($pct -ge 100) { 12 } elseif ($pct -ge 10) { 16 } else { 19 }
        $font = New-Object System.Drawing.Font('Segoe UI', $fs, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
        $sf = New-Object System.Drawing.StringFormat
        $sf.Alignment = [System.Drawing.StringAlignment]::Center
        $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
        $g.DrawString($txt, $font, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF 0, 0, 32, 33), $sf)
        $g.Dispose()

        $hicon = $bmp.GetHicon()
        $script:NotifyIcon.Icon = [System.Drawing.Icon]::FromHandle($hicon)
        if ($script:LastIconHandle -ne [IntPtr]::Zero) { [void][TrayNative.Ico]::DestroyIcon($script:LastIconHandle) }
        $script:LastIconHandle = $hicon
        $bmp.Dispose(); $font.Dispose(); $brush.Dispose(); $sf.Dispose()

        # tooltip: korte samenvatting van de limieten
        $parts = @()
        if ($script:LastBuckets) {
            foreach ($b in $script:LastBuckets) {
                if ([string]$b.Key -eq 'extra_usage') { continue }
                $parts += ('{0} {1:0}%' -f $b.LabelCompact, $b.Pct)
            }
        }
        $tip = 'Claude usage'
        if ($parts.Count) { $tip = ($parts -join ' | ') }
        if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 60) + '...' }
        $script:NotifyIcon.Text = $tip
    } catch { Write-ErrorLog 'TrayIcon' $_.Exception.Message }
}

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$script:TrayToggleItem = $trayMenu.Items.Add('Paneel tonen')
$script:TrayToggleItem.add_Click({ Toggle-Overlay })
[void]$trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$tmRefresh = $trayMenu.Items.Add('Nu verversen')
$tmRefresh.add_Click({ $sync.Force = $true })
$tmSettings = $trayMenu.Items.Add('Instellingen...')
$tmSettings.add_Click({ Show-Overlay; Show-SettingsWindow })
$tmReset = $trayMenu.Items.Add('Terug naar rechtsonder')
$tmReset.add_Click({ $script:UserMoved = $false; Show-Overlay; Set-DefaultPosition; Save-Settings })
$tmStatus = $trayMenu.Items.Add('Statuspagina openen')
$tmStatus.add_Click({ try { Start-Process 'https://status.claude.com' } catch { } })
[void]$trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$tmExit = $trayMenu.Items.Add('Afsluiten')
$tmExit.add_Click({ Exit-App })

$script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
$script:NotifyIcon.Text = 'Claude usage'
$script:NotifyIcon.Visible = $true
$script:NotifyIcon.ContextMenuStrip = $trayMenu
$script:NotifyIcon.add_MouseDoubleClick({ Toggle-Overlay })
Update-TrayIcon

# Bij hoogte-wijziging (SizeToContent) de onderkant verankerd houden
$window.Add_SizeChanged({
    param($s, $e)
    if ($script:AnchorBottom -gt 0) {
        $window.Top = $script:AnchorBottom - $e.NewSize.Height
    }
})

$window.Add_ContentRendered({
    Apply-CompactMode

    # Meteen de laatst bekende cijfers tonen; live data overschrijft dit zodra die binnen is
    $cached = Load-UsageCache
    if ($cached) {
        try {
            $script:LastJson = $cached.Json
            $script:CacheTime = $cached.SavedAt
            Render-Usage $cached.Json $false
            Set-Footer ('Laatste gegevens ' + $cached.SavedAt.ToString('HH:mm') + ' - vernieuwen...') `
                       ('Data ' + $cached.SavedAt.ToString('HH:mm') + '...')
        } catch { }
    }
    if ($Settings -and $script:UserMoved -and
        $Settings.PSObject.Properties['left'] -and $Settings.PSObject.Properties['bottom']) {
        $vl = [Windows.SystemParameters]::VirtualScreenLeft
        $vt = [Windows.SystemParameters]::VirtualScreenTop
        $vw = [Windows.SystemParameters]::VirtualScreenWidth
        $vh = [Windows.SystemParameters]::VirtualScreenHeight
        if ($Settings.left -ge $vl -and $Settings.left -lt ($vl + $vw) -and
            $Settings.bottom -gt $vt -and $Settings.bottom -le ($vt + $vh)) {
            $window.Left = [double]$Settings.left
            $script:AnchorBottom = [double]$Settings.bottom
            $window.Top = $script:AnchorBottom - $window.ActualHeight
        } else {
            Set-DefaultPosition
        }
    } else {
        Set-DefaultPosition
    }

    # Niet in Alt-Tab tonen (toolwindow); wel activeerbaar i.v.m. login-invoerveld
    try {
        Add-Type -Namespace Native -Name Win32 -MemberDefinition @'
[DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
[DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
'@
        $hwnd = (New-Object Windows.Interop.WindowInteropHelper($window)).Handle
        $script:Hwnd = $hwnd
        $exStyle = [Native.Win32]::GetWindowLong($hwnd, -20)
        [void][Native.Win32]::SetWindowLong($hwnd, -20, $exStyle -bor 0x80)
    } catch { }

    $timer.Start()
    if ($script:PosResetMin -gt 0) { $script:NextPosReset = (Get-Date).AddMinutes($script:PosResetMin) }

    # Als het paneel de vorige keer verborgen was: alleen het tray-icoon tonen
    if (-not $script:OverlayVisible) { $window.Hide() }
    Update-TrayMenu
})

$window.Add_Closing({
    param($s, $e)
    # Kruisje/Alt+F4 verbergt naar het systeemvak; echt afsluiten gaat via 'Afsluiten'
    if (-not $script:ExitRequested) {
        $e.Cancel = $true
        Hide-Overlay
    }
})

$window.Add_Closed({
    Save-Settings
    $sync.Stop = $true
    $timer.Stop()
    try { if ($script:NotifyIcon) { $script:NotifyIcon.Visible = $false; $script:NotifyIcon.Dispose() } } catch { }
    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
})

# Debug: self-render van de UI naar PNG (onafhankelijk van DWM/PrintWindow)
if ($DumpPng) {
    $script:DumpTimer = New-Object Windows.Threading.DispatcherTimer
    $script:DumpTimer.Interval = [TimeSpan]::FromSeconds(8)
    $script:DumpTimer.Add_Tick({
        $script:DumpTimer.Stop()
        try {
            $w = [int][Math]::Ceiling($RootBorder.ActualWidth)
            $h = [int][Math]::Ceiling($RootBorder.ActualHeight)
            $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32))
            $rtb.Render($RootBorder)
            $png = New-Object Windows.Media.Imaging.PngBitmapEncoder
            $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
            $fs = [System.IO.File]::Create($DumpPng)
            $png.Save($fs)
            $fs.Close()
        } catch { }
    })
    $script:DumpTimer.Start()
}

# Modeless tonen + eigen dispatcher-lus, zodat het venster verborgen kan worden
# terwijl de app in het systeemvak blijft draaien.
$window.Show()
if (-not $script:OverlayVisible) { $window.Hide() }
[System.Windows.Threading.Dispatcher]::Run()

# --- Opruimen ---------------------------------------------------------------
$sync.Stop = $true
try { if ($script:NotifyIcon) { $script:NotifyIcon.Visible = $false; $script:NotifyIcon.Dispose() } } catch { }
try { $worker.Stop() } catch { }
try { $worker.Dispose() } catch { }
try { $runspace.Close() } catch { }
try { $mutex.ReleaseMutex() } catch { }
