# Общий принтер: Windows <-> Windows и Windows <-> Astra Linux.
# Запуск: printer.bat (сам попросит права администратора).
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$passFile = Join-Path $here 'printer-pass.txt'
$shareUser = 'printer'
# Учётка, которую пункт 3 предлагает по умолчанию (можно стереть и ввести другую)
$defLogin = 'User'
$defPass = '1'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Запустите printer.bat от администратора.' }
$legacy = -not (Get-Command Get-Printer -ErrorAction SilentlyContinue)
if ($legacy) {
    Write-Host 'Режим совместимости Windows 7 / PowerShell 2.0' -ForegroundColor Cyan
    function Get-Printer {
        param([string]$Name)
        Get-WmiObject Win32_Printer | Where-Object { -not $Name -or $_.Name -eq $Name } | ForEach-Object {
            $p = $_
            $type = 'Local'
            if ($p.Network -and -not $p.Local) { $type = 'Connection' }
            $p | Add-Member NoteProperty Type $type -PassThru
        }
    }
    function Add-Printer {
        param([string]$ConnectionName)
        & rundll32.exe printui.dll,PrintUIEntry /in /n "$ConnectionName"
    }
}

function Choose($title, $items) {
    $items = @($items)
    if ($items.Count -eq 0) { throw "Нечего выбрать: $title" }
    if ($items.Count -eq 1) { return $items[0] }
    Write-Host ""
    Write-Host $title
    for ($i = 0; $i -lt $items.Count; $i++) { Write-Host "  $($i + 1)) $($items[$i])" }
    do { $n = Read-Host 'Номер' } until (($n -as [int]) -ge 1 -and ($n -as [int]) -le $items.Count)
    return $items[[int]$n - 1]
}

function Yes($text) { return ((Read-Host "$text (д/н)") -match '^[дДyY]') }

# IPv4 этого компьютера, без виртуальных адаптеров (WMI — работает и там, где нет Get-NetIPAddress)
function LanIPs {
    $bad = 'Virtual|vEthernet|WSL|Hyper-V|VMware|VirtualBox|Loopback|TAP|Bluetooth|Tunnel|VPN|WireGuard|OpenVPN|ZeroTier|Tailscale'
    $all = @(Get-WmiObject Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=TRUE' |
             Where-Object { $_.IPAddress })
    $ips = @($all | Where-Object { $_.Description -notmatch $bad } | ForEach-Object { $_.IPAddress } |
             Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -notmatch '^(127|169\.254)\.' })
    if ($ips.Count -eq 0) {
        $ips = @($all | ForEach-Object { $_.IPAddress } |
                 Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -notmatch '^(127|169\.254)\.' })
    }
    $ips
}

# Проверка TCP-порта без Test-NetConnection (его нет на части систем)
function PortOpen($addr, $port) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $t = $c.BeginConnect($addr, $port, $null, $null)
        $ok = $t.AsyncWaitHandle.WaitOne(2000, $false)
        return ($ok -and $c.Connected)
    } catch { return $false } finally { $c.Close() }
}

# Запуск консольной команды без ложных ошибок PowerShell:
# stderr через "команда 2>&1" при $ErrorActionPreference='Stop' свалил бы весь скрипт
function Native([string]$cmdline) {
    $o = & cmd /c "$cmdline 2>&1"
    return ($o | Out-String)
}

# Принтеры, которые можно открыть для сети: локальные, не виртуальные,
# и не те, что сами подключены к другому компьютеру (порт Linux_...)
function LocalPrinters {
    @(Get-Printer |
      Where-Object { $_.Type -eq 'Local' -and $_.PortName -notmatch '^Linux_' -and $_.Name -notmatch 'PDF|XPS|Fax|OneNote' } |
      ForEach-Object Name)
}

