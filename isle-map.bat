<# : batch portion
@echo off
setlocal
title Isle Map Bridge
set "ISLE_MAP_SELF=%~f0"
powershell -NoLogo -NoProfile -Command "Invoke-Expression ([IO.File]::ReadAllText($env:ISLE_MAP_SELF))"
if errorlevel 1 pause
endlocal
goto :EOF
#>

# Isle Map Bridge (Windows).
#
# The lines above are the batch part: they hand this same file to PowerShell,
# which ships with Windows, so nothing has to be installed.
#
# Puts your position on a shared islemaps.com map. Whenever The Isle copies
# your location to the clipboard, this sends it to your room. It never reads
# or touches the game itself. Double-click it, answer two questions, play.
#
# Parents: set $DefaultRoom below to your family's room code so new players
# only have to type a name.
#
# Written for Windows PowerShell 5.1: no newer syntax.

$DefaultRoom = ''

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # no download progress bars over the menu
$MapHost = 'www.islemaps.com'
$UserAgent = 'isle-map-bridge/1.0.1'
$ClipboardPollSeconds = 1.0
$MinSendGapSeconds = 2.5   # the site's own page enforces 2 s
$MaxBackoffSeconds = 60.0
$MaxNameLength = 24
$Menu = '[N] name   [R] room   [O] open map   [P] pause/resume   [Q] quit'
$Number = '-?\d{1,3}(?:,\d{3})*(?:\.\d+)?|-?\d+(?:\.\d+)?'
$CoordsPattern = "^\s*($Number),\s+($Number)(?:,\s+($Number))?\s*$"
$NoCancel = [Threading.CancellationToken]::None

# ---------- parsing (pure) ----------

function ConvertTo-MapUnits([string]$NumberText) {
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    return [double]::Parse($NumberText.Replace(',', ''), $invariant) / 1000.0
}

# '-12,345.6, 78,901.2,  3,456.7' -> map units, or $null. The game copies 2-3
# comma-grouped numbers; the site divides each by 1000.
function ConvertTo-Coordinate([string]$Text) {
    $match = [regex]::Match($Text, $CoordsPattern)
    if (-not $match.Success) { return $null }
    $coord = [ordered]@{
        lat = ConvertTo-MapUnits $match.Groups[1].Value
        lng = ConvertTo-MapUnits $match.Groups[2].Value
    }
    if ($match.Groups[3].Success) { $coord.alt = ConvertTo-MapUnits $match.Groups[3].Value }
    return $coord
}

# Accepts a bare room code or a pasted islemaps link.
function ConvertTo-RoomCode([string]$Text) {
    $match = [regex]::Match($Text.Trim(), '(?:room=)?([A-Za-z0-9]{4,12})\s*$')
    if ($match.Success) { return $match.Groups[1].Value.ToUpperInvariant() }
    return $null
}

function ConvertTo-CleanName([string]$Text) {
    $name = ($Text -replace '[\x00-\x1f\x7f-\x9f]', '').Trim()
    if ($name.Length -gt $MaxNameLength) { $name = $name.Substring(0, $MaxNameLength).Trim() }
    if ($name) { return $name }
    return $null
}

# ---------- saved settings ----------

function Get-ConfigPath {
    $base = $env:APPDATA
    if (-not $base) { $base = Join-Path $HOME '.config' }
    return Join-Path (Join-Path $base 'IsleMapBridge') 'config.json'
}

function Read-Config {
    $saved = $null
    try { $saved = Get-Content -Raw -LiteralPath (Get-ConfigPath) | ConvertFrom-Json } catch { $saved = $null }
    $config = @{ name = $null; room = $null; userId = [guid]::NewGuid().ToString() }
    if ($saved) {
        $config.name = ConvertTo-CleanName ([string]$saved.name)
        $config.room = ConvertTo-RoomCode ([string]$saved.room)
        if ($saved.userId) { $config.userId = [string]$saved.userId }
    }
    return $config
}

function Save-Config($Config) {
    $path = Get-ConfigPath
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [ordered]@{ name = $Config.name; room = $Config.room; userId = $Config.userId } |
        ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
}

# ---------- islemaps.com room API ----------

