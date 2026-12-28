# AISTVM - o dia T: la o dia that (VHDX NTFS) hien trong "This PC" nhu C/D.
#
# Workflow dat task "AISTVM-DriveMount" chay file nay o che do an khi tai khoan
# Windows dang nhap. Script khong de lai file script/profile/log tren may:
# cau hinh nam trong payload nen cua task; tien trinh chay nen duoc tach bang
# mot loader co dinh (command line khong chua profile/token/script), con task va
# payload bi xoa sau khi mount xong; o T: van dinh kem ngay ca khi nguoi dung
# dang xuat/dang nhap lai.
#
# Cach dung o:
#   1. Tao/dinh kem VHDX dong tai %ProgramData%\AISTVM\DriveT.vhdx, NTFS nhan
#      DATA, gan chu cai T:. Day la o dia that: hien trong "This PC", trong
#      Win+X > Disk Management va trong moi hop thoai chon file.
#   2. Khong dung duoc VHDX (thieu quyen/image la) thi lui ve subst (thu muc
#      %USERPROFILE%\DriveT mang ten o T:) - van dung nhu o dia.
#   3. File trong o duoc dong bo voi may chu; du lieu nam tren may chu nen may
#      moi dang nhap cung tai khoan van thay dung file cu.

param([switch]$Auto)
# __PROFILE_B64__

# Khi chay tu task logon: tach tien trinh that su ra khoi Task Scheduler de
# script co the xoa task khoi C: ma khong bi Task Scheduler ket thuc giua chung.
# Payload nen duoc truyen qua bien moi truong AISTVM_SCRIPT_GZ; tien trinh nen
# chi chay loader co dinh (khong chua profile/token trong command line) va xoa
# bien moi truong do ngay khi khoi dong.
if ($Auto -and -not $env:AISTVM_DETACHED) {
    $scriptGz = [Environment]::GetEnvironmentVariable('AISTVM_SCRIPT_GZ')
    if ($scriptGz) {
        $env:AISTVM_DETACHED = '1'
        $loader = @(
            '$z = $env:AISTVM_SCRIPT_GZ'
            'Remove-Item Env:AISTVM_SCRIPT_GZ -ErrorAction SilentlyContinue'
            'if (-not $z) { exit 1 }'
            '$c = [Convert]::FromBase64String($z)'
            '$m = New-Object IO.MemoryStream(,$c)'
            '$g = New-Object IO.Compression.GZipStream($m,[IO.Compression.CompressionMode]::Decompress)'
            '$r = New-Object IO.StreamReader($g)'
            '$t = $r.ReadToEnd()'
            '$r.Dispose(); $g.Dispose(); $m.Dispose()'
            '$sb = [scriptblock]::Create($t)'
            'Remove-Variable t, z, c -ErrorAction SilentlyContinue'
            '& $sb -Auto'
        ) -join "`r`n"
        $loaderB64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loader))
        $shellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        try {
            Start-Process -FilePath $shellExe -ArgumentList @(
                '-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass',
                '-EncodedCommand', $loaderB64
            ) -WindowStyle Hidden | Out-Null
            exit 0
        } catch { }
    }
}

$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
$ErrorActionPreference = 'Continue'

function Say([string]$Message) {
    if (-not $Auto) { Write-Host $Message }
}

# Chi mot tien trinh duoc mount.
$mutex = New-Object System.Threading.Mutex($false, 'Global\AISTVM-DriveT')
if (-not $mutex.WaitOne(0)) {
    exit 0
}

