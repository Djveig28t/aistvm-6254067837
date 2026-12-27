# AISTVM - Telegram Drive: o dia THAT (VHDX) hien trong "This PC" va Disk Management.
#
# MAC DINH tu chay: workflow dat task "AISTVM-DriveMount" goi file nay voi -Auto
# khi tai khoan Windows dang nhap, nen o dia co san - khong can lenh, khong hoi gi.
#
# Cach dung o:
#   1. Tao/dinh kem VHDX dong trong %USERPROFILE%, NTFS nhan TelegramDrive, gan chu
#      cai (T:, ban thi U:, V:...). Day la o dia that: hien trong "This PC", trong
#      Win+X > Disk Management va trong moi hop thoai chon file.
#   2. Khong dung duoc VHDX (thieu quyen/image la) thi lui ve subst (thu muc
#      %USERPROFILE%\TeleDrive mang ten o T:) - van dung nhu o dia.
#   3. Keo file tu Telegram ve o, roi moi 60 giay day file moi/sua doi len.
#
# Log: C:\ProgramData\AISTVM\drive\drive.log

param([switch]$Auto)

$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$LogDir = Join-Path $env:ProgramData 'AISTVM\drive'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
try { Start-Transcript -Path (Join-Path $LogDir 'drive.log') -Append -Force | Out-Null } catch { }
$ErrorActionPreference = 'Continue'

function Say([string]$Message) { Write-Host $Message }

Say "=== Telegram Drive $(Get-Date -Format o) (Auto=$Auto) ==="

# Chi mot tien trinh duoc mount (task logon + shortcut khong duoc danh nhau).
$mutex = New-Object System.Threading.Mutex($false, 'Global\AISTVM-TelegramDrive')
if (-not $mutex.WaitOne(0)) {
    Say 'O dia dang chay o tien trinh khac - chi mo Explorer.'
    $mounted = Join-Path $LogDir 'mount.txt'
    if (Test-Path $mounted) {
        $root = (Get-Content $mounted -Raw).Trim()
        if ($root -and (Test-Path $root)) { Start-Process explorer.exe $root }
    }
    exit 0
}

