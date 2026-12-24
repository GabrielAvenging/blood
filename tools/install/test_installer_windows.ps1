#Requires -Version 5.1
<#
.SYNOPSIS
    Empirical Windows self-test suite for tools/install/install.ps1, tools/install/uninstall.ps1,
    tools/install/package-windows.ps1, and the packaged archive layout.

.DESCRIPTION
    Runs strictly inside an isolated temporary directory and an isolated HKCU test
    registry subkey (deleted on exit) so the host's real HKCU\Environment registry
    key is NEVER modified (verified byte-for-byte before & after!).

    Proves empirically on live Windows NTFS (PowerShell 5.1 & pwsh 7+):
      1. PowerShell AST parse validation across all repo tools/install/*.ps1 (0 syntax errors).
      2. Pure unit tests of REG_EXPAND_SZ-preserving PATH add/remove/dedup, exact-match
         SHA256SUMS.txt parsing + conflict rejection, HTTPS enforcement, Zip-Slip +
         duplicate-destination guards, manifest containment, slot naming, and path_updated gating.
      3. Real Unicode-safe PE32+ mock blood.exe (v1 & v2), bdev.exe, orphan legacy.exe, and
         cross-arch ARM64 (0xAA64) mock PE32+ binaries compiled via clang.exe + lld-link.exe,
         packaged with tools/install/package-windows.ps1 (host-arch auto-detection, -Arch alias
         canonicalization, README.md inclusion, K2 sysroot.k2 + k2-std\<key>\std.pack validation, junk/.pdb filtering,
         SHA256SUMS.txt upsert, version split-brain rejection, single-arch + dual-arch
         packaging, and cross-arch 0xAA64 install.ps1 PE verification).
      4. Tampered SHA-256 fails closed (exit != 0) BEFORE extraction.
      5. Clean v1 install into a bracketed/spaced/Unicode root (`install [live] <lambda>`) +
         real NTFS rollback safety when a root file swap faults.
      6. Zero-downtime live upgrade (v1 -> v2) AND same-archive reinstall (v2 -> v2) while
         v1 bin\blood.exe is running AND holding real Win32 CreateFileMappingW/MapViewOfFile
         locks inside BOTH share\blood\std-store-<v1>\k2-std\<key>\test.pack AND legacy
         share\blood\std-store\k2-std\<key>\test.pack (plus v2 slot reuse while v2 pack is mapped).
      7. Mapped-store-resilient uninstall.ps1: preserves .blood-install-manifest.json and
         uninstall.ps1 when DeferredCount > 0 (clean retry after unlock!), preserves non-owned
         user files AND non-owned share\blood\std-store-* dirs, refuses portable-zip fallthrough,
         respects path_updated=false gating, and leaves real HKCU\Environment\Path untouched.
#>
[CmdletBinding()]
param(
    [string]$WorkDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "../.."))
$installScript = Join-Path $PSScriptRoot "install.ps1"
$uninstallScript = Join-Path $PSScriptRoot "uninstall.ps1"
$packageScript = Join-Path $PSScriptRoot "package-windows.ps1"

$passCount = 0
function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )
    if (-not $Condition) {
        throw "ASSERTION FAILED: $Message"
    }
    $script:passCount++
    Write-Host "  [PASS] $Message"
}

function Get-RegistryPathSnapshot {
    param([string]$SubKey = "Environment")
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($SubKey, $false)
    if ($null -eq $k) {
        return [pscustomobject]@{ Exists = $false; Kind = $null; Value = $null }
    }
    try {
        $val = $k.GetValue("Path", $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $kind = if ($null -ne $val) { $k.GetValueKind("Path") } else { $null }
        return [pscustomobject]@{ Exists = ($null -ne $val); Kind = $kind; Value = [string]$val }
    } finally {
        $k.Dispose()
    }
}

function Invoke-PwshSubprocess {
    param(
        [string[]]$Arguments
    )
    $pwshExe = (Get-Process -Id $PID).Path
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $pwshExe
    $quoted = foreach ($a in $Arguments) {
        if ($a -match '[\s"\[\]]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
    }
    $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass " + ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $p = [System.Diagnostics.Process]::Start($psi)
    try {
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        [void]$p.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $p.ExitCode
            Stdout   = $outTask.GetAwaiter().GetResult()
            Stderr   = $errTask.GetAwaiter().GetResult()
        }
    } finally {
        $p.Dispose()
    }
}

function ConvertTo-NormalizedProcessOutput {
    param([AllowNull()][string]$Text)
    if ($null -eq $Text) { return "" }
    # pwsh 7 formats redirected errors with ANSI color sequences and wraps long
    # lines at console width with '|' gutter markers; normalize so refusal-message
    # assertions match under both Windows PowerShell 5.1 and pwsh 7.
    $plain = $Text -replace '\x1b\[[0-9;?]*[ -/]*[@-~]', ''
    $plain = $plain -replace '\s*\|\s*', ' '
    return ($plain -replace '\s+', ' ')
}

function Find-TestClangExe {
    if (-not [string]::IsNullOrWhiteSpace($env:BLOOD_CC) -and (Test-Path -LiteralPath $env:BLOOD_CC)) {
        return $env:BLOOD_CC
    }
    $cmd = Get-Command "clang.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $isArm64 = ($env:PROCESSOR_ARCHITECTURE -eq "ARM64" -or $env:PROCESSOR_ARCHITEW6432 -eq "ARM64")
    $archSub = if ($isArm64) { "ARM64" } else { "x64" }
    $cands = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $cands.Add((Join-Path $env:USERPROFILE "scoop\apps\llvm\current\bin\clang.exe"))
    }
    $cands.Add("C:\Program Files\LLVM\bin\clang.exe")
    foreach ($ver in @("18", "2026", "2022")) {
        foreach ($ed in @("BuildTools", "Community", "Professional", "Enterprise", "Insiders")) {
            $cands.Add("C:\Program Files\Microsoft Visual Studio\$ver\$ed\VC\Tools\Llvm\$archSub\bin\clang.exe")
        }
        $cands.Add("C:\Program Files (x86)\Microsoft Visual Studio\$ver\BuildTools\VC\Tools\Llvm\$archSub\bin\clang.exe")
    }
    $cands.Add("C:\Program Files (x86)\LLVM\bin\clang.exe")
    foreach ($c in $cands) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    throw "clang.exe is required on PATH or in standard LLVM/VS/Scoop directories to compile real PE32+ mock blood.exe binaries."
}

function Get-HostWindowsCanonicalArch {
    if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64" -or $env:PROCESSOR_ARCHITEW6432 -eq "ARM64") {
        return "aarch64"
    }
    return "x86_64"
}

function Find-TestLldLinkExe {
    param([string]$ClangPath)
    $sibling = Join-Path ([System.IO.Path]::GetDirectoryName($ClangPath)) "lld-link.exe"
    if (Test-Path -LiteralPath $sibling) { return $sibling }
    $cmd = Get-Command "lld-link.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "lld-link.exe is required alongside clang.exe to link cross-arch mock PE32+ binaries."
}

function Compile-CrossArchMockPe {
    param(
        [Parameter(Mandatory = $true)][string]$Arch,
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$OutExe
    )
    $clangPath = Find-TestClangExe
    $lldPath = Find-TestLldLinkExe -ClangPath $clangPath
    $isArm64 = ($Arch -eq "aarch64" -or $Arch -eq "arm64")
    $triple = if ($isArm64) { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }
    $machine = if ($isArm64) { "ARM64" } else { "X64" }
    $objPath = "$OutExe.obj"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($SourcePath, "int _start(void) { return 0; }`n", $utf8NoBom)
    & $clangPath -c -O1 --target=$triple $SourcePath -o $objPath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to compile cross-arch mock object '$objPath' for $triple (exit $LASTEXITCODE)."
    }
    & $lldPath /NOLOGO /Brepro /SUBSYSTEM:CONSOLE /ENTRY:_start "/MACHINE:$machine" /NODEFAULTLIB "/OUT:$OutExe" $objPath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to link cross-arch mock PE32+ '$OutExe' for $machine (exit $LASTEXITCODE)."
    }
    Remove-Item -LiteralPath $objPath -Force -ErrorAction SilentlyContinue
}

function Compile-MockBloodExe {
    param(
        [string]$VersionBanner,
        [string]$SourcePath,
        [string]$OutExe,
        [string]$Arch = ""
    )
    $clangPath = Find-TestClangExe
    $targetArch = if ([string]::IsNullOrWhiteSpace($Arch)) { Get-HostWindowsCanonicalArch } else { $Arch }
    $targetTriple = if ($targetArch -eq "aarch64" -or $targetArch -eq "arm64") { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }

    $cSrc = @"
#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <wchar.h>

static void write_ready_w(const wchar_t *path) {
    HANDLE hf = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf != INVALID_HANDLE_VALUE) {
        const char msg[] = "ready\n";
        DWORD written = 0;
        WriteFile(hf, msg, (DWORD)(sizeof(msg) - 1), &written, NULL);
        CloseHandle(hf);
    }
}

int main(void) {
    int argc = 0;
    LPWSTR *argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (!argv) {
        return 10;
    }
    if (argc >= 2 && wcscmp(argv[1], L"--version") == 0) {
        printf("$VersionBanner\n");
        fflush(stdout);
        LocalFree(argv);
        return 0;
    }
    if (argc >= 4 && wcscmp(argv[1], L"--hold-lock") == 0) {
        HANDLE files[16];
        HANDLE maps[16];
        void *views[16];
        int count = 0;
        for (int i = 4; i < argc && count < 16; i++) {
            HANDLE hFile = CreateFileW(argv[i], GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
            if (hFile == INVALID_HANDLE_VALUE) {
                fprintf(stderr, "CreateFileW failed (%lu)\n", (unsigned long)GetLastError());
                LocalFree(argv);
                return 2;
            }
            HANDLE hMap = CreateFileMappingW(hFile, NULL, PAGE_READONLY, 0, 0, NULL);
            if (!hMap) {
                fprintf(stderr, "CreateFileMappingW failed (%lu)\n", (unsigned long)GetLastError());
                CloseHandle(hFile);
                LocalFree(argv);
                return 3;
            }
            void *view = MapViewOfFile(hMap, FILE_MAP_READ, 0, 0, 0);
            if (!view) {
                fprintf(stderr, "MapViewOfFile failed (%lu)\n", (unsigned long)GetLastError());
                CloseHandle(hMap);
                CloseHandle(hFile);
                LocalFree(argv);
                return 4;
            }
            files[count] = hFile;
            maps[count] = hMap;
            views[count] = view;
            count++;
        }
        write_ready_w(argv[2]);
        while (GetFileAttributesW(argv[3]) == INVALID_FILE_ATTRIBUTES) {
            Sleep(20);
        }
        for (int i = 0; i < count; i++) {
            UnmapViewOfFile(views[i]);
            CloseHandle(maps[i]);
            CloseHandle(files[i]);
        }
        LocalFree(argv);
        return 0;
    }
    if (argc >= 5 && wcscmp(argv[1], L"--exclusive-lock") == 0) {
        HANDLE hFile = CreateFileW(argv[4], GENERIC_READ, 0, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hFile == INVALID_HANDLE_VALUE) {
            fprintf(stderr, "exclusive CreateFileW failed (%lu)\n", (unsigned long)GetLastError());
            LocalFree(argv);
            return 5;
        }
        write_ready_w(argv[2]);
        while (GetFileAttributesW(argv[3]) == INVALID_FILE_ATTRIBUTES) {
            Sleep(20);
        }
        CloseHandle(hFile);
        LocalFree(argv);
        return 0;
    }
    printf("$VersionBanner\n");
    LocalFree(argv);
    return 0;
}
"@
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($SourcePath, $cSrc, $utf8NoBom)
    & $clangPath -O1 -fms-runtime-lib=dll "--target=$targetTriple" -fuse-ld=lld "-Wl,/Brepro,/NODEFAULTLIB:libcmt" $SourcePath -lmsvcrt -lucrt -lvcruntime -llegacy_stdio_definitions -lkernel32 -lshell32 -o $OutExe
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to compile mock PE32+ binary '$OutExe' with clang.exe (exit $LASTEXITCODE)."
    }
}

function Add-ExtraEntryToZipAndResign {
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string]$ChecksumsPath,
        [Parameter(Mandatory = $true)][string]$SourceFile,
        [Parameter(Mandatory = $true)][string]$EntryName
    )
    $zip = [System.IO.Compression.ZipFile]::Open($ZipPath, [System.IO.Compression.ZipArchiveMode]::Update)
    try {
        $entry = $zip.CreateEntry($EntryName, [System.IO.Compression.CompressionLevel]::Optimal)
        $entry.LastWriteTime = New-Object System.DateTimeOffset(2026, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
        $inStream = [System.IO.File]::OpenRead($SourceFile)
        $outStream = $entry.Open()
        try {
            $inStream.CopyTo($outStream)
        } finally {
            $outStream.Dispose()
            $inStream.Dispose()
        }
    } finally {
        $zip.Dispose()
    }
    $sha = Get-BloodFileSha256 -Path $ZipPath
    $name = [System.IO.Path]::GetFileName($ZipPath)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ChecksumsPath, "$sha  $name`n", $utf8NoBom)
    return $sha
}

$hkcuBefore = Get-RegistryPathSnapshot -SubKey "Environment"

$createdTemp = $false
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    $WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("blood-installer-test-" + [guid]::NewGuid().ToString('N'))
    $createdTemp = $true
}
$WorkDir = [System.IO.Path]::GetFullPath($WorkDir)
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

$testRegSubKey = "Software\BloodInstallerTest-" + [guid]::NewGuid().ToString('N')
$lockProc = $null
$v2MapProc = $null
$exclProc = $null

try {
    # Seed isolated HKCU test subkey with a REG_EXPAND_SZ Path containing %VAR% tokens
    $rk = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($testRegSubKey)
    try {
        $rk.SetValue("Path", "%SystemRoot%\system32;%USERPROFILE%\bin", [Microsoft.Win32.RegistryValueKind]::ExpandString)
    } finally {
        $rk.Dispose()
    }

    # -----------------------------------------------------------------------
    # 1. PowerShell AST syntax validation across all tools/install/*.ps1
    # -----------------------------------------------------------------------
    Write-Host "==> [1/7] PowerShell AST syntax validation (tools/install/*.ps1)"
    $psFiles = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter "*.ps1" | Sort-Object Name)
    Assert-True ($psFiles.Count -ge 4) "Found $($psFiles.Count) PowerShell scripts in tools/install/"
    foreach ($pf in $psFiles) {
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($pf.FullName, [ref]$tokens, [ref]$parseErrors)
        Assert-True ($parseErrors.Count -eq 0) "AST parse 0 syntax errors: $($pf.Name)"
    }

    # -----------------------------------------------------------------------
    # 2. Pure unit tests (dot-sourced from install.ps1 & uninstall.ps1)
    # -----------------------------------------------------------------------
    Write-Host "==> [2/7] Pure unit tests (PATH REG_EXPAND_SZ, SHA256SUMS, HTTPS, Zip-Slip, duplicates, slots, gating)"
    . $installScript
    . $uninstallScript

    $expandedDefaultBin = [System.Environment]::ExpandEnvironmentVariables("%LOCALAPPDATA%\Programs\Blood\bin")
    $baseRaw = "%SystemRoot%\system32;%USERPROFILE%\bin"

    $r1 = Add-BloodUserPathEntry -RawPath $baseRaw -EntryToAdd "%LOCALAPPDATA%\Programs\Blood\bin" -ExpandedEntry $expandedDefaultBin
    Assert-True ($r1.Changed -eq $true) "Add-BloodUserPathEntry appends Blood bin to unexpanded REG_EXPAND_SZ PATH"
    Assert-True ($r1.NewValue -eq "%SystemRoot%\system32;%USERPROFILE%\bin;%LOCALAPPDATA%\Programs\Blood\bin") "Add-BloodUserPathEntry preserves existing %VAR% tokens verbatim"

    $r2 = Add-BloodUserPathEntry -RawPath $r1.NewValue -EntryToAdd "%localappdata%\programs\blood\bin\" -ExpandedEntry $expandedDefaultBin
    Assert-True ($r2.Changed -eq $false) "Add-BloodUserPathEntry deduplicates case-insensitively with trailing slash"

    $r3 = Add-BloodUserPathEntry -RawPath ("%SystemRoot%\system32;$expandedDefaultBin\") -EntryToAdd "%LOCALAPPDATA%\Programs\Blood\bin" -ExpandedEntry $expandedDefaultBin
    Assert-True ($r3.Changed -eq $false) "Add-BloodUserPathEntry deduplicates raw %LOCALAPPDATA% form against already-expanded path"

    $u1 = Remove-BloodUserPathEntry -RawPath $r1.NewValue -EntriesToRemove @("%LOCALAPPDATA%\Programs\Blood\bin", $expandedDefaultBin)
    Assert-True ($u1.Changed -eq $true -and $u1.NewValue -eq $baseRaw) "Remove-BloodUserPathEntry removes Blood entry while preserving %SystemRoot% and %USERPROFILE%"

    $u2 = Remove-BloodUserPathEntry -RawPath ("%SystemRoot%\system32;$expandedDefaultBin\;%USERPROFILE%\bin") -EntriesToRemove @("%LOCALAPPDATA%\Programs\Blood\bin")
    Assert-True ($u2.Changed -eq $true -and $u2.NewValue -eq $baseRaw) "Remove-BloodUserPathEntry removes expanded entry when given raw %LOCALAPPDATA% token"

    $u3 = Remove-BloodUserPathEntry -RawPath $baseRaw -EntriesToRemove @("%LOCALAPPDATA%\Programs\Blood\bin")
    Assert-True ($u3.Changed -eq $false -and $u3.NewValue -eq $baseRaw) "Remove-BloodUserPathEntry is idempotent when entry is absent"

    $sampleSums = "# comment`n" + ("a" * 64) + "  blood-0.0.1-windows-x86_64.zip`n" + ("c" * 64) + " *subdir/blood-0.0.2-windows-x86_64.zip`n" + ("B" * 64) + " *blood-0.0.2-windows-x86_64.zip`n" + ("d" * 64) + "  ./blood-0.0.3-windows-x86_64.zip`n"
    Assert-True ((Find-BloodArchiveChecksum -ChecksumsContent $sampleSums -ArchiveFileName "blood-0.0.1-windows-x86_64.zip") -eq ("a" * 64)) "Find-BloodArchiveChecksum parses standard sha256sum entry"
    Assert-True ((Find-BloodArchiveChecksum -ChecksumsContent $sampleSums -ArchiveFileName "BLOOD-0.0.2-WINDOWS-X86_64.ZIP") -eq ("b" * 64)) "Find-BloodArchiveChecksum ignores subdir/ entry and matches exact filename case-insensitively"
    Assert-True ((Find-BloodArchiveChecksum -ChecksumsContent $sampleSums -ArchiveFileName "blood-0.0.3-windows-x86_64.zip") -eq ("d" * 64)) "Find-BloodArchiveChecksum accepts optional ./ prefix"
    $subdirOnlySums = ("e" * 64) + "  evil/blood-0.0.2-windows-x86_64.zip`n"
    Assert-True ($null -eq (Find-BloodArchiveChecksum -ChecksumsContent $subdirOnlySums -ArchiveFileName "blood-0.0.2-windows-x86_64.zip")) "Find-BloodArchiveChecksum rejects subdir-only basename spoofing"
    Assert-True ($null -eq (Find-BloodArchiveChecksum -ChecksumsContent $sampleSums -ArchiveFileName "missing.zip")) "Find-BloodArchiveChecksum returns null for missing archive"

    $conflictThrew = $false
    try {
        $conflictSums = ("a" * 64) + "  blood-0.0.2-windows-x86_64.zip`n" + ("b" * 64) + "  blood-0.0.2-windows-x86_64.zip`n"
        [void](Find-BloodArchiveChecksum -ChecksumsContent $conflictSums -ArchiveFileName "blood-0.0.2-windows-x86_64.zip")
    } catch {
        $conflictThrew = ($_.Exception.Message -match 'conflicting')
    }
    Assert-True $conflictThrew "Find-BloodArchiveChecksum fails closed on conflicting duplicate digests"

    $shaLockPath = Join-Path $WorkDir "archive-hash-lock.bin"
    [System.IO.File]::WriteAllBytes($shaLockPath, [byte[]]@(1, 2, 3, 4, 5))
    $shaLockExpected = Get-BloodFileSha256 -Path $shaLockPath
    $shaLockSums = Join-Path $WorkDir "archive-hash-lock-sums.txt"
    $shaLockRoot = Join-Path $WorkDir "install-archive-hash-lock"
    [System.IO.File]::WriteAllText($shaLockSums, "$shaLockExpected  archive-hash-lock.bin`n")
    $shaWriter = [System.IO.File]::Open($shaLockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try {
        $shaShareRejected = $false
        try { [void](Get-BloodFileSha256 -Path $shaLockPath) } catch { $shaShareRejected = $true }
        Assert-True $shaShareRejected "Get-BloodFileSha256 rejects concurrent writer during archive verification"
        $copyShareRejected = $false
        try {
            [void](Invoke-BloodInstall -ArchivePath $shaLockPath -ChecksumsPath $shaLockSums -InstallRoot $shaLockRoot -NoPathUpdate -SkipDoctor)
        } catch { $copyShareRejected = ($_.Exception.GetBaseException() -is [System.IO.IOException]) }
        Assert-True $copyShareRejected "Offline archive snapshot rejects an already open writer"
        Assert-True (-not (Test-Path -LiteralPath $shaLockRoot)) "Concurrent writer refusal leaves install root absent"
    } finally { $shaWriter.Dispose() }
    Assert-True ((Get-BloodFileSha256 -Path $shaLockPath) -eq $shaLockExpected) "Get-BloodFileSha256 hashes after writer closes"

    # Mark the oversized fixture sparse through its owned handle; this needs no
    # elevation and avoids allocating a real 512 MiB file for the refusal test.
    if (-not ('BloodInstallerTestSparse' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class BloodInstallerTestSparse {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(SafeFileHandle file, uint code,
        IntPtr input, uint inputSize, IntPtr output, uint outputSize,
        out uint returned, IntPtr overlapped);
}
'@
    }
    $largeArchive = Join-Path $WorkDir "blood-0.0.1-windows-x86_64.zip"
    $largeSums = Join-Path $WorkDir "large-archive-sums.txt"
    $largeRoot = Join-Path $WorkDir "install-large-archive"
    $largeFile = [System.IO.File]::Create($largeArchive)
    try {
        $returned = [uint32]0
        if (-not [BloodInstallerTestSparse]::DeviceIoControl($largeFile.SafeFileHandle, 0x900c4,
                [IntPtr]::Zero, 0, [IntPtr]::Zero, 0, [ref]$returned, [IntPtr]::Zero)) {
            throw [System.ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error())
        }
        $largeFile.SetLength(512MB + 1)
    } finally { $largeFile.Dispose() }
    [System.IO.File]::WriteAllText($largeSums, ("0" * 64) + "  " + [System.IO.Path]::GetFileName($largeArchive) + "`n")
    $largeRejected = $false
    try {
        [void](Invoke-BloodInstall -ArchivePath $largeArchive -ChecksumsPath $largeSums -InstallRoot $largeRoot -NoPathUpdate -SkipDoctor)
    } catch { $largeRejected = ($_.Exception.Message -match 'Archive exceeds maximum size of 536870912 bytes') }
    Assert-True $largeRejected "Offline archive snapshot rejects a sparse file above 512 MiB before hashing"
    Assert-True (-not (Test-Path -LiteralPath $largeRoot)) "Oversized offline archive leaves install root absent"

    Assert-True ($null -ne (Assert-BloodHttpsUrl -Url "https://github.com/anomalyco/blood/releases/download/v0.0.2/blood-0.0.2-windows-x86_64.zip")) "Assert-BloodHttpsUrl accepts https:// URL"
    $httpRejected = $false
    try {
        [void](Assert-BloodHttpsUrl -Url "http://example.com/blood.zip")
    } catch {
        $httpRejected = ($_.Exception.Message -match 'non-HTTPS')
    }
    Assert-True $httpRejected "Assert-BloodHttpsUrl rejects http:// URL"

    # Reject duplicate normalized ZIP destinations (case-insensitive collision on NTFS)
    $dupZipPath = Join-Path $WorkDir "dup-dest.zip"
    $dupZip = [System.IO.Compression.ZipFile]::Open($dupZipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $e1 = $dupZip.CreateEntry("bin/blood.exe")
        $s1 = $e1.Open(); $s1.WriteByte(65); $s1.Dispose()
        $e2 = $dupZip.CreateEntry("BIN/BLOOD.EXE")
        $s2 = $e2.Open(); $s2.WriteByte(66); $s2.Dispose()
    } finally {
        $dupZip.Dispose()
    }
    $dupRejected = $false
    try {
        Expand-BloodVerifiedArchive -ZipPath $dupZipPath -StageDir (Join-Path $WorkDir "dup-stage")
    } catch {
        $dupRejected = ($_.Exception.Message -match 'duplicate')
    }
    Assert-True $dupRejected "Expand-BloodVerifiedArchive rejects duplicate normalized ZIP destinations"

    # Long-path archive extraction regression: MAX_PATH-exceeding entry must extract on PS 5.1 & pwsh 7
    $longZipPath = Join-Path $WorkDir "long-dest.zip"
    $longEntry = "share/blood/std-store/" + ("x" * 80) + "/" + ("y" * 80) + "/" + ("z" * 80) + "/proof.lock"
    $longZip = [System.IO.Compression.ZipFile]::Open($longZipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $longZipEntry = $longZip.CreateEntry($longEntry)
        $longZipStream = $longZipEntry.Open()
        try { $longZipStream.WriteByte(65) } finally { $longZipStream.Dispose() }
    } finally {
        $longZip.Dispose()
    }
    $longStage = Join-Path $WorkDir "long-stage"
    $longStageExtended = ConvertTo-BloodExtendedPath -Path $longStage
    $longCleanupOk = $false
    try {
        Expand-BloodVerifiedArchive -ZipPath $longZipPath -StageDir $longStage
        $longDest = [System.IO.Path]::GetFullPath((Join-Path $longStage ($longEntry.Replace('/', '\'))))
        Assert-True ($longDest.Length -gt 260) "Long-path regression destination exceeds MAX_PATH ($($longDest.Length) chars)"
        Assert-True ([System.IO.File]::Exists((ConvertTo-BloodExtendedPath -Path $longDest))) "Expand-BloodVerifiedArchive extracts archive entry beyond MAX_PATH"
    } finally {
        try {
            Remove-BloodPathForce -Root $WorkDir -Path $longStage
            $longCleanupOk = -not [System.IO.Directory]::Exists($longStageExtended)
        } catch {}
        if (-not $longCleanupOk -and [System.IO.Directory]::Exists($longStageExtended)) {
            try { [System.IO.Directory]::Delete($longStageExtended, $true) } catch {}
        }
        Remove-Item -LiteralPath $longZipPath -Force -ErrorAction SilentlyContinue
    }
    Assert-True $longCleanupOk "Remove-BloodPathForce removes long-path staged extraction tree"

    Assert-True ((ConvertTo-BloodExtendedPath -Path "C:\tmp\stage\proof.lock") -eq "\\?\C:\tmp\stage\proof.lock") "ConvertTo-BloodExtendedPath prefixes local drive path"
    Assert-True ((ConvertTo-BloodExtendedPath -Path "\\?\C:\tmp\stage\proof.lock") -eq "\\?\C:\tmp\stage\proof.lock") "ConvertTo-BloodExtendedPath leaves extended path unchanged"
    Assert-True ((ConvertTo-BloodExtendedPath -Path "\\server\share\proof.lock") -eq "\\?\UNC\server\share\proof.lock") "ConvertTo-BloodExtendedPath converts UNC path"
    Assert-True ((ConvertTo-BloodExtendedPath -Path "\\.\pipe\blood") -eq "\\.\pipe\blood") "ConvertTo-BloodExtendedPath leaves device paths unchanged"
    Assert-True ((ConvertTo-BloodExtendedPath -Path "/tmp/blood/proof.lock") -eq "/tmp/blood/proof.lock") "ConvertTo-BloodExtendedPath leaves non-Windows paths unchanged"
    Assert-True ((ConvertTo-BloodExtendedPath -Path "relative\proof.lock") -eq "relative\proof.lock") "ConvertTo-BloodExtendedPath leaves relative paths unchanged"
    Assert-True ((ConvertTo-BloodExtendedPath -Path "") -eq "") "ConvertTo-BloodExtendedPath leaves empty path unchanged"

    # Pure drive-root path construction (never touches R:\): extended drive roots keep their
    # rooted separator, containment uses one child separator, and ancestors stay rooted.
    $driveChain = Get-BloodOwnedPathChain -Root "R:\" -Path "R:\temp\blood-dl-12345\stage"
    Assert-True ($driveChain.RootPath -eq "\\?\R:\") "Get-BloodOwnedPathChain keeps extended drive root rooted (\\?\R:\)"
    Assert-True ($driveChain.FullPath -eq "\\?\R:\temp\blood-dl-12345\stage") "Get-BloodOwnedPathChain extends drive-root child with a single separator"
    Assert-True ($driveChain.RelativePath -eq "temp\blood-dl-12345\stage") "Get-BloodOwnedPathChain extracts drive-root relative path without dropping characters"
    Assert-True ($driveChain.Ancestors.Count -eq 3 -and $driveChain.Ancestors[0] -eq "\\?\R:\" -and $driveChain.Ancestors[1] -eq "\\?\R:\temp" -and $driveChain.Ancestors[2] -eq "\\?\R:\temp\blood-dl-12345") "Get-BloodOwnedPathChain constructs rooted drive-root ancestors with single separators"
    $driveExtChain = Get-BloodOwnedPathChain -Root "\\?\R:\" -Path "\\?\R:\temp\stage\"
    Assert-True ($driveExtChain.RootPath -eq "\\?\R:\" -and $driveExtChain.FullPath -eq "\\?\R:\temp\stage" -and $driveExtChain.RelativePath -eq "temp\stage" -and $driveExtChain.Ancestors.Count -eq 2 -and $driveExtChain.Ancestors[1] -eq "\\?\R:\temp") "Get-BloodOwnedPathChain normalizes extended drive root before trimming"
    $trimChain = Get-BloodOwnedPathChain -Root "C:\tmp\blood\" -Path "C:\tmp\blood\share\blood\std-store\"
    Assert-True ($trimChain.RootPath -eq "\\?\C:\tmp\blood" -and $trimChain.FullPath -eq "\\?\C:\tmp\blood\share\blood\std-store" -and $trimChain.RelativePath -eq "share\blood\std-store") "Get-BloodOwnedPathChain trims non-root trailing separators"

    $missingCleanupPath = Join-Path $WorkDir "missing-cleanup-path"
    Remove-BloodPathForce -Root $WorkDir -Path $missingCleanupPath
    Assert-True (-not [System.IO.Directory]::Exists($missingCleanupPath)) "Remove-BloodPathForce treats missing path as a no-op"

    # Read-only clearing: read-only files and directories must be deleted, not deferred.
    $readOnlyRoot = Join-Path $WorkDir "readonly-cleanup-root"
    $readOnlyNested = Join-Path $readOnlyRoot "nested"
    New-Item -ItemType Directory -Force -Path $readOnlyNested | Out-Null
    $readOnlyFile = Join-Path $readOnlyNested "readonly.txt"
    [System.IO.File]::WriteAllText($readOnlyFile, "readonly-content")
    [System.IO.File]::SetAttributes($readOnlyFile, [System.IO.FileAttributes]::ReadOnly)
    [System.IO.File]::SetAttributes($readOnlyNested, [System.IO.FileAttributes]::ReadOnly)
    Assert-True (([System.IO.File]::GetAttributes($readOnlyFile) -band [System.IO.FileAttributes]::ReadOnly) -ne 0) "Read-only cleanup fixture has ReadOnly attribute set"
    Remove-BloodPathForce -Root $WorkDir -Path $readOnlyRoot
    Assert-True (-not (Test-Path -LiteralPath $readOnlyRoot)) "Remove-BloodPathForce clears ReadOnly attributes and removes file/directory tree"

    $junctionTarget = Join-Path $WorkDir "junction-target"
    $junctionTree = Join-Path $WorkDir "junction-tree"
    New-Item -ItemType Directory -Force -Path $junctionTarget, $junctionTree | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $junctionTarget "keep.txt"), "keep")
    $junctionLink = Join-Path $junctionTree "link"
    & $env:ComSpec /c "mklink /J `"$junctionLink`" `"$junctionTarget`"" | Out-Null
    Assert-True (Test-Path -LiteralPath $junctionLink) "Test setup created directory junction"
    Remove-BloodPathForce -Root $WorkDir -Path $junctionTree
    Assert-True (-not (Test-Path -LiteralPath $junctionTree)) "Remove-BloodPathForce removes tree containing junction"
    Assert-True (Test-Path -LiteralPath (Join-Path $junctionTarget "keep.txt")) "Remove-BloodPathForce does not follow junction into target"

    # Long-path installer slot cleanup (inactive old std-store slot under MAX_PATH limit)
    $slotCleanupRoot = Join-Path $WorkDir "slot-cleanup-root"
    $oldSlotFull = Join-Path $slotCleanupRoot "share\blood\std-store-0.0.1-abcdef012345"
    $oldDeepRel = "k2-std\" + ("q" * 80) + "\" + ("r" * 80) + "\" + ("s" * 80) + "\proofs"
    $oldDeepDir = Join-Path $oldSlotFull $oldDeepRel
    $oldDeepFile = Join-Path $oldDeepDir "proof.lock"
    New-BloodDirectoryForce -Path $oldDeepDir
    [System.IO.File]::WriteAllBytes((ConvertTo-BloodExtendedPath -Path $oldDeepFile), [byte[]]@(1))
    Assert-True ($oldDeepFile.Length -gt 260) "Long-path cleanup fixture exceeds MAX_PATH ($($oldDeepFile.Length) chars)"
    Remove-BloodTombstones -Root $slotCleanupRoot -ActiveStdStoreSlot "std-store-0.0.2-abcdef012345" -OwnedFiles @() -OwnedDirs @() -OwnedTombstones @()
    $oldSlotTombs = @(Get-ChildItem -LiteralPath (Join-Path $slotCleanupRoot "share\blood") -Filter ".std-store-*.old-*" -Force -ErrorAction SilentlyContinue)
    Assert-True ($oldSlotTombs.Count -eq 0) "Remove-BloodTombstones removed the old-slot tombstone after rename (not just renamed it)"
    Assert-True (-not [System.IO.Directory]::Exists((ConvertTo-BloodExtendedPath -Path $oldSlotFull))) "Remove-BloodTombstones reaps long-path inactive std-store slot"

    # Intermediate reparse point (junction) must refuse recursive cleanup without changing outside target
    $ancestorRoot = Join-Path $WorkDir "ancestor-reparse-root"
    $ancestorOutside = Join-Path $WorkDir "ancestor-reparse-outside"
    $ancestorShare = Join-Path $ancestorRoot "share"
    New-Item -ItemType Directory -Force -Path $ancestorShare, $ancestorOutside | Out-Null
    $ancestorSlotName = "std-store-0.0.1-abcdef012345"
    $ancestorOutsideSlot = Join-Path $ancestorOutside $ancestorSlotName
    New-Item -ItemType Directory -Force -Path $ancestorOutsideSlot | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $ancestorOutsideSlot "keep.txt"), "keep-outside")
    $ancestorJunction = Join-Path $ancestorShare "blood"
    & $env:ComSpec /c "mklink /J `"$ancestorJunction`" `"$ancestorOutside`"" | Out-Null
    Assert-True (Test-Path -LiteralPath $ancestorJunction) "Test setup created intermediate share\blood junction"
    $ancestorRefused = $false
    try {
        Remove-BloodPathForce -Root $ancestorRoot -Path (Join-Path $ancestorJunction $ancestorSlotName)
    } catch {
        $ancestorRefused = ($_.Exception.Message -match 'reparse point')
    }
    Assert-True $ancestorRefused "Remove-BloodPathForce refuses cleanup through intermediate junction ancestor"
    Assert-True (Test-Path -LiteralPath (Join-Path $ancestorOutsideSlot "keep.txt")) "Remove-BloodPathForce left outside junction target unchanged"
    Remove-BloodTombstones -Root $ancestorRoot -ActiveStdStoreSlot "std-store-0.0.2-abcdef012345" -OwnedFiles @() -OwnedDirs @() -OwnedTombstones @()
    Assert-True (Test-Path -LiteralPath (Join-Path $ancestorOutsideSlot "keep.txt")) "Remove-BloodTombstones refused inactive slot reap through intermediate junction"
    $ancestorTombs = @(Get-ChildItem -LiteralPath $ancestorOutside -Filter ".*.old-*" -Force -ErrorAction SilentlyContinue)
    Assert-True ($ancestorTombs.Count -eq 0) "Remove-BloodTombstones did not rename or tombstone outside junction target"
    [System.IO.Directory]::Delete((ConvertTo-BloodExtendedPath -Path $ancestorJunction), $false)
    Remove-BloodPathForce -Root $WorkDir -Path $ancestorRoot
    Remove-BloodPathForce -Root $WorkDir -Path $ancestorOutside

    # Long-path uninstall helper preserves locked-file deferral and removes after unlock
    $uninstallSlotRoot = Join-Path $WorkDir "uninstall-long-path-root"
    $uninstallSlotDir = Join-Path $uninstallSlotRoot "share\blood\std-store-0.0.1-abcdef012345"
    $uninstallDeepRel = "k2-std\" + ("u" * 80) + "\" + ("v" * 80) + "\" + ("w" * 80)
    $uninstallDeepDir = Join-Path $uninstallSlotDir $uninstallDeepRel
    $uninstallDeepFile = Join-Path $uninstallDeepDir "proof.lock"
    New-BloodDirectoryForce -Path $uninstallDeepDir
    [System.IO.File]::WriteAllBytes((ConvertTo-BloodExtendedPath -Path $uninstallDeepFile), [byte[]]@(1))
    Assert-True ($uninstallDeepFile.Length -gt 260) "Long-path uninstall fixture exceeds MAX_PATH ($($uninstallDeepFile.Length) chars)"
    $lockStream = [System.IO.File]::Open((ConvertTo-BloodExtendedPath -Path $uninstallDeepFile), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $lockedRemoved = Remove-BloodDirectoryItem -Root $uninstallSlotRoot -DirPath $uninstallSlotDir
        Assert-True (-not $lockedRemoved) "Remove-BloodDirectoryItem defers long-path directory containing locked file"
        Assert-True ([System.IO.Directory]::Exists((ConvertTo-BloodExtendedPath -Path $uninstallSlotDir))) "Locked long-path directory remains after deferred removal"
    } finally {
        $lockStream.Dispose()
    }
    Assert-True (Remove-BloodDirectoryItem -Root $uninstallSlotRoot -DirPath $uninstallSlotDir) "Remove-BloodDirectoryItem removes long-path directory after unlock"
    Assert-True (-not [System.IO.Directory]::Exists((ConvertTo-BloodExtendedPath -Path $uninstallSlotDir))) "Long-path directory is gone after uninstall retry"

    # Uninstaller recursive cleanup must also refuse an intermediate junction ancestor
    $unAncRoot = Join-Path $WorkDir "uninstall-ancestor-root"
    $unAncOutside = Join-Path $WorkDir "uninstall-ancestor-outside"
    $unAncShare = Join-Path $unAncRoot "share"
    New-Item -ItemType Directory -Force -Path $unAncShare, $unAncOutside | Out-Null
    $unAncSlotName = "std-store-0.0.1-abcdef012345"
    $unAncOutsideSlot = Join-Path $unAncOutside $unAncSlotName
    New-Item -ItemType Directory -Force -Path $unAncOutsideSlot | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $unAncOutsideSlot "keep.txt"), "keep-outside")
    $unAncJunction = Join-Path $unAncShare "blood"
    & $env:ComSpec /c "mklink /J `"$unAncJunction`" `"$unAncOutside`"" | Out-Null
    Assert-True (Test-Path -LiteralPath $unAncJunction) "Test setup created uninstall intermediate share\blood junction"
    $unAncRefused = $false
    try {
        [void](Remove-BloodDirectoryItem -Root $unAncRoot -DirPath (Join-Path $unAncJunction $unAncSlotName))
    } catch {
        $unAncRefused = ($_.Exception.Message -match 'reparse point')
    }
    Assert-True $unAncRefused "Remove-BloodDirectoryItem refuses cleanup through intermediate junction ancestor"
    Assert-True (Test-Path -LiteralPath (Join-Path $unAncOutsideSlot "keep.txt")) "Remove-BloodDirectoryItem left outside junction target unchanged"
    [System.IO.Directory]::Delete((ConvertTo-BloodExtendedPath -Path $unAncJunction), $false)
    Remove-BloodPathForce -Root $WorkDir -Path $unAncRoot
    Remove-BloodPathForce -Root $WorkDir -Path $unAncOutside

    # Linked installation root (junction) must fail closed before install/uninstall mutations,
    # leaving intact files, manifest, and bin files unchanged.
    $linkedTarget = Join-Path $WorkDir "linked-root-target"
    $linkedBin = Join-Path $linkedTarget "bin"
    New-Item -ItemType Directory -Force -Path $linkedBin | Out-Null
    $linkedIntact = Join-Path $linkedTarget "intact.txt"
    $linkedBinExe = Join-Path $linkedBin "blood.exe"
    $linkedManifest = Join-Path $linkedTarget ".blood-install-manifest.json"
    $linkedUninstall = Join-Path $linkedTarget "uninstall.ps1"
    [System.IO.File]::WriteAllText($linkedIntact, "keep-intact")
    [System.IO.File]::WriteAllText($linkedBinExe, "keep-exe")
    [System.IO.File]::WriteAllText($linkedUninstall, "throw 'should-not-run'")
    $linkedManifestObj = [ordered]@{
        schema_version = 1
        product = "blood"
        version = "0.0.1"
        path_updated = $false
        owned_files = @("intact.txt", "bin\blood.exe", "uninstall.ps1")
        owned_dirs = @()
        owned_tombstones = @()
    }
    [System.IO.File]::WriteAllText($linkedManifest, ($linkedManifestObj | ConvertTo-Json -Depth 4))
    $linkedManifestBefore = [System.IO.File]::ReadAllText($linkedManifest)
    $linkedRoot = Join-Path $WorkDir "linked-install-root"
    & $env:ComSpec /c "mklink /J `"$linkedRoot`" `"$linkedTarget`"" | Out-Null
    Assert-True (Test-Path -LiteralPath $linkedRoot) "Test setup created linked installation root junction"
    $linkedInstallRefused = $false
    try {
        [void](Invoke-BloodInstall -ArchivePath (Join-Path $WorkDir "missing-linked.zip") -ChecksumsPath (Join-Path $WorkDir "missing-linked-sums.txt") -InstallRoot $linkedRoot -NoPathUpdate -SkipDoctor)
    } catch {
        $linkedInstallRefused = ($_.Exception.Message -match 'reparse point')
    }
    Assert-True $linkedInstallRefused "Invoke-BloodInstall rejects reparse installation root before archive or mutation"
    $linkedUninstallRefused = $false
    try {
        [void](Invoke-BloodUninstall -InstallRoot $linkedRoot -NoPathUpdate)
    } catch {
        $linkedUninstallRefused = ($_.Exception.Message -match 'reparse point')
    }
    Assert-True $linkedUninstallRefused "Invoke-BloodUninstall rejects reparse installation root before deletion"
    Assert-True (([System.IO.File]::ReadAllText($linkedIntact)) -eq "keep-intact" -and ([System.IO.File]::ReadAllText($linkedBinExe)) -eq "keep-exe") "Linked root refusal left intact and owned bin files unchanged"
    Assert-True (([System.IO.File]::ReadAllText($linkedManifest)) -eq $linkedManifestBefore -and (Test-Path -LiteralPath $linkedUninstall)) "Linked root refusal left manifest and uninstall.ps1 unchanged"
    Assert-True (@(Get-ChildItem -LiteralPath $linkedTarget -Filter ".stage-*" -Force -ErrorAction SilentlyContinue).Count -eq 0) "Linked root refusal did not create stage directory"
    [System.IO.Directory]::Delete((ConvertTo-BloodExtendedPath -Path $linkedRoot), $false)
    Remove-BloodPathForce -Root $WorkDir -Path $linkedTarget

    # Blank manifest owned_files entries must be rejected in preflight before any earlier owned file is deleted.
    $blankRoot = Join-Path $WorkDir "blank-owned-files-root"
    $blankBin = Join-Path $blankRoot "bin"
    New-Item -ItemType Directory -Force -Path $blankBin | Out-Null
    $blankExe = Join-Path $blankBin "blood.exe"
    [System.IO.File]::WriteAllText($blankExe, "keep-owned-exe")
    $blankManifest = Join-Path $blankRoot ".blood-install-manifest.json"
    $blankManifestObj = [ordered]@{
        schema_version = 1
        product = "blood"
        version = "0.0.1"
        path_updated = $false
        owned_files = @("bin\blood.exe", "")
        owned_dirs = @()
        owned_tombstones = @()
    }
    [System.IO.File]::WriteAllText($blankManifest, ($blankManifestObj | ConvertTo-Json -Depth 4))
    $blankUninstallRefused = $false
    try {
        [void](Invoke-BloodUninstall -InstallRoot $blankRoot -NoPathUpdate)
    } catch {
        $blankUninstallRefused = ($_.Exception.Message -match 'owned_files')
    }
    Assert-True $blankUninstallRefused "Invoke-BloodUninstall rejects blank owned_files entry in preflight"
    Assert-True (Test-Path -LiteralPath $blankExe) "blank owned_files uninstall refusal left earlier owned file intact"
    $blankInstallRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", (Join-Path $WorkDir "missing-blank.zip"),
        "-ChecksumsPath", (Join-Path $WorkDir "missing-blank-sums.txt"),
        "-InstallRoot", $blankRoot,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($blankInstallRun.ExitCode -ne 0 -and ((ConvertTo-NormalizedProcessOutput ($blankInstallRun.Stdout + $blankInstallRun.Stderr)) -match 'owned_files') -and (Test-Path -LiteralPath $blankExe)) "install.ps1 rejects blank owned_files entry before archive or mutation"
    Remove-BloodPathForce -Root $WorkDir -Path $blankRoot

    Assert-True (Test-BloodZipEntrySafe -StageRootFull "C:\tmp\stage" -EntryFullName "bin/blood.exe") "Zip-Slip guard accepts bin/blood.exe"
    Assert-True (-not (Test-BloodZipEntrySafe -StageRootFull "C:\tmp\stage" -EntryFullName "../escape.exe")) "Zip-Slip guard rejects ../escape.exe"
    Assert-True (-not (Test-BloodZipEntrySafe -StageRootFull "C:\tmp\stage" -EntryFullName "C:\Windows\evil.exe")) "Zip-Slip guard rejects rooted drive path"
    Assert-True (Test-BloodPathInsideRoot -RootFull "C:\tmp\blood" -RelativePath "share\blood\std-store") "Containment accepts share\blood\std-store"
    Assert-True (-not (Test-BloodPathInsideRoot -RootFull "C:\tmp\blood" -RelativePath "..\other")) "Containment rejects ..\other"

    Assert-True ((Get-BloodStdStoreSlotName -Version "0.0.2" -Sha256 "abcdef0123456789abcdef") -eq "std-store-0.0.2-abcdef012345") "Get-BloodStdStoreSlotName formats std-store-<ver>-<sha12>"
    Assert-True (-not (Get-BloodStdStoreSlotName -Version "../evil" -Sha256 "abcdef0123456789").Contains("..")) "Get-BloodStdStoreSlotName sanitizes traversal sequences"

    # P0 regression unit tests: ownership-strict std-store slot and tombstone classifiers
    Assert-True (Test-BloodOwnedStdStoreDirName -Name "std-store") "Owned slot classifier accepts exact legacy std-store"
    Assert-True (Test-BloodOwnedStdStoreDirName -Name "std-store-0.0.2-abcdef012345") "Owned slot classifier accepts std-store-<ver>-<sha12>"
    Assert-True (-not (Test-BloodOwnedStdStoreDirName -Name "std-store-notes")) "Owned slot classifier rejects unowned std-store-notes"
    Assert-True (-not (Test-BloodOwnedStdStoreDirName -Name "std-store-user-custom")) "Owned slot classifier rejects unowned std-store-user-custom"
    Assert-True (-not (Test-BloodOwnedStdStoreDirName -Name "std-store-0.0.2-nothex123456")) "Owned slot classifier rejects non-hex suffix"
    Assert-True (Test-BloodOwnedTombstoneItem -Name ".blood.old-20261212T010203456Z-abcdef.exe" -IsDirectory $false -Scope "bin" -OwnedFiles @("bin\blood.exe")) "Tombstone classifier accepts owned bin\blood.exe tombstone"
    Assert-True (Test-BloodOwnedTombstoneItem -Name ".LICENSE.old-20261212T010203456Z-abcdef" -IsDirectory $false -Scope "root" -OwnedFiles @("LICENSE")) "Tombstone classifier accepts extensionless owned root tombstone"
    Assert-True (-not (Test-BloodOwnedTombstoneItem -Name ".notes.old-draft" -IsDirectory $true -Scope "root" -OwnedFiles @("LICENSE"))) "Tombstone classifier rejects unowned .notes.old-draft dir"
    Assert-True (-not (Test-BloodOwnedTombstoneItem -Name ".notes.old-draft" -IsDirectory $false -Scope "bin" -OwnedFiles @("bin\blood.exe"))) "Tombstone classifier rejects non-timestamp .notes.old-draft file"
    Assert-True (-not (Test-BloodOwnedTombstoneItem -Name ".notes.old-20261212T010203456Z-abcdef.txt" -IsDirectory $false -Scope "root" -OwnedFiles @("LICENSE"))) "Tombstone classifier rejects unowned file even with matching UTC timestamp"
    Assert-True (-not (Test-BloodOwnedTombstoneItem -Name ".blood.old-20261212T010203456Z-abcdef.exe" -IsDirectory $true -Scope "bin" -OwnedFiles @("bin\blood.exe"))) "Tombstone classifier rejects directory in bin scope"
    Assert-True (Test-BloodOwnedTombstoneItem -Name ".std-store-0.0.1-abcdef012345.old-20261212T010203456Z-abcdef" -IsDirectory $true -Scope "share-blood") "Tombstone classifier accepts owned std-store slot dir tombstone"
    Assert-True (-not (Test-BloodOwnedTombstoneItem -Name ".std-store-notes.old-20261212T010203456Z-abcdef" -IsDirectory $true -Scope "share-blood")) "Tombstone classifier rejects unowned std-store-notes dir tombstone"
    Assert-True (-not (Test-BloodUninstallOwnedTombstoneItem -Name ".notes.old-draft" -IsDirectory $true -Scope "root" -OwnedFiles @("LICENSE"))) "Uninstall tombstone classifier rejects unowned .notes.old-draft dir"
    Assert-True (Test-BloodUninstallOwnedTombstoneItem -Name ".blood.old-20261212T010203456Z.exe" -IsDirectory $false -Scope "bin" -OwnedFiles @("bin\blood.exe")) "Uninstall tombstone classifier accepts owned uninstall tombstone"

    # K2 proof mtimes gate slot reuse exactly (UTC ticks), reject empty/V1/broken slots, work beyond MAX_PATH.
    $k2u = Join-Path $WorkDir "k2-unit"
    $k2uKey = "k2-std\ab12cd34"
    $k2uProof = "$k2uKey\proofs\ef56ab78"
    $k2uDeepDir = "$k2uKey\proofs\0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    $k2uDeepRel = "$k2uDeepDir\behavior-1"
    $k2uOdd = [DateTime]::new(2001, 2, 3, 4, 5, 7, [DateTimeKind]::Utc).AddTicks(1234567)
    $k2uLive = Join-Path $k2u "live\std-store-0.0.2-0123456789ab"
    $k2uStaged = Join-Path $k2u "staged\share\blood\std-store"
    foreach ($k2uDir in @($k2uLive, $k2uStaged)) {
        New-Item -ItemType Directory -Force -Path (Join-Path $k2uDir $k2uKey), (Join-Path $k2uDir $k2uProof), (Join-Path $k2uDir $k2uDeepDir) | Out-Null
        foreach ($k2uRel in @("sysroot.k2", "$k2uKey\std.pack", "$k2uProof\intern.pack", $k2uDeepRel)) {
            [System.IO.File]::WriteAllText((Join-Path $k2uDir $k2uRel), "k2-$k2uRel")
            [System.IO.File]::SetLastWriteTimeUtc((Join-Path $k2uDir $k2uRel), $k2uOdd)
        }
    }
    $k2uLiveProof = Join-Path $k2uLive "$k2uProof\intern.pack"
    Assert-True (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged) "K2 slot reuse accepts sealed std.pack with exact odd/subsecond proof mtimes"
    $k2uLivePack = Join-Path $k2uLive "$k2uKey\std.pack"
    $k2uPackOriginal = [System.IO.File]::ReadAllBytes($k2uLivePack)
    $k2uPackCorrupt = [byte[]]$k2uPackOriginal.Clone()
    $k2uPackCorrupt[0] = [byte]($k2uPackCorrupt[0] -bxor 0xFF)
    [System.IO.File]::WriteAllBytes($k2uLivePack, $k2uPackCorrupt)
    $k2uCorruptHashBefore = Get-BloodFileSha256 -Path $k2uLivePack
    Assert-True ((Get-Item -LiteralPath $k2uLivePack).Length -eq $k2uPackOriginal.Length) "K2 slot equal-length corruption preserves std.pack length"
    Assert-True (-not (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged)) "K2 slot reuse rejects equal-length std.pack byte corruption"
    Assert-True ((Get-BloodFileSha256 -Path $k2uLivePack) -eq $k2uCorruptHashBefore) "K2 slot reuse check does not mutate corrupted live std.pack"
    [System.IO.File]::WriteAllBytes($k2uLivePack, $k2uPackOriginal)
    [System.IO.File]::SetLastWriteTimeUtc($k2uLivePack, $k2uOdd)
    Assert-True (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged) "K2 slot reuse accepts restored equal-length std.pack bytes"
    $k2uLiveDeepProof = Join-Path $k2uLive $k2uDeepRel
    $k2uDeepOriginal = [System.IO.File]::ReadAllBytes($k2uLiveDeepProof)
    Remove-Item -LiteralPath $k2uLiveDeepProof -Force
    Assert-True (-not (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged)) "K2 slot reuse rejects missing deep behavior-1 proof"
    [System.IO.File]::WriteAllBytes($k2uLiveDeepProof, $k2uDeepOriginal)
    [System.IO.File]::SetLastWriteTimeUtc($k2uLiveDeepProof, $k2uOdd)
    Assert-True (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged) "K2 slot reuse accepts restored deep behavior-1 proof"
    [System.IO.File]::SetLastWriteTimeUtc($k2uLiveProof, $k2uOdd.AddTicks(1))
    Assert-True (-not (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged)) "K2 slot reuse rejects 1-tick stale proof mtime"
    Assert-True ([System.IO.File]::GetLastWriteTimeUtc($k2uLiveProof).Ticks -eq $k2uOdd.AddTicks(1).Ticks) "K2 slot reuse check does not mutate live proof mtime"
    [System.IO.File]::SetLastWriteTimeUtc($k2uLiveProof, $k2uOdd)
    [System.IO.File]::WriteAllBytes((Join-Path $k2uStaged "sysroot.k2"), [byte[]]@())
    Assert-True (-not (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged)) "K2 slot reuse rejects empty sysroot.k2"
    [System.IO.File]::WriteAllText((Join-Path $k2uStaged "sysroot.k2"), "k2-sysroot.k2")
    Assert-True (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged) "K2 slot reuse intact before empty pack mutation"
    [System.IO.File]::WriteAllBytes((Join-Path $k2uStaged "$k2uKey\std.pack"), [byte[]]@())
    Assert-True (-not (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged)) "K2 slot reuse rejects empty std.pack"
    [System.IO.File]::WriteAllText((Join-Path $k2uStaged "$k2uKey\std.pack"), "k2-$k2uKey\std.pack")
    $k2uSecond = "k2-std\bb"
    foreach ($k2uDir in @($k2uLive, $k2uStaged)) {
        New-Item -ItemType Directory -Force -Path (Join-Path $k2uDir $k2uSecond) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $k2uDir "$k2uSecond\std.pack"), "secondary")
    }
    Assert-True (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged) "K2 slot reuse accepts non-empty secondary std.pack"
    foreach ($k2uDir in @($k2uLive, $k2uStaged)) { [System.IO.File]::WriteAllBytes((Join-Path $k2uDir "$k2uSecond\std.pack"), [byte[]]@()) }
    Assert-True (-not (Test-BloodStdStoreK2Valid -StdStoreDir $k2uStaged)) "K2 validation rejects empty secondary std.pack"
    Assert-True (-not (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLive -StagedStdStoreDir $k2uStaged)) "K2 slot reuse rejects empty secondary std.pack"
    $k2uV1 = Join-Path $k2u "v1"; New-Item -ItemType Directory -Force -Path (Join-Path $k2uV1 "heads") | Out-Null; [System.IO.File]::WriteAllText((Join-Path $k2uV1 "heads\main"), "v1")
    Assert-True (-not (Test-BloodStdStoreK2Valid -StdStoreDir $k2uV1)) "K2 std-store validation rejects legacy V1 store"
    $k2uLongRoot = Join-Path $WorkDir ("k2-long-" + ("d" * 80) + "\" + ("e" * 80) + "\" + ("f" * 80))
    $k2uLongLive = Join-Path $k2uLongRoot "live\std-store-0.0.2-0123456789ab"; $k2uLongStaged = Join-Path $k2uLongRoot "staged\share\blood\std-store"
    try {
        foreach ($k2uLongPlain in @($k2uLongLive, $k2uLongStaged)) {
            $k2uExt = "\\?\" + $k2uLongPlain
            [System.IO.Directory]::CreateDirectory("$k2uExt\$k2uKey") | Out-Null; [System.IO.Directory]::CreateDirectory("$k2uExt\$k2uProof") | Out-Null; [System.IO.Directory]::CreateDirectory("$k2uExt\$k2uDeepDir") | Out-Null
            foreach ($k2uRel in @("sysroot.k2", "$k2uKey\std.pack", "$k2uProof\intern.pack", $k2uDeepRel)) {
                [System.IO.File]::WriteAllText("$k2uExt\$k2uRel", "long-$k2uRel")
                [System.IO.File]::SetLastWriteTimeUtc("$k2uExt\$k2uRel", $k2uOdd)
            }
        }
        Assert-True ((Join-Path $k2uLongLive "$k2uProof\intern.pack").Length -gt 260) "Long K2 slot fixture exceeds MAX_PATH"
        $k2uLongDeepProof = "\\?\" + (Join-Path $k2uLongLive $k2uDeepRel)
        Assert-True ($k2uLongDeepProof.Length -gt 260) "Long K2 deep behavior-1 proof fixture exceeds MAX_PATH"
        Assert-True (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLongLive -StagedStdStoreDir $k2uLongStaged) "K2 slot reuse works beyond MAX_PATH on PS 5.1"
        $k2uLongDeepBytes = [System.IO.File]::ReadAllBytes($k2uLongDeepProof)
        [System.IO.File]::Delete($k2uLongDeepProof)
        Assert-True (-not (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLongLive -StagedStdStoreDir $k2uLongStaged)) "K2 slot reuse rejects missing long-path deep behavior-1 proof on PS 5.1"
        [System.IO.File]::WriteAllBytes($k2uLongDeepProof, $k2uLongDeepBytes)
        [System.IO.File]::SetLastWriteTimeUtc($k2uLongDeepProof, $k2uOdd)
        Assert-True (Test-BloodStdStoreSlotIntact -LiveSlotDir $k2uLongLive -StagedStdStoreDir $k2uLongStaged) "K2 slot reuse accepts restored long-path deep behavior-1 proof on PS 5.1"
    } finally { try { [System.IO.Directory]::Delete("\\?\" + $k2uLongRoot, $true) } catch {} }
    # Malformed K2 proof metadata fails closed; legacy/wrapped/dot archives restore proof times and omit metadata.
    $k2uProofEntry = "share/blood/std-store/" + $k2uProof.Replace('\', '/') + "/intern.pack"
    foreach ($k2MetaCase in @(@("odd", [byte[]]@(49, 50, 51)), @("short", [byte[]]@()))) {
        $k2MetaZip = Join-Path $WorkDir "k2-meta-$($k2MetaCase[0]).zip"; $k2MetaArc = [System.IO.Compression.ZipFile]::Open($k2MetaZip, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            $k2MetaProof = $k2MetaArc.CreateEntry($k2uProofEntry)
            $k2MetaProofStream = $k2MetaProof.Open(); try { $k2MetaProofStream.WriteByte(65) } finally { $k2MetaProofStream.Dispose() }
            $k2MetaEntry = $k2MetaArc.CreateEntry(".blood-proof-mtimes")
            $k2MetaStream = $k2MetaEntry.Open()
            try { $k2MetaStream.Write($k2MetaCase[1], 0, $k2MetaCase[1].Length) } finally { $k2MetaStream.Dispose() }
        } finally { $k2MetaArc.Dispose() }
        $k2MetaRejected = $false; try { Expand-BloodVerifiedArchive -ZipPath $k2MetaZip -StageDir (Join-Path $WorkDir "k2-meta-$($k2MetaCase[0])-stage") } catch { $k2MetaRejected = ($_.Exception.Message -match 'proof time metadata') }
        Assert-True $k2MetaRejected "Expand-BloodVerifiedArchive rejects malformed K2 proof time metadata ($($k2MetaCase[0]))"
    }
    $k2LegacyZip = Join-Path $WorkDir "k2-legacy.zip"; $k2LegacyArc = [System.IO.Compression.ZipFile]::Open($k2LegacyZip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $k2LegacyEntry = $k2LegacyArc.CreateEntry($k2uProofEntry)
        $k2LegacyEntry.LastWriteTime = [DateTimeOffset]::new(2002, 1, 2, 3, 4, 6, [TimeSpan]::Zero)
        $k2LegacyStream = $k2LegacyEntry.Open(); try { $k2LegacyStream.WriteByte(65) } finally { $k2LegacyStream.Dispose() }
    } finally { $k2LegacyArc.Dispose() }
    $k2LegacyRead = [System.IO.Compression.ZipFile]::OpenRead($k2LegacyZip)
    try { $k2LegacyTicks = $k2LegacyRead.Entries[0].LastWriteTime.UtcDateTime.Ticks } finally { $k2LegacyRead.Dispose() }
    Expand-BloodVerifiedArchive -ZipPath $k2LegacyZip -StageDir (Join-Path $WorkDir "k2-legacy-stage")
    Assert-True ([System.IO.File]::GetLastWriteTimeUtc((Join-Path $WorkDir "k2-legacy-stage\share\blood\std-store\$k2uProof\intern.pack")).Ticks -eq $k2LegacyTicks) "Legacy archive without proof metadata restores ZIP entry UTC time on proof files"
    $k2uTickBytes = [System.BitConverter]::GetBytes([long]$k2uOdd.Ticks)
    foreach ($k2WrapCase in @(@("wrapped", "release/", "release"), @("dot", "./", ""))) {
        $k2WrapZip = Join-Path $WorkDir "k2-$($k2WrapCase[0]).zip"; $k2WrapArc = [System.IO.Compression.ZipFile]::Open($k2WrapZip, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($k2WrapEntry in @(@("$($k2WrapCase[1])bin/blood.exe", [byte[]]@(77)), @("$($k2WrapCase[1])$k2uProofEntry", [byte[]]@(80)), @("$($k2WrapCase[1]).blood-proof-mtimes", $k2uTickBytes))) {
                $k2WrapE = $k2WrapArc.CreateEntry($k2WrapEntry[0]); $k2WrapS = $k2WrapE.Open()
                try { $k2WrapS.Write($k2WrapEntry[1], 0, $k2WrapEntry[1].Length) } finally { $k2WrapS.Dispose() }
            }
        } finally { $k2WrapArc.Dispose() }
        $k2WrapStage = Join-Path $WorkDir "k2-$($k2WrapCase[0])-stage"
        Expand-BloodVerifiedArchive -ZipPath $k2WrapZip -StageDir $k2WrapStage
        $k2WrapBase = if ($k2WrapCase[2]) { Join-Path $k2WrapStage $k2WrapCase[2] } else { $k2WrapStage }
        Assert-True ([System.IO.File]::GetLastWriteTimeUtc((Join-Path $k2WrapBase $k2uProofEntry.Replace('/', '\'))).Ticks -eq $k2uOdd.Ticks) "K2 proof exact ticks restored for $($k2WrapCase[0]) archive"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $k2WrapBase ".blood-proof-mtimes"))) "K2 proof metadata skipped extraction for $($k2WrapCase[0]) archive"
    }
    $k2MixZip = Join-Path $WorkDir "k2-mixed.zip"; $k2MixArc = [System.IO.Compression.ZipFile]::Open($k2MixZip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($k2MixName in @("bin/blood.exe", "release/bin/blood.exe")) {
            $k2MixE = $k2MixArc.CreateEntry($k2MixName); $k2MixS = $k2MixE.Open(); try { $k2MixS.WriteByte(77) } finally { $k2MixS.Dispose() }
        }
    } finally { $k2MixArc.Dispose() }
    $k2MixRejected = $false; try { Expand-BloodVerifiedArchive -ZipPath $k2MixZip -StageDir (Join-Path $WorkDir "k2-mixed-stage") } catch { $k2MixRejected = ($_.Exception.Message -match 'mixed payload roots') }
    Assert-True $k2MixRejected "Expand-BloodVerifiedArchive rejects mixed payload roots"
    # P2 regression unit tests: Select-BloodReleaseTag and empty GitHub release fallback under StrictMode
    Assert-True ($null -eq (Select-BloodReleaseTag -Releases $null)) "Select-BloodReleaseTag handles null under StrictMode"
    Assert-True ($null -eq (Select-BloodReleaseTag -Releases @())) "Select-BloodReleaseTag handles empty array under StrictMode"
    Assert-True ($null -eq (Select-BloodReleaseTag -Releases "")) "Select-BloodReleaseTag handles empty string under StrictMode"
    Assert-True ($null -eq (Select-BloodReleaseTag -Releases ([pscustomobject]@{ message = "not found" }))) "Select-BloodReleaseTag handles object missing draft/tag_name under StrictMode"
    Assert-True ($null -eq (Select-BloodReleaseTag -Releases @([pscustomobject]@{ draft = $true; tag_name = "v0.0.3" }))) "Select-BloodReleaseTag returns null when only draft releases exist"
    Assert-True ((Select-BloodReleaseTag -Releases @([pscustomobject]@{ draft = $true; tag_name = "v0.0.3" }, [pscustomobject]@{ tag_name = "v0.0.2" })) -eq "v0.0.2") "Select-BloodReleaseTag skips draft and accepts non-draft object without draft property"
    $emptyReleaseThrewExpected = $false
    try {
        & {
            function Invoke-RestMethod {
                param($Uri, $Headers, [switch]$UseBasicParsing)
                if ($Uri -like '*/releases/latest') {
                    throw "The remote server returned an error: (404) Not Found."
                }
                return @()
            }
            [void](Resolve-BloodReleaseDownloadUrls -Version "latest" -Repo "anomalyco/blood" -Arch "x86_64" -ArchiveUrl "" -ChecksumsUrl "")
        }
    } catch {
        $emptyReleaseThrewExpected = ($_.Exception.Message -match 'Could not resolve latest release tag')
    }
    Assert-True $emptyReleaseThrewExpected "Resolve-BloodReleaseDownloadUrls emits clean diagnostic (no StrictMode PropertyNotFoundException) on empty GitHub releases"

    Assert-True ($null -eq (Select-BloodReleaseTag -Releases @([pscustomobject]@{ prerelease = $true; tag_name = "v0.0.4" }))) "Select-BloodReleaseTag returns null when only prerelease releases exist"
    Assert-True ((Select-BloodReleaseTag -Releases @([pscustomobject]@{ prerelease = $true; tag_name = "v0.0.4" }, [pscustomobject]@{ tag_name = "v0.0.3" })) -eq "v0.0.3") "Select-BloodReleaseTag skips prerelease and accepts stable release"
    $winCandidates = @(
        [pscustomobject]@{ tag_name = "v0.0.18"; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = "blood-0.0.18-linux-x86_64.tar.gz" }) },
        [pscustomobject]@{ tag_name = "v0.0.17"; draft = $false; prerelease = $true;  assets = @([pscustomobject]@{ name = "blood-0.0.17-windows-x86_64.zip" }) },
        [pscustomobject]@{ tag_name = "v0.0.16"; draft = $true;  prerelease = $false; assets = @([pscustomobject]@{ name = "blood-0.0.16-windows-x86_64.zip" }) },
        [pscustomobject]@{ tag_name = "v0.0.15"; draft = $false; prerelease = $false },
        [pscustomobject]@{ tag_name = "v0.0.12"; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = "blood-0.0.12-windows-x86_64.zip" }) }
    )
    Assert-True ((Select-BloodReleaseTag -Releases $winCandidates -WindowsArch "x86_64") -eq "v0.0.12") "Select-BloodReleaseTag -WindowsArch skips missing-zip, prerelease, draft, and assetless releases"
    Assert-True ($null -eq (Select-BloodReleaseTag -Releases $winCandidates -WindowsArch "aarch64")) "Select-BloodReleaseTag -WindowsArch returns null when no release matches arch"
    $script:seenFallback = $false
    $script:fallbackUri = $null
    $fallbackResolved = & {
        function Invoke-RestMethod {
            param($Uri, $Headers, [switch]$UseBasicParsing)
            if ($Uri -like '*/releases/latest') {
                return [pscustomobject]@{ tag_name = "v0.0.18"; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = "blood-0.0.18-linux-x86_64.tar.gz" }) }
            }
            $script:seenFallback = $true
            $script:fallbackUri = $Uri
            return @(
                [pscustomobject]@{ tag_name = "v0.0.18"; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = "blood-0.0.18-linux-x86_64.tar.gz" }) },
                [pscustomobject]@{ tag_name = "v0.0.13"; draft = $false; prerelease = $true;  assets = @([pscustomobject]@{ name = "blood-0.0.13-windows-x86_64.zip" }) },
                [pscustomobject]@{ tag_name = "v0.0.12"; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = "blood-0.0.12-windows-x86_64.zip" }) }
            )
        }
        Resolve-BloodReleaseDownloadUrls -Version "latest" -Repo "anomalyco/blood" -Arch "x86_64" -ArchiveUrl "" -ChecksumsUrl ""
    }
    Assert-True ($script:seenFallback -and $script:fallbackUri -eq 'https://api.github.com/repos/anomalyco/blood/releases?per_page=100' -and $fallbackResolved.Version -eq "0.0.12" -and $fallbackResolved.ArchiveName -eq "blood-0.0.12-windows-x86_64.zip") "Resolve-BloodReleaseDownloadUrls falls back past latest without Windows ZIP to latest stable with ZIP"
    $smartSample = "C:\Users\O'Brien" + [char]0x2019 + "s\Blood\bin"
    $smartEscaped = [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($smartSample)
    $smartParsed = [scriptblock]::Create("'$smartEscaped'").Invoke()[0]
    Assert-True ($smartParsed -eq $smartSample) "EscapeSingleQuotedStringContent preserves ASCII and Unicode smart single quotes"
    $unitRegSubKey = "Software\BloodInstallerUnitTest-$([guid]::NewGuid().ToString('N'))"
    try {
        $prevProcPath = $env:Path
        $unitBin = Join-Path $WorkDir "unit-path-bin"
        $u1 = Update-BloodUserPathRegistry -PathToken $unitBin -ExpandedBinDir $unitBin -RegistrySubKey $unitRegSubKey
        $u2 = Update-BloodUserPathRegistry -PathToken $unitBin -ExpandedBinDir $unitBin -RegistrySubKey $unitRegSubKey
        Assert-True ($u1.Changed -eq $true -and $u1.ProcessChanged -eq $false -and $u2.Changed -eq $false -and $u2.ProcessChanged -eq $false -and $env:Path -eq $prevProcPath) "Update-BloodUserPathRegistry reports ProcessChanged=$false on isolated subkey without mutating process PATH"
    } finally {
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($unitRegSubKey, $false)
    }

    Assert-True (Test-BloodShouldRemoveUserPath -Manifest ([pscustomobject]@{ path_updated = $true })) "PATH removal enabled when path_updated=true"
    Assert-True (-not (Test-BloodShouldRemoveUserPath -Manifest ([pscustomobject]@{ path_updated = $false }))) "PATH removal skipped when path_updated=false"
    Assert-True (Test-BloodShouldRemoveUserPath -Manifest ([pscustomobject]@{ product = "blood" })) "PATH removal enabled for legacy manifest lacking path_updated"
    Assert-True (-not (Test-BloodShouldRemoveUserPath -Manifest ([pscustomobject]@{ path_updated = $true }) -NoPathUpdate)) "PATH removal skipped when -NoPathUpdate is set"
    $hostCanonArch = Get-HostWindowsCanonicalArch
    Assert-True ((Resolve-BloodCanonicalArch -ArchName "") -eq $hostCanonArch) "Resolve-BloodCanonicalArch auto-detects host arch ($hostCanonArch) when omitted"
    Assert-True ((Resolve-BloodCanonicalArch -ArchName "arm64") -eq "aarch64") "Resolve-BloodCanonicalArch maps arm64 -> aarch64"
    Assert-True ((Resolve-BloodCanonicalArch -ArchName "x64") -eq "x86_64") "Resolve-BloodCanonicalArch maps x64 -> x86_64"

    # Visual Studio 2026 ("18") toolchain discovery regression tests (#144)
    $prevProcArch = $env:PROCESSOR_ARCHITECTURE
    $prevProcArchW64 = $env:PROCESSOR_ARCHITEW6432
    try {
        $env:PROCESSOR_ARCHITECTURE = "AMD64"
        $env:PROCESSOR_ARCHITEW6432 = ""
        $x64LlvmDirs = @(Get-BloodStandardLlvmDirs)
        $vs18X64Bt86 = "C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Tools\Llvm\x64\bin"
        $vs18X64Comm = "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Tools\Llvm\x64\bin"
        $vs18X64Ins  = "C:\Program Files\Microsoft Visual Studio\18\Insiders\VC\Tools\Llvm\x64\bin"
        $vs26X64Bt86 = "C:\Program Files (x86)\Microsoft Visual Studio\2026\BuildTools\VC\Tools\Llvm\x64\bin"
        $vs22X64Bt86 = "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\Llvm\x64\bin"
        $idx18 = [Array]::IndexOf($x64LlvmDirs, $vs18X64Bt86)
        $idx26 = [Array]::IndexOf($x64LlvmDirs, $vs26X64Bt86)
        $idx22 = [Array]::IndexOf($x64LlvmDirs, $vs22X64Bt86)
        Assert-True (($x64LlvmDirs -contains $vs18X64Comm) -and ($x64LlvmDirs -contains $vs18X64Ins) -and ($idx18 -ge 0) -and ($idx18 -lt $idx26) -and ($idx26 -lt $idx22)) "Get-BloodStandardLlvmDirs (x64) probes Visual Studio 18 before 2026 and 2022"

        $env:PROCESSOR_ARCHITECTURE = "ARM64"
        $armLlvmDirs = @(Get-BloodStandardLlvmDirs)
        $vs18ArmBt86 = "C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Tools\Llvm\ARM64\bin"
        Assert-True ($armLlvmDirs -contains $vs18ArmBt86) "Get-BloodStandardLlvmDirs (ARM64) probes Visual Studio 18 BuildTools ARM64 bin"
    } finally {
        $env:PROCESSOR_ARCHITECTURE = $prevProcArch
        $env:PROCESSOR_ARCHITEW6432 = $prevProcArchW64
    }
    $vsMockPf64 = Join-Path $WorkDir "vs-mock-pf64"
    $vsMockPf86 = Join-Path $WorkDir "vs-mock-pf86"
    $vsMock18Bt = Join-Path $vsMockPf86 "Microsoft Visual Studio\18\BuildTools"
    $vsMock22Cm = Join-Path $vsMockPf64 "Microsoft Visual Studio\2022\Community"
    New-Item -ItemType Directory -Force -Path $vsMock18Bt, $vsMock22Cm | Out-Null
    $vsFallback = @(Get-BloodVisualStudioFallbackRoots -ProgramFilesRoots @($vsMockPf64, $vsMockPf86, $vsMockPf86))
    Assert-True ($vsFallback.Count -eq 2 -and $vsFallback[0] -eq $vsMock18Bt -and $vsFallback[1] -eq $vsMock22Cm) "Get-BloodVisualStudioFallbackRoots orders Visual Studio 18 (x86 BuildTools) ahead of 2022 (Program Files) without duplicates"

    # Verify install.ps1 and uninstall.ps1 NEVER call [Environment]::SetEnvironmentVariable via PowerShell AST
    $instTokens = $null; $instErrs = $null
    $instAst = [System.Management.Automation.Language.Parser]::ParseFile($installScript, [ref]$instTokens, [ref]$instErrs)
    $uninstTokens = $null; $uninstErrs = $null
    $uninstAst = [System.Management.Automation.Language.Parser]::ParseFile($uninstallScript, [ref]$uninstTokens, [ref]$uninstErrs)
    $instSetEnvCalls = @($instAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -eq 'SetEnvironmentVariable' }, $true))
    $uninstSetEnvCalls = @($uninstAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -eq 'SetEnvironmentVariable' }, $true))
    Assert-True ($instSetEnvCalls.Count -eq 0) "install.ps1 AST contains zero SetEnvironmentVariable calls"
    Assert-True ($uninstSetEnvCalls.Count -eq 0) "uninstall.ps1 AST contains zero SetEnvironmentVariable calls"
    $instRaw = [System.IO.File]::ReadAllText($installScript)
    $uninstRaw = [System.IO.File]::ReadAllText($uninstallScript)
    Assert-True ($instRaw -match 'DoNotExpandEnvironmentNames' -and $instRaw -match 'ExpandString' -and $instRaw -match 'SendMessageTimeoutW') "install.ps1 uses DoNotExpandEnvironmentNames + ExpandString + SendMessageTimeoutW"
    Assert-True ($uninstRaw -match 'DoNotExpandEnvironmentNames' -and $uninstRaw -match 'ExpandString' -and $uninstRaw -match 'SendMessageTimeoutW') "uninstall.ps1 uses DoNotExpandEnvironmentNames + ExpandString + SendMessageTimeoutW"

    # -----------------------------------------------------------------------
    # 3. Build real PE32+ mock blood.exe v1 & v2, bdev.exe, legacy.exe + packs
    # -----------------------------------------------------------------------
    Write-Host "==> [3/7] Compiling Unicode-safe PE32+ mock binaries and testing package-windows.ps1 hardening"
    $mockDir = Join-Path $WorkDir "mock"
    New-Item -ItemType Directory -Force -Path $mockDir | Out-Null

    $bloodV1 = Join-Path $mockDir "blood-v1.exe"
    $bloodV2 = Join-Path $mockDir "blood-v2.exe"
    $bdevV1 = Join-Path $mockDir "bdev-v1.exe"
    $legacyExe = Join-Path $mockDir "legacy.exe"
    Compile-MockBloodExe -VersionBanner "blood 0.0.1 (mock-v1)" -SourcePath (Join-Path $mockDir "v1.c") -OutExe $bloodV1
    Compile-MockBloodExe -VersionBanner "blood 0.0.2 (mock-v2)" -SourcePath (Join-Path $mockDir "v2.c") -OutExe $bloodV2
    Compile-MockBloodExe -VersionBanner "bdev 0.2.0 (mock)" -SourcePath (Join-Path $mockDir "bdev.c") -OutExe $bdevV1
    Compile-MockBloodExe -VersionBanner "legacy 0.0.1 (mock)" -SourcePath (Join-Path $mockDir "legacy.c") -OutExe $legacyExe

    $stdV1 = Join-Path $mockDir "std-store-v1"
    $stdV2 = Join-Path $mockDir "std-store-v2"
    $stdNoSeg = Join-Path $mockDir "std-store-noseg"
    # Mock K2 sysroots: sysroot.k2 manifest + k2-std\<key>\std.pack (the layout blood build --std-store seals).
    $k2Rel = 'k2-std\ab12cd34'
    New-Item -ItemType Directory -Force -Path (Join-Path $stdV1 $k2Rel) | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $stdV2 $k2Rel) | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $stdNoSeg $k2Rel) | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $stdV1 "sysroot.k2"), "v1-marker")
    [System.IO.File]::WriteAllText((Join-Path $stdV1 "$k2Rel\std.pack"), "seg-v1")
    [System.IO.File]::WriteAllText((Join-Path $stdV1 "$k2Rel\std.paths"), "bmt-v1")
    [System.IO.File]::WriteAllText((Join-Path $stdV1 "$k2Rel\test.pack"), ("v1-pack-payload-" * 256))
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "sysroot.k2"), "v2-marker")
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "$k2Rel\std.pack"), "seg-v2")
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "$k2Rel\std.paths"), "bmt-v2")
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "$k2Rel\test.pack"), ("v2-pack-payload-" * 256))
    # K2 proof fixtures with odd/subsecond UTC mtimes; only proof files carry exact ticks through packaging/install.
    $v2ProofRel = "$k2Rel\proofs\ef56ab78"; New-Item -ItemType Directory -Force -Path (Join-Path $stdV2 $v2ProofRel) | Out-Null
    $v2ProofIntern = Join-Path $stdV2 "$v2ProofRel\intern.pack"; $v2ProofFront = Join-Path $stdV2 "$v2ProofRel\std.front"; $v2ProofBehavior = Join-Path $stdV2 "$v2ProofRel\behavior-1"
    [System.IO.File]::WriteAllText($v2ProofIntern, "proof-intern-v2"); [System.IO.File]::WriteAllText($v2ProofFront, "proof-front-v2"); [System.IO.File]::WriteAllText($v2ProofBehavior, "proof-behavior-1-v2")
    $oddBehaviorTime = [System.DateTime]::new(2000, 6, 7, 8, 9, 10, [System.DateTimeKind]::Utc).AddTicks(3456789)
    $oddInternTime = [System.DateTime]::new(2001, 2, 3, 4, 5, 7, [System.DateTimeKind]::Utc).AddTicks(1234567)
    $oddFrontTime = [System.DateTime]::new(1999, 12, 31, 23, 59, 59, [System.DateTimeKind]::Utc).AddTicks(7654321)
    [System.IO.File]::SetLastWriteTimeUtc($v2ProofBehavior, $oddBehaviorTime); [System.IO.File]::SetLastWriteTimeUtc($v2ProofIntern, $oddInternTime); [System.IO.File]::SetLastWriteTimeUtc($v2ProofFront, $oddFrontTime)
    $oddBehaviorTicks = [System.IO.File]::GetLastWriteTimeUtc($v2ProofBehavior).Ticks; $oddInternTicks = [System.IO.File]::GetLastWriteTimeUtc($v2ProofIntern).Ticks; $oddFrontTicks = [System.IO.File]::GetLastWriteTimeUtc($v2ProofFront).Ticks
    $sysrootTicks = [System.DateTime]::new(2003, 5, 6, 7, 8, 9, [System.DateTimeKind]::Utc).AddTicks(4567891).Ticks
    [System.IO.File]::SetLastWriteTimeUtc((Join-Path $stdV2 "sysroot.k2"), $sysrootTicks)
    # Plant junk files in stdV2 to prove package-windows.ps1 filters them out!
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "warm.pdb"), "leak-pdb")
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "warm.exe.1234.5678.pdb"), "leak-pdb-2")
    [System.IO.File]::WriteAllText((Join-Path $stdV2 ".blood-tmp-999"), "temp-leak")
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "$k2Rel\.std.pack.blood-tmp-4242-1-0"), "temp-pack-leak")
    [System.IO.File]::WriteAllText((Join-Path $stdV2 "desktop.ini"), "[.ShellClassInfo]")
    [System.IO.File]::WriteAllText((Join-Path $stdNoSeg "sysroot.k2"), "noseg-marker")

    $distV1 = Join-Path $WorkDir "dist-v1"
    $distV2 = Join-Path $WorkDir "dist-v2"
    New-Item -ItemType Directory -Force -Path $distV2 | Out-Null
    # Pre-seed distV2\SHA256SUMS.txt with a sibling Linux archive entry to prove non-destructive upsert!
    $siblingLine = ("f" * 64) + "  blood-0.0.2-linux-x86_64.tar.gz`n"
    [System.IO.File]::WriteAllText((Join-Path $distV2 "SHA256SUMS.txt"), $siblingLine, (New-Object System.Text.UTF8Encoding($false)))

    $hostArchAlias = if ($hostCanonArch -eq "aarch64") { "arm64" } else { "x64" }
    $crossArch = if ($hostCanonArch -eq "aarch64") { "x86_64" } else { "aarch64" }
    $crossArchAlias = if ($crossArch -eq "aarch64") { "arm64" } else { "x64" }

    $pkg1 = & $packageScript -Version "0.0.1" -BloodExe $bloodV1 -BdevExe $bdevV1 -StdStoreDir $stdV1 -OutDir $distV1
    # Pass arch alias (x64 / arm64) to prove canonicalization -> blood-0.0.2-windows-<canon>.zip!
    $pkg2 = & $packageScript -Version "0.0.2" -Arch $hostArchAlias -BloodExe $bloodV2 -BdevExe $bdevV1 -StdStoreDir $stdV2 -OutDir $distV2
    $pkg2Det = & $packageScript -Version "0.0.2" -Arch $hostArchAlias -BloodExe $bloodV2 -BdevExe $bdevV1 -StdStoreDir $stdV2 -OutDir (Join-Path $WorkDir "dist-det")
    Assert-True ($pkg2Det.Sha256 -eq $pkg2.Sha256) "package-windows.ps1 is deterministic for identical K2 proof inputs (same archive SHA-256)"

    Assert-True ($pkg2.Arch -eq $hostCanonArch -and $pkg2.ArchiveName -eq "blood-0.0.2-windows-$hostCanonArch.zip") "package-windows.ps1 canonicalizes -Arch $hostArchAlias -> $hostCanonArch"
    $distV2Sums = [System.IO.File]::ReadAllText($pkg2.ChecksumsPath)
    Assert-True ($distV2Sums.Contains("blood-0.0.2-linux-x86_64.tar.gz") -and $distV2Sums.Contains("blood-0.0.2-windows-$hostCanonArch.zip")) "package-windows.ps1 upserts SHA256SUMS.txt without overwriting sibling platforms"

    # Inspect v2 zip contents: README.md present, junk/.pdb filtered out, Ordinal sorted
    $v2ZipInspect = [System.IO.Compression.ZipFile]::OpenRead($pkg2.ArchivePath)
    try {
        $entryNames = @($v2ZipInspect.Entries | ForEach-Object { $_.FullName })
        $metaInspect = $v2ZipInspect.GetEntry(".blood-proof-mtimes")
        $metaMem = New-Object System.IO.MemoryStream
        $metaInStream = $metaInspect.Open()
        try { $metaInStream.CopyTo($metaMem) } finally { $metaInStream.Dispose() }
        $metaBytes = $metaMem.ToArray()
        $metaMem.Dispose()
    } finally {
        $v2ZipInspect.Dispose()
    }
    Assert-True ($entryNames -contains "README.md" -and $entryNames -contains "LICENSE" -and $entryNames -contains "uninstall.ps1") "Packaged archive includes README.md alongside LICENSE and uninstall.ps1"
    Assert-True ($entryNames -contains "UNICODE-LICENSE.txt") "Packaged archive includes the Unicode notice"
    Assert-True (-not ($entryNames | Where-Object { $_ -match 'warm.*\.pdb|\.blood-tmp-|desktop\.ini' })) "Packaged archive filters out warm*.pdb, .blood-tmp-*, and desktop.ini"
    $sortedCopy = @($entryNames)
    [Array]::Sort($sortedCopy, [System.StringComparer]::Ordinal)
    Assert-True (($entryNames -join "`n") -eq ($sortedCopy -join "`n")) "Packaged archive entries are sorted with StringComparer.Ordinal"
    Assert-True ($metaBytes.Length -eq 24 -and [System.BitConverter]::ToInt64($metaBytes, 0) -eq $oddBehaviorTicks -and [System.BitConverter]::ToInt64($metaBytes, 8) -eq $oddInternTicks -and [System.BitConverter]::ToInt64($metaBytes, 16) -eq $oddFrontTicks) "K2 proof metadata streams 3 exact UTC ticks in ordinal ZIP order"

    # Reject version split-brain (-Version 0.0.9 against blood 0.0.2)
    $verMismatchRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $packageScript,
        "-Version", "0.0.9",
        "-BloodExe", $bloodV2,
        "-BdevExe", $bdevV1,
        "-StdStoreDir", $stdV2,
        "-OutDir", (Join-Path $WorkDir "dist-badver")
    )
    Assert-True ($verMismatchRun.ExitCode -ne 0 -and ($verMismatchRun.Stdout + $verMismatchRun.Stderr) -match 'Version mismatch') "package-windows.ps1 rejects version split-brain loudly"

    # Reject mismatched PE COFF Machine (e.g. host binary passed to cross -Arch)
    $wrongMachRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $packageScript,
        "-Version", "0.0.2",
        "-Arch", $crossArchAlias,
        "-BloodExe", $bloodV2,
        "-BdevExe", $bdevV1,
        "-StdStoreDir", $stdV2,
        "-OutDir", (Join-Path $WorkDir "dist-wrongmach")
    )
    Assert-True ($wrongMachRun.ExitCode -ne 0 -and ($wrongMachRun.Stdout + $wrongMachRun.Stderr) -match 'wrong PE COFF Machine') "package-windows.ps1 rejects PE COFF machine mismatch for -Arch $crossArchAlias"

    # Cross-arch ARM64 (0xAA64) PE32+ mock binaries: package a standalone archive, then
    # cross-stage it through install.ps1 with the PE header check below.
    $bloodArm64 = if ($hostCanonArch -eq "aarch64") { $bloodV2 } else {
        $p = Join-Path $mockDir "blood-arm64.exe"
        Compile-CrossArchMockPe -Arch "aarch64" -SourcePath (Join-Path $mockDir "arm64_blood.c") -OutExe $p
        $p
    }
    $bdevArm64 = if ($hostCanonArch -eq "aarch64") { $bdevV1 } else {
        $p = Join-Path $mockDir "bdev-arm64.exe"
        Compile-CrossArchMockPe -Arch "aarch64" -SourcePath (Join-Path $mockDir "arm64_bdev.c") -OutExe $p
        $p
    }
    Assert-True ((Get-BloodPeMachine -Path $bloodArm64) -eq [uint16]0xAA64) "Cross-arch mock blood.exe has PE COFF Machine 0xAA64"

    $distArmOnly = Join-Path $WorkDir "dist-arm64-only"
    $pkgArmOnly = & $packageScript -Version "0.0.2" -Arch "arm64" -BloodExe $bloodArm64 -BdevExe $bdevArm64 -StdStoreDir $stdV2 -OutDir $distArmOnly
    Assert-True ($pkgArmOnly.Arch -eq "aarch64" -and $pkgArmOnly.ArchiveName -eq "blood-0.0.2-windows-aarch64.zip") "package-windows.ps1 packages ARM64 (0xAA64) archive"

    # Now package the cross-arch archive into shared $distV2 to prove both arch checksums land.
    $crossBlood = if ($crossArch -eq "aarch64") { $bloodArm64 } else {
        $x64Tmp = Join-Path $mockDir "blood-x64-cross.exe"
        Compile-CrossArchMockPe -Arch "x86_64" -SourcePath (Join-Path $mockDir "x64_blood.c") -OutExe $x64Tmp
        $x64Tmp
    }
    $crossBdev = if ($crossArch -eq "aarch64") { $bdevArm64 } else {
        $x64Bdev = Join-Path $mockDir "bdev-x64-cross.exe"
        Compile-CrossArchMockPe -Arch "x86_64" -SourcePath (Join-Path $mockDir "x64_bdev.c") -OutExe $x64Bdev
        $x64Bdev
    }
    $pkg2Cross = & $packageScript -Version "0.0.2" -Arch $crossArchAlias -BloodExe $crossBlood -BdevExe $crossBdev -StdStoreDir $stdV2 -OutDir $distV2
    Assert-True ($pkg2Cross.Arch -eq $crossArch -and $pkg2Cross.ArchiveName -eq "blood-0.0.2-windows-$crossArch.zip") "package-windows.ps1 packages the cross arch ($crossArch) archive"

    # Cross-stage ARM64 (0xAA64) archive via install.ps1 on x64 host: must verify 0xAA64 PE header cleanly without executing!
    $crossInstallRoot = Join-Path $WorkDir "install-arm64-cross"
    $armInstallRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkgArmOnly.ArchivePath,
        "-ChecksumsPath", $pkgArmOnly.ChecksumsPath,
        "-InstallRoot", $crossInstallRoot,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    if ($armInstallRun.ExitCode -ne 0) { Write-Host "ARM64 INSTALL STDOUT: $($armInstallRun.Stdout)"; Write-Host "ARM64 INSTALL STDERR: $($armInstallRun.Stderr)" }
    Assert-True ($armInstallRun.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $crossInstallRoot "bin\blood.exe"))) "install.ps1 stages ARM64 (0xAA64) archive cleanly with PE32+ verification"
    Assert-True ((Get-BloodPeMachine -Path (Join-Path $crossInstallRoot "bin\blood.exe")) -eq [uint16]0xAA64) "Installed cross-arch bin\blood.exe preserves PE COFF Machine 0xAA64"

    # Reject a K2 std-store with no sealed k2-std\<key>\std.pack
    $noSegRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $packageScript,
        "-Version", "0.0.2",
        "-BloodExe", $bloodV2,
        "-BdevExe", $bdevV1,
        "-StdStoreDir", $stdNoSeg,
        "-OutDir", (Join-Path $WorkDir "dist-noseg")
    )
    Assert-True ($noSegRun.ExitCode -ne 0 -and ($noSegRun.Stdout + $noSegRun.Stderr) -match 'k2-std\\<key>\\std\.pack') "package-windows.ps1 rejects std-store missing k2-std\<key>\std.pack"
    $stdEmptySecond = Join-Path $mockDir "std-empty-second"
    New-Item -ItemType Directory -Force -Path (Join-Path $stdEmptySecond $k2Rel), (Join-Path $stdEmptySecond "k2-std\bb") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $stdEmptySecond "sysroot.k2"), "marker")
    [System.IO.File]::WriteAllText((Join-Path $stdEmptySecond "$k2Rel\std.pack"), "seg")
    [System.IO.File]::WriteAllBytes((Join-Path $stdEmptySecond "k2-std\bb\std.pack"), [byte[]]@())
    $emptySecondRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $packageScript,
        "-Version", "0.0.2",
        "-BloodExe", $bloodV2,
        "-BdevExe", $bdevV1,
        "-StdStoreDir", $stdEmptySecond,
        "-OutDir", (Join-Path $WorkDir "dist-empty-second")
    )
    Assert-True ($emptySecondRun.ExitCode -ne 0 -and ($emptySecondRun.Stdout + $emptySecondRun.Stderr) -match 'std\.pack') "package-windows.ps1 rejects empty secondary k2-std pack"

    # Inject bin/legacy.exe into v1 archive (absent in v2) to prove orphan retirement on upgrade
    $pkg1Sha = Add-ExtraEntryToZipAndResign -ZipPath $pkg1.ArchivePath -ChecksumsPath $pkg1.ChecksumsPath -SourceFile $legacyExe -EntryName "bin/legacy.exe"
    $v1Slot = "std-store-0.0.1-$($pkg1Sha.Substring(0, 12))"
    $v2Slot = "std-store-0.0.2-$($pkg2.Sha256.Substring(0, 12))"

    Assert-True (Test-Path -LiteralPath $pkg1.ArchivePath) "Packaged v1 archive: $($pkg1.ArchiveName)"
    Assert-True (Test-Path -LiteralPath $pkg2.ArchivePath) "Packaged v2 archive: $($pkg2.ArchiveName)"

    # -----------------------------------------------------------------------
    # 4. Fail-closed tampered SHA-256 test
    # -----------------------------------------------------------------------
    Write-Host "==> [4/7] Tampered SHA-256 fail-closed check"
    $tamperedDir = Join-Path $WorkDir "tampered"
    New-Item -ItemType Directory -Force -Path $tamperedDir | Out-Null
    $tamperedZip = Join-Path $tamperedDir $pkg1.ArchiveName
    $bytes = [System.IO.File]::ReadAllBytes($pkg1.ArchivePath)
    $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 0xFF
    [System.IO.File]::WriteAllBytes($tamperedZip, $bytes)

    $tamperInstallRoot = Join-Path $WorkDir "install-tampered"
    $tamperRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $tamperedZip,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $tamperInstallRoot,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($tamperRun.ExitCode -ne 0) "Tampered archive fails closed with non-zero exit ($($tamperRun.ExitCode))"
    Assert-True (($tamperRun.Stderr + $tamperRun.Stdout) -match 'SHA-256 mismatch') "Tampered archive reports SHA-256 mismatch"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $tamperInstallRoot "bin\blood.exe"))) "Tampered archive aborted BEFORE extraction"

    # Matching -ExpectedSha256 (uppercase) succeeds against a matching archive + SHA256SUMS.txt
    $expectedOkRoot = Join-Path $WorkDir "install-expected-sha-ok"
    $expectedOkRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $expectedOkRoot,
        "-ExpectedSha256", $pkg1Sha.ToUpperInvariant(),
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    if ($expectedOkRun.ExitCode -ne 0) { Write-Host "EXPECTED SHA OK STDOUT: $($expectedOkRun.Stdout)"; Write-Host "EXPECTED SHA OK STDERR: $($expectedOkRun.Stderr)" }
    Assert-True ($expectedOkRun.ExitCode -eq 0) "Matching -ExpectedSha256 (uppercase) succeeds"
    Assert-True (Test-Path -LiteralPath (Join-Path $expectedOkRoot "bin\blood.exe")) "Matching -ExpectedSha256 extracted bin\blood.exe"

    # Replace the caller's archive after hashing but before extraction.
    $swapDir = Join-Path $WorkDir "archive-swap"
    $swapTemp = Join-Path $swapDir "temp"
    $swapTempTarget = Join-Path $swapDir "temp-target"
    New-Item -ItemType Directory -Force -Path $swapTempTarget | Out-Null
    New-Item -ItemType Junction -Path $swapTemp -Target $swapTempTarget | Out-Null
    $swapAcl = Get-Acl -LiteralPath $swapTempTarget
    $everyone = [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::WorldSid, $null)
    $swapAcl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
        $everyone, 'Modify', 'ContainerInherit, ObjectInherit', 'InheritOnly', 'Allow'))
    $swapAcl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
        $everyone, 'ReadAndExecute, CreateFiles, CreateDirectories', 'None', 'None', 'Allow'))
    Set-Acl -LiteralPath $swapTempTarget -AclObject $swapAcl
    $swapSource = Join-Path $swapDir $pkg1.ArchiveName
    [System.IO.File]::Copy($pkg1.ArchivePath, $swapSource)
    $swapRoot = Join-Path $WorkDir "install-archive-swap"
    $swapState = @{ Source = $swapSource; Replacement = $pkg2.ArchivePath; Temp = $swapTemp; Swapped = $false; Private = $false }
    $swapAction = {
        [System.IO.File]::Copy($swapState.Replacement, $swapState.Source, $true)
        $swapState.Swapped = $true
        $files = @(Get-ChildItem -LiteralPath $swapState.Temp -File -Force)
        if ($files.Count -eq 1) {
            $probe = $null
            try {
                $probe = [System.IO.File]::Open($files[0].FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite,
                    ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            } catch {
                $swapState.Private = ($_.Exception.GetBaseException() -is [System.IO.IOException])
            } finally {
                if ($null -ne $probe) { $probe.Dispose() }
            }
        }
    }.GetNewClosure()
    $swapBreakpoint = Set-PSBreakpoint -Command Expand-BloodVerifiedArchive -Action $swapAction
    $savedTemp = $env:TEMP
    $savedTmp = $env:TMP
    try {
        $env:TEMP = $swapTemp
        $env:TMP = $swapTemp
        & $installScript -ArchivePath $swapSource -ChecksumsPath $pkg1.ChecksumsPath -ExpectedSha256 $pkg1Sha -InstallRoot $swapRoot -NoPathUpdate -SkipDoctor
    } finally {
        $env:TEMP = $savedTemp
        $env:TMP = $savedTmp
        Remove-PSBreakpoint -Breakpoint $swapBreakpoint
    }
    Assert-True ($swapState.Swapped -and (Get-BloodFileSha256 -Path $swapSource) -eq $pkg2.Sha256) "Caller archive was replaced between verification and extraction"
    Assert-True $swapState.Private "Snapshot excludes other opens even under permissive temporary-directory ACLs"
    $swapManifest = [System.IO.File]::ReadAllText((Join-Path $swapRoot ".blood-install-manifest.json")) | ConvertFrom-Json
    Assert-True ($swapManifest.archive -eq $pkg1.ArchiveName -and $swapManifest.sha256 -eq $pkg1Sha) "Manifest records original archive name and trusted digest"
    Assert-True ($swapManifest.version_banner -eq "blood 0.0.1 (mock-v1)" -and (& (Join-Path $swapRoot "bin\blood.exe") --version) -eq "blood 0.0.1 (mock-v1)") "Installer smoke-ran and installed the verified payload"
    Assert-True (@(Get-ChildItem -LiteralPath $swapTemp -Force).Count -eq 0) "Archive swap left no temporary files"

    # Exercise the real download entry point, with only the HTTP transport mocked.
    & {
        $mock = @{ ArchiveUrl = "https://fixture.invalid/$($pkg1.ArchiveName)"; SumsUrl = "https://fixture.invalid/SHA256SUMS.txt" }
        $pathLikeName = "escaped-windows-$hostCanonArch.zip"
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        try { $mock.User = $identity.User } finally { $identity.Dispose() }
        function Invoke-WebRequest {
            param($Uri, $OutFile, $Headers, [switch]$UseBasicParsing)
            if ($Uri -eq $mock.SumsUrl) {
                $mock.Sums = $OutFile
                $acl = Get-Acl -LiteralPath ([System.IO.Path]::GetDirectoryName($OutFile))
                $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
                $mock.Private = ($acl.AreAccessRulesProtected -and $rules.Count -eq 1 -and
                    $rules[0].IdentityReference.Equals($mock.User) -and $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Equals($mock.User))
                if ($mock.Mode -eq 'pathlike-name') {
                    [System.IO.File]::WriteAllText($OutFile, "$pkg1Sha  $pathLikeName`n", [System.Text.UTF8Encoding]::new($false))
                } else {
                    [System.IO.File]::WriteAllBytes($OutFile, [System.IO.File]::ReadAllBytes($pkg1.ChecksumsPath))
                }
            } elseif ($Uri -eq $mock.ArchiveUrl) {
                $mock.ArchiveRequests++
                $mock.Archive = $OutFile
                if ([System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($OutFile)) -ne [System.IO.Path]::GetDirectoryName($mock.Sums)) {
                    throw "Archive download escaped private staging: $OutFile"
                }
                $acl = Get-Acl -LiteralPath $mock.Sums
                $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
                $mock.SumsPrivate = ($rules.Count -eq 1 -and $rules[0].IdentityReference.Equals($mock.User))
                if ($mock.Mode -eq 'rewrite-sums') {
                    # Even the installer identity replacing staged sums cannot change
                    # the digest already obtained before the archive request.
                    [System.IO.File]::WriteAllText($mock.Sums, "$($pkg2.Sha256)  $($pkg1.ArchiveName)`n", [System.Text.UTF8Encoding]::new($false))
                    [System.IO.File]::WriteAllBytes($OutFile, [System.IO.File]::ReadAllBytes($pkg2.ArchivePath))
                } else {
                    [System.IO.File]::WriteAllBytes($OutFile, [System.IO.File]::ReadAllBytes($pkg1.ArchivePath))
                }
            } else { throw "Unexpected mock download: $Uri" }
        }
        $savedTemp = $env:TEMP
        $savedTmp = $env:TMP
        try {
            $env:TEMP = $swapTemp
            $env:TMP = $swapTemp
            foreach ($mode in @('post-hash', 'rewrite-sums', 'pin-mismatch', 'pathlike-name')) {
                $mock.Mode = $mode
                $mock.ArchiveRequests = 0
                $mock.Private = $false
                $mock.SumsPrivate = $false
                $mock.Blocked = $false
                $mock.Replacement = $pkg2.ArchivePath
                $downloadRoot = Join-Path $WorkDir "install-download-$mode"
                $downloadArgs = @{ Version = "0.0.1"; ArchiveUrl = $mock.ArchiveUrl; ChecksumsUrl = $mock.SumsUrl
                    InstallRoot = $downloadRoot; NoPathUpdate = $true; SkipDoctor = $true }
                $breakpoint = $null
                if ($mode -eq 'post-hash') {
                    $action = {
                        try { [System.IO.File]::Copy($mock.Replacement, $mock.Archive, $true) } catch {
                            $mock.Blocked = (($_.Exception.GetBaseException().HResult -band 0xffff) -eq 32)
                        }
                    }.GetNewClosure()
                    $breakpoint = Set-PSBreakpoint -Command Expand-BloodVerifiedArchive -Action $action
                } elseif ($mode -eq 'pin-mismatch') {
                    $downloadArgs.ExpectedSha256 = "0" * 64
                } elseif ($mode -eq 'pathlike-name') {
                    $downloadArgs.Remove('ArchiveUrl')
                    $downloadArgs.Version = 'test/../../escaped'
                    $downloadArgs.Repo = 'example-org/blood'
                    $mock.ArchiveUrl = "https://github.com/example-org/blood/releases/download/vtest/../../escaped/blood-test/../../$pathLikeName"
                }
                $failure = ""
                try {
                    & $installScript @downloadArgs
                } catch {
                    $failure = $_.Exception.Message
                } finally {
                    if ($null -ne $breakpoint) { Remove-PSBreakpoint -Breakpoint $breakpoint }
                }
                Assert-True $mock.Private "Download staging is owner-only before writing sums ($mode)"
                if ($mode -eq 'pin-mismatch') {
                    Assert-True ($mock.ArchiveRequests -eq 0 -and $failure -match 'Aborting before download' -and -not (Test-Path -LiteralPath $downloadRoot)) "Mismatched pinned download digest aborts before requesting archive"
                } else {
                    Assert-True ($mock.SumsPrivate -and $mock.ArchiveRequests -eq 1) "Downloaded sums exclude other principals before archive request ($mode)"
                    if ($mode -eq 'post-hash') {
                        Assert-True ($failure -eq "" -and $mock.Blocked) "Downloaded archive rejects actual post-hash replacement with a sharing violation"
                        $manifest = [System.IO.File]::ReadAllText((Join-Path $downloadRoot ".blood-install-manifest.json")) | ConvertFrom-Json
                        Assert-True ($manifest.archive -eq $pkg1.ArchiveName -and $manifest.sha256 -eq $pkg1Sha -and $manifest.version_banner -eq "blood 0.0.1 (mock-v1)") "Downloaded archive retains trusted name, digest and smoke-run payload"
                    } elseif ($mode -eq 'pathlike-name') {
                        Assert-True ($failure -eq "") "Path-like release tag keeps the archive inside private staging"
                        $manifest = [System.IO.File]::ReadAllText((Join-Path $downloadRoot ".blood-install-manifest.json")) | ConvertFrom-Json
                        Assert-True ($manifest.archive -eq $pathLikeName -and $manifest.sha256 -eq $pkg1Sha) "Path-like release tag retains the published checksum basename"
                    } else {
                        Assert-True ($failure -match 'SHA-256 mismatch' -and $failure.Contains($pkg1Sha) -and -not (Test-Path -LiteralPath $downloadRoot)) "Changing staged sums and archive without a pin still rejects the replacement"
                    }
                }
                Assert-True (@(Get-ChildItem -LiteralPath $swapTemp -Force).Count -eq 0) "Download temp junction is clean after $mode"
            }
        } finally {
            $env:TEMP = $savedTemp
            $env:TMP = $savedTmp
        }
    }

    # Mismatched -ExpectedSha256 fails closed BEFORE extraction and leaves InstallRoot absent
    $expectedMismatchSha = "0000000000000000000000000000000000000000000000000000000000000001"
    $expectedMismatchRoot = Join-Path $WorkDir "install-expected-sha-mismatch"
    $expectedMismatchRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $expectedMismatchRoot,
        "-ExpectedSha256", $expectedMismatchSha,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($expectedMismatchRun.ExitCode -ne 0) "Mismatched -ExpectedSha256 fails closed with non-zero exit ($($expectedMismatchRun.ExitCode))"
    Assert-True ((ConvertTo-NormalizedProcessOutput ($expectedMismatchRun.Stderr + $expectedMismatchRun.Stdout)) -match 'expected manifest digest') "Mismatched -ExpectedSha256 reports expected manifest digest"
    Assert-True (-not (Test-Path -LiteralPath $expectedMismatchRoot)) "Mismatched -ExpectedSha256 left InstallRoot absent"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $expectedMismatchRoot "bin\blood.exe"))) "Mismatched -ExpectedSha256 aborted BEFORE extraction"

    # Malformed -ExpectedSha256 is rejected BEFORE extraction and leaves InstallRoot absent
    $expectedBadFormatRoot = Join-Path $WorkDir "install-expected-sha-malformed"
    $expectedBadFormatRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $expectedBadFormatRoot,
        "-ExpectedSha256", "abc123",
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($expectedBadFormatRun.ExitCode -ne 0) "Malformed -ExpectedSha256 fails closed with non-zero exit ($($expectedBadFormatRun.ExitCode))"
    Assert-True ((ConvertTo-NormalizedProcessOutput ($expectedBadFormatRun.Stderr + $expectedBadFormatRun.Stdout)) -match 'Invalid -ExpectedSha256') "Malformed -ExpectedSha256 reports Invalid -ExpectedSha256"
    Assert-True (-not (Test-Path -LiteralPath $expectedBadFormatRoot)) "Malformed -ExpectedSha256 left InstallRoot absent"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $expectedBadFormatRoot "bin\blood.exe"))) "Malformed -ExpectedSha256 aborted BEFORE extraction"

    # Blank and whitespace-padded -ExpectedSha256 are rejected BEFORE extraction
    $expectedBlankRoot = Join-Path $WorkDir "install-expected-sha-blank"
    $expectedBlankRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $expectedBlankRoot,
        "-ExpectedSha256", "   ",
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($expectedBlankRun.ExitCode -ne 0 -and ((ConvertTo-NormalizedProcessOutput ($expectedBlankRun.Stderr + $expectedBlankRun.Stdout)) -match 'Invalid -ExpectedSha256') -and -not (Test-Path -LiteralPath $expectedBlankRoot)) "Blank -ExpectedSha256 reports Invalid -ExpectedSha256 before extraction"

    $expectedPaddedRoot = Join-Path $WorkDir "install-expected-sha-padded"
    $expectedPaddedRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $expectedPaddedRoot,
        "-ExpectedSha256", " $pkg1Sha ",
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($expectedPaddedRun.ExitCode -ne 0 -and ((ConvertTo-NormalizedProcessOutput ($expectedPaddedRun.Stderr + $expectedPaddedRun.Stdout)) -match 'Invalid -ExpectedSha256') -and -not (Test-Path -LiteralPath $expectedPaddedRoot)) "Padded -ExpectedSha256 reports Invalid -ExpectedSha256 before extraction"

    # -----------------------------------------------------------------------
    # 5. Clean v1 install in bracketed/spaced/Unicode root + NTFS rollback safety
    # -----------------------------------------------------------------------
    Write-Host "==> [5/7] Clean v1 install in bracketed/spaced/Unicode root & NTFS rollback safety"
    $installRoot = Join-Path $WorkDir ("install [live] " + [char]0x03BB)
    $v1Run = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($v1Run.ExitCode -ne 0) { Write-Host "V1 STDOUT: $($v1Run.Stdout)"; Write-Host "V1 STDERR: $($v1Run.Stderr)" }
    Assert-True ($v1Run.ExitCode -eq 0) "Clean v1 install into bracketed/spaced/Unicode root exits 0"
    $v1NormOut = ConvertTo-NormalizedProcessOutput $v1Run.Stdout
    $v1HasRefresh = ($v1NormOut -match '\$env:Path = ''[^'']*install \[live\] [^'']*\\bin;'' \+ \$env:Path')
    if (-not $v1HasRefresh) { Write-Host "V1 STDOUT: $($v1Run.Stdout)" }
    Assert-True $v1HasRefresh "Clean v1 install prints current-session PATH refresh command"
    $liveBlood = Join-Path $installRoot "bin\blood.exe"
    $liveLegacy = Join-Path $installRoot "bin\legacy.exe"
    $currentPtr = Join-Path $installRoot "share\blood\std-store.current"
    $v1SlotDir = Join-Path $installRoot "share\blood\$v1Slot"
    $v2SlotDir = Join-Path $installRoot "share\blood\$v2Slot"
    Assert-True ((& $liveBlood --version).Trim() -eq "blood 0.0.1 (mock-v1)") "Installed v1 blood.exe --version matches"
    Assert-True (Test-Path -LiteralPath (Join-Path $installRoot "README.md")) "Installed root contains README.md"
    Assert-True (Test-Path -LiteralPath (Join-Path $installRoot "UNICODE-LICENSE.txt")) "Installed root contains the Unicode notice"
    Assert-True (Test-Path -LiteralPath $liveLegacy) "Installed v1 includes orphan candidate bin\legacy.exe"
    Assert-True ([System.IO.File]::ReadAllText($currentPtr).Trim() -eq $v1Slot) "std-store.current points to v1 slot ($v1Slot)"
    Assert-True ([System.IO.File]::ReadAllText((Join-Path $v1SlotDir "sysroot.k2")) -eq "v1-marker") "v1 slot sysroot.k2 matches"
    $manifestFile = Join-Path $installRoot ".blood-install-manifest.json"
    Assert-True (Test-Path -LiteralPath $manifestFile) "Ownership manifest written"
    $manifestParsed = [System.IO.File]::ReadAllText($manifestFile) | ConvertFrom-Json
    Assert-True ($manifestParsed.path_updated -eq $true) "Ownership manifest records path_updated=true after adding to isolated test PATH"
    $regAfterV1 = Get-RegistryPathSnapshot -SubKey $testRegSubKey
    Assert-True ($regAfterV1.Kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString -and $regAfterV1.Value.Contains("%SystemRoot%\system32") -and $regAfterV1.Value.Contains((Join-Path $installRoot "bin"))) "Isolated test registry Path updated as REG_EXPAND_SZ preserving %SystemRoot%"
    Assert-True (@(Get-ChildItem -LiteralPath $installRoot -Filter ".stage-*" -Force -ErrorAction SilentlyContinue).Count -eq 0) "Zero leftover .stage-* directories"

    # Plant non-owned user files/dirs (including std-store-notes and .notes.old-draft\) BEFORE
    # upgrade, reinstall, and uninstall to prove neither install.ps1 nor uninstall.ps1 deletes them!
    $userFile = Join-Path $installRoot "user-custom-note.txt"
    [System.IO.File]::WriteAllText($userFile, "keep-me")
    $userCustomStore = Join-Path $installRoot "share\blood\std-store-user-custom"
    New-Item -ItemType Directory -Force -Path $userCustomStore | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $userCustomStore "keep.txt"), "do-not-delete")
    $userNotesStore = Join-Path $installRoot "share\blood\std-store-notes"
    New-Item -ItemType Directory -Force -Path $userNotesStore | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $userNotesStore "notes.txt"), "my-notes")
    $userOldDraftRoot = Join-Path $installRoot ".notes.old-draft"
    $userOldDraftBin = Join-Path $installRoot "bin\.notes.old-draft"
    $userOldDraftShare = Join-Path $installRoot "share\blood\.notes.old-draft"
    New-Item -ItemType Directory -Force -Path $userOldDraftRoot, $userOldDraftBin, $userOldDraftShare | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $userOldDraftRoot "draft.txt"), "keep-root-draft")
    [System.IO.File]::WriteAllText((Join-Path $userOldDraftBin "draft.txt"), "keep-bin-draft")
    [System.IO.File]::WriteAllText((Join-Path $userOldDraftShare "draft.txt"), "keep-share-draft")

    # Trigger a REAL NTFS fault during v2 root swap (holding LICENSE with FILE_SHARE_NONE)
    $exclReady = Join-Path $WorkDir "excl.ready"
    $exclStop = Join-Path $WorkDir "excl.stop"
    $licenseFile = Join-Path $installRoot "LICENSE"
    $exclPsi = New-Object System.Diagnostics.ProcessStartInfo
    $exclPsi.FileName = $bdevV1
    $exclPsi.Arguments = "--exclusive-lock `"$exclReady`" `"$exclStop`" `"$licenseFile`""
    $exclPsi.WorkingDirectory = $WorkDir
    $exclPsi.UseShellExecute = $false
    $exclPsi.CreateNoWindow = $true
    $exclProc = [System.Diagnostics.Process]::Start($exclPsi)
    for ($w = 0; $w -lt 100 -and -not (Test-Path -LiteralPath $exclReady); $w++) { Start-Sleep -Milliseconds 25 }
    Assert-True (Test-Path -LiteralPath $exclReady) "Fault-injection helper holds exclusive NTFS lock on LICENSE"

    $rbRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($rbRun.ExitCode -ne 0) "Swap with exclusive lock on root file fails non-zero ($($rbRun.ExitCode))"
    Assert-True ((& $liveBlood --version).Trim() -eq "blood 0.0.1 (mock-v1)") "Rollback restored bin\blood.exe cleanly back to v1"
    Assert-True ([System.IO.File]::ReadAllText($currentPtr).Trim() -eq $v1Slot) "Rollback restored std-store.current back to v1 slot"
    Assert-True (-not (Test-Path -LiteralPath $v2SlotDir)) "Rollback removed newly placed v2 slot directory"
    Assert-True (@(Get-ChildItem -LiteralPath $installRoot -Filter ".stage-*" -Force -ErrorAction SilentlyContinue).Count -eq 0) "Rollback cleaned up .stage-* directory"

    [System.IO.File]::WriteAllText($exclStop, "stop")
    [void]$exclProc.WaitForExit(5000)
    $exclProc.Dispose()
    $exclProc = $null

    # End-to-end intermediate junction refusal: an existing v1 install whose share\blood
    # (then bin) is an intermediate junction to an outside target must be rejected before
    # any installer or uninstaller mutation, leaving previous install and outside files untouched.
    $juncRoot = Join-Path $WorkDir "intermediate-junction-root"
    $juncV1Run = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $juncRoot,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($juncV1Run.ExitCode -eq 0) "End-to-end junction fixture installed v1 cleanly"
    $juncLicense = Join-Path $juncRoot "LICENSE"
    $juncUninstall = Join-Path $juncRoot "uninstall.ps1"
    $juncManifest = Join-Path $juncRoot ".blood-install-manifest.json"
    $juncShareBlood = Join-Path $juncRoot "share\blood"
    $juncOutside = Join-Path $WorkDir "intermediate-junction-share-outside"
    [System.IO.Directory]::Move($juncShareBlood, $juncOutside)
    [System.IO.File]::WriteAllText((Join-Path $juncOutside "outside-keep.txt"), "keep-share-outside")
    $juncSlotFile = Get-ChildItem -LiteralPath $juncOutside -Recurse -File -Force | Where-Object { $_.Name -eq "sysroot.k2" } | Select-Object -First 1
    Assert-True ($null -ne $juncSlotFile) "End-to-end junction fixture captured outside K2 sysroot"
    $juncLicenseHash = Get-BloodFileSha256 -Path $juncLicense
    $juncManifestText = [System.IO.File]::ReadAllText($juncManifest)
    $juncUninstallHash = Get-BloodFileSha256 -Path $juncUninstall
    $juncOutsideCurrent = [System.IO.File]::ReadAllText((Join-Path $juncOutside "std-store.current"))
    $juncSlotHash = Get-BloodFileSha256 -Path $juncSlotFile.FullName
    & $env:ComSpec /c "mklink /J `"$juncShareBlood`" `"$juncOutside`"" | Out-Null
    Assert-True (Test-Path -LiteralPath $juncShareBlood) "Test setup created intermediate share\blood junction inside installed root"
    $juncInstallRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $juncRoot,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($juncInstallRun.ExitCode -ne 0 -and ((ConvertTo-NormalizedProcessOutput ($juncInstallRun.Stdout + $juncInstallRun.Stderr)) -match 'reparse point')) "install.ps1 refuses upgrade through intermediate share\blood junction before mutation"
    $juncUninstallRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $juncUninstall,
        "-InstallRoot", $juncRoot,
        "-NoPathUpdate"
    )
    Assert-True ($juncUninstallRun.ExitCode -ne 0 -and ((ConvertTo-NormalizedProcessOutput ($juncUninstallRun.Stdout + $juncUninstallRun.Stderr)) -match 'reparse point')) "uninstall.ps1 refuses cleanup through intermediate share\blood junction before mutation"
    Assert-True ((Get-BloodFileSha256 -Path $juncLicense) -eq $juncLicenseHash -and (Get-BloodFileSha256 -Path $juncUninstall) -eq $juncUninstallHash -and ([System.IO.File]::ReadAllText($juncManifest) -eq $juncManifestText)) "share\blood junction refusal left previous root install files and manifest untouched"
    Assert-True ((Get-BloodFileSha256 -Path $juncSlotFile.FullName) -eq $juncSlotHash -and ([System.IO.File]::ReadAllText((Join-Path $juncOutside "std-store.current")) -eq $juncOutsideCurrent) -and (Test-Path -LiteralPath (Join-Path $juncOutside "outside-keep.txt"))) "share\blood junction refusal left outside junction target files untouched"
    Assert-True (@(Get-ChildItem -LiteralPath $juncRoot -Filter ".stage-*" -Force -ErrorAction SilentlyContinue).Count -eq 0) "share\blood junction refusal created no stage directory"
    [System.IO.Directory]::Delete((ConvertTo-BloodExtendedPath -Path $juncShareBlood), $false)
    [System.IO.Directory]::Move($juncOutside, $juncShareBlood)

    $juncBin = Join-Path $juncRoot "bin"
    $juncBinOutside = Join-Path $WorkDir "intermediate-junction-bin-outside"
    [System.IO.Directory]::Move($juncBin, $juncBinOutside)
    [System.IO.File]::WriteAllText((Join-Path $juncBinOutside "bin-keep.txt"), "keep-bin-outside")
    $juncBinBloodHash = Get-BloodFileSha256 -Path (Join-Path $juncBinOutside "blood.exe")
    $juncBinBdevHash = Get-BloodFileSha256 -Path (Join-Path $juncBinOutside "bdev.exe")
    $juncLicenseHash = Get-BloodFileSha256 -Path $juncLicense
    $juncManifestText = [System.IO.File]::ReadAllText($juncManifest)
    $juncUninstallHash = Get-BloodFileSha256 -Path $juncUninstall
    & $env:ComSpec /c "mklink /J `"$juncBin`" `"$juncBinOutside`"" | Out-Null
    Assert-True (Test-Path -LiteralPath $juncBin) "Test setup created intermediate bin junction inside installed root"
    $juncBinInstallRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $juncRoot,
        "-NoPathUpdate",
        "-SkipDoctor"
    )
    Assert-True ($juncBinInstallRun.ExitCode -ne 0 -and ((ConvertTo-NormalizedProcessOutput ($juncBinInstallRun.Stdout + $juncBinInstallRun.Stderr)) -match 'reparse point')) "install.ps1 refuses upgrade through intermediate bin junction before mutation"
    $juncBinUninstallRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $juncUninstall,
        "-InstallRoot", $juncRoot,
        "-NoPathUpdate"
    )
    Assert-True ($juncBinUninstallRun.ExitCode -ne 0 -and ((ConvertTo-NormalizedProcessOutput ($juncBinUninstallRun.Stdout + $juncBinUninstallRun.Stderr)) -match 'reparse point')) "uninstall.ps1 refuses cleanup through intermediate bin junction before mutation"
    Assert-True ((Get-BloodFileSha256 -Path (Join-Path $juncBinOutside "blood.exe")) -eq $juncBinBloodHash -and (Get-BloodFileSha256 -Path (Join-Path $juncBinOutside "bdev.exe")) -eq $juncBinBdevHash -and (Test-Path -LiteralPath (Join-Path $juncBinOutside "bin-keep.txt"))) "bin junction refusal left outside junction target files untouched"
    Assert-True ((Get-BloodFileSha256 -Path $juncLicense) -eq $juncLicenseHash -and (Get-BloodFileSha256 -Path $juncUninstall) -eq $juncUninstallHash -and ([System.IO.File]::ReadAllText($juncManifest) -eq $juncManifestText)) "bin junction refusal left previous root install files and manifest untouched"
    Assert-True (@(Get-ChildItem -LiteralPath $juncRoot -Filter ".stage-*" -Force -ErrorAction SilentlyContinue).Count -eq 0) "bin junction refusal created no stage directory"
    [System.IO.Directory]::Delete((ConvertTo-BloodExtendedPath -Path $juncBin), $false)
    [System.IO.Directory]::Move($juncBinOutside, $juncBin)
    Remove-BloodPathForce -Root $WorkDir -Path $juncRoot

    # -----------------------------------------------------------------------
    # 6. Zero-downtime live upgrade (v1 -> v2) + reinstall (v2 -> v2) while
    #    v1 blood.exe is RUNNING and memory-mapping BOTH v1 slot & legacy std-store!
    # -----------------------------------------------------------------------
    Write-Host "==> [6/7] Zero-downtime live upgrade & reinstall under active mapped std-store locks"

    $legacyStoreDir = Join-Path $installRoot "share\blood\std-store"
    New-Item -ItemType Directory -Force -Path (Join-Path $legacyStoreDir $k2Rel) | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $legacyStoreDir "sysroot.k2"), "legacy-marker")
    $legacyPack = Join-Path $legacyStoreDir "$k2Rel\test.pack"
    [System.IO.File]::WriteAllText($legacyPack, ("legacy-pack-payload-" * 256))
    $v1Pack = Join-Path $v1SlotDir "$k2Rel\test.pack"

    $lockReady = Join-Path $WorkDir "lock.ready"
    $lockStop = Join-Path $WorkDir "lock.stop"
    $lockPsi = New-Object System.Diagnostics.ProcessStartInfo
    $lockPsi.FileName = $liveBlood
    $lockPsi.Arguments = "--hold-lock `"$lockReady`" `"$lockStop`" `"$v1Pack`" `"$legacyPack`""
    $lockPsi.WorkingDirectory = $WorkDir
    $lockPsi.UseShellExecute = $false
    $lockPsi.CreateNoWindow = $true
    $lockProc = [System.Diagnostics.Process]::Start($lockPsi)
    for ($w = 0; $w -lt 100 -and -not (Test-Path -LiteralPath $lockReady); $w++) { Start-Sleep -Milliseconds 25 }
    Assert-True ((Test-Path -LiteralPath $lockReady) -and (-not $lockProc.HasExited)) "v1 bin\blood.exe is running & memory-mapping BOTH std-store-<v1> and legacy std-store (PID $($lockProc.Id))"

    $upRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($upRun.ExitCode -ne 0) { Write-Host "UPGRADE STDOUT: $($upRun.Stdout)"; Write-Host "UPGRADE STDERR: $($upRun.Stderr)" }
    Assert-True ($upRun.ExitCode -eq 0) "Zero-downtime v1 -> v2 upgrade exits 0 while v1 exe + both std-store packs are mapped"
    Assert-True (-not $lockProc.HasExited) "Running v1 blood.exe stayed alive with mapped packs during upgrade"
    Assert-True ((& $liveBlood --version).Trim() -eq "blood 0.0.2 (mock-v2)") "Live bin\blood.exe immediately serves v2"
    Assert-True ([System.IO.File]::ReadAllText($currentPtr).Trim() -eq $v2Slot) "std-store.current atomically switched to v2 slot ($v2Slot)"
    Assert-True ([System.IO.File]::ReadAllText((Join-Path $v2SlotDir "sysroot.k2")) -eq "v2-marker") "v2 slot sysroot.k2 serves v2-marker"
    $v2ProofInstalled = Join-Path $v2SlotDir $v2ProofRel
    Assert-True ([System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "intern.pack")).Ticks -eq $oddInternTicks -and [System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "std.front")).Ticks -eq $oddFrontTicks -and [System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "behavior-1")).Ticks -eq $oddBehaviorTicks) "Installed K2 proof files preserve exact odd/subsecond UTC mtimes"
    Assert-True ([System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2SlotDir "sysroot.k2")).Ticks -ne $sysrootTicks) "Non-proof sysroot.k2 does not carry incidental build mtime"
    Assert-True (-not (Test-Path -LiteralPath $liveLegacy)) "Orphan bin\legacy.exe from v1 manifest was retired on upgrade"
    $manifestV2 = [System.IO.File]::ReadAllText($manifestFile) | ConvertFrom-Json
    Assert-True ($manifestV2.path_updated -eq $true) "path_updated=true survived v1 -> v2 upgrade"
    $tombstones = @(Get-ChildItem -LiteralPath (Join-Path $installRoot "bin") -Filter ".blood.old-*.exe" -Force)
    Assert-True ($tombstones.Count -ge 1) "Locked v1 binary moved aside to tombstone ($($tombstones[0].Name))"

    # Same-archive v2 -> v2 reinstall while v2's own pack is ALSO memory-mapped -> proves in-place slot reuse!
    $v2Pack = Join-Path $v2SlotDir "$k2Rel\test.pack"
    $v2MapReady = Join-Path $WorkDir "v2map.ready"
    $v2MapStop = Join-Path $WorkDir "v2map.stop"
    $v2MapPsi = New-Object System.Diagnostics.ProcessStartInfo
    $v2MapPsi.FileName = $bdevV1
    $v2MapPsi.Arguments = "--hold-lock `"$v2MapReady`" `"$v2MapStop`" `"$v2Pack`""
    $v2MapPsi.WorkingDirectory = $WorkDir
    $v2MapPsi.UseShellExecute = $false
    $v2MapPsi.CreateNoWindow = $true
    $v2MapProc = [System.Diagnostics.Process]::Start($v2MapPsi)
    for ($w = 0; $w -lt 100 -and -not (Test-Path -LiteralPath $v2MapReady); $w++) { Start-Sleep -Milliseconds 25 }
    Assert-True ((Test-Path -LiteralPath $v2MapReady) -and (-not $v2MapProc.HasExited)) "v2 slot pack is memory-mapped before same-archive reinstall"
    $v2PackTimeBeforeReuse = [System.IO.File]::GetLastWriteTimeUtc($v2Pack).Ticks
    $v2PackHashBeforeReuse = Get-BloodFileSha256 -Path $v2Pack
    $v2SlotCreationBeforeReuse = (Get-Item -LiteralPath $v2SlotDir -Force).CreationTimeUtc.Ticks

    $reinstallRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($reinstallRun.ExitCode -ne 0) { Write-Host "REINSTALL STDOUT: $($reinstallRun.Stdout)"; Write-Host "REINSTALL STDERR: $($reinstallRun.Stderr)" }
    Assert-True ($reinstallRun.ExitCode -eq 0) "Same-archive v2 -> v2 reinstall exits 0 via in-place slot reuse even while v2 pack is mapped"
    Assert-True ([System.IO.File]::GetLastWriteTimeUtc($v2Pack).Ticks -eq $v2PackTimeBeforeReuse -and [System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "std.front")).Ticks -eq $oddFrontTicks) "Valid K2 slot reused in place under lock preserves exact proof times"
    Assert-True ((Get-BloodFileSha256 -Path $v2Pack) -eq $v2PackHashBeforeReuse -and (Get-Item -LiteralPath $v2SlotDir -Force).CreationTimeUtc.Ticks -eq $v2SlotCreationBeforeReuse) "Intact K2 slot reuse leaves live slot identity and pack bytes unchanged"
    Assert-True ([System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "behavior-1")).Ticks -eq $oddBehaviorTicks -and [System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "intern.pack")).Ticks -eq $oddInternTicks) "Intact K2 slot reuse preserves deep behavior-1 and intern proof ticks"
    $manifestV2Again = [System.IO.File]::ReadAllText($manifestFile) | ConvertFrom-Json
    Assert-True ($manifestV2Again.path_updated -eq $true) "path_updated=true survived same-archive v2 -> v2 reinstall"

    # Let v1 exit (releasing v1 exe + v1 pack + legacy pack), then re-run v2 install -> verify reaping!
    [System.IO.File]::WriteAllText($lockStop, "stop")
    [void]$lockProc.WaitForExit(5000)
    $lockProc.Dispose()
    $lockProc = $null

    $reapRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    Assert-True ($reapRun.ExitCode -eq 0) "Post-unlock reinstall exits 0"
    $tombstonesAfter = @(Get-ChildItem -LiteralPath (Join-Path $installRoot "bin") -Filter ".blood.old-*.exe" -Force -ErrorAction SilentlyContinue)
    Assert-True ($tombstonesAfter.Count -eq 0) "Unlocked bin\ tombstone reaped automatically"
    Assert-True (-not (Test-Path -LiteralPath $v1SlotDir)) "Stale std-store-<v1> directory reaped automatically after unlock"
    Assert-True (-not (Test-Path -LiteralPath $legacyStoreDir)) "Inactive legacy share\blood\std-store reaped automatically after unlock"
    Assert-True (Test-Path -LiteralPath (Join-Path $userCustomStore "keep.txt")) "install.ps1 preserved unowned share\blood\std-store-user-custom across upgrade/reinstall"
    Assert-True (Test-Path -LiteralPath (Join-Path $userNotesStore "notes.txt")) "install.ps1 preserved unowned share\blood\std-store-notes across upgrade/reinstall"
    Assert-True (Test-Path -LiteralPath (Join-Path $userOldDraftRoot "draft.txt")) "install.ps1 preserved unowned .notes.old-draft\ in root"
    Assert-True (Test-Path -LiteralPath (Join-Path $userOldDraftBin "draft.txt")) "install.ps1 preserved unowned bin\.notes.old-draft\"
    Assert-True (Test-Path -LiteralPath (Join-Path $userOldDraftShare "draft.txt")) "install.ps1 preserved unowned share\blood\.notes.old-draft\"

    # P1 regression test: damaged std-store slot (missing/zeroed k2-std\<key>\std.pack while sysroot.k2
    # still matches) MUST NOT be reused on reinstall; install.ps1 must restore the pack segment!
    [System.IO.File]::WriteAllText($v2MapStop, "stop")
    [void]$v2MapProc.WaitForExit(5000)
    $v2MapProc.Dispose()
    $v2MapProc = $null

    [System.IO.File]::SetLastWriteTimeUtc((Join-Path $v2ProofInstalled "intern.pack"), $oddInternTime.AddTicks(1))
    $staleRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    Assert-True ($staleRun.ExitCode -eq 0 -and [System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "intern.pack")).Ticks -eq $oddInternTicks) "Stale proof mtime reinstall replaces slot and restores exact UTC ticks"

    # Equal-length byte corruption in sealed std.pack MUST NOT be reused; reinstall replaces and restores it.
    $v2SegPack = Join-Path $v2SlotDir "$k2Rel\std.pack"
    $v2PackOriginalBytes = [System.IO.File]::ReadAllBytes($v2SegPack)
    $v2PackOriginalHash = Get-BloodFileSha256 -Path $v2SegPack
    $v2PackCorruptBytes = [byte[]]$v2PackOriginalBytes.Clone()
    $v2PackCorruptBytes[0] = [byte]($v2PackCorruptBytes[0] -bxor 0xFF)
    [System.IO.File]::WriteAllBytes($v2SegPack, $v2PackCorruptBytes)
    Assert-True ((Get-Item -LiteralPath $v2SegPack).Length -eq $v2PackOriginalBytes.Length -and (Get-BloodFileSha256 -Path $v2SegPack) -ne $v2PackOriginalHash) "Simulated equal-length std.pack byte corruption alters content only"
    $equalLenRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($equalLenRun.ExitCode -ne 0) { Write-Host "EQUAL-LENGTH STDOUT: $($equalLenRun.Stdout)"; Write-Host "EQUAL-LENGTH STDERR: $($equalLenRun.Stderr)" }
    Assert-True ($equalLenRun.ExitCode -eq 0) "Reinstall over equal-length std.pack byte corruption exits 0"
    Assert-True ((Get-BloodFileSha256 -Path $v2SegPack) -eq $v2PackOriginalHash -and [System.IO.File]::ReadAllBytes($v2SegPack).Length -eq $v2PackOriginalBytes.Length) "Reinstall restored equal-length corrupted k2-std\<key>\std.pack"
    Assert-True ([System.IO.File]::GetLastWriteTimeUtc((Join-Path $v2ProofInstalled "behavior-1")).Ticks -eq $oddBehaviorTicks) "Corrupted-slot replacement restored exact proof ticks"

    # Missing deep behavior-1 proof MUST NOT be reused; reinstall replaces the slot and restores it.
    $v2InstalledBehavior = Join-Path $v2ProofInstalled "behavior-1"
    $v2BehaviorOriginalBytes = [System.IO.File]::ReadAllBytes($v2InstalledBehavior)
    Remove-Item -LiteralPath $v2InstalledBehavior -Force
    Assert-True (-not (Test-Path -LiteralPath $v2InstalledBehavior)) "Simulated missing deep behavior-1 proof in installed v2 std-store"
    $missingProofRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($missingProofRun.ExitCode -ne 0) { Write-Host "MISSING-PROOF STDOUT: $($missingProofRun.Stdout)"; Write-Host "MISSING-PROOF STDERR: $($missingProofRun.Stderr)" }
    Assert-True ($missingProofRun.ExitCode -eq 0) "Reinstall over missing deep behavior-1 proof exits 0"
    Assert-True ((Test-Path -LiteralPath $v2InstalledBehavior) -and ([System.IO.File]::ReadAllBytes($v2InstalledBehavior).Length -eq $v2BehaviorOriginalBytes.Length) -and ([System.IO.File]::GetLastWriteTimeUtc($v2InstalledBehavior).Ticks -eq $oddBehaviorTicks)) "Reinstall restored missing deep behavior-1 proof with exact content and mtime"

    Remove-Item -LiteralPath $v2SegPack -Force
    Assert-True (-not (Test-Path -LiteralPath $v2SegPack)) "Simulated damaged v2 std-store by deleting k2-std\<key>\std.pack (sysroot.k2 intact)"
    $repairRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($repairRun.ExitCode -ne 0) { Write-Host "REPAIR STDOUT: $($repairRun.Stdout)"; Write-Host "REPAIR STDERR: $($repairRun.Stderr)" }
    Assert-True ($repairRun.ExitCode -eq 0) "Reinstall over damaged std-store (missing pack) exits 0"
    Assert-True ((Test-Path -LiteralPath $v2SegPack) -and ([System.IO.File]::ReadAllText($v2SegPack) -eq "seg-v2")) "Reinstall restored missing k2-std\<key>\std.pack instead of reusing broken slot"

    # Also verify a zero-byte truncated pack segment is rejected and repaired on reinstall
    [System.IO.File]::WriteAllBytes($v2SegPack, [byte[]]@())
    $repairTruncRun = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $installRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    Assert-True ($repairTruncRun.ExitCode -eq 0 -and ([System.IO.File]::ReadAllText($v2SegPack) -eq "seg-v2")) "Reinstall restored 0-byte truncated k2-std\<key>\std.pack"

    # Re-map v2 pack before testing locked uninstall in step 7
    Remove-Item -LiteralPath $v2MapReady, $v2MapStop -Force -ErrorAction SilentlyContinue
    $v2MapProc = [System.Diagnostics.Process]::Start($v2MapPsi)
    for ($w = 0; $w -lt 100 -and -not (Test-Path -LiteralPath $v2MapReady); $w++) { Start-Sleep -Milliseconds 25 }
    Assert-True ((Test-Path -LiteralPath $v2MapReady) -and (-not $v2MapProc.HasExited)) "v2 slot pack re-mapped for locked uninstall check"

    # -----------------------------------------------------------------------
    # 7. Mapped-store-resilient uninstall + retry + non-owned preservation + portable refusal + PATH gating
    # -----------------------------------------------------------------------
    Write-Host "==> [7/7] Locked uninstall manifest preservation + retry, non-owned preservation, portable refusal & PATH gating"

    # v2MapProc is STILL mapping share\blood\$v2Slot\k2-std\<key>\test.pack!
    Assert-True (-not $v2MapProc.HasExited) "v2 std-store pack is actively memory-mapped during uninstall"
    $unRun = Invoke-PwshSubprocess -Arguments @(
        "-File", (Join-Path $installRoot "uninstall.ps1"),
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($unRun.ExitCode -ne 0) { Write-Host "UNINSTALL STDOUT: $($unRun.Stdout)"; Write-Host "UNINSTALL STDERR: $($unRun.Stderr)" }
    $unAllOut = $unRun.Stdout + $unRun.Stderr
    Assert-True ($unRun.ExitCode -eq 0) "uninstall.ps1 with a memory-mapped std-store exits 0"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $installRoot "bin\blood.exe"))) "uninstall.ps1 removed bin\blood.exe"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $installRoot "bin\bdev.exe"))) "uninstall.ps1 removed bin\bdev.exe"
    Assert-True (-not (Test-Path -LiteralPath $currentPtr)) "uninstall.ps1 removed share\blood\std-store.current"
    Assert-True (Test-Path -LiteralPath $manifestFile) "uninstall.ps1 KEPT .blood-install-manifest.json while DeferredCount > 0"
    Assert-True (Test-Path -LiteralPath (Join-Path $installRoot "uninstall.ps1")) "uninstall.ps1 KEPT itself while DeferredCount > 0 so retry works"
    Assert-True ($unAllOut -match 'locked item\(s\) deferred' -and $unAllOut -notmatch 'preserved non-owned user files') "uninstall.ps1 reports deferred state accurately (no misleading 'preserved non-owned user files' text)"
    Assert-True (Test-Path -LiteralPath $userFile) "uninstall.ps1 preserved non-owned user file (user-custom-note.txt)"
    Assert-True (Test-Path -LiteralPath (Join-Path $userCustomStore "keep.txt")) "uninstall.ps1 preserved non-owned share\blood\std-store-user-custom"

    $regAfterUn = Get-RegistryPathSnapshot -SubKey $testRegSubKey
    Assert-True ($regAfterUn.Kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString -and $regAfterUn.Value -eq "%SystemRoot%\system32;%USERPROFILE%\bin") "uninstall.ps1 cleaned Blood bin from isolated test PATH while preserving REG_EXPAND_SZ %VAR% tokens"

    # Release v2MapProc and retry uninstall.ps1 -> finishes cleanly, deletes v2Slot + manifest + uninstall.ps1!
    [System.IO.File]::WriteAllText($v2MapStop, "stop")
    [void]$v2MapProc.WaitForExit(5000)
    $v2MapProc.Dispose()
    $v2MapProc = $null

    $unRetry = Invoke-PwshSubprocess -Arguments @(
        "-File", (Join-Path $installRoot "uninstall.ps1"),
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($unRetry.ExitCode -ne 0) { Write-Host "UNINSTALL RETRY STDOUT: $($unRetry.Stdout)"; Write-Host "UNINSTALL RETRY STDERR: $($unRetry.Stderr)" }
    Assert-True ($unRetry.ExitCode -eq 0) "Retry uninstall.ps1 after unlock exits 0"
    Assert-True (-not (Test-Path -LiteralPath $v2SlotDir)) "Retry uninstall.ps1 removed previously locked v2Slot"
    Assert-True (-not (Test-Path -LiteralPath $manifestFile)) "Retry uninstall.ps1 removed .blood-install-manifest.json once DeferredCount == 0"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $installRoot "uninstall.ps1"))) "Retry uninstall.ps1 removed itself once DeferredCount == 0"
    Assert-True (Test-Path -LiteralPath $userFile) "Retry uninstall.ps1 still preserved user-custom-note.txt"
    Assert-True (Test-Path -LiteralPath (Join-Path $userCustomStore "keep.txt")) "Retry uninstall.ps1 still preserved non-owned share\blood\std-store-user-custom"
    Assert-True (Test-Path -LiteralPath (Join-Path $userNotesStore "notes.txt")) "Retry uninstall.ps1 still preserved non-owned share\blood\std-store-notes"
    Assert-True (Test-Path -LiteralPath (Join-Path $userOldDraftRoot "draft.txt")) "Retry uninstall.ps1 still preserved non-owned .notes.old-draft\ in root"
    Assert-True (Test-Path -LiteralPath (Join-Path $userOldDraftBin "draft.txt")) "Retry uninstall.ps1 still preserved non-owned bin\.notes.old-draft\"
    Assert-True (Test-Path -LiteralPath (Join-Path $userOldDraftShare "draft.txt")) "Retry uninstall.ps1 still preserved non-owned share\blood\.notes.old-draft\"

    # Locked tombstone regression: manifest owned_tombstones and scanned .*.old-* entries must
    # defer when locked, warn, avoid double-counting overlap, and preserve manifest + uninstall.ps1.
    $tombManifestRoot = Join-Path $WorkDir "uninstall-locked-manifest-tombstone"
    $tmBin = Join-Path $tombManifestRoot "bin"
    New-Item -ItemType Directory -Force -Path $tmBin | Out-Null
    $tmExe = Join-Path $tmBin "blood.exe"
    $tmLegacy = Join-Path $tmBin ".legacy.tombstone"
    $tmOverlap = Join-Path $tmBin ".blood.old-20261212T010203456Z.exe"
    $tmManifest = Join-Path $tombManifestRoot ".blood-install-manifest.json"
    $tmUninstall = Join-Path $tombManifestRoot "uninstall.ps1"
    [System.IO.File]::WriteAllText($tmExe, "exe")
    [System.IO.File]::WriteAllText($tmLegacy, "legacy-tombstone")
    [System.IO.File]::WriteAllText($tmOverlap, "overlap-tombstone")
    Copy-Item -LiteralPath $uninstallScript -Destination $tmUninstall
    $tmManifestObj = [ordered]@{
        schema_version = 1
        product = "blood"
        version = "0.0.1"
        path_updated = $false
        owned_files = @("bin\blood.exe", "uninstall.ps1")
        owned_dirs = @()
        owned_tombstones = @("bin\.legacy.tombstone", "bin\.blood.old-20261212T010203456Z.exe")
    }
    [System.IO.File]::WriteAllText($tmManifest, ($tmManifestObj | ConvertTo-Json -Depth 4))
    $tmLock1 = [System.IO.File]::Open($tmLegacy, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $tmLock2 = $null
    try {
        $tmLock2 = [System.IO.File]::Open($tmOverlap, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $tmRun = Invoke-PwshSubprocess -Arguments @(
            "-File", $tmUninstall,
            "-NoPathUpdate"
        )
        if ($tmRun.ExitCode -ne 0) { Write-Host "LOCKED-MANIFEST-TOMB STDOUT: $($tmRun.Stdout)"; Write-Host "LOCKED-MANIFEST-TOMB STDERR: $($tmRun.Stderr)" }
        $tmNormOut = ConvertTo-NormalizedProcessOutput ($tmRun.Stdout + $tmRun.Stderr)
        Assert-True ($tmRun.ExitCode -eq 0) "uninstall.ps1 with locked manifest tombstones exits 0"
        Assert-True (-not (Test-Path -LiteralPath $tmExe)) "uninstall.ps1 removed unlocked bin\blood.exe while tombstones remained locked"
        Assert-True ((Test-Path -LiteralPath $tmLegacy) -and (Test-Path -LiteralPath $tmOverlap)) "Locked manifest tombstones remained on disk until unlocked"
        Assert-True ((Test-Path -LiteralPath $tmManifest) -and (Test-Path -LiteralPath $tmUninstall)) "uninstall.ps1 preserved manifest and itself while manifest tombstones were locked"
        Assert-True ($tmNormOut -match '2 locked item\(s\) deferred' -and $tmNormOut -match 'Could not remove') "uninstall.ps1 warned and counted overlapping locked manifest tombstone once"
    } finally {
        if ($null -ne $tmLock2) { $tmLock2.Dispose() }
        $tmLock1.Dispose()
    }
    $tmRetry = Invoke-PwshSubprocess -Arguments @(
        "-File", $tmUninstall,
        "-NoPathUpdate"
    )
    if ($tmRetry.ExitCode -ne 0) { Write-Host "LOCKED-MANIFEST-TOMB RETRY STDOUT: $($tmRetry.Stdout)"; Write-Host "LOCKED-MANIFEST-TOMB RETRY STDERR: $($tmRetry.Stderr)" }
    Assert-True ($tmRetry.ExitCode -eq 0 -and -not (Test-Path -LiteralPath $tombManifestRoot)) "Retry uninstall.ps1 removed unlocked manifest tombstones, manifest, uninstall.ps1, and root"

    $tombScanRoot = Join-Path $WorkDir "uninstall-locked-scanned-tombstone"
    $tsBin = Join-Path $tombScanRoot "bin"
    New-Item -ItemType Directory -Force -Path $tsBin | Out-Null
    $tsExe = Join-Path $tsBin "blood.exe"
    $tsTomb = Join-Path $tsBin ".blood.old-20261212T010203456Z.exe"
    $tsManifest = Join-Path $tombScanRoot ".blood-install-manifest.json"
    $tsUninstall = Join-Path $tombScanRoot "uninstall.ps1"
    [System.IO.File]::WriteAllText($tsExe, "exe")
    [System.IO.File]::WriteAllText($tsTomb, "scanned-tombstone")
    Copy-Item -LiteralPath $uninstallScript -Destination $tsUninstall
    $tsManifestObj = [ordered]@{
        schema_version = 1
        product = "blood"
        version = "0.0.1"
        path_updated = $false
        owned_files = @("bin\blood.exe", "uninstall.ps1")
        owned_dirs = @()
        owned_tombstones = @()
    }
    [System.IO.File]::WriteAllText($tsManifest, ($tsManifestObj | ConvertTo-Json -Depth 4))
    $tsLock = [System.IO.File]::Open($tsTomb, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $tsRun = Invoke-PwshSubprocess -Arguments @(
            "-File", $tsUninstall,
            "-NoPathUpdate"
        )
        if ($tsRun.ExitCode -ne 0) { Write-Host "LOCKED-SCANNED-TOMB STDOUT: $($tsRun.Stdout)"; Write-Host "LOCKED-SCANNED-TOMB STDERR: $($tsRun.Stderr)" }
        $tsNormOut = ConvertTo-NormalizedProcessOutput ($tsRun.Stdout + $tsRun.Stderr)
        Assert-True ($tsRun.ExitCode -eq 0) "uninstall.ps1 with locked scanned tombstone exits 0"
        Assert-True (-not (Test-Path -LiteralPath $tsExe)) "uninstall.ps1 removed unlocked bin\blood.exe while scanned tombstone remained locked"
        Assert-True ((Test-Path -LiteralPath $tsTomb) -and (Test-Path -LiteralPath $tsManifest) -and (Test-Path -LiteralPath $tsUninstall)) "uninstall.ps1 preserved scanned tombstone, manifest, and itself while locked"
        Assert-True ($tsNormOut -match '1 locked item\(s\) deferred' -and $tsNormOut -match 'Could not remove') "uninstall.ps1 warned and deferred locked scanned tombstone"
    } finally {
        $tsLock.Dispose()
    }
    $tsRetry = Invoke-PwshSubprocess -Arguments @(
        "-File", $tsUninstall,
        "-NoPathUpdate"
    )
    if ($tsRetry.ExitCode -ne 0) { Write-Host "LOCKED-SCANNED-TOMB RETRY STDOUT: $($tsRetry.Stdout)"; Write-Host "LOCKED-SCANNED-TOMB RETRY STDERR: $($tsRetry.Stderr)" }
    Assert-True ($tsRetry.ExitCode -eq 0 -and -not (Test-Path -LiteralPath $tombScanRoot)) "Retry uninstall.ps1 removed unlocked scanned tombstone, manifest, uninstall.ps1, and root"

    # Portable-zip non-fallthrough test: unpacked zip has bin\blood.exe + uninstall.ps1, NO manifest -> MUST refuse!
    $portableDir = Join-Path $WorkDir "portable-zip"
    Expand-BloodVerifiedArchive -ZipPath $pkg2.ArchivePath -StageDir $portableDir
    $portRun = Invoke-PwshSubprocess -Arguments @(
        "-File", (Join-Path $portableDir "uninstall.ps1"),
        "-NoPathUpdate"
    )
    Assert-True ($portRun.ExitCode -ne 0 -and ($portRun.Stdout + $portRun.Stderr) -match 'portable archive') "uninstall.ps1 refuses portable-zip non-fallthrough instead of targeting LOCALAPPDATA"
    Assert-True (Test-Path -LiteralPath (Join-Path $portableDir "bin\blood.exe")) "Portable-zip refusal left portable bin\blood.exe untouched"

    # Prove path_updated=false gating: pre-existing PATH entry is NOT removed on uninstall
    $miniRoot = Join-Path $WorkDir "install-preexisting-path"
    $miniBin = Join-Path $miniRoot "bin"
    $rk2 = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testRegSubKey, $true)
    try {
        $rk2.SetValue("Path", "%SystemRoot%\system32;$miniBin", [Microsoft.Win32.RegistryValueKind]::ExpandString)
    } finally {
        $rk2.Dispose()
    }
    $miniInst = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg2.ArchivePath,
        "-ChecksumsPath", $pkg2.ChecksumsPath,
        "-InstallRoot", $miniRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    Assert-True ($miniInst.ExitCode -eq 0) "Install with pre-existing PATH entry exits 0"
    $miniManifest = [System.IO.File]::ReadAllText((Join-Path $miniRoot ".blood-install-manifest.json")) | ConvertFrom-Json
    Assert-True ($miniManifest.path_updated -eq $false) "Install records path_updated=false when PATH already contained bin"
    $miniUn = Invoke-PwshSubprocess -Arguments @(
        "-File", (Join-Path $miniRoot "uninstall.ps1"),
        "-EnvRegistrySubKey", $testRegSubKey
    )
    Assert-True ($miniUn.ExitCode -eq 0) "Uninstall with path_updated=false exits 0"
    $regAfterMini = Get-RegistryPathSnapshot -SubKey $testRegSubKey
    Assert-True ($regAfterMini.Value -eq "%SystemRoot%\system32;$miniBin") "Uninstall preserved pre-existing PATH entry when path_updated=false"
    Assert-True (-not (Test-Path -LiteralPath $miniRoot)) "Clean uninstall with zero user files removed install root directory"

    # Optional share\blood\{skill,migrations} payload swap: install, clean upgrade replacement, uninstall.
    $extrasDist1 = Join-Path $WorkDir "dist-extras1"
    $extrasDist2 = Join-Path $WorkDir "dist-extras2"
    $extrasSrc = Join-Path $WorkDir "extras-src"
    New-Item -ItemType Directory -Force -Path $extrasDist1, $extrasDist2, $extrasSrc | Out-Null
    $extrasZip1 = Join-Path $extrasDist1 $pkg1.ArchiveName
    $extrasSums1 = Join-Path $extrasDist1 "SHA256SUMS.txt"
    $extrasZip2 = Join-Path $extrasDist2 $pkg2.ArchiveName
    $extrasSums2 = Join-Path $extrasDist2 "SHA256SUMS.txt"
    Copy-Item -LiteralPath $pkg1.ArchivePath -Destination $extrasZip1
    Copy-Item -LiteralPath $pkg2.ArchivePath -Destination $extrasZip2
    $skillV1 = Join-Path $extrasSrc "SKILL-v1.md"
    $skillRefV1 = Join-Path $extrasSrc "std-v1.md"
    $migrationsV1 = Join-Path $extrasSrc "UPGRADE-v1.md"
    $skillV2 = Join-Path $extrasSrc "SKILL-v2.md"
    $migrationsV2 = Join-Path $extrasSrc "UPGRADE-v2.md"
    [System.IO.File]::WriteAllText($skillV1, "skill-v1`n")
    [System.IO.File]::WriteAllText($skillRefV1, "std-ref-v1`n")
    [System.IO.File]::WriteAllText($migrationsV1, "migrations-v1`n")
    [System.IO.File]::WriteAllText($skillV2, "skill-v2`n")
    [System.IO.File]::WriteAllText($migrationsV2, "migrations-v2`n")
    [void](Add-ExtraEntryToZipAndResign -ZipPath $extrasZip1 -ChecksumsPath $extrasSums1 -SourceFile $skillV1 -EntryName "share/blood/skill/SKILL.md")
    [void](Add-ExtraEntryToZipAndResign -ZipPath $extrasZip1 -ChecksumsPath $extrasSums1 -SourceFile $skillRefV1 -EntryName "share/blood/skill/references/std.md")
    [void](Add-ExtraEntryToZipAndResign -ZipPath $extrasZip1 -ChecksumsPath $extrasSums1 -SourceFile $migrationsV1 -EntryName "share/blood/migrations/UPGRADE.md")
    [void](Add-ExtraEntryToZipAndResign -ZipPath $extrasZip2 -ChecksumsPath $extrasSums2 -SourceFile $skillV2 -EntryName "share/blood/skill/SKILL.md")
    [void](Add-ExtraEntryToZipAndResign -ZipPath $extrasZip2 -ChecksumsPath $extrasSums2 -SourceFile $migrationsV2 -EntryName "share/blood/migrations/UPGRADE.md")

    $extrasRoot = Join-Path $WorkDir "install-share-blood-extras"
    $extrasInst1 = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $extrasZip1,
        "-ChecksumsPath", $extrasSums1,
        "-InstallRoot", $extrasRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey,
        "-NoPathUpdate"
    )
    if ($extrasInst1.ExitCode -ne 0) { Write-Host "EXTRAS INSTALL 1 STDOUT: $($extrasInst1.Stdout)"; Write-Host "EXTRAS INSTALL 1 STDERR: $($extrasInst1.Stderr)" }
    Assert-True ($extrasInst1.ExitCode -eq 0) "Install with optional share\blood\{skill,migrations} exits 0"
    $extrasSkillFile = Join-Path $extrasRoot "share\blood\skill\SKILL.md"
    $extrasRefFile = Join-Path $extrasRoot "share\blood\skill\references\std.md"
    $extrasMigFile = Join-Path $extrasRoot "share\blood\migrations\UPGRADE.md"
    Assert-True ((Test-Path -LiteralPath $extrasSkillFile) -and ([System.IO.File]::ReadAllText($extrasSkillFile) -eq "skill-v1`n")) "Install places share\blood\skill\SKILL.md with v1 content"
    Assert-True ((Test-Path -LiteralPath $extrasRefFile) -and ([System.IO.File]::ReadAllText($extrasRefFile) -eq "std-ref-v1`n")) "Install places nested share\blood\skill\references\std.md with v1 content"
    Assert-True ((Test-Path -LiteralPath $extrasMigFile) -and ([System.IO.File]::ReadAllText($extrasMigFile) -eq "migrations-v1`n")) "Install places share\blood\migrations\UPGRADE.md with v1 content"
    $extrasManifest1 = [System.IO.File]::ReadAllText((Join-Path $extrasRoot ".blood-install-manifest.json")) | ConvertFrom-Json
    $extrasOwnedDirs1 = @($extrasManifest1.owned_dirs)
    Assert-True (($extrasOwnedDirs1 -contains "share\blood\skill") -and ($extrasOwnedDirs1 -contains "share\blood\migrations")) "Manifest owned_dirs contains share\blood\skill and share\blood\migrations"

    $extrasInst2 = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $extrasZip2,
        "-ChecksumsPath", $extrasSums2,
        "-InstallRoot", $extrasRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey,
        "-NoPathUpdate"
    )
    if ($extrasInst2.ExitCode -ne 0) { Write-Host "EXTRAS INSTALL 2 STDOUT: $($extrasInst2.Stdout)"; Write-Host "EXTRAS INSTALL 2 STDERR: $($extrasInst2.Stderr)" }
    Assert-True ($extrasInst2.ExitCode -eq 0) "Upgrade install over share\blood\{skill,migrations} exits 0"
    Assert-True (([System.IO.File]::ReadAllText($extrasSkillFile) -eq "skill-v2`n") -and ([System.IO.File]::ReadAllText($extrasMigFile) -eq "migrations-v2`n")) "Upgrade replaces share\blood\{skill,migrations} files with v2 content"
    Assert-True (-not (Test-Path -LiteralPath $extrasRefFile)) "Upgrade cleanly replaces share\blood\skill directory (stale references\std.md removed)"
    $extrasTombstones = @(Get-ChildItem -LiteralPath (Join-Path $extrasRoot "share\blood") -Force | Where-Object { $_.Name -match '^\.(skill|migrations)\.old-' })
    Assert-True ($extrasTombstones.Count -eq 0) "Upgrade leaves no .skill.old-* or .migrations.old-* tombstones"

    $extrasUn = Invoke-PwshSubprocess -Arguments @(
        "-File", (Join-Path $extrasRoot "uninstall.ps1"),
        "-NoPathUpdate",
        "-EnvRegistrySubKey", $testRegSubKey
    )
    if ($extrasUn.ExitCode -ne 0) { Write-Host "EXTRAS UNINSTALL STDOUT: $($extrasUn.Stdout)"; Write-Host "EXTRAS UNINSTALL STDERR: $($extrasUn.Stderr)" }
    Assert-True ($extrasUn.ExitCode -eq 0) "Uninstall after share\blood\{skill,migrations} install exits 0"
    Assert-True (-not (Test-Path -LiteralPath $extrasRoot)) "Uninstall removed share\blood\{skill,migrations} and the install root"

    # Regression: unowned pre-existing share\blood\skill without a prior manifest must not be overwritten.
    $unownedRoot = Join-Path $WorkDir "install-unowned-extras"
    $unownedNoteDir = Join-Path $unownedRoot "share\blood\skill"
    New-Item -ItemType Directory -Force -Path $unownedNoteDir | Out-Null
    $unownedNote = Join-Path $unownedNoteDir "unmanaged-user-note.txt"
    [System.IO.File]::WriteAllText($unownedNote, "keep-me-safe`n")
    $unownedInst = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $extrasZip1,
        "-ChecksumsPath", $extrasSums1,
        "-InstallRoot", $unownedRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey,
        "-NoPathUpdate"
    )
    if ($unownedInst.ExitCode -eq 0) { Write-Host "UNOWNED INSTALL STDOUT: $($unownedInst.Stdout)"; Write-Host "UNOWNED INSTALL STDERR: $($unownedInst.Stderr)" }
    Assert-True ($unownedInst.ExitCode -ne 0) "Install refuses existing unmanaged share\blood\skill with no prior manifest"
    Assert-True ((Test-Path -LiteralPath $unownedNote) -and ([System.IO.File]::ReadAllText($unownedNote) -eq "keep-me-safe`n")) "Refused install preserved unmanaged share\blood\skill\unmanaged-user-note.txt"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $unownedRoot "bin\blood.exe"))) "Refused install did not place bin\blood.exe"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $unownedRoot ".blood-install-manifest.json"))) "Refused install did not write .blood-install-manifest.json"
    $unownedStages = @(Get-ChildItem -LiteralPath $unownedRoot -Force | Where-Object { $_.Name -like ".stage-*" })
    Assert-True ($unownedStages.Count -eq 0) "Refused install left no .stage-* directory in install root"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $unownedRoot "share\blood\migrations"))) "Refused install did not place share\blood\migrations"

    # Regression: prior manifest that does not own share\blood\skill must not be overwritten.
    $unownedPriorRoot = Join-Path $WorkDir "install-unowned-extras-prior"
    $unownedPriorBase = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $pkg1.ArchivePath,
        "-ChecksumsPath", $pkg1.ChecksumsPath,
        "-InstallRoot", $unownedPriorRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey,
        "-NoPathUpdate"
    )
    if ($unownedPriorBase.ExitCode -ne 0) { Write-Host "UNOWNED PRIOR BASE STDOUT: $($unownedPriorBase.Stdout)"; Write-Host "UNOWNED PRIOR BASE STDERR: $($unownedPriorBase.Stderr)" }
    Assert-True ($unownedPriorBase.ExitCode -eq 0) "Base install for unowned-extras prior-manifest test exits 0"
    $unownedPriorBloodExe = Join-Path $unownedPriorRoot "bin\blood.exe"
    $unownedPriorManifestPath = Join-Path $unownedPriorRoot ".blood-install-manifest.json"
    $unownedPriorBloodHash = (Get-FileHash -LiteralPath $unownedPriorBloodExe -Algorithm SHA256).Hash
    $unownedPriorManifestText = [System.IO.File]::ReadAllText($unownedPriorManifestPath)
    $unownedPriorNoteDir = Join-Path $unownedPriorRoot "share\blood\skill"
    New-Item -ItemType Directory -Force -Path $unownedPriorNoteDir | Out-Null
    $unownedPriorNote = Join-Path $unownedPriorNoteDir "unmanaged-user-note.txt"
    [System.IO.File]::WriteAllText($unownedPriorNote, "keep-prior-safe`n")
    $unownedPriorInst = Invoke-PwshSubprocess -Arguments @(
        "-File", $installScript,
        "-ArchivePath", $extrasZip1,
        "-ChecksumsPath", $extrasSums1,
        "-InstallRoot", $unownedPriorRoot,
        "-SkipDoctor",
        "-EnvRegistrySubKey", $testRegSubKey,
        "-NoPathUpdate"
    )
    if ($unownedPriorInst.ExitCode -eq 0) { Write-Host "UNOWNED PRIOR INSTALL STDOUT: $($unownedPriorInst.Stdout)"; Write-Host "UNOWNED PRIOR INSTALL STDERR: $($unownedPriorInst.Stderr)" }
    Assert-True ($unownedPriorInst.ExitCode -ne 0) "Install refuses existing share\blood\skill not owned by prior manifest"
    Assert-True ((Test-Path -LiteralPath $unownedPriorNote) -and ([System.IO.File]::ReadAllText($unownedPriorNote) -eq "keep-prior-safe`n")) "Refused upgrade preserved unmanaged share\blood\skill\unmanaged-user-note.txt"
    Assert-True ((Test-Path -LiteralPath $unownedPriorBloodExe) -and ((Get-FileHash -LiteralPath $unownedPriorBloodExe -Algorithm SHA256).Hash -eq $unownedPriorBloodHash)) "Refused upgrade left prior bin\blood.exe intact"
    Assert-True ((Test-Path -LiteralPath $unownedPriorManifestPath) -and ([System.IO.File]::ReadAllText($unownedPriorManifestPath) -eq $unownedPriorManifestText)) "Refused upgrade left prior .blood-install-manifest.json intact"
    $unownedPriorTombstones = @(Get-ChildItem -LiteralPath (Join-Path $unownedPriorRoot "share\blood") -Force | Where-Object { $_.Name -match '^\.skill\.old-' })
    Assert-True ($unownedPriorTombstones.Count -eq 0) "Refused upgrade created no .skill.old-* tombstone"

    $hkcuAfter = Get-RegistryPathSnapshot -SubKey "Environment"
    Assert-True ($hkcuBefore.Exists -eq $hkcuAfter.Exists -and $hkcuBefore.Kind -eq $hkcuAfter.Kind -and $hkcuBefore.Value -eq $hkcuAfter.Value) "Real HKCU\Environment\Path is byte-for-byte untouched"

    Write-Host ""
    Write-Host "ALL $passCount INSTALLER SELF-TESTS PASSED!"
} finally {
    if ($lockProc -and -not $lockProc.HasExited) { try { $lockProc.Kill() } catch {}; $lockProc.Dispose() }
    if ($v2MapProc -and -not $v2MapProc.HasExited) { try { $v2MapProc.Kill() } catch {}; $v2MapProc.Dispose() }
    if ($exclProc -and -not $exclProc.HasExited) { try { $exclProc.Kill() } catch {}; $exclProc.Dispose() }
    try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($testRegSubKey, $false) } catch {}
    if ($createdTemp -and (Test-Path -LiteralPath $WorkDir)) {
        try { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    }
}