function Remove-LeftoverFiles {
    foreach ($path in @(
        (Join-Path $env:ProgramData 'AISTVM\drive\profile.json'),
        (Join-Path $env:ProgramData 'AISTVM\drive\aistvm-drive.ps1'),
        (Join-Path $env:ProgramData 'AISTVM\drive\drive.log'),
        (Join-Path $env:ProgramData 'AISTVM\drive\mount.txt')
    )) {
        try { if (Test-Path $path) { Remove-Item $path -Force -ErrorAction SilentlyContinue } } catch { }
    }
    $legacyDir = Join-Path $env:ProgramData 'AISTVM\drive'
    if (Test-Path $legacyDir) {
        try { Remove-Item $legacyDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
    try {
        Get-ChildItem -Path $env:TEMP -File -Filter 'aistvm-diskpart-*.txt' -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    } catch { }
}

function Remove-MountTask {
    # Task chi can chay mot lan tren may: sau khi mount xong, go payload khoi C:.
    try { Unregister-ScheduledTask -TaskName 'AISTVM-DriveMount' -Confirm:$false -ErrorAction SilentlyContinue } catch { }
}

$Profile = $null
$injected = Get-Variable -Name AISTVMProfileB64 -ErrorAction SilentlyContinue
if ($injected -and $injected.Value) {
    try {
        $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$injected.Value))
        $Profile = $json | ConvertFrom-Json
    } catch { $Profile = $null }
} else {
    $legacyProfile = Join-Path $env:ProgramData 'AISTVM\drive\profile.json'
    if (Test-Path $legacyProfile) {
        try { $Profile = Get-Content $legacyProfile -Raw | ConvertFrom-Json } catch { $Profile = $null }
    }
}
if (-not $Profile) {
    Say 'Khong tim thay cau hinh o dia.'
    exit 1
}

$Server = ([string]$Profile.server).TrimEnd('/')
# User id co the vuot Int32 (vd 6254067837) - phai dung Int64.
$UserId = [long]$Profile.user_id
$QuotaMb = 0
if ($Profile.quota_mb) { $QuotaMb = [int]$Profile.quota_mb }
# Cổng công khai chặn body ~40 MB: file lớn hơn được đẩy theo từng phần 16 MB.
$UploadChunk = 16MB

Remove-LeftoverFiles

function Headers([string]$Token) { return @{ 'X-AISTVM-Disk' = $Token } }

function Get-RemoteList([string]$Token) {
    return Invoke-RestMethod -Uri "$Server/api/disk/list" -Headers (Headers $Token) -TimeoutSec 60
}

