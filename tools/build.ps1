param(
    [ValidateSet('windows-arm64', 'windows-x64', 'all')]
    [string]$Target = 'windows-arm64',
    [switch]$SkipTests,
    [switch]$NoZip,
    [switch]$NoInstaller
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist'
$rootExePath = Join-Path $dist 'KittyLaserCursor.exe'

function Get-PackageVersion {
    param([string]$PkgFile)
    $raw = Get-Content -LiteralPath $PkgFile -Raw -Encoding UTF8
    if ($raw -match 'version:\s*"([^"]+)"') {
        return $Matches[1]
    }
    throw "Could not parse version from $PkgFile"
}

function Get-HostTarget {
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
        return 'windows-arm64'
    }
    return 'windows-x64'
}

function Find-LlvmBinDir {
    param([string]$TargetTriple)
    $candidates = @()
    if ($env:BLOOD_CC -and (Test-Path $env:BLOOD_CC)) {
        $candidates += (Split-Path -Parent $env:BLOOD_CC)
    }
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vswhere) {
        $installs = & $vswhere -all -products * -property installationPath
        foreach ($inst in $installs) {
            if ($TargetTriple -eq 'windows-arm64') {
                $candidates += (Join-Path $inst 'VC\Tools\Llvm\ARM64\bin')
                $candidates += (Join-Path $inst 'VC\Tools\Llvm\x64\bin')
            } else {
                $candidates += (Join-Path $inst 'VC\Tools\Llvm\x64\bin')
                $candidates += (Join-Path $inst 'VC\Tools\Llvm\ARM64\bin')
            }
        }
    }
    $candidates += 'C:\Program Files\LLVM\bin'
    foreach ($dir in $candidates) {
        if ($dir -and (Test-Path (Join-Path $dir 'clang.exe')) -and (Test-Path (Join-Path $dir 'lld-link.exe'))) {
            return $dir
        }
    }
    throw 'Could not locate Clang 16+ and lld-link. Install Visual Studio Build Tools with LLVM/Clang or set $env:BLOOD_CC.'
}

function Find-IsccPath {
    $cmd = Get-Command 'ISCC.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
        "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
        "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path $p)) { return $p }
    }
    return $null
}

function Ensure-Utf8Bom {
    param([string]$FilePath)
    $bytes = [System.IO.File]::ReadAllBytes($FilePath)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        return
    }
    $bom = [byte[]](0xEF, 0xBB, 0xBF)
    $out = New-Object byte[] ($bom.Length + $bytes.Length)
    [System.Buffer]::BlockCopy($bom, 0, $out, 0, $bom.Length)
    [System.Buffer]::BlockCopy($bytes, 0, $out, $bom.Length, $bytes.Length)
    [System.IO.File]::WriteAllBytes($FilePath, $out)
}

