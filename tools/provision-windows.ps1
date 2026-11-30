<#
.SYNOPSIS
    Build the three files WindowsiOS needs on iPad, from an official
    Windows 11 ARM64 ISO, on a normal Windows PC.

.DESCRIPTION
    Produces, inside -OutDir:
        windows11.hvsparse   the 32 GB GPT disk image, holes removed
        code.fd              EDK2 aarch64 UEFI firmware (copied from QEMU)
        vars.fd              UEFI NVRAM variable store (copied from QEMU)

    Then copy all three to the iPad:
        Files app -> On My iPad -> Windows 11 -> Machines/Win11

    No QEMU, no Python, no Hyper-V required. A fixed VHD is built, Windows is
    applied into it with DISM, and the VHD (whose payload is raw disk bytes
    followed by a 512-byte footer) is packed straight into the iOS container.

.PARAMETER IsoPath
    Windows 11 24H2 ARM64 ISO. Must be the ARM64 edition.

.PARAMETER OutDir
    Output folder. Needs ~50 GB free (32 GB VHD + packed image).

.PARAMETER VirtioIso
    Optional virtio-win ISO; NetKVM w11/ARM64 drivers are injected so Windows
    gets a working NIC.

.PARAMETER QemuShareDir
    Optional folder holding edk2-aarch64-code.fd / edk2-arm-vars.fd. Auto-found
    under Program Files\qemu if omitted.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\provision-windows.ps1 `
        -IsoPath D:\Win11_24H2_ARM64.iso -VirtioIso D:\virtio-win.iso
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$IsoPath,
    [string]$OutDir = (Join-Path $PSScriptRoot 'win11-out'),
    [string]$VirtioIso = '',
    [int]$DiskGB = 32,
    [string]$QemuShareDir = '',
    [switch]$ReuseWim
)

$ErrorActionPreference = 'Stop'

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this from an elevated PowerShell (Run as Administrator).'
    }
}

function Get-FreeLetter {
    param([string[]]$Exclude = @())
    $used = @((Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue).Name) + $Exclude
    foreach ($l in @('S','T','U','V','W','X','Y','Z','Q','P','O','N','M','L','K','J','I','H','G','F','E','D')) {
        if ($used -notcontains $l) { return $l }
    }
    throw 'No free drive letter available.'
}

function Invoke-DiskPart {
    param([string]$Script)
    $tmp = Join-Path $env:TEMP ("dp_" + [guid]::NewGuid().ToString('N') + ".txt")
    Set-Content -Path $tmp -Value $Script -Encoding ASCII
    $p = Start-Process -FilePath diskpart.exe -ArgumentList "/s `"$tmp`"" -Wait -PassThru -NoNewWindow
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -ne 0) { throw "diskpart failed (exit $($p.ExitCode))" }
}

function Mount-Iso {
    param([string]$Path)
    $img = Mount-DiskImage -ImagePath $Path -PassThru
    $letter = ($img | Get-Volume).DriveLetter
    if (-not $letter) { throw "Could not mount $Path" }
    return [pscustomobject]@{ Image = $img; Letter = $letter }
}

# --- hvsparse writer (same format as host/hvsparse.c) -----------------------
$hvSource = @'
using System;
using System.IO;
using System.Text;

public static class HvSparse
{
    public const int Chunk = 8 << 20;

    // Reads src[0 .. src.Length - skipTail) and writes an HVSPARSE container.
    public static long Pack(string src, string dst, long skipTail)
    {
        long logical = new FileInfo(src).Length - skipTail;
        byte[] buf = new byte[Chunk];
        using (var input = new FileStream(src, FileMode.Open, FileAccess.Read, FileShare.Read, Chunk, FileOptions.SequentialScan))
        using (var output = new FileStream(dst, FileMode.Create, FileAccess.Write, FileShare.None, Chunk))
        using (var bw = new BinaryWriter(output, Encoding.ASCII))
        {
            bw.Write(Encoding.ASCII.GetBytes("HVSPARSE"));
            bw.Write(logical);

            long off = 0;
            while (off < logical)
            {
                int want = (int)Math.Min((long)Chunk, logical - off);
                input.Position = off;
                int got = 0;
                while (got < want)
                {
                    int n = input.Read(buf, got, want - got);
                    if (n <= 0) break;
                    got += n;
                }
                if (got <= 0) break;

                bool zero = true;
                for (int i = 0; i < got; i++) { if (buf[i] != 0) { zero = false; break; } }

                if (!zero)
                {
                    bw.Write(off);
                    bw.Write((long)got);
                    bw.Write(buf, 0, got);
                }
                off += got;
            }
            bw.Write(0L);
            bw.Write(0L);
        }
        return new FileInfo(dst).Length;
    }
}
'@

