$Repo = "https://raw.githubusercontent.com/VladimirRabcun/homed-zigbee-deconz-midi/main"

function Get-Val([string]$EnvName, [string]$Prompt, [string]$Default) {
    $v = [Environment]::GetEnvironmentVariable($EnvName)
    if ($v) { return $v }
    $v = Read-Host $Prompt
    if ($v) { return $v }
    return $Default
}

function Fail([string]$Msg) { throw $Msg }

function Get-Subnets {
    $bases = @()
    foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne 'Up') { continue }
        if ($nic.NetworkInterfaceType -notin @('Ethernet', 'Wireless80211')) { continue }
        foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
            if ($ua.Address.AddressFamily -ne 'InterNetwork') { continue }
            $b = $ua.Address.GetAddressBytes()
            if ($b[0] -eq 127 -or ($b[0] -eq 169 -and $b[1] -eq 254)) { continue }
            $bases += "$($b[0]).$($b[1]).$($b[2])"
        }
    }
    return @($bases | Select-Object -Unique)
}

function Scan-Port([string[]]$Bases, [int]$Port, [int]$TimeoutMs) {
    $conns = @{}
    foreach ($base in $Bases) {
        foreach ($n in 1..254) {
            $h = "$base.$n"
            try {
                $client = New-Object Net.Sockets.TcpClient
                $ar = $client.BeginConnect($h, $Port, $null, $null)
                $conns[$h] = @{ Client = $client; Result = $ar }
            } catch { }
        }
    }
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    do {
        $openCount = 0
        foreach ($v in $conns.Values) { if ($v.Client.Connected) { $openCount++ } }
        if ($openCount -eq $conns.Count) { break }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    $open = @()
    foreach ($h in $conns.Keys) {
        if ($conns[$h].Client.Connected) { $open += $h }
        try { $conns[$h].Client.Close() } catch { }
    }
    return $open
}

function Find-MidiDevice([string]$Adb) {
    $found = @()
    foreach ($h in (Scan-Port (Get-Subnets) 5555 1500)) {
        $t = "${h}:5555"
        & $Adb connect $t 2>$null | Out-Null
        $name = (& $Adb -s $t shell "hostname" 2>$null | Out-String).Trim()
        $model = (& $Adb -s $t shell "cat /proc/device-tree/model" 2>$null | Out-String).Trim()
        if ($name -match 'Midi' -or $model -match 'Midi|Cucumber') {
            $found += @{ IP = $h; Name = $name }
        } else {
            & $Adb disconnect $t 2>$null | Out-Null
        }
    }
    return @($found | Sort-Object { [version]$_.IP })
}

function Test-MqttBroker([string]$HostIp) {
    try {
        $c = New-Object Net.Sockets.TcpClient
        $ar = $c.BeginConnect($HostIp, 1883, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(1000)) { $c.Close(); return $false }
        $c.EndConnect($ar)
        $s = $c.GetStream()
        $s.ReadTimeout = 1000
        $s.WriteTimeout = 1000
        $packet = [byte[]]@(0x10, 0x0C, 0x00, 0x04, 0x4D, 0x51, 0x54, 0x54, 0x04, 0x02, 0x00, 0x3C, 0x00, 0x00)
        $s.Write($packet, 0, $packet.Length)
        $buf = New-Object byte[] 4
        $n = $s.Read($buf, 0, 4)
        $c.Close()
        return ($n -ge 2 -and $buf[0] -eq 0x20)
    } catch { return $false }
}

function Find-MqttBroker {
    $brokers = @()
    foreach ($h in (Scan-Port (Get-Subnets) 1883 1500)) {
        if (Test-MqttBroker $h) { $brokers += $h }
    }
    return @($brokers | Sort-Object { [version]$_ })
}

function Test-MqttPrefix {
    param(
        [string]$BrokerHost,
        [int]$BrokerPort,
        [string]$Username,
        [string]$Password,
        [string]$Prefix
    )
    $client = $null
    try {
        function Get-Remaining([int]$n) {
            $arr = New-Object 'System.Collections.Generic.List[byte]'
            do {
                $d = $n % 128
                $n = [int][math]::Floor($n / 128)
                if ($n -gt 0) { $d = $d -bor 128 }
                $arr.Add([byte]$d)
            } while ($n -gt 0)
            return $arr.ToArray()
        }
        function Add-Utf8($list, [string]$s) {
            $b = [Text.Encoding]::UTF8.GetBytes($s)
            $list.Add([byte](($b.Length -shr 8) -band 0xff))
            $list.Add([byte]($b.Length -band 0xff))
            $list.AddRange($b)
        }
        function Read-Exact($stream, [int]$n) {
            $buf = New-Object byte[] $n
            $off = 0
            while ($off -lt $n) {
                $r = $stream.Read($buf, $off, $n - $off)
                if ($r -le 0) { return $null }
                $off += $r
            }
            return ,$buf
        }
        function Read-MqttPacket($stream) {
            $first = $stream.ReadByte()
            if ($first -lt 0) { return $null }
            $len = 0
            $mult = 1
            $ok = $false
            for ($i = 0; $i -lt 4; $i++) {
                $b = $stream.ReadByte()
                if ($b -lt 0) { return $null }
                $len += ($b -band 0x7f) * $mult
                if (($b -band 0x80) -eq 0) { $ok = $true; break }
                $mult *= 128
            }
            if (-not $ok) { return $null }
            $payload = $null
            if ($len -gt 0) {
                $payload = Read-Exact $stream $len
                if ($null -eq $payload) { return $null }
            }
            return @{ Type = [int]($first -shr 4); Payload = $payload }
        }

        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect($BrokerHost, $BrokerPort, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(2500)) {
            return @{ State = 'error'; Topic = 'таймаут подключения' }
        }
        $client.EndConnect($ar)
        $stream = $client.GetStream()
        $stream.ReadTimeout = 2500
        $stream.WriteTimeout = 2500

        $body = New-Object 'System.Collections.Generic.List[byte]'
        Add-Utf8 $body 'MQTT'
        $body.Add([byte]4)
        $flags = 0x02
        $hasUser = -not [string]::IsNullOrEmpty($Username)
        $hasPass = -not [string]::IsNullOrEmpty($Password)
        if ($hasUser -or $hasPass) { $flags = $flags -bor 0x80; $hasUser = $true }
        if ($hasPass) { $flags = $flags -bor 0x40 }
        $body.Add([byte]$flags)
        $body.Add([byte]0)
        $body.Add([byte]10)
        $clientId = 'homedchk-' + $PID + '-' + (Get-Random -Minimum 1000 -Maximum 9999)
        Add-Utf8 $body $clientId
        if ($hasUser) { Add-Utf8 $body $Username }
        if ($hasPass) { Add-Utf8 $body $Password }

        $pkt = New-Object 'System.Collections.Generic.List[byte]'
        $pkt.Add([byte]0x10)
        foreach ($bb in @(Get-Remaining $body.Count)) { $pkt.Add([byte]$bb) }
        $pkt.AddRange($body)
        $stream.Write($pkt.ToArray(), 0, $pkt.Count)

        $p = Read-MqttPacket $stream
        if ($null -eq $p -or $p.Type -ne 2 -or $null -eq $p.Payload -or $p.Payload.Length -lt 2) {
            return @{ State = 'error'; Topic = 'нет CONNACK' }
        }
        if ($p.Payload[1] -ne 0) {
            return @{ State = 'error'; Topic = ('CONNACK rc=' + $p.Payload[1]) }
        }

        $sub = New-Object 'System.Collections.Generic.List[byte]'
        $sub.Add([byte]0)
        $sub.Add([byte]1)
        Add-Utf8 $sub ($Prefix + '/#')
        $sub.Add([byte]0)
        $spkt = New-Object 'System.Collections.Generic.List[byte]'
        $spkt.Add([byte]0x82)
        foreach ($bb in @(Get-Remaining $sub.Count)) { $spkt.Add([byte]$bb) }
        $spkt.AddRange($sub)
        $stream.Write($spkt.ToArray(), 0, $spkt.Count)

        $subacked = $false
        $found = ''
        $occupied = $false
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt 1500) {
            $stream.ReadTimeout = if ($subacked) { 300 } else { 2000 }
            try {
                $p = Read-MqttPacket $stream
            } catch {
                if ($subacked) { break }
                return @{ State = 'error'; Topic = 'таймаут ответа брокера' }
            }
            if ($null -eq $p) {
                if ($subacked) { break }
                return @{ State = 'error'; Topic = 'брокер закрыл соединение' }
            }
            if ($p.Type -eq 9) {
                if ($p.Payload -and $p.Payload.Length -ge 3 -and $p.Payload[$p.Payload.Length - 1] -eq 0x80) {
                    return @{ State = 'error'; Topic = 'SUBACK отклонён' }
                }
                $subacked = $true
            }
            elseif ($p.Type -eq 3 -and $p.Payload -and $p.Payload.Length -ge 2) {
                $tl = ($p.Payload[0] -shl 8) -bor $p.Payload[1]
                if ($tl -le ($p.Payload.Length - 2)) {
                    $topic = [Text.Encoding]::UTF8.GetString($p.Payload, 2, $tl)
                    if ($topic.StartsWith($Prefix + '/service/')) {
                        $payloadLen = $p.Payload.Length - 2 - $tl
                        $payloadText = if ($payloadLen -gt 0) { [Text.Encoding]::UTF8.GetString($p.Payload, 2 + $tl, $payloadLen) } else { "" }
                        if ($payloadText -match '"status"\s*:\s*"online"' -and $payloadText -notmatch 'offline') {
                            $fresh = $true
                            if ($payloadText -match '"timestamp"\s*:\s*(\d+)') {
                                $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                                if (($now - [int64]$matches[1]) -gt 90) { $fresh = $false }
                            }
                            if ($fresh) {
                                $occupied = $true
                                $found = $topic
                                break
                            }
                        }
                    }
                }
            }
        }
        if (-not $subacked -and -not $occupied) {
            return @{ State = 'error'; Topic = 'нет SUBACK' }
        }
        if ($occupied) {
            return @{ State = 'occupied'; Topic = $found }
        }
        return @{ State = 'free'; Topic = '' }
    }
    catch {
        return @{ State = 'error'; Topic = $_.Exception.Message }
    }
    finally {
        if ($client) { try { $client.Close() } catch { } }
    }
}

