# AISTVM - O dia Telegram (kieu TeleDrive) cho may Windows tam thoi.
#
# MAC DINH tu chay: workflow dat task "AISTVM-DriveMount" goi file nay voi -Auto
# ngay khi tai khoan Windows dang nhap, nen o T: co san  khong can go lenh, khong
# hoi gi. Thieu/het han token thi moi hoi mat khau bot gui trong chat rieng
# (shortcut "Telegram Drive" tren Desktop chay dung che do hoi mat khau).
#
# Script:
#   1. dung token cua phien, hoac hoi mat khau o dia,
#   2. dang nhap API cua bot, tai file cua ban tu Telegram ve C:\TeleDrive\<user>,
#   3. map thu muc do thanh o T: trong File Explorer,
#   4. moi 60 giay day file moi/sua doi len Telegram va keo file moi ve.
#
# Du lieu nam trong acc Telegram cua quan tri vien (moi nguoi mot khong gian),
# nen tao may moi van thay dung du lieu cua minh.

param([switch]$Auto)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$ProfilePath = Join-Path $env:ProgramData 'AISTVM\drive\profile.json'
if (-not (Test-Path $ProfilePath)) {
    Write-Host 'Khong tim thay cau hinh o dia (profile.json). Bao quan tri vien.' -ForegroundColor Red
    if (-not $Auto) { Start-Sleep -Seconds 8 }
    exit 1
}
$Profile = Get-Content $ProfilePath -Raw | ConvertFrom-Json
$Server = $Profile.server.TrimEnd('/')
$UserId = [int]$Profile.user_id
$LocalRoot = Join-Path $env:USERPROFILE 'TeleDrive'
$DriveLetter = if ($Profile.drive) { [string]$Profile.drive } else { 'T' }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Ask-Password([string]$Title) {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(420, 190)
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false

    $label = New-Object System.Windows.Forms.Label
    $label.Text = "Nhap mat khau o dia (bot gui trong chat rieng):"
    $label.AutoSize = $true
    $label.Location = New-Object System.Drawing.Point(16, 18)
    $form.Controls.Add($label)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Location = New-Object System.Drawing.Point(18, 48)
    $box.Size = New-Object System.Drawing.Size(370, 26)
    $box.UseSystemPasswordChar = $true
    $form.Controls.Add($box)

    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = "Go /disk trong bot neu quen mat khau."
    $hint.AutoSize = $true
    $hint.ForeColor = [System.Drawing.Color]::Gray
    $hint.Location = New-Object System.Drawing.Point(16, 80)
    $form.Controls.Add($hint)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Mo o dia'
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $ok.Location = New-Object System.Drawing.Point(210, 110)
    $form.Controls.Add($ok)
    $form.AcceptButton = $ok

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Huy'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $cancel.Location = New-Object System.Drawing.Point(300, 110)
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

function Sync-Down([string]$Token, $Files) {
    $pulled = 0
    foreach ($file in $Files) {
        $target = Join-Path $LocalRoot ($file.path -replace '/', '\')
        $need = $true
        if (Test-Path $target) {
            $info = Get-Item $target
            if ($file.modified -and $info.LastWriteTimeUtc -ge ([DateTimeOffset]::FromUnixTimeSeconds([int64]$file.modified).UtcDateTime)) {
                $need = $false
            }
        }
        if (-not $need) { continue }
        $dir = Split-Path $target -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $encoded = [uri]::EscapeDataString($file.path)
        Invoke-WebRequest -Uri "$Server/api/disk/file?path=$encoded" -Headers (Headers $Token) `
            -OutFile $target -TimeoutSec 3600 | Out-Null
        $pulled++
        Write-Host ("  <- {0} ({1:N0} bytes)" -f $file.path, $file.size)
    }
    return $pulled
}

function Sync-Up([string]$Token, $Files) {
    $remote = @{}
    foreach ($file in $Files) { $remote[$file.path] = $file }
    $pushed = 0
    Get-ChildItem -Path $LocalRoot -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
        $rel = $_.FullName.Substring($LocalRoot.Length + 1) -replace '\\', '/'
        if ($_.Name.StartsWith('~$')) { return }
        $known = $remote[$rel]
        if ($known -and [int64]$known.size -eq $_.Length -and
            $known.modified -and $_.LastWriteTimeUtc -le ([DateTimeOffset]::FromUnixTimeSeconds([int64]$known.modified).UtcDateTime)) {
            return
        }
        $encoded = [uri]::EscapeDataString($rel)
        try {
            Invoke-RestMethod -Uri "$Server/api/disk/file?path=$encoded" -Method Put -Headers (Headers $Token) `
                -InFile $_.FullName -ContentType 'application/octet-stream' -TimeoutSec 3600 | Out-Null
            $pushed++
            Write-Host ("  -> {0}" -f $rel)
        } catch {
            Write-Host ("  ! loi khi day {0}: {1}" -f $rel, $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    return $pushed
}

function Mount-Drive {
    $exists = Get-PSDrive -Name $DriveLetter -ErrorAction SilentlyContinue
    if ($exists) { return }
    if ($LocalRoot -match '^[A-Za-z]:') {
        & (Join-Path $env:SystemRoot 'System32\subst.exe') "${DriveLetter}:" $LocalRoot | Out-Null
    } else {
        New-PSDrive -Name $DriveLetter -PSProvider FileSystem -Root $LocalRoot -Scope Global | Out-Null
    }
}

# ------------------------------------------------------------ lay token
$token = [string]$Profile.token
if ($token) {
    try {
        $null = Get-RemoteList $token      # token cua phien con hieu luc
        Write-Host 'Dang nhap o dia bang token cua phien (tu dong).'
    } catch {
        $token = ''
    }
}
if (-not $token) {
    # Khong co token: hoi mat khau (mo tu shortcut, hoac token da het han).
    $password = Ask-Password 'O dia Telegram - AISTVM'
    if (-not $password) { exit 0 }
    try {
        $session = Login $password
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Khong dang nhap duoc: $_", 'O dia Telegram',
            'OK', 'Error') | Out-Null
        exit 1
    }
    $token = $session.token
    Write-Host ("Dang nhap OK: {0} - da dung {1} / {2} MB" -f $session.username, $session.used_mb, $session.quota_mb)
}

if (-not (Test-Path $LocalRoot)) { New-Item -ItemType Directory -Path $LocalRoot -Force | Out-Null }

# ------------------------------------------------------------ mount + dong bo
Mount-Drive
Write-Host ("O dia {0}: -> {1}" -f $DriveLetter, $LocalRoot) -ForegroundColor Green
if (-not $Auto) { Start-Process explorer.exe "$($DriveLetter):\" }

while ($true) {
    try {
        $list = Get-RemoteList $token
        $pulled = Sync-Down $token $list.files
        $pushed = Sync-Up $token $list.files
        if ($pulled -or $pushed) {
            Write-Host ("Dong bo: +{0} ve may, +{1} len Telegram" -f $pulled, $pushed)
        }
    } catch {
        Write-Host ("Mat ket noi tam thoi: {0} - thu lai sau 60s" -f $_.Exception.Message) -ForegroundColor Yellow
        if ($Auto -and -not (Get-PSDrive -Name $DriveLetter -ErrorAction SilentlyContinue)) {
            Mount-Drive
        }
    }
    Start-Sleep -Seconds 60
}