# ======================= 1. ОТКРЫТЬ ПРИНТЕР ЭТОГО КОМПЬЮТЕРА =======================
function Share {
    if ($legacy) { Start-Process control.exe -ArgumentList 'printers'; Write-Host 'Windows 7: откройте свойства принтера, вкладку Доступ. Используйте существующую разрешённую учётную запись.'; return }
    $printer = Choose 'Какой принтер этого компьютера открыть для сети?' (LocalPrinters)

    # В имени общего доступа — только латиница: Linux подставляет его в адрес smb://
    $share = $printer -replace '[^A-Za-z0-9]', ''
    if (-not $share) { $share = 'Printer' }
    if ($share.Length -gt 20) { $share = $share.Substring(0, 20) }
    Set-Printer -Name $printer -Shared $true -ShareName $share -Published $false

    if ((Get-Service LanmanServer -ErrorAction SilentlyContinue).Status -ne 'Running') { Start-Service LanmanServer }
    # Правило "Общий доступ к файлам и принтерам" по умолчанию работает только в сетях
    # "Частная"/"Доменная" — включаем для всех профилей, иначе порт 445 снаружи закрыт
    try {
        Set-NetFirewallRule -Group '@FirewallAPI.dll,-28502' -Enabled True -Profile Any -ErrorAction Stop | Out-Null
    } catch { }

    # Учётка для входа с Linux: у обычного пользователя часто нет пароля, а без пароля SMB не пускает.
    # Пароль создаётся один раз и лежит рядом с программой, иначе Linux пришлось бы переподключать каждый запуск.
    $pass = $null
    if (Test-Path $passFile) { $pass = ([System.IO.File]::ReadAllText($passFile)).Trim() }
    if (-not $pass) {
        $pass = -join ((48..57 + 65..90 + 97..122) | Get-Random -Count 12 | ForEach-Object { [char]$_ })
        [System.IO.File]::WriteAllText($passFile, $pass + "`r`n")
        & icacls $passFile /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
    }
    $sec = ConvertTo-SecureString $pass -AsPlainText -Force
    if (Get-LocalUser $shareUser -ErrorAction SilentlyContinue) {
        Set-LocalUser $shareUser -Password $sec
    } else {
        New-LocalUser $shareUser -Password $sec -PasswordNeverExpires -AccountNeverExpires -Description 'Печать с Linux' | Out-Null
    }
    try { Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $shareUser } catch { }   # 545 = группа "Пользователи"

    # Не показывать эту учётку на экране входа
    $k = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
    if (-not (Test-Path $k)) { New-Item $k -Force | Out-Null }
    New-ItemProperty -Path $k -Name $shareUser -Value 0 -PropertyType DWord -Force | Out-Null

    $ips = @(LanIPs)
    if ($ips.Count -eq 0) { $ips = @('<IP этого компьютера>') }

    # "Визитка" для пункта 3 на других компьютерах: чтобы имя общего принтера подставлялось само.
    # Пароля здесь нет — публичная папка открыта всем.
    try {
        Set-Content -Path (Join-Path $env:PUBLIC 'printer-share.txt') -Encoding UTF8 -Value @(
            "PC=$env:COMPUTERNAME",
            "SHARE=$share",
            "PRINTER=$printer",
            "DATE=$(Get-Date)")
        Write-Host "  Визитка для других ПК: \\$($ips[0])\Users\Public\printer-share.txt"
    } catch { Write-Host "  [!] Не смог записать визитку в C:\Users\Public" -ForegroundColor Yellow }

    Write-Host ""
    Write-Host "Готово. Принтер '$printer' открыт для сети как '$share'." -ForegroundColor Green
    Write-Host "  Windows: printer.bat -> пункт 3, введите $($ips[0]) и логин/пароль ниже"
    Write-Host "  Linux:   sudo bash printer.sh -> пункт 2, введите $($ips[0]) и логин/пароль ниже"
    Write-Host ""
    Write-Host "  IP:       $($ips -join ' или ')"
    Write-Host "  Путь:     \\$($ips[0])\$share"
    Write-Host "  Принтер:  $share"
    Write-Host "  Логин:    $shareUser"
    Write-Host "  Пароль:   $pass" -ForegroundColor Yellow
    Write-Host "  (пароль сохранён в printer-pass.txt и при повторных запусках не меняется)"

    # Windows не пускает общий доступ в сетях "Общедоступная"
    if (Get-Command Get-NetConnectionProfile -ErrorAction SilentlyContinue) {
        $pub = @(Get-NetConnectionProfile | Where-Object { $_.NetworkCategory -eq 'Public' })
        if ($pub.Count -gt 0) {
            Write-Host "  [!] Сеть '$($pub[0].Name)' — 'Общедоступная': Windows блокирует общий доступ." -ForegroundColor Yellow
            if (Yes '  Переключить её на «Частная»?') {
                try {
                    Set-NetConnectionProfile -InterfaceAlias $pub[0].InterfaceAlias -NetworkCategory Private
                    Write-Host "  Сеть переключена на 'Частная'." -ForegroundColor Green
                } catch { Write-Host "  Не удалось переключить: $($_.Exception.Message)" -ForegroundColor Red }
            }
        }
    }

    # Проверка, что второй компьютер реально сможет зайти
    $listening = @()
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        $listening = @(Get-NetTCPConnection -LocalPort 445 -State Listen -ErrorAction SilentlyContinue)
    } else {
        $listening = @(netstat -an | Select-String ':445\s')
    }
    $shareOk = $false
    if (Get-Command Get-SmbShare -ErrorAction SilentlyContinue) {
        $shareOk = [bool](Get-SmbShare -Name $share -ErrorAction SilentlyContinue)
    }
    Write-Host ""
    Write-Host '  Проверка на этом компьютере:'
    if ($listening.Count -gt 0) { Write-Host '   порт 445 слушается: да' }
    else { Write-Host '   порт 445 слушается: НЕТ — перезапустите службу Server или проверьте антивирус' -ForegroundColor Red }
    if ($shareOk) { Write-Host "   общий принтер '$share' зарегистрирован: да" }
    elseif (Get-Command Get-SmbShare -ErrorAction SilentlyContinue) { Write-Host "   общий принтер '$share' зарегистрирован: НЕТ" -ForegroundColor Red }
}