function Get-MqttPrefixSuggestion {
    param(
        [string]$BrokerHost,
        [int]$BrokerPort,
        [string]$Username,
        [string]$Password,
        [string]$Occupied,
        [string]$DeviceIp
    )
    $hname = Invoke-DeviceShell "hostname"
    $suf = if ($hname) { $hname.ToLower() -replace '[^a-z0-9]', '' } else { "" }
    if ($suf.Length -gt 4) { $suf = $suf.Substring($suf.Length - 4) }
    if (-not $suf) { $suf = ($DeviceIp -split '\.')[-1] }
    $baseCand = "homed-midi-$suf"
    $cand = $baseCand
    $n = 1
    if ($cand -eq $Occupied) { $n = 2; $cand = "$baseCand-$n" }
    while ($true) {
        $cst = Test-MqttPrefix -BrokerHost $BrokerHost -BrokerPort $BrokerPort -Username $Username -Password $Password -Prefix $cand
        if ($cst.State -ne 'occupied') { break }
        $n++
        $cand = "$baseCand-$n"
        if ($n -ge 20) { break }
    }
    return $cand
}

$extraComponents = @(
    @{ Name = 'automation'; Title = 'HOMEd Automation — автоматизации' },
    @{ Name = 'custom';     Title = 'HOMEd Custom — виртуальные устройства' },
    @{ Name = 'recorder';   Title = 'HOMEd Recorder — история в SQLite' },
    @{ Name = 'modbus';     Title = 'HOMEd Modbus — устройства Modbus RTU/TCP' },
    @{ Name = 'display';    Title = 'HOMEd Display — панели openHASP' },
    @{ Name = 'mcp';        Title = 'HOMEd MCP — MCP-сервер (порт 8086)' },
    @{ Name = 'cloud';      Title = 'HOMEd Cloud — Алиса через homed.dev (нужен токен)' },
    @{ Name = 'camera';     Title = 'HOMEd Camera — камеры (нужен внешний go2rtc)' }
)