# --- main ------------------------------------------------------------------
Assert-Admin
if (-not (Test-Path $IsoPath)) { throw "ISO not found: $IsoPath" }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path

$vhd = Join-Path $OutDir 'win11.vhd'
$wim = Join-Path $OutDir 'install.wim'
$hv  = Join-Path $OutDir 'windows11.hvsparse'
$img = Join-Path $OutDir 'windows11.img'   # optional debug copy, not produced

if (Test-Path $vhd) { Remove-Item $vhd -Force }
if (Test-Path $hv)  { Remove-Item $hv  -Force }

Write-Host "[1/8] Mounting ISO..." -ForegroundColor Cyan
$iso = Mount-Iso $IsoPath
$srcRoot = "$($iso.Letter):\sources"

try {
    Write-Host "[2/8] Preparing install.wim..." -ForegroundColor Cyan
    $srcWim = Join-Path $srcRoot 'install.wim'
    $srcEsd = Join-Path $srcRoot 'install.esd'

    if ($ReuseWim -and (Test-Path $wim)) {
        Write-Host "      reusing existing $wim" -ForegroundColor DarkGray
    } elseif (Test-Path $srcWim) {
        Copy-Item $srcWim $wim -Force
    } elseif (Test-Path $srcEsd) {
        Write-Host '      install.esd found - exporting to WIM (takes a few minutes)...'
        $idx = 1
        try {
            $imgs = Get-WindowsImage -ImagePath $srcEsd
            $pro = $imgs | Where-Object { $_.ImageName -match 'Pro' } | Select-Object -First 1
            if ($pro) { $idx = $pro.ImageIndex }
        } catch { }
        & dism.exe /Export-Image /SourceImageFile:"$srcEsd" /SourceIndex:$idx /DestinationImageFile:"$wim" /Compress:max /CheckIntegrity
        if ($LASTEXITCODE -ne 0) { throw 'DISM Export-Image failed.' }
    } else {
        throw "No install.wim / install.esd under $srcRoot"
    }

    $index = 1
    try {
        $list = Get-WindowsImage -ImagePath $wim
        $pro = $list | Where-Object { $_.ImageName -match 'Pro' } | Select-Object -First 1
        if ($pro) { $index = $pro.ImageIndex }
        Write-Host ("      Edition: " + (($list | Where-Object ImageIndex -eq $index).ImageName))
    } catch { }

    $efiLetter = Get-FreeLetter
    $winLetter = Get-FreeLetter -Exclude $efiLetter
    Write-Host "[3/8] Creating ${DiskGB}GB fixed VHD (EFI=$efiLetter, Windows=$winLetter)..." -ForegroundColor Cyan
    Write-Host '      A fixed VHD is written out in full; this can take a few minutes.'

    $dp = @"
create vdisk file="$vhd" maximum=$($DiskGB * 1024) type=fixed
select vdisk file="$vhd"
attach vdisk
create partition efi size=100
format quick fs=fat32 label="System"
assign letter=$efiLetter
create partition msr size=16
create partition primary
format quick fs=ntfs label="Windows"
assign letter=$winLetter
exit
"@
    Invoke-DiskPart $dp

    Write-Host "[4/8] Applying Windows image (10-25 min)..." -ForegroundColor Cyan
    & dism.exe /Apply-Image /ImageFile:"$wim" /Index:$index /ApplyDir:"${winLetter}:\"
    if ($LASTEXITCODE -ne 0) { throw 'DISM Apply-Image failed.' }
    if (-not (Test-Path "${winLetter}:\Windows\System32\ntoskrnl.exe")) { throw 'Applied image looks incomplete.' }

    Write-Host "[5/8] Writing UEFI boot files..." -ForegroundColor Cyan
    & bcdboot.exe "${winLetter}:\Windows" /s "${efiLetter}:" /f UEFI
    if ($LASTEXITCODE -ne 0) { throw 'bcdboot failed.' }

    # bcdboot run from an x64 host can leave an x64 bootmgfw.efi behind. The VM boots
    # ARM64, so force the boot manager that came with the applied ARM64 image, on both
    # the vendor path and the removable-media fallback path EDK2 scans by itself.
    $armBoot = "${winLetter}:\Windows\Boot\EFI\bootmgfw.efi"
    $espBoot = "${efiLetter}:\EFI\Microsoft\Boot\bootmgfw.efi"
    $espFallbackDir = "${efiLetter}:\EFI\Boot"
    if (Test-Path $armBoot) {
        Copy-Item $armBoot $espBoot -Force
        New-Item -ItemType Directory -Force -Path $espFallbackDir | Out-Null
        Copy-Item $armBoot (Join-Path $espFallbackDir 'BOOTAA64.EFI') -Force
        Write-Host '      ARM64 bootmgfw.efi placed on the ESP (vendor + \EFI\Boot\BOOTAA64.EFI).' -ForegroundColor DarkGray
    } else {
        Write-Warning "No ARM64 bootmgfw.efi at $armBoot"
    }
    if (-not (Test-Path "${efiLetter}:\EFI\Microsoft\Boot\BCD")) { throw 'ESP has no BCD store.' }

    if ($VirtioIso) {
        Write-Host "[6/8] Injecting virtio NetKVM driver..." -ForegroundColor Cyan
        $vio = Mount-Iso $VirtioIso
        try {
            $drv = Join-Path "$($vio.Letter):\" 'NetKVM\w11\ARM64'
            if (Test-Path $drv) {
                & dism.exe /Image:"${winLetter}:\" /Add-Driver /Driver:"$drv" /Recurse
                if ($LASTEXITCODE -ne 0) { Write-Warning 'Driver injection failed; Windows will run without networking.' }
            } else {
                Write-Warning "NetKVM\w11\ARM64 not found on $VirtioIso"
            }
        } finally {
            Dismount-DiskImage -ImagePath $VirtioIso -ErrorAction SilentlyContinue | Out-Null
        }
    } else {
        Write-Host "[6/8] Skipping drivers (no -VirtioIso). Windows will have no network." -ForegroundColor Yellow
    }

    Write-Host "[6b/8] Bypassing TPM / Secure Boot / RAM checks..." -ForegroundColor Cyan
    & reg.exe load HKLM\WINIOS_OFF "${winLetter}:\Windows\System32\config\SYSTEM" | Out-Null
    try {
        foreach ($v in 'BypassTPMCheck','BypassSecureBootCheck','BypassRAMCheck','BypassCPUCheck') {
            & reg.exe add "HKLM\WINIOS_OFF\Setup\LabConfig" /v $v /t REG_DWORD /d 1 /f | Out-Null
        }
    } finally {
        & reg.exe unload HKLM\WINIOS_OFF | Out-Null
    }

    Write-Host "[7/8] Detaching VHD..." -ForegroundColor Cyan
    Invoke-DiskPart @"
select vdisk file="$vhd"
detach vdisk
exit
"@

    Write-Host "[8/8] Packing hvsparse (5-15 min)..." -ForegroundColor Cyan
    Add-Type -TypeDefinition $hvSource -Language CSharp
    $bytes = [HvSparse]::Pack($vhd, $hv, 512)
    Write-Host ("      windows11.hvsparse = {0:N2} GB" -f ($bytes / 1GB))
    Remove-Item $vhd -Force

    # Firmware
    if (-not $QemuShareDir) {
        foreach ($c in @("$env:ProgramFiles\qemu\share", "$env:ProgramFiles\qemu", "${env:ProgramFiles(x86)}\qemu\share")) {
            if (Test-Path (Join-Path $c 'edk2-aarch64-code.fd')) { $QemuShareDir = $c; break }
        }
    }
    if ($QemuShareDir -and (Test-Path (Join-Path $QemuShareDir 'edk2-aarch64-code.fd'))) {
        Copy-Item (Join-Path $QemuShareDir 'edk2-aarch64-code.fd') (Join-Path $OutDir 'code.fd') -Force
        Copy-Item (Join-Path $QemuShareDir 'edk2-arm-vars.fd')    (Join-Path $OutDir 'vars.fd') -Force
        Write-Host '      code.fd / vars.fd copied from QEMU.' -ForegroundColor Green
    } else {
        Write-Warning 'code.fd / vars.fd not found. Install QEMU for Windows (qemu.weilnetz.de) and copy share\qemu\edk2-aarch64-code.fd -> code.fd, edk2-arm-vars.fd -> vars.fd.'
    }

    Write-Host ''
    Write-Host 'Done. Files:' -ForegroundColor Green
    Get-ChildItem $OutDir | Select-Object Name, @{n='Size';e={'{0:N1} MB' -f ($_.Length/1MB)}} | Format-Table -AutoSize
    Write-Host ''
    Write-Host 'Copy all three into:  Files -> On My iPad -> Windows 11 -> Machines\Win11'
    Write-Host 'Then launch the app; the first start unpacks the image (~3-5 min).'
}
finally {
    Dismount-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue | Out-Null
    try {
        Invoke-DiskPart @"
select vdisk file="$vhd"
detach vdisk
exit
"@
    } catch { }
}
