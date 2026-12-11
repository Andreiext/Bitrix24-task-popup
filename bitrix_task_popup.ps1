# Всплывающее окно поверх всех окон при новой задаче в Битрикс24.
# Работает на встроенном PowerShell Windows, ничего устанавливать не нужно.
# Настройки берутся из config.ini в этой же папке.
# Запуск: start.bat   Пример окна: test.bat   Выход: значок у часов -> «Выход».
param([switch]$Test)

$ErrorActionPreference = 'Stop'
$Dir        = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $Dir 'config.ini'
$StatePath  = Join-Path $Dir 'state.json'
$LogPath    = Join-Path $Dir 'popup.log'

function Write-Log([string]$msg) {
    try { Add-Content -Path $LogPath -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg) -Encoding UTF8 } catch {}
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class B24Win {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint f);
    [StructLayout(LayoutKind.Sequential)]
    struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
    [DllImport("user32.dll")] static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
    public static void Flash(IntPtr h) {
        FLASHWINFO f = new FLASHWINFO();
        f.cbSize = (uint)Marshal.SizeOf(typeof(FLASHWINFO)); f.hwnd = h; f.dwFlags = 3 | 12; f.uCount = 0; f.dwTimeout = 0;
        FlashWindowEx(ref f);
    }
    public static void Top(IntPtr h) { SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010); }
}
public class B24WebClient : System.Net.WebClient {
    protected override System.Net.WebRequest GetWebRequest(Uri address) {
        System.Net.WebRequest r = base.GetWebRequest(address);
        r.Timeout = 20000;
        return r;
    }
}
"@
# Окно, которое встаёт поверх всех, но не перехватывает фокус клавиатуры
# (чтобы случайно не нажать кнопку, если человек в этот момент печатает).
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
public class B24Form : System.Windows.Forms.Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override System.Windows.Forms.CreateParams CreateParams {
        get { System.Windows.Forms.CreateParams cp = base.CreateParams; cp.ExStyle |= 0x00000008; return cp; }
    }
}
"@
[void][B24Win]::SetProcessDPIAware()
[System.Windows.Forms.Application]::EnableVisualStyles()
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------ настройки

$DefaultConfig = @"
[bitrix]
; Входящий вебхук (права: Задачи). Вида https://xxx.bitrix24.md/rest/15/abcd1234/
webhook =
; ID сотрудника. Пусто = владелец вебхука (число после /rest/)
user_id =
; Показывать задачи, где я соисполнитель (yes/no)
also_accomplice = no
; Не показывать задачи, которые я поставил сам себе (yes/no)
skip_own = yes
; Показывать только задачи, в названии которых есть этот текст (пусто = все)
title_filter =

[popup]
; Как часто проверять, секунд (не меньше 10)
interval = 30
; Звуковой сигнал (yes/no)
sound = yes
; Повторять сигнал каждые N секунд, пока окно открыто (0 = нет)
repeat_sound = 60
; Сколько окон одновременно (остальные - одной сводкой)
max_windows = 5
"@

function Test-Yes($v) { return ("$v".Trim().ToLower() -in @('yes', 'true', '1', 'on', 'да')) }