function Select-Components([string[]]$Installed) {
    $base = @('zigbee', 'web')
    if ($Installed.Count -eq 0) {
        Write-Host "Базовый состав:"
        Write-Host "  1) HOMEd ZigBee + HOMEd Web [по умолчанию]"
        Write-Host "  2) Только ZigBee-сервис для ZHA/Zigbee2MQTT (без HOMEd)"
        $baseSel = Read-Host "Выберите [1]"
        if ($baseSel -eq '2') { return @('zigbee-service') }
    } else {
        $base = @('zigbee')
    }
    Write-Host "Дополнительные компоненты (Enter — без дополнительных; a — все):"
    for ($i = 0; $i -lt $extraComponents.Count; $i++) {
        $mark = ""
        if ($Installed -contains $extraComponents[$i].Name) { $mark = " [установлен]" }
        Write-Host ("  {0}) {1}{2}" -f ($i + 1), $extraComponents[$i].Title, $mark)
    }
    $sel = Read-Host "Номера через запятую (например 1,3)"
    $picked = @()
    if ($sel -eq 'a' -or $sel -eq 'A') {
        $picked = @($extraComponents | ForEach-Object { $_.Name })
    } elseif ($sel) {
        foreach ($p in ($sel -split '[,\s]+')) {
            if ($p -match '^\d+$' -and [int]$p -ge 1 -and [int]$p -le $extraComponents.Count) {
                $picked += $extraComponents[[int]$p - 1].Name
            }
        }
    }
    return $base + @($picked | Select-Object -Unique)
}

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$adb = $null
$found = Get-Command adb -ErrorAction SilentlyContinue
if ($found) { $adb = $found.Source }
if (-not $adb) {
    $ptDir = Join-Path $env:TEMP "homed-midi-install"
    $adbExe = Join-Path $ptDir "platform-tools\adb.exe"
    if (-not (Test-Path $adbExe)) {
        Write-Host ">> adb не найден в PATH, скачиваю Android Platform Tools (около 8 МБ)..."
        try {
            $zip = Join-Path $ptDir "platform-tools.zip"
            New-Item -ItemType Directory -Force -Path $ptDir | Out-Null
            Invoke-WebRequest -UseBasicParsing "https://dl.google.com/android/repository/platform-tools-latest-windows.zip" -OutFile $zip
            Expand-Archive -Path $zip -DestinationPath $ptDir -Force
        } catch {
            Fail "adb не найден в PATH, и скачать Platform Tools не удалось: $($_.Exception.Message)"
        }
    }
    if (Test-Path $adbExe) { $adb = $adbExe } else { Fail "adb не найден в PATH и не скачался." }
}

