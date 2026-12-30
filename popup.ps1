# Всплывающие окна о задачах Битрикс24 (Exterior SRL)
# Запуск: Bitrix24Tasks.exe (работает в фоне, значок возле часов)
# Ярлык на рабочий стол и автозапуск: CreateShortcut.bat
# © 2026 Andrei Chiru
param([switch]$Test, [switch]$Install)

$ErrorActionPreference = 'Stop'
$Dir        = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $Dir 'config.ini'
$LogPath    = Join-Path $Dir 'popup.log'
$StatePath  = Join-Path $Dir 'popup_state.txt'

function Write-Log([string]$msg) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $msg + "`r`n"
    try { [IO.File]::AppendAllText($LogPath, $line, [Text.Encoding]::UTF8) } catch {}
}

try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System;
using System.Windows.Forms;
using System.Runtime.InteropServices;
public class PopupForm : Form {
    // Окно поверх всех, но не забирает клавиатуру
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { CreateParams cp = base.CreateParams; cp.ExStyle |= 0x08000000 | 0x00000008; return cp; }
    }
    [StructLayout(LayoutKind.Sequential)]
    struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
    [DllImport("user32.dll")] static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
    public void Flash(uint count) {
        FLASHWINFO f = new FLASHWINFO();
        f.cbSize = (uint)Marshal.SizeOf(f); f.hwnd = this.Handle; f.dwFlags = 3; f.uCount = count; f.dwTimeout = 0;
        FlashWindowEx(ref f);
    }
}
"@
} catch {
    Write-Log ('Ошибка загрузки окон: ' + $_.Exception.Message)
    exit 1
}
[System.Windows.Forms.Application]::EnableVisualStyles()
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$script:Cfg = @{}

# ---------------- Настройки ----------------
function Read-Config {
    $c = @{}
    if (-not (Test-Path $ConfigPath)) { throw "Не найден файл config.ini в папке $Dir" }
    $sec = ''
    foreach ($raw in [IO.File]::ReadAllLines($ConfigPath, [Text.Encoding]::UTF8)) {
        $l = $raw.Trim()
        if ($l -eq '' -or $l.StartsWith(';') -or $l.StartsWith('#')) { continue }
        if ($l -match '^\[(.+)\]$') { $sec = $matches[1].Trim().ToLower(); continue }
        $i = $l.IndexOf('=')
        if ($i -lt 1) { continue }
        $c[$sec + '.' + $l.Substring(0, $i).Trim().ToLower()] = $l.Substring($i + 1).Trim()
    }
    return $c
}
function Cfg([string]$key, [string]$def) {
    $v = $script:Cfg[$key]
    if ($v -eq $null -or $v -eq '') { return $def } else { return $v }
}
function CfgBool([string]$key, [bool]$def) {
    $v = Cfg $key ''
    if ($v -eq '') { return $def }
    return @('yes','y','да','1','true','on') -contains $v.ToLower()
}
function CfgInt([string]$key, [int]$def) {
    $n = 0
    if ([int]::TryParse((Cfg $key ''), [ref]$n)) { return $n } else { return $def }
}
function Load-Config {
    $script:Cfg = Read-Config
    $wh = Cfg 'bitrix.webhook' ''
    if ($wh -eq '') { throw 'В config.ini не заполнен webhook' }
    $script:Webhook = $wh.TrimEnd('/') + '/'
    $script:Portal  = ([Uri]$script:Webhook).GetLeftPart([UriPartial]::Authority)
    $uid = Cfg 'bitrix.user_id' ''
    if ($uid -eq '' -and $script:Webhook -match '/rest/(\d+)/') { $uid = $matches[1] }
    if ($uid -eq '') { throw 'Не удалось определить user_id: укажите его в config.ini' }
    $script:Uid = [int]$uid
}