function Read-Config {
    if (-not (Test-Path $ConfigPath)) {
        [IO.File]::WriteAllText($ConfigPath, $DefaultConfig, (New-Object Text.UTF8Encoding($true)))
    }
    $c = @{ webhook = ''; user_id = ''; also_accomplice = 'no'; skip_own = 'yes'; title_filter = '';
            interval = '30'; sound = 'yes'; repeat_sound = '60'; max_windows = '5' }
    foreach ($line in [IO.File]::ReadAllLines($ConfigPath, [Text.Encoding]::UTF8)) {
        $l = $line.Trim()
        if ($l -eq '' -or $l.StartsWith(';') -or $l.StartsWith('#') -or $l.StartsWith('[')) { continue }
        $i = $l.IndexOf('=')
        if ($i -gt 0) { $c[$l.Substring(0, $i).Trim().ToLower()] = $l.Substring($i + 1).Trim() }
    }
    $wh = $c.webhook
    if ($wh -and -not $wh.EndsWith('/')) { $wh += '/' }
    $uid = $c.user_id
    if (-not $uid -and $wh -match '/rest/(\d+)/') { $uid = $Matches[1] }
    $portal = ''
    if ($wh -match '^(https?://[^/]+)') { $portal = $Matches[1] }
    $num = { param($v, $d) $n = 0; if ([int]::TryParse("$v", [ref]$n)) { $n } else { $d } }
    return @{
        webhook         = $wh
        portal          = $portal
        user_id         = $uid
        also_accomplice = (Test-Yes $c.also_accomplice)
        skip_own        = (Test-Yes $c.skip_own)
        title_filter    = $c.title_filter.ToLower()
        interval        = [Math]::Max(10, (& $num $c.interval 30))
        sound           = (Test-Yes $c.sound)
        repeat_sound    = [Math]::Max(0, (& $num $c.repeat_sound 60))
        max_windows     = [Math]::Max(1, (& $num $c.max_windows 5))
    }
}

function Get-LastId {
    try { return [int]((Get-Content $StatePath -Raw | ConvertFrom-Json).last_id) } catch { return 0 }
}
function Save-LastId([int]$id) {
    try { Set-Content -Path $StatePath -Value ('{"last_id": ' + $id + '}') -Encoding ASCII } catch { Write-Log "state.json: $_" }
}

# ------------------------------------------------------------------ Битрикс24 API

function Invoke-B24([string]$method, $params) {
    $wc = New-Object B24WebClient
    $wc.Encoding = [Text.Encoding]::UTF8
    $wc.Headers['Content-Type'] = 'application/json; charset=utf-8'
    $json = ConvertTo-Json -InputObject $params -Depth 6 -Compress
    try {
        $resp = $wc.UploadString($Cfg.webhook + $method + '.json', 'POST', $json)
    } catch [System.Net.WebException] {
        $msg = $_.Exception.Message
        $r = $_.Exception.Response
        if ($r) {
            $body = (New-Object IO.StreamReader($r.GetResponseStream(), [Text.Encoding]::UTF8)).ReadToEnd()
            $j = $null
            try { $j = $body | ConvertFrom-Json } catch {}
            if ($j -and $j.error) { $msg = "$($j.error): $($j.error_description)" }
        }
        throw $msg
    }
    $res = $resp | ConvertFrom-Json
    if ($res.error) { throw "$($res.error): $($res.error_description)" }
    return $res.result
}

$Select = @('ID', 'TITLE', 'DESCRIPTION', 'CREATED_BY', 'RESPONSIBLE_ID', 'DEADLINE', 'PRIORITY', 'CREATED_DATE', 'STATUS')

function Get-B24Tasks([string]$role, [hashtable]$extra, [hashtable]$order) {
    $flt = @{}
    $flt[$role] = $Cfg.user_id
    foreach ($k in $extra.Keys) { $flt[$k] = $extra[$k] }
    if ($Cfg.skip_own) { $flt['!CREATED_BY'] = $Cfg.user_id }
    $r = Invoke-B24 'tasks.task.list' @{ filter = $flt; order = $order; select = $Select }
    if ($r -and $r.tasks) { return $r.tasks }
}

function Get-Roles {
    $roles = @('RESPONSIBLE_ID')
    if ($Cfg.also_accomplice) { $roles += 'ACCOMPLICE' }
    return $roles
}

function Get-MaxTaskId {
    $best = 0
    foreach ($role in (Get-Roles)) {
        $t = @(Get-B24Tasks $role @{} @{ ID = 'desc' })
        if ($t.Count -gt 0) { $best = [Math]::Max($best, [int]$t[0].id) }
    }
    return $best
}

function Get-NewTasks([int]$lastId) {
    $found = @{}
    foreach ($role in (Get-Roles)) {
        foreach ($t in @(Get-B24Tasks $role @{ '>ID' = $lastId } @{ ID = 'asc' })) {
            if ($t -and [int]$t.id -gt $lastId) { $found[[int]$t.id] = $t }
        }
    }
    return @($found.Keys | Sort-Object | ForEach-Object { $found[$_] })
}