$Device = [Environment]::GetEnvironmentVariable("HOMED_DEVICE")
if (-not $Device) {
    Write-Host ">> ищу колонку в локальной сети (порт 5555)..."
    $found = @(Find-MidiDevice $adb)
    if ($found.Count -eq 1) {
        $Device = $found[0].IP
        Write-Host ">> найдена колонка: $Device ($($found[0].Name))"
    } elseif ($found.Count -gt 1) {
        Write-Host "Найдено несколько колонок Миди:"
        for ($i = 0; $i -lt $found.Count; $i++) {
            Write-Host ("  {0}) {1} ({2})" -f ($i + 1), $found[$i].IP, $found[$i].Name)
        }
        $pick = Read-Host "Выберите номер или введите IP"
        if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $found.Count) {
            $Device = $found[[int]$pick - 1].IP
        } else {
            $Device = $pick
        }
    } else {
        $Device = Read-Host "Колонка не найдена. IP колонки"
    }
}
if (-not $Device) { Fail "IP колонки не задан." }

$target = $Device
if ($target -notmatch ":") { $target = "${target}:5555" }

Write-Host ">> подключаюсь к $target..."
& $adb connect $target | Out-Host
$state = (& $adb -s $target get-state 2>$null | Out-String).Trim()
if ($state -ne "device") {
    Fail "Не удалось подключиться к колонке через adb ($state)."
}