# ======================= 2. ПОДКЛЮЧИТЬ ПРИНТЕР С LINUX =======================
function ConnectFromLinux {
    $ip = (Read-Host 'IP компьютера с Linux').Trim()
    if (-not $ip) { return }
    if (-not (PortOpen $ip 9100)) {
        throw "Нет связи с ${ip}:9100. На Linux сначала запустите printer.sh -> пункт 1 (открыть доступ)."
    }

    if ($legacy) {
        $drv = @(Get-WmiObject Win32_PrinterDriver | Where-Object { $_.Name -match '^MS Publisher Imagesetter,' })
        if ($drv.Count -eq 0) { Start-Process rundll32.exe -ArgumentList 'printui.dll,PrintUIEntry /il'; Write-Host "Установите драйвер PostScript MS Publisher Imagesetter и стандартный TCP/IP порт $ip (RAW 9100), затем повторите."; return }
        $port = "Linux_$ip"
        $name = "Принтер Linux ($ip)"
        if (-not (Get-WmiObject Win32_TCPIPPrinterPort | Where-Object { $_.Name -eq $port })) {
            $p = ([wmiclass]'Win32_TCPIPPrinterPort').CreateInstance()
            $p.Name = $port; $p.HostAddress = $ip; $p.Protocol = 1; $p.PortNumber = 9100; $p.SNMPEnabled = $false
            $p.Put() | Out-Null
        }
        $printer = Get-WmiObject Win32_Printer | Where-Object { $_.Name -eq $name }
        if (-not $printer) {
            $p = ([wmiclass]'Win32_Printer').CreateInstance()
            $p.Name = $name; $p.DriverName = 'MS Publisher Imagesetter'; $p.PortName = $port; $p.Local = $true
            $p.Put() | Out-Null
        }
        $printer = Get-WmiObject Win32_Printer | Where-Object { $_.Name -eq $name }
        if (-not $printer) { throw 'Принтер не найден после установки.' }
        Write-Host "Принтер подключён: $name" -ForegroundColor Green
        if (Yes 'Напечатать тестовую страницу?') { $result = $printer.PrintTestPage(); if ($result.ReturnValue -ne 0) { throw "Ошибка печати: $($result.ReturnValue)" } }
        return
    }

    # Linux сам переводит PostScript в язык своего принтера, драйвер конкретной модели тут не нужен
    $drv = $null
    foreach ($d in @('Microsoft PS Class Driver', 'MS Publisher Imagesetter')) {
        if (Get-PrinterDriver -Name $d -ErrorAction SilentlyContinue) { $drv = $d; break }
        try { Add-PrinterDriver -Name $d -ErrorAction Stop; $drv = $d; break } catch { }
    }
    if (-not $drv) { throw 'Не найден драйвер PostScript ("Microsoft PS Class Driver"). Установите его в Windows.' }

    $port = "Linux_$ip"
    $name = "Принтер Linux ($ip)"
    if (-not (Get-PrinterPort -Name $port -ErrorAction SilentlyContinue)) {
        Add-PrinterPort -Name $port -PrinterHostAddress $ip -PortNumber 9100
    }
    if (Get-Printer -Name $name -ErrorAction SilentlyContinue) {
        Write-Host "Принтер '$name' уже подключён." -ForegroundColor Yellow
    } else {
        Add-Printer -Name $name -DriverName $drv -PortName $port
        Write-Host "Готово. Принтер '$name' подключён (драйвер: $drv)." -ForegroundColor Green
    }
    if (Yes 'Напечатать тестовую страницу?') {
        Get-CimInstance Win32_Printer -Filter "Name='$name'" | Invoke-CimMethod -MethodName PrintTestPage | Out-Null
    }
}