function Get-TaskUrl($id) { return "$($Cfg.portal)/company/personal/user/$($Cfg.user_id)/tasks/task/view/$id/" }

function Format-B24Date($v) {
    if (-not $v) { return 'не указан' }
    if ($v -is [datetime]) { return $v.ToString('dd.MM.yyyy HH:mm') }
    try { return [DateTimeOffset]::Parse("$v").LocalDateTime.ToString('dd.MM.yyyy HH:mm') } catch { return "$v" }
}

function Get-CleanText($s, [int]$limit = 450) {
    $s = "$s"
    $s = [regex]::Replace($s, '\[/?[^\]]{1,40}\]', '')
    $s = [regex]::Replace($s, '<[^>]+>', '')
    $s = [regex]::Replace($s, '(\r?\n){3,}', "`r`n`r`n").Trim()
    $s = $s -replace "(?<!\r)\n", "`r`n"
    if ($s.Length -gt $limit) { $s = $s.Substring(0, $limit).TrimEnd() + '…' }
    return $s
}

# ------------------------------------------------------------------ окно задачи

$g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
$S = $g.DpiX / 96.0
$g.Dispose()
function px([double]$v) { return [int]([Math]::Round($v * $S)) }

$ColHead  = [System.Drawing.Color]::FromArgb(47, 198, 246)
$ColHigh  = [System.Drawing.Color]::FromArgb(229, 72, 77)
$ColText  = [System.Drawing.Color]::FromArgb(31, 42, 55)
$ColMuted = [System.Drawing.Color]::FromArgb(107, 119, 133)
$ColBox   = [System.Drawing.Color]::FromArgb(243, 246, 249)
$ColBtn   = [System.Drawing.Color]::FromArgb(59, 200, 245)
$ColGreen = [System.Drawing.Color]::FromArgb(157, 207, 0)
$ColGrey  = [System.Drawing.Color]::FromArgb(230, 234, 238)

$W = px 440
$Script:Popups = New-Object System.Collections.ArrayList

function New-Label([string]$text, [float]$size, [string]$style = 'Regular', $color = $ColText) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.AutoSize = $true
    $l.MaximumSize = New-Object System.Drawing.Size(($W - (px 32)), 0)
    $l.Font = New-Object System.Drawing.Font('Segoe UI', $size, [System.Drawing.FontStyle]$style)
    $l.ForeColor = $color
    $l.Margin = New-Object System.Windows.Forms.Padding((px 16), (px 3), (px 16), 0)
    $l.UseMnemonic = $false
    return $l
}

function New-Btn([string]$text, $back, $fore) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.AutoSize = $true
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $back
    $b.ForeColor = $fore
    $b.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $b.Padding = New-Object System.Windows.Forms.Padding((px 6), (px 3), (px 6), (px 3))
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, (px 6), 0)
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    return $b
}