function Invoke-DeviceShell([string]$Cmd) {
    return (& $adb -s $target shell $Cmd 2>$null | Out-String).Trim()
}

$existing = @()
$oldVersion = ""
$ci = Invoke-DeviceShell "if [ -f /data/homed/components.txt ]; then cat /data/homed/components.txt; elif [ -f /data/homed/homed-zigbee.conf ]; then echo zigbee,web; fi"
if ($ci) {
    $existing = @($ci -split '[,\s]+' | Where-Object { $_ })
}
if ($existing.Count -gt 0) {
    $oldVersion = Invoke-DeviceShell "head -n 1 /data/homed/version.txt 2>/dev/null"
}
$existingPrefix = Invoke-DeviceShell "grep -h '^prefix=' /data/homed/homed-*.conf 2>/dev/null | grep -v '^prefix=homeassistant' | head -n 1 | cut -d= -f2-"

$uninstall = $false
$envAction = [Environment]::GetEnvironmentVariable("HOMED_ACTION")
if ($envAction -and ($envAction -match '^(remove|uninstall|delete)$')) { $uninstall = $true }

$envComponents = [Environment]::GetEnvironmentVariable("HOMED_COMPONENTS")
if ($uninstall) {
    $components = @()
}
elseif ($envComponents) {
    $components = @($envComponents -split '[,\s]+' | Where-Object { $_ })
}
elseif ($existing.Count -gt 0) {
    Write-Host ("Найдена установка HOMEd: {0}" -f ($existing -join ', '))
    if ($oldVersion) { Write-Host ("Версия комплекта: {0}" -f $oldVersion) }
    Write-Host "  1) Обновить (конфиги и базы сохранятся) [по умолчанию]"
    Write-Host "  2) Добавить компоненты"
    Write-Host "  3) Удалить HOMEd и ZigBee с колонки"
    Write-Host "  0) Выход"
    $act = Read-Host "Выберите действие [1]"
    if ($act -eq '0') { return }
    if ($act -eq '3') {
        $uninstall = $true
        $components = @()
    }
    elseif ($act -eq '2') {
        $components = @(Select-Components $existing)
        foreach ($c in $existing) {
            if ($components -notcontains $c) { $components += $c }
        }
    } else {
        $components = $existing
    }
}
else {
    $components = @(Select-Components @())
}

$radioOnly = ($components -contains 'zigbee-service')
$needMqtt = (-not $radioOnly) -and ($existing.Count -eq 0)
if (-not $radioOnly) {
    foreach ($c in $components) {
        if ($existing -notcontains $c) { $needMqtt = $true }
    }
}