# ------------------------------------------------------------------ o dia
function Test-Drive([string]$Letter) {
    if (Get-PSDrive -Name $Letter -ErrorAction SilentlyContinue) { return $true }
    # rclone mount (network-mode) khong phai luc nao cung hien trong Get-PSDrive.
    return [bool](Test-Path -LiteralPath "${Letter}:\" -ErrorAction SilentlyContinue)
}

# Chu cai con bi subst cu (che do thu muc) chiem thi go ra; o dia that thi giu nguyen.
function Test-DriveFree([string]$Letter) {
    if (-not (Test-Drive $Letter)) { return $true }
    $subst = Join-Path $env:SystemRoot 'System32\subst.exe'
    & $subst "$($Letter):" /d 2>$null | Out-Null
    return -not (Test-Drive $Letter)
}

function Find-FreeLetter {
    # O dia luon la T: giong C/D; neu T: dang bi mot o that khac chiem thi
    # khong am tham doi sang chu cai khac.
    if (Test-DriveFree 'T') { return 'T' }
    return ''
}

function Get-MountedDrive {
    return Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.FileSystemLabel -eq 'DATA' -and $_.DriveLetter } |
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

function Get-VhdDir {
    # VHDX la file that: moi byte ghi vao T: deu lam file nay phinh ra. Dat no o
    # dia tam cua runner (D:) de khong an dung luong o C: cua Windows.
    foreach ($candidate in @('D', 'E', 'F')) {
        $volume = Get-Volume -DriveLetter $candidate -ErrorAction SilentlyContinue |
            Where-Object { [string]$_.DriveType -eq 'Fixed' -and [int64]$_.Size -gt 20GB }
        if (-not $volume) { continue }
        $dir = Join-Path ($candidate + ':\') 'AISTVM'
        try {
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
            return $dir
        } catch { }
    }
    $baseDir = Join-Path $env:ProgramData 'AISTVM'
    if (-not (Test-Path $baseDir)) { New-Item -ItemType Directory -Path $baseDir -Force | Out-Null }
    return $baseDir
}

function Mount-Vhd {
    $baseDir = Get-VhdDir
    $vhd = Join-Path $baseDir 'DriveT.vhdx'
    $sizeMb = if ($QuotaMb -gt 0) { [int]$QuotaMb } else { 307200 }
    if ($sizeMb -lt 4096) { $sizeMb = 4096 }
    # VHDX dong: chi phinh khi ghi, nhung neu de no phinh kin dia chua file thi
    # Windows chet. Gioi han kich thuoc theo dung luong trong cua dia do.
    try {
        $qualifier = [IO.Path]::GetPathRoot($vhd).TrimEnd('\').TrimEnd(':')
        $hostVolume = Get-Volume -DriveLetter $qualifier -ErrorAction SilentlyContinue
        if ($hostVolume) {
            $capMb = [int](($hostVolume.SizeRemaining - 8GB) / 1MB)
            if ($capMb -ge 4096 -and $sizeMb -gt $capMb) {
                $sizeMb = $capMb
                Say ("Gioi han VHDX con ${sizeMb}MB theo dung luong trong cua $qualifier")
            }
        }
    } catch { }

    # VHDX da dinh kem tu phien truoc: dung lai, va tra ve T: neu T: con trong.
    $current = Get-MountedDrive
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
    if (-not $letter) {
        Say 'Khong the dung chu cai T: (dang bi chiem).'
        return ''
    }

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
        Say 'Khong dinh kem duoc VHDX cu - tao lai (du lieu van con tren may chu).'
        Invoke-Diskpart @("select vdisk file=`"$vhd`"", 'detach vdisk') | Out-Null
        Remove-Item $vhd -Force -ErrorAction SilentlyContinue
    }

    Say "Tao VHDX dong ${sizeMb}MB tai $vhd"
    Invoke-Diskpart @(
        "create vdisk file=`"$vhd`" maximum=$sizeMb type=expandable",
        "select vdisk file=`"$vhd`"",
        'attach vdisk',
        'create partition primary',
        'format fs=ntfs quick label=DATA',
        "assign letter=$letter"
    ) | Out-Null
    if ((Test-Drive $letter) -and (Test-Path "${letter}:\")) {
        Say "O dia that ${letter}: da san sang (VHDX moi, NTFS)."
        Grant-DriveAccess $letter
        return $letter
    }
    Say 'VHDX that bai - chuyen sang che do thu muc (subst).'
    try { Invoke-Diskpart @("select vdisk file=`"$vhd`"", 'detach vdisk') | Out-Null } catch { }
    if (Test-Path $vhd) { Remove-Item $vhd -Force -ErrorAction SilentlyContinue }
    return ''
}

function Mount-Subst([string]$Folder) {
    $letter = Find-FreeLetter
    if (-not $letter) { return '' }
    if (-not (Test-Path $Folder)) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }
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
        # Du phong: thu muc tren dia tam (khong phai C:) mang ten o T:.
        try { $letter = Mount-Subst (Join-Path (Get-VhdDir) 'DriveT') }
        catch { Say "Mount-Subst loi: $($_.Exception.Message)" }
    }
    return $letter
}

function Get-FileSha256([string]$Path) {
    try {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    } catch {
        return ''
    }
}

function Set-FileMtime([string]$Path, $Modified) {
    try {
        $seconds = [int64]$Modified
        if ($seconds -le 0) { return }
        $dt = [DateTimeOffset]::FromUnixTimeSeconds($seconds).UtcDateTime
        (Get-Item -LiteralPath $Path -Force).LastWriteTimeUtc = $dt
    } catch { }
}

function Get-ItemUnixMtime($Item) {
    try { return ([DateTimeOffset]$Item.LastWriteTimeUtc).ToUnixTimeSeconds() } catch { return 0 }
}

function Sync-Down([string]$Token, $Files, [string]$Root) {
    $pulled = 0
    foreach ($file in $Files) {
        $rel = [string]$file.path
        if (-not $rel) { continue }
        $target = Join-Path $Root ($rel -replace '/', '\')
        $rSize = [int64]$file.size
        $rMod = 0
        if ($file.modified) { try { $rMod = [int64]$file.modified } catch { $rMod = 0 } }
        $rSha = ([string]$file.sha).ToLowerInvariant()
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            $info = Get-Item -LiteralPath $target -Force
            $localSize = [int64]$info.Length
            $localMtime = Get-ItemUnixMtime $info
            if ($localSize -eq $rSize -and $rMod -gt 0 -and $localMtime -eq $rMod) {
                continue
            }
            if ($localSize -eq $rSize -and $rSha) {
                $localHash = Get-FileSha256 $target
                if ($localHash -and $localHash -eq $rSha) {
                    if ($rMod -gt 0) { Set-FileMtime $target $rMod }
                    continue
                }
            }
            # Local file differs (newly copied/edited, or its push failed):
            # never overwrite it from Sync-Down. Sync-Up pushes local content first.
            Say ("  ! giu file cuc bo (khac may chu): {0}" -f $rel)
            continue
        }
        $dir = Split-Path $target -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $encoded = [uri]::EscapeDataString($rel)
        $tmp = Join-Path $dir (".aistvm-dl-{0}.tmp" -f $PID)
        try {
            Invoke-WebRequest -Uri "$Server/api/disk/file?path=$encoded" -Headers (Headers $Token) `
                -OutFile $tmp -TimeoutSec 3600 -UseBasicParsing | Out-Null
            if (Test-Path -LiteralPath $target -PathType Leaf) {
                # A local file appeared while downloading: keep it if it differs.
                $existing = Get-Item -LiteralPath $target -Force
                $same = $false
                if ([int64]$existing.Length -eq $rSize) {
                    $h1 = Get-FileSha256 $target
                    $h2 = Get-FileSha256 $tmp
                    if ($h1 -and $h1 -eq $h2) { $same = $true }
                }
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                if (-not $same) { continue }
                if ($rMod -gt 0) { Set-FileMtime $target $rMod }
                continue
            }
            Move-Item -LiteralPath $tmp -Destination $target -Force
            if ($rMod -gt 0) { Set-FileMtime $target $rMod }
            $pulled++
            Say ("  <- {0} ({1:N0} bytes)" -f $rel, $rSize)
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            Say ("  ! loi khi keo {0}: {1}" -f $rel, $_.Exception.Message)
        }
    }
    return $pulled
}

function Test-SyncPath([string]$Rel) {
    # Bo qua rac he thong: thu muc an cua NTFS ($RECYCLE.BIN, $WinREAgent...),
    # System Volume Information, file cau hinh cua Explorer/Office va file tam.
    foreach ($segment in ($Rel -split '/')) {
        if (-not $segment) { continue }
        if ($segment.StartsWith('$') -or $segment -eq 'System Volume Information') { return $false }
    }
    $name = ($Rel -split '/')[-1]
    if ($name -in @('desktop.ini', 'thumbs.db', 'ehthumbs.db', '.ds_store', 'pagefile.sys', 'hiberfil.sys', 'swapfile.sys')) {
        return $false
    }
    if ($name.StartsWith('~$') -or $name.StartsWith('.aistvm-dl-')) { return $false }
    return $true
}

function Sync-Up([string]$Token, $Files, [string]$Root) {
    $remote = @{}
    foreach ($file in $Files) { $remote[[string]$file.path] = $file }
    $pushed = 0
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    Get-ChildItem -Path $Root -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
        $full = $_.FullName
        $rel = $full.Substring($rootFull.Length).TrimStart('\') -replace '\\', '/'
        if (-not $rel -or -not (Test-SyncPath $rel)) { return }
        $known = $remote[$rel]
        $localSize = [int64]$_.Length
        $localMtime = Get-ItemUnixMtime $_
        if ($known) {
            $rSize = [int64]$known.size
            $rMod = 0
            if ($known.modified) { try { $rMod = [int64]$known.modified } catch { $rMod = 0 } }
            if ($localSize -eq $rSize -and $rMod -gt 0) {
                if ($localMtime -eq $rMod) { return }
                $localHash = Get-FileSha256 $full
                $rSha = ([string]$known.sha).ToLowerInvariant()
                if ($localHash -and $rSha -and $localHash -eq $rSha) {
                    Set-FileMtime $full $rMod
                    return
                }
            }
        }
        $encoded = [uri]::EscapeDataString($rel)
        $headers = @{ 'X-AISTVM-Disk' = $Token }
        if ($localMtime -gt 0) { $headers['X-AISTVM-Mtime'] = [string]$localMtime }
        try {
            if ($localSize -le $UploadChunk) {
                Invoke-RestMethod -Uri "$Server/api/disk/file?path=$encoded" -Method Put -Headers $headers `
                    -InFile $full -ContentType 'application/octet-stream' -TimeoutSec 3600 | Out-Null
            } else {
                # Cổng công khai chặn body ~40 MB: đẩy từng phần 16 MB, phần cuối
                # tự ghép lại và kiểm sha256 phía server.
                $sha = (Get-FileSha256 $full).ToLowerInvariant()
                if (-not $sha) { throw 'khong tinh duoc sha256' }
                $parts = [int][Math]::Ceiling($localSize / $UploadChunk)
                $stream = [IO.File]::OpenRead($full)
                try {
                    for ($i = 0; $i -lt $parts; $i++) {
                        $want = [int][Math]::Min($UploadChunk, $localSize - ($i * $UploadChunk))
                        $buffer = New-Object byte[] $want
                        $read = 0
                        while ($read -lt $want) {
                            $n = $stream.Read($buffer, $read, $want - $read)
                            if ($n -le 0) { break }
                            $read += $n
                        }
                        if ($read -ne $want) { throw "doc file thieu o phan $i" }
                        $uri = "$Server/api/disk/file?path=$encoded&parts=$parts&part=$i&sha=$sha&size=$localSize"
                        Invoke-RestMethod -Uri $uri -Method Put -Headers $headers `
                            -Body $buffer -ContentType 'application/octet-stream' -TimeoutSec 3600 | Out-Null
                    }
                } finally { $stream.Close() }
            }
            $pushed++
            Say ("  -> {0}" -f $rel)
        } catch {
            Say ("  ! loi khi day {0}: {1}" -f $rel, $_.Exception.Message)
        }
    }
    return $pushed
}


# --------------------------------------------------- o dia cloud (rclone)
# O T: la o dia ao: moi file nam tren Telegram cua nguoi dung, may Windows chi
# giu cache nho (mac dinh 4 GB) nen khong con an het o C/D. Dan file vao T: la
# rclone day len may chu ngay khi file dong lai; mo/copy file ra la tai lai tu
# Telegram theo dung khoang byte can. Khong dung duoc rclone thi lui ve VHDX.
$script:CloudLetter = ''
$script:RclonePid = 0
$script:RcloneExe = ''
$script:RcloneConf = ''
$script:RcloneArgs = @()

function Get-BinDir {
    $dir = Join-Path (Get-VhdDir) 'aistvm-cloud'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Test-WinFsp {
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'WinFsp\bin\winfsp-x64.dll'),
        (Join-Path $env:ProgramFiles 'WinFsp\bin\winfsp-x64.dll')
    )
    foreach ($dll in $candidates) {
        if ($dll -and (Test-Path $dll)) { return $true }
    }
    return $false
}

function Install-WinFsp {
    if (Test-WinFsp) { return $true }
    $dir = Get-BinDir
    $msi = Join-Path $dir 'winfsp.msi'
    try {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/winfsp/winfsp/releases/latest' `
            -Headers @{ 'User-Agent' = 'aistvm-drive' } -TimeoutSec 60
        $asset = $release.assets | Where-Object { $_.name -match '^winfsp-[\d.]+\.msi$' } | Select-Object -First 1
        if (-not $asset) { throw 'khong tim thay goi MSI WinFsp' }
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $msi -UseBasicParsing -TimeoutSec 300
        $signature = Get-AuthenticodeSignature -FilePath $msi
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'WinFsp|Zissimopoulos') {
            throw 'chu ky WinFsp MSI khong hop le'
        }
        $installer = Start-Process -FilePath msiexec.exe `
            -ArgumentList @('/i', ('"' + $msi + '"'), '/qn', '/norestart') -Wait -PassThru
        if ($installer.ExitCode -notin @(0, 3010, 1638)) { throw "msiexec tra $($installer.ExitCode)" }
        return (Test-WinFsp)
    } catch {
        Say "Khong cai duoc WinFsp: $($_.Exception.Message)"
        return $false
    } finally {
        try { if (Test-Path $msi) { Remove-Item $msi -Force -ErrorAction SilentlyContinue } } catch { }
    }
}

function Install-Rclone {
    $dir = Get-BinDir
    $exe = Join-Path $dir 'rclone.exe'
    if (Test-Path $exe) { return $exe }
    $zip = Join-Path $dir 'rclone.zip'
    $tmp = Join-Path $dir 'rclone-unzip'
    try {
        Invoke-WebRequest -Uri 'https://downloads.rclone.org/rclone-current-windows-amd64.zip' `
            -OutFile $zip -UseBasicParsing -TimeoutSec 600
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
        $found = Get-ChildItem -Path $tmp -Recurse -Filter 'rclone.exe' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $found) { throw 'goi rclone khong co rclone.exe' }
        Copy-Item -LiteralPath $found.FullName -Destination $exe -Force
        return $exe
    } catch {
        Say "Khong tai duoc rclone: $($_.Exception.Message)"
        return ''
    } finally {
        try { if (Test-Path $zip) { Remove-Item $zip -Force -ErrorAction SilentlyContinue } } catch { }
        try { if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
    }
}

function Write-RcloneConf([string]$Exe, [string]$Token) {
    $dir = Get-BinDir
    $conf = Join-Path $dir 'rclone.conf'
    $obscured = (& $Exe obscure $Token 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $obscured) { throw 'rclone obscure loi' }
    $lines = @(
        '[dav]',
        'type = webdav',
        "url = $Server/dav",
        'vendor = other',
        "user = $UserId",
        "pass = $obscured",
        '',
        '[store]',
        'type = chunker',
        'remote = dav:',
        # Cong khai chan body ~40 MB: chia moi object thanh 16 MB, rclone ghep lai
        # khi doc nen nguoi dung van thay mot file lien mach.
        'chunk_size = 16M',
        'name_format = *.rclone_chunk.###'
    )
    [IO.File]::WriteAllLines($conf, $lines, (New-Object Text.UTF8Encoding($false)))
    return $conf
}

function Mount-CloudDrive {
    $script:CloudLetter = ''
    if (-not (Install-WinFsp)) { return $false }
    $exe = Install-Rclone
    if (-not $exe) { return $false }
    $script:RcloneExe = $exe
    try { $script:RcloneConf = Write-RcloneConf $exe $token } catch {
        Say "Khong tao duoc cau hinh rclone: $($_.Exception.Message)"
        return $false
    }
    $letter = ([string]$Profile.drive).TrimEnd(':', '\')
    if ($letter -notmatch '^[A-Za-z]$') { $letter = 'T' }
    # Chu cai con bi subst cu chiem thi go ra truoc khi mount.
    Test-DriveFree $letter | Out-Null
    $dir = Get-BinDir
    $log = Join-Path $dir 'rclone.log'
    $cache = Join-Path $dir 'cache'
    $script:RcloneArgs = @(
        'mount', 'store:', "${letter}:",
        '--config', $script:RcloneConf,
        # Ghi thi luu cache ngan roi day len may chu; doc thi tai thang tu
        # Telegram (khong giu ban sao 300 GB tren may).
        '--vfs-cache-mode', 'writes',
        '--vfs-cache-max-size', '4G',
        '--vfs-cache-max-age', '12h',
        '--vfs-write-back', '1s',
        '--cache-dir', $cache,
        '--dir-cache-time', '10s',
        '--poll-interval', '0',
        '--attr-timeout', '5s',
        '--network-mode',
        '--file-perms', '0777',
        '--dir-perms', '0777',
        '--volname', 'AISTVM',
        '--no-console',
        '--log-file', $log,
        '--log-level', 'NOTICE'
    )
    try {
        $process = Start-Process -FilePath $exe -ArgumentList $script:RcloneArgs `
            -WindowStyle Hidden -PassThru
    } catch {
        Say "Khong chay duoc rclone: $($_.Exception.Message)"
        return $false
    }
    $script:RclonePid = $process.Id
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        if (Test-Drive $letter) { break }
        if ($process.HasExited) { break }
        Start-Sleep -Seconds 2
    }
    if (-not (Test-Drive $letter)) {
        Say 'rclone khong mount duoc o ao.'
        try { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue } catch { }
        return $false
    }
    # Thu ghi roi doc lai de chac chan duong len may chu thong.
    $probe = "${letter}:\aistvm-probe.txt"
    $ok = $false
    for ($attempt = 0; $attempt -lt 5 -and -not $ok; $attempt++) {
        try {
            $stamp = [string](Get-Date -Format 'o')
            Set-Content -LiteralPath $probe -Value $stamp -Encoding UTF8 -ErrorAction Stop
            if ((Get-Content -LiteralPath $probe -Raw -ErrorAction Stop).Trim() -eq $stamp) { $ok = $true }
        } catch {
            Start-Sleep -Seconds 2
        }
    }
    try { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue } catch { }
    if (-not $ok) {
        Say 'O ao mount duoc nhung khong ghi/doc duoc.'
        try { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue } catch { }
        return $false
    }
    $script:CloudLetter = $letter
    return $true
}

function Watch-CloudDrive {
    while ($true) {
        Start-Sleep -Seconds 60
        $alive = $false
        try { $alive = [bool](Get-Process -Id $script:RclonePid -ErrorAction SilentlyContinue) } catch { }
        $mounted = Test-Drive $script:CloudLetter
        if ($alive -and $mounted) { continue }
        Say 'rclone dung hoac o ao mat - mount lai.'
        if ($script:RclonePid) {
            try { Stop-Process -Id $script:RclonePid -Force -ErrorAction SilentlyContinue } catch { }
        }
        if (-not (Mount-CloudDrive)) { Start-Sleep -Seconds 30 }
    }
}

# ------------------------------------------------------------ dang nhap
$token = [string]$Profile.token
if ($token) {
    try {
        $first = Get-RemoteList $token
        if ($first.quota_mb) { $QuotaMb = [int]$first.quota_mb }
        Say ("Dang nhap o dia bang token cua phien (tu dong) - han muc {0} MB." -f $QuotaMb)
    } catch {
        $status = 0
        try { $status = [int]$_.Exception.Response.StatusCode } catch { }
        if ($status -eq 401) {
            Say 'Token khong dung duoc - het han.'
            $token = ''
        } else {
            Say "Chua ket noi duoc may chu ($($_.Exception.Message)) - se thu lai trong vong dong bo."
        }
    }
}
if (-not $token) {
    Say 'Thieu token dang nhap o dia.'
    exit 1
}

# ------------------------------------------------------------------ vao viec
# Uu tien o ao (rclone + WinFsp): may khong phai giu du lieu, chi cache nho.
$letter = ''
$cloudMode = $false
try { $cloudMode = Mount-CloudDrive } catch { Say "O ao loi: $($_.Exception.Message)" }
if ($cloudMode) {
    $letter = $script:CloudLetter
} else {
    Say 'Khong dung duoc o ao - lui ve VHDX (du lieu van dong bo may chu).'
    $letter = Mount-Drive
}
if (-not $letter) {
    Say 'Khong tao duoc o dia nao.'
    exit 1
}
$Root = "${letter}:\"
Say "O dia ${letter}: -> $Root"
# Mount xong moi go task/payload khoi C:; neu mount loi, task con lai de lan
# dang nhap sau thu lai.
Remove-MountTask

try { & (Join-Path $env:SystemRoot 'System32\ie4uinit.exe') -show | Out-Null } catch { }
if (-not $Auto) { Start-Process explorer.exe $Root }
if ($cloudMode) {
    # rclone giu o T: song; neu tien trinh chet thi mount lai.
    Watch-CloudDrive
    exit 0
}
# Don file tam tai xuong con sot lai neu lan truoc bi ngat giua chung.
try {
    Get-ChildItem -Path $Root -Recurse -File -Force -Filter '.aistvm-dl-*.tmp' -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
} catch { }

while ($true) {
    try {
        $list = Get-RemoteList $token
        if ($list.quota_mb) { $QuotaMb = [int]$list.quota_mb }
        # Day thay doi cuc bo (ke ca file vua copy co mtime cu) truoc, roi moi
        # keo thay doi tu may chu de khong ghi de mat file cuc bo.
        $pushed = Sync-Up $token $list.files $Root
        if ($pushed -gt 0) {
            try { $list = Get-RemoteList $token } catch { }
        }
        $pulled = Sync-Down $token $list.files $Root
        if ($pulled -or $pushed) {
            Say ("Dong bo: +{0} ve may, +{1} len may chu" -f $pulled, $pushed)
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