function Show-TaskPopup($task, [bool]$summary = $false) {
    $id   = [int]$task.id
    $high = ("$($task.priority)" -eq '2')
    $slot = $Script:Popups.Count

    $f = New-Object B24Form
    $f.Text = 'Новая задача в Битрикс24'
    $f.FormBorderStyle = 'FixedSingle'
    $f.MaximizeBox = $false
    $f.MinimizeBox = $false
    $f.ShowInTaskbar = $true
    $f.BackColor = [System.Drawing.Color]::White
    $f.StartPosition = 'Manual'
    $f.Location = New-Object System.Drawing.Point(-5000, -5000)
    $f.AutoSize = $true
    $f.AutoSizeMode = 'GrowAndShrink'
    $f.Icon = [System.Drawing.SystemIcons]::Information

    $flow = New-Object System.Windows.Forms.FlowLayoutPanel
    $flow.FlowDirection = 'TopDown'
    $flow.WrapContents = $false
    $flow.AutoSize = $true
    $flow.AutoSizeMode = 'GrowAndShrink'
    $flow.Margin = New-Object System.Windows.Forms.Padding(0)
    $flow.Padding = New-Object System.Windows.Forms.Padding(0, 0, 0, (px 14))
    $f.Controls.Add($flow)

    # шапка
    $head = New-Object System.Windows.Forms.Label
    $head.AutoSize = $false
    $head.Size = New-Object System.Drawing.Size($W, (px 38))
    $head.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (px 8))
    $head.Padding = New-Object System.Windows.Forms.Padding((px 14), 0, (px 14), 0)
    $head.TextAlign = 'MiddleLeft'
    $head.ForeColor = [System.Drawing.Color]::White
    $head.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $head.BackColor = $(if ($high) { $ColHigh } else { $ColHead })
    $prefix = $(if ($summary) { 'Новые задачи' } elseif ($high) { '! ВАЖНАЯ ЗАДАЧА' } else { 'Новая задача' })
    $head.Text = $prefix + $(if ($summary) { '' } else { "   #$id" }) + '      ' + (Get-Date -Format 'HH:mm')
    $flow.Controls.Add($head)

    $title = "$($task.title)"
    if (-not $title) { $title = '(без названия)' }
    $flow.Controls.Add((New-Label $title 13 'Bold'))

    if (-not $summary) {
        $creatorName = $null
        if ($task.creator -and $task.creator.name) { $creatorName = $task.creator.name }
        if ($creatorName) { $flow.Controls.Add((New-Label "Поставил:  $creatorName" 9.5 'Regular' $ColMuted)) }
        $flow.Controls.Add((New-Label ("Крайний срок:  " + (Format-B24Date $task.deadline)) 9.5 'Bold'))
        $flow.Controls.Add((New-Label ("Создана:  " + (Format-B24Date $task.createdDate)) 9.5 'Regular' $ColMuted))
    }

    $desc = Get-CleanText $task.description
    if ($desc) {
        $d = New-Label $desc 9.5
        $d.BackColor = $ColBox
        $d.Padding = New-Object System.Windows.Forms.Padding((px 8))
        $d.Margin = New-Object System.Windows.Forms.Padding((px 16), (px 8), (px 16), 0)
        $d.MinimumSize = New-Object System.Drawing.Size(($W - (px 32)), 0)
        $flow.Controls.Add($d)
    }

    $status = New-Label '' 8.5 'Regular' $ColMuted
    $flow.Controls.Add($status)

    $btns = New-Object System.Windows.Forms.FlowLayoutPanel
    $btns.FlowDirection = 'LeftToRight'
    $btns.AutoSize = $true
    $btns.WrapContents = $false
    $btns.Margin = New-Object System.Windows.Forms.Padding((px 16), (px 8), (px 16), 0)
    $flow.Controls.Add($btns)

    $bOpen  = New-Btn 'Открыть в Битрикс24' $ColBtn ([System.Drawing.Color]::White)
    $bStart = New-Btn 'Начать выполнение' $ColGreen ([System.Drawing.Color]::White)
    $bClose = New-Btn 'Закрыть' $ColGrey $ColText
    [void]$btns.Controls.Add($bOpen)
    if (-not $summary) { [void]$btns.Controls.Add($bStart) }
    [void]$btns.Controls.Add($bClose)

    $url = $(if ($summary) { "$($Cfg.portal)/company/personal/user/$($Cfg.user_id)/tasks/" } else { Get-TaskUrl $id })
    $f.Tag = @{ id = $id; url = $url; status = $status; start = $bStart }

    $bOpen.Add_Click({ $t = $this.FindForm().Tag; try { Start-Process $t.url } catch { $t.status.Text = "Не удалось открыть: $_" } })
    $bClose.Add_Click({ $this.FindForm().Close() })
    $bStart.Add_Click({
        $t = $this.FindForm().Tag
        $this.Enabled = $false
        $this.Text = 'Запускаю…'
        $this.Refresh()
        try {
            [void](Invoke-B24 'tasks.task.start' @{ taskId = $t.id })
            $this.Text = '✓ В работе'
            $this.BackColor = $ColGrey
            $this.ForeColor = $ColText
            $t.status.ForeColor = $ColMuted
            $t.status.Text = 'Задача переведена в статус «Выполняется».'
        } catch {
            $this.Enabled = $true
            $this.Text = 'Начать выполнение'
            $t.status.ForeColor = $ColHigh
            $t.status.Text = "Ошибка: $_"
            Write-Log "tasks.task.start #$($t.id): $_"
        }
    })

    # держим окно поверх всех, даже если другая программа встала сверху
    $keep = New-Object System.Windows.Forms.Timer
    $keep.Interval = 2000
    $keep.Tag = $f
    $keep.Add_Tick({ try { [B24Win]::Top($this.Tag.Handle) } catch {} })
    $f.Tag.timer = $keep

    $f.Add_FormClosed({
        $this.Tag.timer.Stop()
        $this.Tag.timer.Dispose()
        $Script:Popups.Remove($this)
        if ($Test -and $Script:Popups.Count -eq 0) { $Script:Ctx.ExitThread() }
    })

    [void]$Script:Popups.Add($f)
    $f.Show()
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $x = $wa.Right - $f.Width - (px 16) - $slot * (px 28)
    $y = [Math]::Max($wa.Top + (px 10), $wa.Bottom - $f.Height - (px 16) - $slot * (px 40))
    $f.Location = New-Object System.Drawing.Point($x, $y)
    [B24Win]::Top($f.Handle)
    [B24Win]::Flash($f.Handle)
    $keep.Start()
    if ($Cfg.sound) { [System.Media.SystemSounds]::Exclamation.Play() }
}