# ---------------- Битрикс24 ----------------
function Invoke-Bx([string]$method, $params) {
    $url  = $script:Webhook + $method + '.json'
    $json = ConvertTo-Json $params -Depth 6 -Compress
    $wc = New-Object Net.WebClient
    $wc.Encoding = [Text.Encoding]::UTF8
    $wc.Headers['Content-Type'] = 'application/json; charset=utf-8'
    try {
        $resp = $wc.UploadString($url, 'POST', $json)
    } catch {
        $desc = $_.Exception.Message
        $ex = $_.Exception
        while ($ex -and -not ($ex -is [Net.WebException])) { $ex = $ex.InnerException }
        if ($ex -and $ex.Response) {
            try {
                $sr = New-Object IO.StreamReader($ex.Response.GetResponseStream(), [Text.Encoding]::UTF8)
                $j = $sr.ReadToEnd() | ConvertFrom-Json
                if ($j.error_description) { $desc = $j.error_description } elseif ($j.error) { $desc = $j.error }
            } catch {}
        }
        $desc = $desc -replace '^Исключение при вызове "\w+" с "\d+" аргументами:\s*', '' -replace '^Exception calling "\w+" with "\d+" argument\(s\):\s*', ''
        throw ($method + ': ' + $desc.Trim('"', ' '))
    } finally { $wc.Dispose() }
    $obj = $resp | ConvertFrom-Json
    if ($obj.error) { throw ($method + ': ' + $obj.error_description) }
    return $obj
}

function Get-Tasks($filter, [string]$dir = 'asc') {
    $all = New-Object Collections.ArrayList
    $start = 0
    while ($true) {
        $r = Invoke-Bx 'tasks.task.list' @{
            filter = $filter
            select = @('ID','TITLE','CREATED_BY','RESPONSIBLE_ID','STATUS','DEADLINE','CREATED_DATE')
            order  = @{ ID = $dir }
            start  = $start
        }
        foreach ($t in @($r.result.tasks)) { if ($t) { [void]$all.Add($t) } }
        if ($r.next -and $all.Count -lt 500) { $start = $r.next } else { break }
    }
    return ,$all
}