$ProfilePath = Join-Path $LogDir 'profile.json'
if (-not (Test-Path $ProfilePath)) {
    Say 'Khong tim thay profile.json - bao quan tri vien.'
    if (-not $Auto) { Start-Sleep -Seconds 8 }
    exit 1
}
$Profile = Get-Content $ProfilePath -Raw | ConvertFrom-Json
$Server = ([string]$Profile.server).TrimEnd('/')
# Telegram id vuot Int32 (vd 6254067837) - phai dung Int64, neu khong script chet ngay
$UserId = [long]$Profile.user_id
$QuotaMb = 0
if ($Profile.quota_mb) { $QuotaMb = [int]$Profile.quota_mb }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Ask-Password([string]$Title) {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(430, 200)
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false

    $label = New-Object System.Windows.Forms.Label
    $label.Text = 'Nhap mat khau o dia (bot gui trong chat rieng):'
    $label.AutoSize = $true
    $label.Location = New-Object System.Drawing.Point(16, 18)
    $form.Controls.Add($label)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Location = New-Object System.Drawing.Point(18, 48)
    $box.Size = New-Object System.Drawing.Size(380, 26)
    $box.UseSystemPasswordChar = $true
    $form.Controls.Add($box)

    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = 'Go /disk trong bot neu quen mat khau.'
    $hint.AutoSize = $true
    $hint.ForeColor = [System.Drawing.Color]::Gray
    $hint.Location = New-Object System.Drawing.Point(16, 80)
    $form.Controls.Add($hint)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Mo o dia'
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $ok.Location = New-Object System.Drawing.Point(215, 112)
    $form.Controls.Add($ok)
    $form.AcceptButton = $ok

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Huy'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $cancel.Location = New-Object System.Drawing.Point(305, 112)
    $form.Controls.Add($cancel)
    $form.CancelButton = $cancel

    $form.Add_Shown({ $box.Focus() })
    if ($form.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    return $box.Text
}

function Login([string]$Password) {
    $body = @{ user_id = $UserId; password = $Password } | ConvertTo-Json -Compress
    try {
        return Invoke-RestMethod -Uri "$Server/api/disk/login" -Method Post -Body $body `
            -ContentType 'application/json' -TimeoutSec 30
    } catch {
        $detail = ''
        try { $detail = ($_.ErrorDetails.Message | ConvertFrom-Json).error } catch { }
        if (-not $detail) { $detail = $_.Exception.Message }
        throw $detail
    }
}

function Headers([string]$Token) { return @{ 'X-AISTVM-Disk' = $Token } }

function Get-RemoteList([string]$Token) {
    return Invoke-RestMethod -Uri "$Server/api/disk/list" -Headers (Headers $Token) -TimeoutSec 60
}

# ------------------------------------------------------------------ o dia
function Test-Drive([string]$Letter) {
    return [bool](Get-PSDrive -Name $Letter -ErrorAction SilentlyContinue)
}

# Chu cai con bi subst cu (che do thu muc) chiem thi go ra; o dia that thi giu nguyen.
function Test-DriveFree([string]$Letter) {
    if (-not (Test-Drive $Letter)) { return $true }
    $subst = Join-Path $env:SystemRoot 'System32\subst.exe'
    & $subst "$($Letter):" /d 2>$null | Out-Null
    return -not (Test-Drive $Letter)
}

function Find-FreeLetter {
    foreach ($letter in @('T', 'U', 'V', 'W', 'X')) {
        if (Test-DriveFree $letter) { return $letter }
    }
    return 'T'
}

function Get-MountedTelegramDrive {
    return Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.FileSystemLabel -eq 'TelegramDrive' -and $_.DriveLetter } |
        Select-Object -First 1
}

# Volume NTFS vua format chi cho Administrators ghi, nen user thuong bi "Access denied"
# khi tao file tren T:. Cap quyen cho Users (SID de khong phu thuoc ngon ngu Windows).
function Grant-DriveAccess([string]$Letter) {
    $root = "${Letter}:\"
    if (-not (Test-Path $root)) { return }
    & icacls $root /grant '*S-1-5-32-545:(OI)(CI)F' 2>$null | Out-Null
    & icacls $root /grant "$($env:USERNAME):(OI)(CI)F" 2>$null | Out-Null
}

function Invoke-Diskpart([string[]]$Lines) {
    $script = Join-Path $env:TEMP ("aistvm-diskpart-{0}.txt" -f $PID)
    Set-Content -Path $script -Value ($Lines -join "`r`n") -Encoding ASCII
    $diskpart = Join-Path $env:SystemRoot 'System32\diskpart.exe'
    $output = & $diskpart /s $script 2>&1
    $code = $LASTEXITCODE
    Remove-Item $script -Force -ErrorAction SilentlyContinue
    Say ("diskpart (exit $code): " + (($output | Out-String).Trim() -replace "`r?`n", ' | '))
    return $code
}

function Mount-Vhd {
    $vhd = Join-Path $env:USERPROFILE 'TelegramDrive.vhdx'
    $sizeMb = if ($QuotaMb -gt 0) { [int]$QuotaMb } else { 65536 }
    if ($sizeMb -lt 4096) { $sizeMb = 4096 }

    # VHDX da dinh kem tu phien truoc: dung lai, va tra ve T: neu T: con trong.
    $current = Get-MountedTelegramDrive
    if ($current) {
        $letter = [string]$current.DriveLetter
        if ($letter -ne 'T' -and (Test-DriveFree 'T')) {
            Invoke-Diskpart @("select volume $letter", "remove letter=$letter", 'assign letter=T') | Out-Null
            if (Test-Drive 'T') { $letter = 'T' }
        }
        if (Test-Drive $letter) {
            Say "O dia that ${letter}: da san sang (VHDX dang dinh kem)."
            Grant-DriveAccess $letter
            return $letter
        }
    }

    $letter = Find-FreeLetter

    if (Test-Path $vhd) {
        Say "Da co $vhd - dinh kem lai."
        Invoke-Diskpart @(
            "select vdisk file=`"$vhd`"",
            'attach vdisk',
            'select partition 1',
            "assign letter=$letter"
        ) | Out-Null
        if ((Test-Drive $letter) -and (Test-Path "${letter}:\")) {
            Say "O dia that ${letter}: da san sang (VHDX co san)."
            Grant-DriveAccess $letter
            return $letter
        }
        Say 'Khong dinh kem duoc VHDX cu - doi ten va tao lai (du lieu van con tren Telegram).'
        Invoke-Diskpart @("select vdisk file=`"$vhd`"", 'detach vdisk') | Out-Null
        $broken = Join-Path $env:USERPROFILE 'TelegramDrive-old.vhdx'
        Remove-Item $broken -Force -ErrorAction SilentlyContinue
        try { Move-Item $vhd $broken -Force -ErrorAction Stop } catch { Say "Khong doi ten duoc VHDX: $($_.Exception.Message)" }
    }

    Say "Tao VHDX dong ${sizeMb}MB tai $vhd"
    Invoke-Diskpart @(
        "create vdisk file=`"$vhd`" maximum=$sizeMb type=expandable",
        "select vdisk file=`"$vhd`"",
        'attach vdisk',
        'create partition primary',
        'format fs=ntfs quick label=TelegramDrive',
        "assign letter=$letter"
    ) | Out-Null
    if ((Test-Drive $letter) -and (Test-Path "${letter}:\")) {
        Say "O dia that ${letter}: da san sang (VHDX moi, NTFS)."
        Grant-DriveAccess $letter
        return $letter
    }
    Say 'VHDX that bai - chuyen sang che do thu muc (subst).'
    return ''
}

function Mount-Subst([string]$Folder) {
    if (-not (Test-Path $Folder)) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }
    $letter = Find-FreeLetter
    $subst = Join-Path $env:SystemRoot 'System32\subst.exe'
    $output = & $subst "${letter}:" $Folder 2>&1
    Say ("subst ${letter}: -> $Folder (exit $LASTEXITCODE) " + (($output | Out-String).Trim()))
    if ((Test-Drive $letter) -and (Test-Path "${letter}:\")) { return $letter }
    return ''
}

function Mount-Drive {
    $letter = ''
    try { $letter = Mount-Vhd } catch { Say "Mount-Vhd loi: $($_.Exception.Message)" }
    if (-not $letter) {
        try { $letter = Mount-Subst (Join-Path $env:USERPROFILE 'TeleDrive') }
        catch { Say "Mount-Subst loi: $($_.Exception.Message)" }
    }
    return $letter
}

function Sync-Down([string]$Token, $Files, [string]$Root) {
    $pulled = 0
    foreach ($file in $Files) {
        $target = Join-Path $Root ($file.path -replace '/', '\')
        if (Test-Path $target) {
            $info = Get-Item $target -Force
            if ($file.modified -and
                $info.LastWriteTimeUtc -ge ([DateTimeOffset]::FromUnixTimeSeconds([int64]$file.modified).UtcDateTime)) {
                continue
            }
        }
        $dir = Split-Path $target -Parent
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $encoded = [uri]::EscapeDataString($file.path)
        try {
            Invoke-WebRequest -Uri "$Server/api/disk/file?path=$encoded" -Headers (Headers $Token) `
                -OutFile $target -TimeoutSec 3600 | Out-Null
            $pulled++
            Say ("  <- {0} ({1:N0} bytes)" -f $file.path, $file.size)
        } catch {
            Say ("  ! loi khi keo {0}: {1}" -f $file.path, $_.Exception.Message)
        }
    }
    return $pulled
}

function Sync-Up([string]$Token, $Files, [string]$Root) {
    $remote = @{}
    foreach ($file in $Files) { $remote[$file.path] = $file }
    $pushed = 0
    Get-ChildItem -Path $Root -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
        $rel = $_.FullName.Substring($Root.Length).TrimStart('\') -replace '\\', '/'
        if (-not $rel) { return }
        if ($_.Name.StartsWith('~$')) { return }
        $known = $remote[$rel]
        if ($known -and [int64]$known.size -eq $_.Length -and $known.modified -and
            $_.LastWriteTimeUtc -le ([DateTimeOffset]::FromUnixTimeSeconds([int64]$known.modified).UtcDateTime)) {
            return
        }
        $encoded = [uri]::EscapeDataString($rel)
        try {
            Invoke-RestMethod -Uri "$Server/api/disk/file?path=$encoded" -Method Put -Headers (Headers $Token) `
                -InFile $_.FullName -ContentType 'application/octet-stream' -TimeoutSec 3600 | Out-Null
            $pushed++
            Say ("  -> {0}" -f $rel)
        } catch {
            Say ("  ! loi khi day {0}: {1}" -f $rel, $_.Exception.Message)
        }
    }
    return $pushed
}

# ------------------------------------------------------------ dang nhap
$token = [string]$Profile.token
if ($token) {
    try {
        $first = Get-RemoteList $token
        if ($first.quota_mb) { $QuotaMb = [int]$first.quota_mb }
        Say ("Dang nhap o dia bang token cua phien (tu dong) - han muc {0} MB." -f $QuotaMb)
    } catch {
        Say "Token khong dung duoc ($($_.Exception.Message)) - hoi mat khau."
        $token = ''
    }
}
if (-not $token) {
    $password = Ask-Password 'O dia Telegram - AISTVM'
    if (-not $password) { Say 'Nguoi dung huy.'; exit 0 }
    try {
        $session = Login $password
    } catch {
        Say "Dang nhap that bai: $_"
        [System.Windows.Forms.MessageBox]::Show("Khong dang nhap duoc: $_", 'O dia Telegram',
            'OK', 'Error') | Out-Null
        exit 1
    }
    $token = $session.token
    if ($session.quota_mb) { $QuotaMb = [int]$session.quota_mb }
    Say ("Dang nhap OK: {0} - da dung {1} / {2} MB" -f $session.username, $session.used_mb, $session.quota_mb)
}

# ------------------------------------------------------------------ vao viec
$letter = Mount-Drive
if (-not $letter) {
    Say 'Khong tao duoc o dia nao - xem log nay de biet chi tiet.'
    if (-not $Auto) {
        [System.Windows.Forms.MessageBox]::Show(
            "Khong tao duoc o dia. Xem log: $LogDir\drive.log", 'O dia Telegram', 'OK', 'Error') | Out-Null
    }
    exit 1
}
$Root = "${letter}:\"
Say "O dia ${letter}: -> $Root"

# Ghi lai chu cai dang dung de shortcut/mo lai biet duong mo.
try { Set-Content -Path (Join-Path $LogDir 'mount.txt') -Value $Root -Encoding ASCII } catch { }

try { & (Join-Path $env:SystemRoot 'System32\ie4uinit.exe') -show | Out-Null } catch { }
if (-not $Auto) { Start-Process explorer.exe $Root }

while ($true) {
    try {
        $list = Get-RemoteList $token
        $pulled = Sync-Down $token $list.files $Root
        $pushed = Sync-Up $token $list.files $Root
        if ($pulled -or $pushed) {
            Say ("Dong bo: +{0} ve may, +{1} len Telegram" -f $pulled, $pushed)
        }
    } catch {
        Say ("Mat ket noi tam thoi: {0} - thu lai sau 60s" -f $_.Exception.Message)
        if (-not (Test-Drive $letter)) {
            Say 'O dia bi ngat - mount lai.'
            $again = Mount-Drive
            if ($again) { $letter = $again; $Root = "${again}:\" }
        }
    }
    Start-Sleep -Seconds 60
}