function Show-Tasks($tasks) {
    $tasks = @($tasks)
    $free = [Math]::Max(0, $Cfg.max_windows - $Script:Popups.Count)
    $i = 0
    foreach ($t in $tasks) {
        if ($i -ge $free) { break }
        Show-TaskPopup $t
        $i++
    }
    $rest = $tasks.Count - $i
    if ($rest -gt 0) {
        Show-TaskPopup ([pscustomobject]@{ id = 0; title = "Ещё новых задач: $rest"; priority = '1'
            description = 'Откройте список задач в Битрикс24, чтобы посмотреть все.' }) $true
    }
}

function Get-SampleTask {
    $now = Get-Date
    return [pscustomobject]@{
        id = 12345; priority = '2'
        title = 'Подготовить счёт и проверить остатки по заказу клиента «Пример»'
        description = "[b]Клиент[/b]: ООО Пример`nНужно до конца дня выставить счёт на камеры Dahua и комплект Ajax, проверить наличие на складе."
        creator = [pscustomobject]@{ name = 'Иван Петров' }
        deadline = $now.Date.AddHours(18).ToString('s')
        createdDate = $now.ToString('s')
    }
}

# ------------------------------------------------------------------ опрос

$Script:LastId = 0
$Script:ErrShown = $false

function Invoke-Poll {
    try {
        if ($Script:LastId -le 0) {
            $Script:LastId = Get-MaxTaskId
            Save-LastId $Script:LastId
            Write-Log "Первый запуск, последняя задача #$($Script:LastId)"
        } else {
            $tasks = @(Get-NewTasks $Script:LastId)
            if ($tasks.Count -gt 0) {
                $Script:LastId = ($tasks | ForEach-Object { [int]$_.id } | Measure-Object -Maximum).Maximum
                Save-LastId $Script:LastId
                if ($Cfg.title_filter) { $tasks = @($tasks | Where-Object { "$($_.title)".ToLower().Contains($Cfg.title_filter) }) }
                if ($tasks.Count -gt 0) {
                    Write-Log ("Новые задачи: " + (($tasks | ForEach-Object { $_.id }) -join ', '))
                    Show-Tasks $tasks
                }
            }
        }
        if ($Script:ErrShown) { $Script:Tray.Text = 'Битрикс24: задачи (работает)' }
        $Script:ErrShown = $false
    } catch {
        $err = "$_"
        Write-Log "Ошибка опроса: $err"
        if (-not $Script:ErrShown) {
            $Script:ErrShown = $true
            $Script:Tray.Text = 'Битрикс24: ошибка подключения'
            $Script:Tray.ShowBalloonTip(15000, 'Битрикс24: ошибка подключения', $err.Substring(0, [Math]::Min(250, $err.Length)), 'Error')
        }
    }
}