function Embed-Win32Resources {
    param(
        [string]$ExeFile,
        [string]$IcoFile,
        [string]$ManifestFile
    )
    if (-not ('PeResourceEmbedder' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;

public static class PeResourceEmbedder {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr BeginUpdateResourceW(string pFileName, bool bDeleteExistingResources);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool UpdateResourceW(IntPtr hUpdate, IntPtr lpType, IntPtr lpName, ushort wLanguage, byte[] lpData, uint cbData);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool EndUpdateResourceW(IntPtr hUpdate, bool fDiscard);

    public static void Embed(string exePath, string icoPath, string manifestPath) {
        IntPtr h = BeginUpdateResourceW(exePath, false);
        if (h == IntPtr.Zero) throw new InvalidOperationException("BeginUpdateResourceW failed: " + Marshal.GetLastWin32Error());
        bool ok = false;
        try {
            byte[] manifest = File.ReadAllBytes(manifestPath);
            if (!UpdateResourceW(h, (IntPtr)24, (IntPtr)1, 0x0409, manifest, (uint)manifest.Length)) {
                throw new InvalidOperationException("UpdateResourceW(RT_MANIFEST) failed: " + Marshal.GetLastWin32Error());
            }

            byte[] ico = File.ReadAllBytes(icoPath);
            ushort count = BitConverter.ToUInt16(ico, 4);
            using (var ms = new MemoryStream())
            using (var bw = new BinaryWriter(ms)) {
                bw.Write((ushort)0);
                bw.Write((ushort)1);
                bw.Write(count);
                for (ushort i = 0; i < count; i++) {
                    int off = 6 + i * 16;
                    byte w = ico[off];
                    byte ht = ico[off + 1];
                    byte cc = ico[off + 2];
                    byte res = ico[off + 3];
                    ushort planes = BitConverter.ToUInt16(ico, off + 4);
                    ushort bpp = BitConverter.ToUInt16(ico, off + 6);
                    uint size = BitConverter.ToUInt32(ico, off + 8);
                    uint imgOff = BitConverter.ToUInt32(ico, off + 12);
                    ushort iconId = (ushort)(i + 1);

                    byte[] img = new byte[size];
                    Buffer.BlockCopy(ico, (int)imgOff, img, 0, (int)size);
                    if (!UpdateResourceW(h, (IntPtr)3, (IntPtr)iconId, 0x0409, img, size)) {
                        throw new InvalidOperationException("UpdateResourceW(RT_ICON) failed: " + Marshal.GetLastWin32Error());
                    }

                    bw.Write(w);
                    bw.Write(ht);
                    bw.Write(cc);
                    bw.Write(res);
                    bw.Write(planes);
                    bw.Write(bpp);
                    bw.Write(size);
                    bw.Write(iconId);
                }
                byte[] grp = ms.ToArray();
                if (!UpdateResourceW(h, (IntPtr)14, (IntPtr)101, 0x0409, grp, (uint)grp.Length)) {
                    throw new InvalidOperationException("UpdateResourceW(RT_GROUP_ICON) failed: " + Marshal.GetLastWin32Error());
                }
            }
            ok = true;
        } finally {
            if (!EndUpdateResourceW(h, !ok) && ok) {
                throw new InvalidOperationException("EndUpdateResourceW failed: " + Marshal.GetLastWin32Error());
            }
        }
    }
}
"@
    }
    $workFile = "$ExeFile.bin"
    Copy-Item -LiteralPath $ExeFile -Destination $workFile -Force
    try {
        for ($attempt = 1; $attempt -le 8; $attempt++) {
            try {
                [PeResourceEmbedder]::Embed($workFile, $IcoFile, $ManifestFile)
                Move-Item -LiteralPath $workFile -Destination $ExeFile -Force
                return
            } catch {
                if ($attempt -eq 8) { throw }
                Start-Sleep -Milliseconds (250 * $attempt)
            }
        }
    } finally {
        if (Test-Path -LiteralPath $workFile) { Remove-Item -LiteralPath $workFile -Force -ErrorAction SilentlyContinue }
    }
}

$version = Get-PackageVersion -PkgFile (Join-Path $root 'package.blood')
$hostTarget = Get-HostTarget
$targets = if ($Target -eq 'all') { @('windows-arm64', 'windows-x64') } else { @($Target) }
$iscc = if (-not $NoInstaller) { Find-IsccPath } else { $null }
if (-not $NoInstaller -and -not $iscc) {
    Write-Warning 'ISCC.exe (Inno Setup 6) not found; skipping installer generation. Install Inno Setup 6 or pass -NoInstaller.'
}

$origPath = $env:PATH
$origBloodCc = $env:BLOOD_CC

Push-Location $root
try {
    New-Item -ItemType Directory -Force $dist | Out-Null

    # Run check/test/lint once using host-preferred Clang
    $hostLlvm = Find-LlvmBinDir -TargetTriple $hostTarget
    $env:PATH = "$hostLlvm;$origPath"
    $env:BLOOD_CC = Join-Path $hostLlvm 'clang.exe'

    blood check
    if ($LASTEXITCODE -ne 0) { throw 'blood check failed' }

    if (-not $SkipTests) {
        blood test
        if ($LASTEXITCODE -ne 0) { throw 'blood test failed' }
        blood lint
        if ($LASTEXITCODE -ne 0) { throw 'blood lint failed' }
    }

    foreach ($t in $targets) {
        $archTag = if ($t -eq 'windows-arm64') { 'arm64' } else { 'x64' }
        $archDir = Join-Path $dist $archTag
        New-Item -ItemType Directory -Force $archDir | Out-Null
        $exePath = Join-Path $archDir 'KittyLaserCursor.exe'

        $llvmBin = Find-LlvmBinDir -TargetTriple $hostTarget
        $env:PATH = "$llvmBin;$origPath"
        $env:BLOOD_CC = Join-Path $llvmBin 'clang.exe'
        Write-Host "=== Building $t (v$version) ==="
        Write-Host "Using Clang: $env:BLOOD_CC"

        $stagingExe = Join-Path $archDir 'KittyLaserCursor.staging.exe'
        if (Test-Path $stagingExe) { Remove-Item -Force $stagingExe }

        blood build --target $t -o $stagingExe
        if ($LASTEXITCODE -ne 0) { throw "blood build --target $t failed" }

        Embed-Win32Resources `
            -ExeFile $stagingExe `
            -IcoFile (Join-Path $root 'Assets\AppIcon.ico') `
            -ManifestFile (Join-Path $root 'platform\app.manifest')

        Move-Item -LiteralPath $stagingExe -Destination $exePath -Force

        $bytes = [System.IO.File]::ReadAllBytes($exePath)
        $peOff = [BitConverter]::ToInt32($bytes, 0x3C)
        $machine = [BitConverter]::ToUInt16($bytes, $peOff + 4)
        $subsystem = [BitConverter]::ToUInt16($bytes, $peOff + 24 + 68)
        $expectedMachine = if ($t -eq 'windows-arm64') { 0xAA64 } else { 0x8664 }
        if ($machine -ne $expectedMachine) {
            throw ("Unexpected PE machine 0x{0:X4}, expected 0x{1:X4}" -f $machine, $expectedMachine)
        }
        Write-Host ("Verified PE ($archTag): machine=0x{0:X4} subsystem={1} size={2} bytes" -f $machine, $subsystem, $bytes.Length)

        $readobj = Join-Path $llvmBin 'llvm-readobj.exe'
        if (Test-Path -LiteralPath $readobj) {
            $imports = & $readobj --coff-imports $exePath | Select-String -Pattern '^\s*Name:\s+(\S+)' | ForEach-Object { $_.Matches[0].Groups[1].Value }
            $forbidden = $imports | Where-Object { $_ -match '^(vcruntime|msvcp|msvcr|concrt|vcomp)' }
            if ($forbidden) {
                throw "Forbidden non-OS runtime DLL import(s) in $archTag binary: $($forbidden -join ', ')"
            }
            Write-Host ("Verified PE imports ($archTag): {0} OS DLLs, 0 VC++ redistributable DLLs" -f $imports.Count)
        }

        if ($t -eq $hostTarget -or $targets.Count -eq 1) {
            if ($t -eq $hostTarget) {
                Copy-Item -LiteralPath $exePath -Destination $rootExePath -Force
            }
        }

        if (-not $NoZip) {
            $zipPath = Join-Path $dist "KittyLaserCursor-Windows-$archTag.zip"
            Compress-Archive -LiteralPath $exePath, (Join-Path $root 'LICENSE'), (Join-Path $root 'README.md') -DestinationPath $zipPath -Force
            $hash = Get-FileHash -LiteralPath $zipPath -Algorithm SHA256
            Write-Host "Archive   : $zipPath"
            Write-Host "SHA256    : $($hash.Hash)"
        }

        if ($iscc) {
            $issFile = Join-Path $root 'tools\installer\KittyLaserCursor.iss'
            $islFile = Join-Path $root 'tools\installer\ChineseSimplified.isl'
            Ensure-Utf8Bom -FilePath $issFile
            if (Test-Path $islFile) { Ensure-Utf8Bom -FilePath $islFile }

            & $iscc /Qp `
                "/DAppVersion=$version" `
                "/DAppArch=$archTag" `
                "/DSourceExe=$exePath" `
                "/DOutputDir=$dist" `
                $issFile
            if ($LASTEXITCODE -ne 0) { throw "ISCC failed for $archTag" }

            $setupPath = Join-Path $dist "KittyLaserCursor-$version-Setup-$archTag.exe"
            $setupInfo = Get-Item -LiteralPath $setupPath
            $setupHash = Get-FileHash -LiteralPath $setupPath -Algorithm SHA256
            Write-Host ("Installer : {0} ({1} bytes)" -f $setupPath, $setupInfo.Length)
            Write-Host "SHA256    : $($setupHash.Hash)"
        }
    }

    $releaseFiles = @()
    foreach ($name in @(
        "KittyLaserCursor-$version-Setup-arm64.exe",
        "KittyLaserCursor-$version-Setup-x64.exe",
        "KittyLaserCursor-Windows-arm64.zip",
        "KittyLaserCursor-Windows-x64.zip"
    )) {
        $fp = Join-Path $dist $name
        if (Test-Path -LiteralPath $fp) { $releaseFiles += $fp }
    }
    if ($releaseFiles.Count -gt 0) {
        $sumLines = foreach ($fp in $releaseFiles) {
            $h = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant()
            "$h  $(Split-Path -Leaf $fp)"
        }
        $sumsPath = Join-Path $dist 'SHA256SUMS.txt'
        [System.IO.File]::WriteAllText($sumsPath, ($sumLines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "Checksums : $sumsPath"
    }

    # Remove intermediate per-arch staging folders to keep dist/ clean
    foreach ($tmpDirName in @('arm64', 'x64')) {
        $p = Join-Path $dist $tmpDirName
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
    }
} finally {
    $env:PATH = $origPath
    $env:BLOOD_CC = $origBloodCc
    Pop-Location
}