# Имя общего принтера на другом компьютере. Источники по порядку:
#  1) "визитка" \\host\Users\Public\printer-share.txt (её пишет пункт 1),
#  2) net view — но тип "Print" в выводе зависит от языка Windows (Print/Печать/…).
function DetectShare([string]$target) {
    $visiting = "\\$target\Users\Public\printer-share.txt"
    try {
        if (Test-Path $visiting) {
            $m = [regex]::Match(((Get-Content $visiting -ErrorAction Stop) -join "`n"), '(?m)^SHARE=(.+)$')
            if ($m.Success) { return $m.Groups[1].Value.Trim() }
        }
    } catch { }

    $printTypes = @('Print', 'Печать', 'Печатать', 'Druck', 'Imprimante', 'Stampante', 'Skrivare')
    $out = ''
    for ($i = 1; $i -le 3 -and -not $out.Trim(); $i++) {
        $out = Native "net view \\$target"
        if (-not $out.Trim()) { Start-Sleep -Seconds 2 }
    }
    $rows = @([regex]::Matches($out, '(?m)^[ \t]*(\S+)[ \t]+(\S+)(?:[ \t]|$)') |
             ForEach-Object { New-Object PSObject -Property @{ Name = $_.Groups[1].Value; Kind = $_.Groups[2].Value } } |
             Where-Object { $_.Name -notmatch '^-+$' -and $_.Name -notmatch '^(Share|Имя|Общие|Общий|Ресурс|Ресурсы)$' -and $_.Kind -notmatch '^(name|имя|тип)$' })
    $printers = @($rows | Where-Object { $printTypes -contains $_.Kind } | ForEach-Object { $_.Name })
    if ($printers.Count -eq 1) { return $printers[0] }
    if ($printers.Count -gt 1) { return (Choose "Какой принтер подключить с $target?" $printers) }

    # тип не распознался (незнакомый язык) — показываем все общие папки/принтеры, кроме скрытых
    $all = @($rows | ForEach-Object { $_.Name } | Where-Object { $_ -notmatch '\$$' })
    if ($all.Count -ge 1) { return (Choose "Какой принтер подключить с $target?" $all) }
    return $null
}