function Invoke-RoomApi([string]$Path, [string]$JsonBody) {
    return Invoke-RestMethod -Uri "https://$MapHost$Path" -Method Post -Body $JsonBody `
        -ContentType 'application/json' -UserAgent $UserAgent -TimeoutSec 15
}

function New-Room {
    try { return [string](Invoke-RoomApi '/api/rooms/create' '{}').roomCode }
    catch { throw "ROOM: Could not create a room ($($_.Exception.Message))" }
}

# The site answers HTTP 500 for a room code that does not exist.
function Join-Room($Config) {
    $body = @{ userId = $Config.userId; username = $Config.name } | ConvertTo-Json -Compress
    $reply = $null
    try { $reply = Invoke-RoomApi "/api/rooms/$($Config.room)/join" $body }
    catch { if (-not $_.Exception.Response) { throw } }   # no HTTP answer = network trouble, retry
    if (-not $reply -or -not $reply.success) { throw "ROOM: Room $($Config.room) did not let us in" }
}

function Get-MapLink([string]$Room) { return "https://$MapHost/?room=$Room" }

function Wait-Task($Task, [int]$Milliseconds, [string]$What) {
    if (-not $Task.Wait($Milliseconds)) { throw "$What timed out" }
}

function Open-RoomSocket($Config) {
    $socket = New-Object System.Net.WebSockets.ClientWebSocket
    try { $socket.Options.SetRequestHeader('User-Agent', $UserAgent) } catch { }
    $query = 'userId=' + [Uri]::EscapeDataString($Config.userId) +
        '&username=' + [Uri]::EscapeDataString($Config.name)
    $uri = [Uri]"wss://$MapHost/api/rooms/$($Config.room)/stream?$query"
    Wait-Task ($socket.ConnectAsync($uri, $NoCancel)) 15000 'Connecting'
    return $socket
}

function Send-Json($Socket, $Message) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Message | ConvertTo-Json -Compress))
    $segment = New-Object 'System.ArraySegment[byte]' -ArgumentList @(, $bytes)
    $text = [System.Net.WebSockets.WebSocketMessageType]::Text
    Wait-Task ($Socket.SendAsync($segment, $text, $true, $NoCancel)) 10000 'Sending'
}

# ---------- console ----------

function Say([string]$Message) { Write-Host ("{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $Message) }

function Read-Clipboard {
    try { $text = Get-Clipboard -Raw } catch { $text = $null }
    if ($null -eq $text) { return '' }
    return [string]$text
}

function Read-Name([string]$Current) {
    $hint = ''
    if ($Current) { $hint = " [$Current]" }
    while ($true) {
        $name = ConvertTo-CleanName (Read-Host "What name should show on the map?$hint")
        if (-not $name) { $name = $Current }
        if ($name) { return $name }
        Write-Host 'Type a name, then press Enter.'
    }
}

# Returns a room code, or $null meaning "make a new room".
function Read-Room([string]$Current) {
    $question = 'Paste a room code or link (or press Enter for a new room)'
    if ($Current) { $question = "Room code or link [$Current] (or type NEW for a new room)" }
    while ($true) {
        $answer = (Read-Host $question).Trim()
        if (-not $answer) { if ($Current) { return $Current } else { return $null } }
        if ($answer -eq 'new') { return $null }
        $room = ConvertTo-RoomCode $answer
        if ($room) { return $room }
        Write-Host "That doesn't look like a room code. It looks like ABC123."
    }
}

function Start-Onboarding($Config) {
    Write-Host "`n=== Isle Map Bridge ===`nFirst-time setup. Two questions and you're done.`n"
    $Config.name = Read-Name $Config.name
    $suggested = $Config.room
    if (-not $suggested) { $suggested = $DefaultRoom }
    $room = Read-Room $suggested
    if (-not $room) { $room = New-Room }
    $Config.room = $room
}

# ---------- the running bridge ----------

function Show-Banner($Bridge) {
    Write-Host "`nName: $($Bridge.Config.name)    Room: $($Bridge.Config.room)"
    Write-Host "Map:  $(Get-MapLink $Bridge.Config.room)"
    Write-Host 'Copy your location in the game and it shows up on the map.'
    Write-Host "$Menu`n"
}

function Connect-Bridge($Bridge) {
    Join-Room $Bridge.Config
    $Bridge.Socket = Open-RoomSocket $Bridge.Config
    $Bridge.Backoff = 1.0
    $Bridge.Receive = $null
    $Bridge.Partial = ''
    Say "Connected to room $($Bridge.Config.room) as $($Bridge.Config.name)."
}