function Get-MyTasks($extraFilter) {
    # Задачи, где я ответственный (+ соисполнитель, если включено). Без дублей.
    $res = New-Object Collections.ArrayList
    $seen = @{}
    $roles = @('RESPONSIBLE_ID')
    if (CfgBool 'bitrix.also_accomplice' $false) { $roles += 'ACCOMPLICE' }
    foreach ($role in $roles) {
        $f = @{}
        foreach ($k in $extraFilter.Keys) { $f[$k] = $extraFilter[$k] }
        $f[$role] = $script:Uid
        foreach ($t in (Get-Tasks $f)) {
            $id = [int]$t.id
            if (-not $seen.ContainsKey($id)) { $seen[$id] = 1; [void]$res.Add($t) }
        }
    }
    $skipOwn = CfgBool 'bitrix.skip_own' $true
    $tf = Cfg 'bitrix.title_filter' ''
    $out = New-Object Collections.ArrayList
    foreach ($t in ($res | Sort-Object { [int]$_.id })) {
        if ($skipOwn -and [int]$t.createdBy -eq $script:Uid) { continue }
        if ($tf -ne '' -and ([string]$t.title).IndexOf($tf, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        [void]$out.Add($t)
    }
    return ,$out
}

function Task-Url($t) { return $script:Portal + '/company/personal/user/' + $script:Uid + '/tasks/task/view/' + $t.id + '/' }
function Fmt-Date($s) {
    if (-not $s) { return '' }
    try { return ([DateTimeOffset]::Parse([string]$s)).LocalDateTime.ToString('dd.MM.yyyy HH:mm') } catch { return [string]$s }
}
$StatusNames = @{ '1'='Новая'; '2'='Ждёт выполнения'; '3'='Выполняется'; '4'='Ждёт контроля'; '5'='Завершена'; '6'='Отложена'; '7'='Отклонена' }
function Status-Name($t) { $n = $StatusNames[[string]$t.status]; if ($n) { return $n } else { return [string]$t.status } }
function Parse-Date($v) {
    if (-not $v) { return $null }
    try { return [DateTimeOffset]::Parse([string]$v) } catch { return $null }
}
# Категория задачи: overdue (просрочена) > new (новая) > active (в работе) > old (ждёт давно)
function Task-Category($t) {
    $now = [DateTimeOffset]::Now
    $dl = Parse-Date $t.deadline
    if ($dl -and $dl -lt $now -and @('4','5','7') -notcontains [string]$t.status) { return 'overdue' }
    $cr = Parse-Date $t.createdDate
    $hours = CfgInt 'popup.new_hours' 24
    if ($cr -and ($now - $cr).TotalHours -le $hours) { return 'new' }
    if ($script:SeenNew.ContainsKey([string]$t.id)) { return 'new' }
    if ([string]$t.status -eq '3') { return 'active' }
    return 'old'
}
$script:SeenNew = @{}
$Cat = @{
    overdue = @{ Name = 'Просроченные';    Back = [Drawing.Color]::FromArgb(255, 214, 214); Fore = [Drawing.Color]::FromArgb(160, 0, 0) }
    new     = @{ Name = 'Новые';           Back = [Drawing.Color]::FromArgb(214, 245, 214); Fore = [Drawing.Color]::FromArgb(0, 100, 0) }
    active  = @{ Name = 'В работе';        Back = [Drawing.Color]::FromArgb(219, 234, 255); Fore = [Drawing.Color]::FromArgb(0, 60, 150) }
    old     = @{ Name = 'Ждут выполнения'; Back = [Drawing.Color]::White;                   Fore = [Drawing.Color]::Black }
}
$CatOrder = @('overdue', 'new', 'active', 'old')
function Creator-Name($t) { if ($t.creator -and $t.creator.name) { return [string]$t.creator.name } else { return '' } }

function Start-BxTask($t) {
    if ([string]$t.status -eq '3') { throw 'уже в работе' }
    try {
        Invoke-Bx 'tasks.task.start' @{ taskId = [int]$t.id } | Out-Null
    } catch {
        $m = $_.Exception.Message
        if ($m -match 'не доступно|not available|ACTION_NOT_ALLOWED') {
            throw 'Битрикс не разрешает начать: вы не ответственный или задача уже начата'
        }
        throw $m
    }
    Write-Log ('Начата задача #' + $t.id)
}

# ---------------- Окна ----------------
$script:Open = New-Object Collections.ArrayList   # открытые окна задач
$script:ListForm = $null
$Wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea

function Play-Sound { if (CfgBool 'popup.sound' $true) { [System.Media.SystemSounds]::Exclamation.Play() } }

function Add-Attention($form) {
    # мигание цветом + системное мигание + повтор звука
    $form.Flash(8)
    $blink = New-Object System.Windows.Forms.Timer
    $blink.Interval = 400
    $blink.Tag = @{ Form = $form; N = 0; Base = $form.BackColor }
    $blink.add_Tick({
        $d = $this.Tag; $d.N++
        if ($d.N % 2 -eq 1) { $d.Form.BackColor = [Drawing.Color]::Gold } else { $d.Form.BackColor = $d.Base }
        if ($d.N -ge 12) { $d.Form.BackColor = $d.Base; $this.Stop() }
    })
    $blink.Start()
    $timers = @($blink)
    $rep = CfgInt 'popup.repeat_sound' 0
    if ($rep -gt 0) {
        $snd = New-Object System.Windows.Forms.Timer
        $snd.Interval = $rep * 1000
        $snd.add_Tick({ Play-Sound })
        $snd.Start()
        $timers += $snd
    }
    $form.Tag = $timers
    $form.add_FormClosed({ foreach ($tm in @($this.Tag)) { if ($tm) { $tm.Stop(); $tm.Dispose() } } })
    Play-Sound
}

function New-Btn([string]$text, [int]$x, [int]$y, [int]$w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Left = $x; $b.Top = $y; $b.Width = $w; $b.Height = 28
    return $b
}

function Show-TaskWindow($t, [string]$header, [bool]$demo) {
    $W = 400; $H = 190
    $f = New-Object PopupForm
    $f.Text = 'Битрикс24 — задача #' + $t.id
    $f.FormBorderStyle = 'FixedToolWindow'
    $f.ShowInTaskbar = $false
    $f.StartPosition = 'Manual'
    $f.ClientSize = New-Object Drawing.Size($W, $H)
    $f.BackColor = [Drawing.Color]::White
    $idx = $script:Open.Count
    $f.Left = $Wa.Right - $f.Width - 10
    $f.Top  = [Math]::Max($Wa.Top, $Wa.Bottom - ($f.Height + 8) * ($idx + 1))

    $c = $Cat[(Task-Category $t)]
    $lh = New-Object System.Windows.Forms.Label
    $lh.Text = '  ' + $header + '  ·  ' + $c.Name.ToLower()
    $lh.Left = 0; $lh.Top = 0; $lh.Width = $W; $lh.Height = 26; $lh.TextAlign = 'MiddleLeft'
    $lh.BackColor = $c.Back; $lh.ForeColor = $c.Fore
    $lh.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $lt = New-Object System.Windows.Forms.Label
    $lt.Text = [string]$t.title; $lt.Left = 12; $lt.Top = 32; $lt.Width = $W - 24; $lt.Height = 58
    $lt.Font = New-Object Drawing.Font('Segoe UI', 11, [Drawing.FontStyle]::Bold)
    $li = New-Object System.Windows.Forms.Label
    $info = @()
    $cn = Creator-Name $t; if ($cn) { $info += ('От: ' + $cn) }
    $dl = Fmt-Date $t.deadline; if ($dl) { $info += ('Срок: ' + $dl) }
    $li.Text = ($info -join '     '); $li.Left = 12; $li.Top = 94; $li.Width = $W - 24; $li.Height = 20
    $ls = New-Object System.Windows.Forms.Label
    $ls.Left = 12; $ls.Top = 116; $ls.Width = $W - 24; $ls.Height = 20; $ls.ForeColor = [Drawing.Color]::Firebrick

    $bStart = New-Btn 'Начать' 12 150 120
    if ([string]$t.status -eq '3') { $bStart.Text = 'Уже в работе'; $bStart.Enabled = $false }
    $bOpen  = New-Btn 'Открыть' 140 150 120
    $bClose = New-Btn 'Закрыть' 268 150 120
    $data = @{ Form = $f; Task = $t; Demo = $demo; Status = $ls }
    $bStart.Tag = $data; $bOpen.Tag = $data; $bClose.Tag = $data

    $bStart.add_Click({
        $d = $this.Tag
        if ($d.Demo) { $d.Status.Text = 'Это пример: в Битрикс ничего не отправлено.'; return }
        try { Start-BxTask $d.Task; $d.Form.Close() }
        catch { $d.Status.Text = 'Не получилось: ' + $_.Exception.Message; Write-Log ('Ошибка: ' + $_.Exception.Message + ' (задача #' + $d.Task.id + ')') }
    })
    $bOpen.add_Click({
        $d = $this.Tag
        if ($d.Demo) { $d.Status.Text = 'Это пример: настоящей задачи нет.'; return }
        try { Start-Process (Task-Url $d.Task) } catch { $d.Status.Text = $_.Exception.Message }
    })
    $bClose.add_Click({ $this.Tag.Form.Close() })
    $f.Controls.AddRange(@($lh, $lt, $li, $ls, $bStart, $bOpen, $bClose))

    [void]$script:Open.Add($f)
    $f.add_FormClosed({ $script:Open.Remove($this) })
    $f.Show()
    Add-Attention $f
    return $f
}

function Set-Row($it, $t) {
    # заполнить строку списка и раскрасить по категории
    $k = Task-Category $t
    $c = $Cat[$k]
    $it.Tag = $t
    $it.SubItems[1].Text = [string]$t.title
    $it.SubItems[2].Text = (Creator-Name $t)
    $cr = Parse-Date $t.createdDate
    if ($cr) { $it.SubItems[3].Text = $cr.LocalDateTime.ToString('dd.MM.yyyy') } else { $it.SubItems[3].Text = '' }
    $it.SubItems[4].Text = (Fmt-Date $t.deadline)
    $it.SubItems[5].Text = (Status-Name $t)
    $it.UseItemStyleForSubItems = $true
    $it.BackColor = $c.Back
    $it.ForeColor = $c.Fore
    $it.Group = $it.ListView.Groups[$k]
}

function Show-TaskList($tasks, [string]$caption, [bool]$replace = $false) {
    # Одно окно со списком. Если оно уже открыто — дополняем его.
    # $replace: список полностью приводится к $tasks (лишние строки убираются).
    $f = $script:ListForm
    if ($replace -and (-not $f -or $f.IsDisposed)) { return }
    $isNew = $false
    if (-not $f -or $f.IsDisposed) {
        $isNew = $true
        $W = 740; $H = 360
        $f = New-Object PopupForm
        $f.FormBorderStyle = 'SizableToolWindow'
        $f.ShowInTaskbar = $false
        $f.StartPosition = 'Manual'
        $f.ClientSize = New-Object Drawing.Size($W, $H)
        $f.BackColor = [Drawing.Color]::White
        $f.Left = [Math]::Max($Wa.Left, $Wa.Right - $f.Width - 430)
        $f.Top  = $Wa.Bottom - $f.Height - 10

        $lv = New-Object System.Windows.Forms.ListView
        $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $true
        $lv.HideSelection = $false; $lv.GridLines = $true
        $lv.Left = 8; $lv.Top = 8; $lv.Width = $W - 16; $lv.Height = $H - 70
        $lv.Anchor = 'Top,Bottom,Left,Right'
        [void]$lv.Columns.Add('№', 60)
        [void]$lv.Columns.Add('Задача', 235)
        [void]$lv.Columns.Add('От кого', 115)
        [void]$lv.Columns.Add('Создана', 80)
        [void]$lv.Columns.Add('Срок', 105)
        [void]$lv.Columns.Add('Статус', 120)
        $lv.ShowGroups = $true
        foreach ($k in $CatOrder) {
            $g = New-Object System.Windows.Forms.ListViewGroup($k, $Cat[$k].Name)
            [void]$lv.Groups.Add($g)
        }
        $ls = New-Object System.Windows.Forms.Label
        $ls.Left = 8; $ls.Top = $H - 58; $ls.Width = $W - 16; $ls.Height = 18
        $ls.ForeColor = [Drawing.Color]::Firebrick; $ls.Anchor = 'Bottom,Left,Right'
        $bStart = New-Btn 'Начать выбранные' 8 ($H - 36) 150
        $bOpen  = New-Btn 'Открыть' 166 ($H - 36) 110
        $bClose = New-Btn 'Закрыть' ($W - 118) ($H - 36) 110
        foreach ($b in @($bStart, $bOpen)) { $b.Anchor = 'Bottom,Left' }
        $bClose.Anchor = 'Bottom,Right'
        $data = @{ Form = $f; List = $lv; Status = $ls }
        $bStart.Tag = $data; $bOpen.Tag = $data; $bClose.Tag = $data; $lv.Tag = $data

        $bStart.add_Click({
            $d = $this.Tag
            $sel = @($d.List.SelectedItems)
            if ($sel.Count -eq 0) { $d.Status.Text = 'Выберите задачу в списке (можно несколько через Ctrl).'; return }
            $errs = @(); $skipped = @()
            foreach ($it in $sel) {
                if ([string]$it.Tag.status -eq '3') { $skipped += ('#' + $it.Tag.id); continue }
                try { Start-BxTask $it.Tag; $d.List.Items.Remove($it) }
                catch { $errs += ('#' + $it.Tag.id + ': ' + $_.Exception.Message); Write-Log ('Ошибка: ' + $_.Exception.Message + ' (задача #' + $it.Tag.id + ')') }
            }
            $msg = @()
            if ($skipped.Count) { $msg += ('Уже в работе: ' + ($skipped -join ', ')) }
            if ($errs.Count) { $msg += ('Не получилось — ' + ($errs -join '; ')) }
            $d.Status.Text = ($msg -join '.  ')
            if ($d.List.Items.Count -eq 0 -and $errs.Count -eq 0) { $d.Form.Close() }
        })
        $openSel = {
            $d = $this.Tag
            foreach ($it in @($d.List.SelectedItems)) { try { Start-Process (Task-Url $it.Tag) } catch { $d.Status.Text = $_.Exception.Message } }
        }
        $bOpen.add_Click($openSel)
        $lv.add_DoubleClick($openSel)
        $bClose.add_Click({ $this.Tag.Form.Close() })
        $f.Controls.AddRange(@($lv, $ls, $bStart, $bOpen, $bClose))
        $f.add_FormClosed({ $script:ListForm = $null })
        $script:ListForm = $f
        $script:ListView = $lv
    }
    $lv = $script:ListView
    $lv.BeginUpdate()
    if ($replace) {
        $want = @{}
        foreach ($t in $tasks) { $want[[string]$t.id] = $t }
        foreach ($it in @($lv.Items)) {
            $id = [string]$it.Tag.id
            if (-not $want.ContainsKey($id)) { $lv.Items.Remove($it); continue }
            # обновить данные строки (статус, срок могли измениться)
            Set-Row $it $want[$id]
        }
    }
    $have = @{}
    foreach ($it in $lv.Items) { $have[[string]$it.Tag.id] = 1 }
    $added = 0
    foreach ($t in $tasks) {
        if ($have.ContainsKey([string]$t.id)) { continue }
        $it = New-Object System.Windows.Forms.ListViewItem([string]$t.id)
        for ($i = 0; $i -lt 5; $i++) { [void]$it.SubItems.Add('') }
        [void]$lv.Items.Add($it)
        Set-Row $it $t
        $added++
    }
    foreach ($g in $lv.Groups) {
        $g.Header = $Cat[$g.Name].Name + ' (' + $g.Items.Count + ')'
    }
    $lv.EndUpdate()
    if ($replace -and $lv.Items.Count -eq 0) { $f.Close(); return }
    $f.Text = $caption + ': ' + $lv.Items.Count
    if ($isNew) { $f.Show(); Add-Attention $f }
    elseif ($added -gt 0) { $f.Flash(8); Play-Sound }
}

# ---------------- Проверка ----------------
function Read-LastId {
    if (Test-Path $StatePath) {
        $n = 0
        if ([int]::TryParse(([IO.File]::ReadAllText($StatePath)).Trim(), [ref]$n)) { return $n }
    }
    return $null
}
function Save-LastId([int]$n) { [IO.File]::WriteAllText($StatePath, [string]$n) }

function Show-New($tasks) {
    $max = CfgInt 'popup.max_windows' 5
    $rest = New-Object Collections.ArrayList
    foreach ($t in $tasks) {
        if ($script:Open.Count -lt $max) { [void](Show-TaskWindow $t ('Новая задача #' + $t.id) $false) }
        else { [void]$rest.Add($t) }
    }
    if ($rest.Count) { Show-TaskList $rest 'Новые задачи' }
}

function Show-Existing([bool]$refresh = $false) {
    # $refresh: только обновить уже открытый список, не открывать новый
    if ($refresh -and (-not $script:ListForm -or $script:ListForm.IsDisposed)) { return }
    $sts = @()
    foreach ($s in ((Cfg 'bitrix.existing_statuses' '1,2,3') -split '[,; ]+')) { if ($s -match '^\d+$') { $sts += [int]$s } }
    if ($sts.Count -eq 0) { return }
    $tasks = Get-MyTasks @{ REAL_STATUS = $sts }
    $onScreen = @{}
    foreach ($w in $script:Open) { if ($w.Text -match '#(\d+)$') { $onScreen[$matches[1]] = 1 } }
    $list = @($tasks | Where-Object { -not $onScreen.ContainsKey([string]$_.id) })
    if ($refresh) { Show-TaskList $list 'Мои незакрытые задачи' $true; return }
    Write-Log ('Незакрытых задач: ' + $list.Count)
    if ($list.Count) { Show-TaskList $list 'Мои незакрытые задачи' $true }
    if ($list.Count -and -not $script:ListForm) { Show-TaskList $list 'Мои незакрытые задачи' }
}

$script:Busy = $false
$script:ErrShown = $false
$script:ErrCount = 0
function Do-Check([bool]$withExisting) {
    if ($script:Busy) { return }
    $script:Busy = $true
    try {
        Load-Config
        $iv = [Math]::Max(10, (CfgInt 'popup.interval' 30))
        if ($script:Timer -and $script:Timer.Interval -ne $iv * 1000) { $script:Timer.Interval = $iv * 1000 }

        if ($script:LastId -eq $null) { $script:LastId = Read-LastId }
        if ($script:LastId -eq $null) {
            $r = Invoke-Bx 'tasks.task.list' @{ order = @{ ID = 'desc' }; select = @('ID') }
            $first = @($r.result.tasks) | Select-Object -First 1
            if ($first) { $script:LastId = [int]$first.id } else { $script:LastId = 0 }
            Save-LastId $script:LastId
            Write-Log ('Первый запуск, последняя задача #' + $script:LastId)
        } else {
            $new = Get-MyTasks @{ '>ID' = $script:LastId }
            if ($new.Count) {
                $mx = ($new | ForEach-Object { [int]$_.id } | Measure-Object -Maximum).Maximum
                if ($mx -gt $script:LastId) { $script:LastId = [int]$mx; Save-LastId $script:LastId }
                foreach ($t in $new) { $script:SeenNew[[string]$t.id] = 1 }
                Write-Log ('Новых задач: ' + $new.Count)
                Show-New $new
            }
        }
        if (CfgBool 'bitrix.show_existing' $true) {
            if ($withExisting) { Show-Existing $false }   # запуск / «Проверить сейчас»: открыть список
            else { Show-Existing $true }                 # плановая проверка: обновить открытый список
        }
        if ($script:ErrCount -gt 0) { Write-Log 'Связь восстановлена' }
        $script:ErrCount = 0
        $script:ErrShown = $false
        if ($script:Tray) { $script:Tray.Text = 'Задачи Битрикс24 — работает' }
    } catch {
        $m = $_.Exception.Message
        $script:ErrCount++
        Write-Log ('Ошибка: ' + $m)
        # короткие обрывы связи (до 3 проверок подряд) не показываем
        if ($script:Tray -and -not $script:ErrShown -and $script:ErrCount -ge 3) {
            $script:Tray.Text = 'Задачи Битрикс24 — ошибка (см. popup.log)'
            $script:Tray.ShowBalloonTip(8000, 'Задачи Битрикс24: нет связи', $m, [System.Windows.Forms.ToolTipIcon]::Warning)
            $script:ErrShown = $true
        }
    } finally {
        $script:Busy = $false
    }
}

function Demo-Task {
    return [pscustomobject]@{
        id = 12345; title = 'Пример: подготовить счёт клиенту по заявке с сайта'
        creator = [pscustomobject]@{ name = 'Иван Петров' }
        deadline = (Get-Date).AddDays(1).ToString('yyyy-MM-ddT18:00:00'); status = '2'
        createdDate = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    }
}

# ---------------- Ярлыки (CreateShortcut.bat) ----------------
if ($Install) {
    $title = 'Задачи Битрикс24'
    $exe = Join-Path $Dir 'Bitrix24Tasks.exe'
    if (-not (Test-Path $exe)) {
        [System.Windows.Forms.MessageBox]::Show("Не найден файл Bitrix24Tasks.exe в папке`n$Dir", $title, 'OK', 'Error') | Out-Null
        exit 1
    }
    function New-Lnk([string]$folder) {
        $sh = New-Object -ComObject WScript.Shell
        $l = $sh.CreateShortcut((Join-Path $folder 'Задачи Битрикс24.lnk'))
        $l.TargetPath = $exe
        $l.WorkingDirectory = $Dir
        $l.IconLocation = $exe + ',0'
        $l.Description = 'Всплывающие окна задач Битрикс24'
        $l.Save()
    }
    try {
        New-Lnk ([Environment]::GetFolderPath('Desktop'))
        $a = [System.Windows.Forms.MessageBox]::Show("Ярлык «$title» создан на рабочем столе.`n`nЗапускать программу автоматически при включении компьютера?", $title, 'YesNo', 'Question')
        if ($a -eq 'Yes') {
            New-Lnk ([Environment]::GetFolderPath('Startup'))
            [System.Windows.Forms.MessageBox]::Show('Готово: программа будет запускаться сама после входа в Windows.', $title, 'OK', 'Information') | Out-Null
        }
    } catch {
        [System.Windows.Forms.MessageBox]::Show('Не удалось создать ярлык: ' + $_.Exception.Message, $title, 'OK', 'Error') | Out-Null
        exit 1
    }
    exit 0
}

# ---------------- Пример окна ----------------
if ($Test) {
    try { $script:Cfg = Read-Config } catch { $script:Cfg = @{} }
    $f = Show-TaskWindow (Demo-Task) 'Новая задача (ПРИМЕР)' $true
    [System.Windows.Forms.Application]::Run($f)
    exit 0
}

# ---------------- Основной режим (start.bat) ----------------
$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\ExteriorBitrixPopup', [ref]$created)
if (-not $created) {
    [System.Windows.Forms.MessageBox]::Show('Программа уже запущена — значок возле часов.', 'Задачи Битрикс24') | Out-Null
    exit 0
}

try { Load-Config; Write-Log ('Старт. Пользователь ' + $script:Uid + ', портал ' + $script:Portal) }
catch { Write-Log ('Старт с ошибкой настроек: ' + $_.Exception.Message) }

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = [System.Drawing.SystemIcons]::Information
$script:Tray.Text = 'Задачи Битрикс24'
$menu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('Проверить сейчас', $null, { Do-Check $true })
[void]$menu.Items.Add('Показать пример окна', $null, { [void](Show-TaskWindow (Demo-Task) 'Новая задача (ПРИМЕР)' $true) })
[void]$menu.Items.Add('Настройки', $null, { Start-Process notepad.exe ('"' + $ConfigPath + '"') })
[void]$menu.Items.Add('Журнал', $null, { if (Test-Path $LogPath) { Start-Process notepad.exe ('"' + $LogPath + '"') } })
[void]$menu.Items.Add('-')
[void]$menu.Items.Add('Выход', $null, {
    Write-Log 'Выход'
    $script:Tray.Visible = $false
    [System.Windows.Forms.Application]::Exit()
})
$script:Tray.ContextMenuStrip = $menu
$script:Tray.add_DoubleClick({ Do-Check $true })
$script:Tray.Visible = $true

# регулярная проверка новых задач
$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = [Math]::Max(10, (CfgInt 'popup.interval' 30)) * 1000
$script:Timer.add_Tick({ Do-Check $false })

# напоминание о незакрытых задачах (минуты, 0 = только при запуске и по «Проверить сейчас»)
$remind = CfgInt 'bitrix.remind_existing' 0
if ($remind -gt 0) {
    $script:RemindTimer = New-Object System.Windows.Forms.Timer
    $script:RemindTimer.Interval = $remind * 60000
    $script:RemindTimer.add_Tick({ Do-Check $true })
    $script:RemindTimer.Start()
}

# первая проверка через 2 секунды после запуска (с незакрытыми задачами)
$boot = New-Object System.Windows.Forms.Timer
$boot.Interval = 2000
$boot.add_Tick({ $this.Stop(); Do-Check $true; $script:Timer.Start() })
$boot.Start()

[System.Windows.Forms.Application]::Run()
$script:Tray.Dispose()
$mutex.ReleaseMutex()