# ======================= 3. ПОДКЛЮЧИТЬ ПРИНТЕР С ДРУГОГО WINDOWS =======================
function ConnectFromWindows {
    $target = (Read-Host 'IP или имя компьютера с Windows, где принтер уже открыт для сети').Trim()
    if (-not $target) { return }
    $open = $false
    for ($i = 1; $i -le 3 -and -not $open; $i++) {
        $open = PortOpen $target 445
        if (-not $open) { Start-Sleep -Seconds 2 }
    }
    if (-not $open) {
        Write-Host ""
        Write-Host "Нет связи с ${target}:445 (SMB) — компьютер не пускает к общим принтерам." -ForegroundColor Red
        Write-Host "На компьютере ${target} (там, где воткнут принтер):"
        Write-Host "  1) запустите printer.bat -> пункт 1 и выполните то, что он напишет в конце"
        Write-Host "  2) сеть должна быть 'Частная' (пункт 1 сам предложит переключить)"
        Write-Host "  3) антивирус (Avast и подобные) не должен блокировать общий доступ"
        Write-Host "На этом компьютере:"
        Write-Host "  4) отключите VPN (Happ Tunnel и подобные) — они заворачивают локальный трафик"
        Write-Host "  5) проверьте, что вы в одной сети: ipconfig"
        throw 'Нет связи по SMB (порт 445).'
    }

    # Учётки сохраняем для этого компьютера: Windows сам подставит их при подключении принтера,
    # поэтому проверка входа через ipc$ тут не нужна (она падает, даже когда печать работает)
    Native "net use \\$target\ipc$ /delete" | Out-Null
    $user = (Read-Host "Логин Windows на том компьютере [$defLogin]").Trim()
    if (-not $user) { $user = $defLogin }
    $pass = Read-Host "Пароль для $user [$defPass]"
    if (-not $pass) { $pass = $defPass }
    & cmdkey "/add:$target" "/user:$user" "/pass:$pass" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Windows не смог сохранить логин/пароль (cmdkey).' }

    # Имя общего принтера определяем сами; если не вышло — спросим
    $share = DetectShare $target
    if ($share) {
        Write-Host "Общий принтер: $share" -ForegroundColor Cyan
    } else {
        Write-Host 'Имя общего принтера напечатал пункт 1 на том компьютере (строка "как ...").'
        $share = (Read-Host 'Имя общего принтера').Trim()
    }
    if (-not $share) { throw 'Имя принтера не задано.' }

    $conn = "\\$target\$share"
    # Windows может переименовать подключённый принтер в "\\IP\ИмяПринтера", поэтому ищем
    # по признаку сетевого подключения: Type=Connection, имя того компьютера и имя общего принтера
    $found = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object {
        $_.Type -eq 'Connection' -and $_.Name -like "\\$target\*" -and ($_.ShareName -eq $share -or $_.Name -eq $conn)
    })
    if ($found.Count -gt 0) {
        Write-Host "Принтер '$($found[0].Name)' уже подключён." -ForegroundColor Yellow
    } else {
        for ($i = 1; $i -le 2 -and $found.Count -eq 0; $i++) {
            try { Add-Printer -ConnectionName $conn } catch { }
            if ($found.Count -eq 0) { & rundll32 printui.dll,PrintUIEntry /in /n "$conn" }
            if ($found.Count -eq 0) {
                Start-Sleep -Seconds 3
                $found = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object {
                    $_.Type -eq 'Connection' -and $_.Name -like "\\$target\*" -and ($_.ShareName -eq $share -or $_.Name -eq $conn)
                })
            }
        }
    }
    if ($found.Count -eq 0) {
        Write-Host ""
        Write-Host "Не удалось подключить $conn." -ForegroundColor Red
        Write-Host "Что проверить на компьютере ${target}:"
        Write-Host "  1) принтер открыт и называется так же:   net share"
        Write-Host "  2) сеть не 'Общедоступная' и разрешён общий доступ к файлам и принтерам (порт 445)"
        Write-Host "  3) SMB включён:   Get-SmbServerConfiguration | Format-List EnableSMB1Protocol,EnableSMB2Protocol"
        Write-Host "  4) логин/пароль — это учётка Windows того компьютера (например та, под которой там входят)"
        Write-Host "  5) проверьте вручную и посмотрите текст ошибки:   net use \\$target\$share"
        Write-Host "  6) если по IP не выходит — запустите снова и введите имя компьютера вместо IP"
        throw 'Подключение не удалось.'
    }
    Write-Host "Готово. Подключён '$($found[0].Name)' (общий принтер '$share' на $target)." -ForegroundColor Green
    Write-Host "  Драйвер: $($found[0].DriverName)"
    if ($found[0].DriverName -match 'Point and Print') {
        Write-Host "  [!] Windows поставила универсальный драйвер. Если печать кривая/молчит — поставьте на этом ПК" -ForegroundColor Yellow
        Write-Host "      настоящий драйвер принтера (или запустите printer.bat от администратора ещё раз)." -ForegroundColor Yellow
    }
    if (Yes 'Напечатать тестовую страницу?') {
        & rundll32 printui.dll,PrintUIEntry /k /n "$($found[0].Name)"
    }
}

# ======================= МЕНЮ =======================
try {
    $mode = Choose 'Что сделать?' @(
        'Открыть доступ к принтеру этого компьютера (для Windows и Linux)',
        'Подключить принтер с компьютера Linux',
        'Подключить принтер с другого компьютера Windows')
    if ($mode -like 'Открыть*') { Share }
    elseif ($mode -like '*Linux*') { ConnectFromLinux }
    else { ConnectFromWindows }
} catch {
    Write-Host ""
    Write-Host ("ОШИБКА: " + $_.Exception.Message) -ForegroundColor Red
    Write-Host 'Если не запускается печать с Linux — проверьте на Linux: systemctl status printer-raw.socket'
}