function Disconnect-Bridge($Bridge) {
    if (-not $Bridge.Socket) { return }
    try {
        Send-Json $Bridge.Socket @{ type = 'leave'; userId = $Bridge.Config.userId }
        $normal = [System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure
        [void]$Bridge.Socket.CloseOutputAsync($normal, 'bye', $NoCancel).Wait(2000)
    } catch { }
    $Bridge.Socket.Dispose()
    $Bridge.Socket = $null
}

function Show-RoomEvent($Bridge, [string]$Json) {
    try { $roomEvent = $Json | ConvertFrom-Json } catch { return }
    if ($roomEvent.userId -eq $Bridge.Config.userId) { return }
    $who = ConvertTo-CleanName ([string]$roomEvent.username)   # untrusted text from the room
    if (-not $who) { $who = 'Someone' }
    if ($roomEvent.type -eq 'participant_joined') { Say "$who joined the room." }
    if ($roomEvent.type -eq 'participant_left') { Say "$who left the room." }
}

# Drains whatever has arrived without waiting; throws when the server hangs up.
function Receive-RoomEvents($Bridge) {
    while ($true) {
        if (-not $Bridge.Receive) {
            $segment = New-Object 'System.ArraySegment[byte]' -ArgumentList @(, $Bridge.Buffer)
            $Bridge.Receive = $Bridge.Socket.ReceiveAsync($segment, $NoCancel)
        }
        if (-not $Bridge.Receive.IsCompleted) { return }
        if ($Bridge.Receive.IsFaulted -or $Bridge.Receive.IsCanceled) { throw 'the connection dropped' }
        $result = $Bridge.Receive.Result
        $Bridge.Receive = $null
        if ($result.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
            throw 'the server closed the connection'
        }
        $Bridge.Partial += [Text.Encoding]::UTF8.GetString($Bridge.Buffer, 0, $result.Count)
        if ($result.EndOfMessage) {
            Show-RoomEvent $Bridge $Bridge.Partial
            $Bridge.Partial = ''
        }
    }
}

function Send-PendingPosition($Bridge, [double]$Now) {
    if (-not $Bridge.Pending -or $Bridge.Paused -or $Now -lt $Bridge.NextSend) { return }
    $coord = $Bridge.Pending
    $Bridge.Pending = $null
    $Bridge.NextSend = $Now + $MinSendGapSeconds
    $message = [ordered]@{ type = 'coordinate' }
    foreach ($key in $coord.Keys) { $message[$key] = $coord[$key] }
    $message.userId = $Bridge.Config.userId
    $message.username = $Bridge.Config.name
    Send-Json $Bridge.Socket $message
    Say ("Sent your position ({0:F1}, {1:F1})." -f $coord.lat, $coord.lng)
}

function Watch-Clipboard($Bridge) {
    $text = Read-Clipboard
    if ($text -eq $Bridge.LastText) { return }
    $Bridge.LastText = $text
    $coord = ConvertTo-Coordinate $text
    if ($coord) { $Bridge.Pending = $coord }
}

function Update-Settings($Bridge, [string]$Name, [string]$Room) {
    Disconnect-Bridge $Bridge
    if ($Name) { $Bridge.Config.name = $Name }
    if ($Room) { $Bridge.Config.room = $Room }
    Save-Config $Bridge.Config
    $Bridge.NextConnect = 0.0
    $Bridge.Backoff = 1.0
    Show-Banner $Bridge
}

function Switch-Room($Bridge) {
    $room = Read-Room $Bridge.Config.room
    try {
        if (-not $room) { $room = New-Room }
        Update-Settings $Bridge $null $room
    } catch { Say "$($_.Exception.Message -replace '^ROOM: ', '')." }
}

# Returns $false when the player asks to quit.
function Invoke-Key($Bridge) {
    if (-not [Console]::KeyAvailable) { return $true }
    switch ([Console]::ReadKey($true).Key.ToString()) {
        'Q' { return $false }
        'N' { Update-Settings $Bridge (Read-Name $Bridge.Config.name) $null }
        'R' { Switch-Room $Bridge }
        'O' { Start-Process (Get-MapLink $Bridge.Config.room); Say 'Opened the map in your browser.' }
        'P' {
            $Bridge.Paused = -not $Bridge.Paused
            if ($Bridge.Paused) { Say 'Paused. Your position is not being shared.' } else { Say 'Sharing again.' }
        }
        'Enter' { Show-Banner $Bridge }
    }
    return $true
}

function Step-Bridge($Bridge, [double]$Now) {
    try {
        if (-not $Bridge.Socket -and $Now -ge $Bridge.NextConnect) { Connect-Bridge $Bridge }
        if ($Bridge.Socket) {
            Receive-RoomEvents $Bridge
            Send-PendingPosition $Bridge $Now
        }
    } catch {
        $problem = $_.Exception.GetBaseException().Message
        if ($problem -like 'ROOM: *') {
            Say "$($problem.Substring(6)). The code may be wrong or the room may have expired."
            Switch-Room $Bridge
        } else {
            Disconnect-Bridge $Bridge
            Say ("Connection problem ($problem). Trying again in {0:F0}s." -f $Bridge.Backoff)
            $Bridge.NextConnect = $Now + $Bridge.Backoff
            $Bridge.Backoff = [Math]::Min($Bridge.Backoff * 2, $MaxBackoffSeconds)
        }
    }
    if ($Now -ge $Bridge.NextPoll) {
        $Bridge.NextPoll = $Now + $ClipboardPollSeconds
        Watch-Clipboard $Bridge
    }
}

function Start-Bridge {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $config = Read-Config
    if (-not ($config.name -and $config.room)) { Start-Onboarding $config }
    Save-Config $config
    $bridge = @{
        Config = $config; Socket = $null; Receive = $null; Partial = ''
        Buffer = New-Object byte[] 8192
        Paused = $false; Pending = $null
        LastText = Read-Clipboard   # ignore what was already there
        NextConnect = 0.0; NextPoll = 0.0; NextSend = 0.0; Backoff = 1.0
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Show-Banner $bridge
    try {
        while (Invoke-Key $bridge) {
            Step-Bridge $bridge $clock.Elapsed.TotalSeconds
            Start-Sleep -Milliseconds 150
        }
    } finally { Disconnect-Bridge $bridge }
    Write-Host "`nBye!"
}

if ($env:ISLE_MAP_NO_RUN -ne '1') {
    try { Start-Bridge }
    catch {
        Write-Host "`nIsle Map Bridge stopped: $($_.Exception.Message -replace '^ROOM: ', '')"
        exit 1
    }
}