# ------------------------------------------------------------------ запуск

$Cfg = Read-Config
$Script:Ctx = New-Object System.Windows.Forms.ApplicationContext

if ($Test) {
    Show-TaskPopup (Get-SampleTask)
    [System.Windows.Forms.Application]::Run($Script:Ctx)
    return
}

if (-not $Cfg.webhook -or -not $Cfg.user_id) {
    [void][System.Windows.Forms.MessageBox]::Show("Не указан вебхук Битрикс24.`n`nОткройте config.ini и вставьте ссылку вебхука в строку webhook =",
        'Битрикс24 — всплывающие задачи', 'OK', 'Error')
    Start-Process notepad.exe $ConfigPath
    return
}

$created = $false
$Script:Mutex = New-Object System.Threading.Mutex($true, 'Local\ExteriorBitrixTaskPopup', [ref]$created)
if (-not $created) {
    [void][System.Windows.Forms.MessageBox]::Show("Программа уже запущена.`nЗначок — возле часов, правой кнопкой → «Выход».",
        'Битрикс24 — всплывающие задачи', 'OK', 'Information')
    return
}

Write-Log "Старт. Пользователь $($Cfg.user_id), портал $($Cfg.portal)"
$Script:LastId = Get-LastId

# значок возле часов
$Script:Tray = New-Object System.Windows.Forms.NotifyIcon
$Script:Tray.Icon = [System.Drawing.SystemIcons]::Information
$Script:Tray.Text = 'Битрикс24: задачи (работает)'
$Script:Tray.Visible = $true
$menu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('Проверить сейчас', $null, { Invoke-Poll })
[void]$menu.Items.Add('Показать пример окна', $null, { Show-TaskPopup (Get-SampleTask) })
[void]$menu.Items.Add('Открыть мои задачи', $null, { Start-Process "$($Cfg.portal)/company/personal/user/$($Cfg.user_id)/tasks/" })
[void]$menu.Items.Add('Настройки (config.ini)', $null, { Start-Process notepad.exe $ConfigPath })
[void]$menu.Items.Add('-')
[void]$menu.Items.Add('Выход', $null, { $Script:Tray.Visible = $false; $Script:Ctx.ExitThread() })
$Script:Tray.ContextMenuStrip = $menu
$Script:Tray.ShowBalloonTip(4000, 'Мониторинг задач Битрикс24 запущен', "Проверка каждые $($Cfg.interval) сек. Значок — возле часов.", 'Info')

$poll = New-Object System.Windows.Forms.Timer
$poll.Interval = $Cfg.interval * 1000
$poll.Add_Tick({ Invoke-Poll })
$poll.Start()

$first = New-Object System.Windows.Forms.Timer
$first.Interval = 1500
$first.Add_Tick({ $this.Stop(); Invoke-Poll })
$first.Start()

if ($Cfg.repeat_sound -gt 0 -and $Cfg.sound) {
    $rep = New-Object System.Windows.Forms.Timer
    $rep.Interval = $Cfg.repeat_sound * 1000
    $rep.Add_Tick({
        if ($Script:Popups.Count -gt 0) {
            [System.Media.SystemSounds]::Exclamation.Play()
            foreach ($p in @($Script:Popups)) { try { [B24Win]::Flash($p.Handle) } catch {} }
        }
    })
    $rep.Start()
}

try {
    [System.Windows.Forms.Application]::Run($Script:Ctx)
} finally {
    $Script:Tray.Visible = $false
    $Script:Tray.Dispose()
    $Script:Mutex.ReleaseMutex()
    Write-Log 'Остановлено'
}