if ($uninstall) {
    $MqttHost = ""
    $MqttPort = ""
    $MqttUser = ""
    $MqttPass = ""
    $Prefix = ""
    $PrefixExplicit = $false
}
elseif ($needMqtt) {
    $MqttHost = [Environment]::GetEnvironmentVariable("HOMED_MQTT_HOST")
    $askPort = $false
    if (-not $MqttHost) {
        Write-Host ">> ищу MQTT-брокер в локальной сети (порт 1883)..."
        $brokers = @(Find-MqttBroker)
        $mqttDefault = "127.0.0.1"
        if ($brokers.Count -eq 1) {
            $mqttDefault = $brokers[0]
            Write-Host ">> найден MQTT-брокер: $mqttDefault"
        } elseif ($brokers.Count -gt 1) {
            $mqttDefault = $brokers[0]
            Write-Host "Найдено MQTT-брокеров: $($brokers.Count):"
            for ($i = 0; $i -lt $brokers.Count; $i++) {
                Write-Host ("  {0}) {1}" -f ($i + 1), $brokers[$i])
            }
        }
        $ans = Read-Host "MQTT host [$mqttDefault] (номер или IP)"
        if ($ans -match '^\d+$' -and [int]$ans -ge 1 -and [int]$ans -le $brokers.Count) {
            $MqttHost = $brokers[[int]$ans - 1]
        } elseif ($ans) {
            $MqttHost = $ans
            $askPort = $true
        } else {
            $MqttHost = $mqttDefault
            if ($brokers.Count -eq 0) { $askPort = $true }
        }
    }
    $MqttPort = [Environment]::GetEnvironmentVariable("HOMED_MQTT_PORT")
    if (-not $MqttPort) {
        $MqttPort = "1883"
        if ($askPort) {
            $ansPort = Read-Host "MQTT port [$MqttPort]"
            if ($ansPort) { $MqttPort = $ansPort }
        }
    }
    $MqttUser = Get-Val "HOMED_MQTT_USER" "MQTT логин (Enter — без логина)" ""
    $MqttPass = Get-Val "HOMED_MQTT_PASS" "MQTT пароль (Enter — без пароля)" ""
    if ($existingPrefix) {
        $prefixDefault = $existingPrefix
    } else {
        $hname = Invoke-DeviceShell "hostname"
        $suf = if ($hname) { $hname.ToLower() -replace '[^a-z0-9]', '' } else { "" }
        if ($suf.Length -gt 4) { $suf = $suf.Substring($suf.Length - 4) }
        if (-not $suf) { $suf = ($Device -split '\.')[-1] }
        $prefixDefault = "homed-midi-$suf"
    }
    $envPrefix = [Environment]::GetEnvironmentVariable("HOMED_MQTT_PREFIX")
    if ($envPrefix) {
        $Prefix = $envPrefix
        $PrefixExplicit = $true
        if (-not ($existingPrefix -and $Prefix -eq $existingPrefix)) {
            $st = Test-MqttPrefix -BrokerHost $MqttHost -BrokerPort ([int]$MqttPort) -Username $MqttUser -Password $MqttPass -Prefix $Prefix
            if ($st.State -eq 'occupied') {
                Fail "Имя MQTT-префикса '$Prefix' уже занято в брокере ($($st.Topic)). Укажите другое имя в HOMED_MQTT_PREFIX."
            }
            if ($st.State -eq 'error') {
                Write-Host "Внимание: не удалось проверить MQTT-префикс '$Prefix': $($st.Topic)"
            }
        }
    } else {
        if (-not $existingPrefix) {
            $st0 = Test-MqttPrefix -BrokerHost $MqttHost -BrokerPort ([int]$MqttPort) -Username $MqttUser -Password $MqttPass -Prefix $prefixDefault
            if ($st0.State -eq 'occupied') {
                Write-Host "Имя MQTT-префикса '$prefixDefault' уже занято в брокере ($($st0.Topic))."
                $prefixDefault = Get-MqttPrefixSuggestion -BrokerHost $MqttHost -BrokerPort ([int]$MqttPort) -Username $MqttUser -Password $MqttPass -Occupied $prefixDefault -DeviceIp $Device
                Write-Host "Предлагаю свободное имя '$prefixDefault'."
            }
            elseif ($st0.State -eq 'error') {
                Write-Host "Внимание: не удалось проверить занятость MQTT-префикса '$prefixDefault': $($st0.Topic)."
            }
        }
        $ansPrefix = Read-Host "MQTT префикс [$prefixDefault]"
        if ($ansPrefix) { $Prefix = $ansPrefix } else { $Prefix = $prefixDefault }
        $PrefixExplicit = $true
        while ($true) {
            if ($existingPrefix -and $Prefix -eq $existingPrefix) { break }
            $st = Test-MqttPrefix -BrokerHost $MqttHost -BrokerPort ([int]$MqttPort) -Username $MqttUser -Password $MqttPass -Prefix $Prefix
            if ($st.State -eq 'free') { break }
            if ($st.State -eq 'error') {
                Write-Host "Внимание: не удалось проверить занятость MQTT-префикса '$Prefix': $($st.Topic). Продолжаю без проверки."
                break
            }
            Write-Host "Имя MQTT-префикса '$Prefix' уже занято в брокере ($($st.Topic))."
            $cand = Get-MqttPrefixSuggestion -BrokerHost $MqttHost -BrokerPort ([int]$MqttPort) -Username $MqttUser -Password $MqttPass -Occupied $Prefix -DeviceIp $Device
            Write-Host "Предлагаю свободное имя '$cand'."
            $ans2 = Read-Host "Введите свое имя или нажмите Enter, чтобы оставить предложенное '$cand'"
            if ($ans2) {
                $Prefix = $ans2
            } else {
                $Prefix = $cand
                break
            }
        }
    }
}
else {
    $MqttHost = "127.0.0.1"
    $MqttPort = "1883"
    $MqttUser = ""
    $MqttPass = ""
    $Prefix = ""
    $PrefixExplicit = $false
}

$tmp = Join-Path $env:TEMP "homed-midi-install"
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

if ($uninstall) {
    Write-Host ">> скачиваю install.sh с GitHub..."
    try {
        Invoke-WebRequest -UseBasicParsing "$Repo/install.sh" -OutFile (Join-Path $tmp "install.sh")
    } catch {
        Fail "Не удалось скачать install.sh с GitHub: $($_.Exception.Message)"
    }
} else {
    Write-Host ">> скачиваю install.sh и комплект с GitHub..."
    try {
        Invoke-WebRequest -UseBasicParsing "$Repo/install.sh" -OutFile (Join-Path $tmp "install.sh")
        Invoke-WebRequest -UseBasicParsing "$Repo/homed-midi-bundle.tar.gz" -OutFile (Join-Path $tmp "homed-midi-bundle.tar.gz")
    } catch {
        Fail "Не удалось скачать файлы с GitHub: $($_.Exception.Message)"
    }
}

Write-Host ">> копирую install.sh на колонку..."
& $adb -s $target shell "mkdir -p /data/local/tmp"
& $adb -s $target push (Join-Path $tmp "install.sh") "/data/local/tmp/install.sh"
if ($LASTEXITCODE -ne 0) { Fail "adb push install.sh не удался." }
if (-not $uninstall) {
    & $adb -s $target push (Join-Path $tmp "homed-midi-bundle.tar.gz") "/data/local/tmp/homed-midi-bundle.tar.gz"
    if ($LASTEXITCODE -ne 0) { Fail "adb push комплекта не удался." }
}

if ($uninstall) {
    Write-Host ">> удаляю HOMEd и ZigBee на колонке..."
    $cmd = "sh /data/local/tmp/install.sh remove"
} else {
    Write-Host ">> запускаю установку на колонке..."
    $compsCsv = ($components -join ',')
    $prefixArg = if ($PrefixExplicit) { $Prefix } else { "" }
    $cmd = "sh /data/local/tmp/install.sh '$MqttHost' '$MqttPort' '$MqttUser' '$MqttPass' '$prefixArg' '$compsCsv'"
}
$prevEnc = [Console]::OutputEncoding
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $out = (& $adb -s $target shell $cmd 2>&1 | Out-String)
} finally {
    [Console]::OutputEncoding = $prevEnc
}
Write-Host $out
if ($uninstall) {
    if ($out -notmatch "удалены") {
        Fail "Удаление на колонке завершилось с ошибкой."
    }
    Write-Host "Готово. HOMEd и ZigBee удалены с ${Device}."
    return
}
if ($out -notmatch "Компоненты:") {
    Fail "Установка на колонке завершилась с ошибкой."
}

Write-Host ">> перезагружаю колонку..."
& $adb -s $target reboot | Out-Null
Write-Host "Готово. Через ~1 минуту сервисы запустятся автоматически."
if ($radioOnly) {
    Write-Host "Установлен только ZigBee-сервис (deCONZ TCP 6638) для ZHA/Zigbee2MQTT; HOMEd не устанавливался."
}
elseif ($components -contains 'web') {
    Write-Host "Веб-интерфейс: http://${Device}:8080 (логин homed, пароль homed)"
}
