#Requires -Version 5.1
<#
.SYNOPSIS
    Per-user, zero-UAC Windows uninstaller for Blood.

.DESCRIPTION
    Removes only files and directories recorded in .blood-install-manifest.json
    (plus stale tombstones and empty owned parent directories) and removes the
    Blood bin entry from HKCU\Environment\Path while preserving REG_EXPAND_SZ
    and broadcasting WM_SETTINGCHANGE("Environment").

    Preserves %LOCALAPPDATA%\blood (caches, toolchain probes, keys) unless
    -PurgeCache is explicitly passed.

.EXAMPLE
    pwsh -File "%LOCALAPPDATA%\Programs\Blood\uninstall.ps1"

.EXAMPLE
    pwsh -File tools/install/uninstall.ps1 -InstallRoot C:\tmp\blood-test -NoPathUpdate
#>
[CmdletBinding()]
param(
    [string]$InstallRoot = "",
    [switch]$NoPathUpdate,
    [switch]$PurgeCache,
    [string]$EnvRegistrySubKey = "Environment"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Pure helpers (safe to unit-test by dot-sourcing tools/install/uninstall.ps1)
# ---------------------------------------------------------------------------

function Normalize-BloodUninstallPathSegment {
    param([string]$Segment)
    if ($null -eq $Segment) { return "" }
    $s = $Segment.Trim()
    if ($s.Length -ge 2 -and $s.StartsWith('"') -and $s.EndsWith('"')) {
        $s = $s.Substring(1, $s.Length - 2).Trim()
    }
    if ($s.Length -eq 0) { return "" }
    $s = $s.Replace('/', '\')
    while ($s.Length -gt 1 -and $s.EndsWith('\')) {
        if ($s.Length -eq 3 -and [char]::IsLetter($s[0]) -and $s[1] -eq ':' -and $s[2] -eq '\') {
            break
        }
        $s = $s.Substring(0, $s.Length - 1)
    }
    return $s
}

function Remove-BloodUserPathEntry {
    <#
    .SYNOPSIS
        Pure user PATH entry removal matching raw or expanded forms case-insensitively
        while preserving every remaining %VAR% entry verbatim.
    #>
    param(
        [AllowEmptyString()]
        [string]$RawPath,
        [Parameter(Mandatory = $true)]
        [string[]]$EntriesToRemove
    )

    $targets = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $EntriesToRemove) {
        if ([string]::IsNullOrWhiteSpace($e)) { continue }
        $nr = Normalize-BloodUninstallPathSegment $e
        if ($nr.Length -gt 0) { [void]$targets.Add($nr) }
        $ne = Normalize-BloodUninstallPathSegment ([System.Environment]::ExpandEnvironmentVariables($nr))
        if ($ne.Length -gt 0) { [void]$targets.Add($ne) }
    }

    $kept = New-Object System.Collections.Generic.List[string]
    $removed = $false

    if (-not [string]::IsNullOrEmpty($RawPath)) {
        foreach ($piece in ($RawPath -split ';')) {
            $trimmed = $piece.Trim()
            if ($trimmed.Length -eq 0) { continue }
            $normRaw = Normalize-BloodUninstallPathSegment $trimmed
            $normExp = Normalize-BloodUninstallPathSegment ([System.Environment]::ExpandEnvironmentVariables($trimmed))
            if ($targets.Contains($normRaw) -or $targets.Contains($normExp)) {
                $removed = $true
                continue
            }
            $kept.Add($trimmed)
        }
    }

    return [pscustomobject]@{
        Changed  = $removed
        NewValue = ($kept -join ';')
    }
}

function Test-BloodPathInsideRoot {
    param(
        [Parameter(Mandatory = $true)][string]$RootFull,
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }
    $rel = $RelativePath.Replace('/', '\')
    if ($rel.StartsWith('\') -or $rel.Contains(':')) { return $false }
    $rootWithSep = $RootFull.TrimEnd('\') + '\'
    $candidate = [System.IO.Path]::GetFullPath((Join-Path $RootFull $rel))
    return $candidate.StartsWith($rootWithSep, [System.StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-BloodExtendedPath {
    <#
    .SYNOPSIS
        Returns the Win32 extended-length form (\\?\ or \\?\UNC\) of an absolute
        Windows drive or UNC path so .NET Framework / Windows PowerShell 5.1 APIs can
        access paths deeper than MAX_PATH without requiring LongPathsEnabled.
        Leaves extended, device, relative, missing, and non-Windows paths unchanged.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    if ($Path.StartsWith('\\?\')) { return $Path }
    if ($Path.StartsWith('\\.\')) { return $Path }
    if ($Path.StartsWith('\\')) { return '\\?\UNC\' + $Path.Substring(2) }
    if ($Path.Length -ge 3 -and [char]::IsLetter($Path[0]) -and $Path[1] -eq ':' -and $Path[2] -eq '\') {
        return '\\?\' + $Path
    }
    return $Path
}

function Get-BloodNormalizedExtendedPath {
    <#
    .SYNOPSIS
        Normalizes an absolute path to extended-length form and trims trailing
        separators except on a drive root (\\?\X:\), which keeps its rooted
        separator for attribute checks. Pure path normalization; no filesystem access.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    $ext = if ($Path.StartsWith('\\?\') -or $Path.StartsWith('\\.\')) {
        $Path
    } else {
        ConvertTo-BloodExtendedPath -Path ([System.IO.Path]::GetFullPath($Path))
    }
    if ($ext.Length -gt 1 -and $ext.EndsWith('\')) {
        $trimmed = $ext.TrimEnd('\')
        if ($trimmed.Length -eq 6 -and $trimmed.StartsWith('\\?\') -and [char]::IsLetter($trimmed[4]) -and $trimmed[5] -eq ':') {
            return $trimmed + '\'
        }
        return $trimmed
    }
    return $ext
}

function Get-BloodAttributesOrNull {
    <#
    .SYNOPSIS
        Returns GetAttributes for a rooted path, or $null when the path does not exist.
        Re-throws every other filesystem error (for example access denied) unchanged.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        return [System.IO.File]::GetAttributes($Path)
    } catch {
        $ex = $_.Exception
        while ($null -ne $ex) {
            if ($ex -is [System.IO.FileNotFoundException] -or $ex -is [System.IO.DirectoryNotFoundException]) {
                return $null
            }
            $ex = $ex.InnerException
        }
        throw
    }
}

function Get-BloodOwnedPathChain {
    <#
    .SYNOPSIS
        Pure path construction for owned-root cleanup: normalizes Root and Path to
        extended form (keeping drive roots rooted), verifies Path is strictly inside
        Root, and returns rooted ancestors with single-separator child joins.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $rootExt = Get-BloodNormalizedExtendedPath -Path $Root
    $pathExt = Get-BloodNormalizedExtendedPath -Path $Path
    if ([string]::IsNullOrEmpty($rootExt)) {
        throw "Refusing recursive cleanup: invalid owned root '$Root'."
    }
    $rootPrefix = if ($rootExt.EndsWith('\')) { $rootExt } else { $rootExt + '\' }
    if (-not $pathExt.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing recursive cleanup outside owned root '$Root': '$Path'."
    }
    $rel = $pathExt.Substring($rootPrefix.Length)
    if ([string]::IsNullOrEmpty($rel)) {
        throw "Refusing recursive cleanup of the owned root itself: '$Root'."
    }
    $segments = $rel.Split('\')
    $ancestors = New-Object System.Collections.Generic.List[string]
    $ancestors.Add($rootExt)
    $current = $rootExt
    for ($i = 0; $i -lt $segments.Length - 1; $i++) {
        $seg = $segments[$i]
        if ([string]::IsNullOrEmpty($seg) -or $seg -eq '.' -or $seg -eq '..') {
            throw "Refusing recursive cleanup with invalid path component in '$Path'."
        }
        $current = if ($current.EndsWith('\')) { $current + $seg } else { $current + '\' + $seg }
        $ancestors.Add($current)
    }
    return [pscustomobject]@{
        RootPath     = $rootExt
        FullPath     = $pathExt
        RelativePath = $rel
        Ancestors    = @($ancestors)
    }
}

function Assert-BloodOwnedPathChainSafe {
    <#
    .SYNOPSIS
        Validates that Path is strictly inside Root and that Root and every
        intermediate directory before Path is not a reparse point. Uses the
        rooted extended-length chain from Get-BloodOwnedPathChain so drive roots
        and paths beyond MAX_PATH are inspected correctly under PS 5.1.
        Throws (fails closed) before any destructive operation.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $chain = Get-BloodOwnedPathChain -Root $Root -Path $Path
    foreach ($ancestor in $chain.Ancestors) {
        $attrs = Get-BloodAttributesOrNull -Path $ancestor
        if ($null -eq $attrs) { return }
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing recursive cleanup through reparse point '$ancestor'."
        }
    }
}

function Assert-BloodSupportedInstallRoot {
    <#
    .SYNOPSIS
        Rejects an existing installation root that is itself a reparse point
        (junction, symlink, mount point) before any install or uninstall mutation.
        A missing root is allowed; reparse points at/below the root are rejected
        separately by Assert-BloodOwnedPathChainSafe before recursive cleanup.
    #>
    param([Parameter(Mandatory = $true)][string]$Root)

    $rootExt = Get-BloodNormalizedExtendedPath -Path $Root
    if ([string]::IsNullOrEmpty($rootExt)) { return }
    $attrs = Get-BloodAttributesOrNull -Path $rootExt
    if ($null -eq $attrs) { return }
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to use installation root '$Root': it is a reparse point (junction or symlink), which is not supported."
    }
}

function Assert-BloodDestinationPathChainSafe {
    <#
    .SYNOPSIS
        Rejects a destination path when Root, any intermediate ancestor, or (with
        -IncludePath) the destination itself is a reparse point. Fails closed before
        install/uninstall mutation. Missing paths are allowed.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$IncludePath
    )

    $chain = Get-BloodOwnedPathChain -Root $Root -Path $Path
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($ancestor in $chain.Ancestors) { $candidates.Add($ancestor) }
    if ($IncludePath) { $candidates.Add($chain.FullPath) }
    foreach ($candidate in $candidates) {
        $attrs = Get-BloodAttributesOrNull -Path $candidate
        if ($null -eq $attrs) { return }
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to use destination '$Path': '$candidate' is a reparse point (junction or symlink), which is not supported."
        }
    }
}

function Assert-BloodManifestDestinationsSafe {
    <#
    .SYNOPSIS
        Preflights bin, share\blood, manifest-owned destinations and the recorded
        std-store slot before any install or uninstall mutation. Rejects missing-safe
        containment, unsafe manifest entries, and reparse points on destination paths
        or their ancestors.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [AllowNull()]$Manifest
    )

    foreach ($relDir in @("bin", "share", "share\blood")) {
        $fullDir = [System.IO.Path]::GetFullPath((Join-Path $Root $relDir))
        Assert-BloodDestinationPathChainSafe -Root $Root -Path $fullDir -IncludePath
    }
    if ($null -eq $Manifest) { return }
    foreach ($spec in @(
        @{ Prop = "owned_files"; Label = "owned_files" },
        @{ Prop = "owned_dirs"; Label = "owned_dirs" },
        @{ Prop = "owned_tombstones"; Label = "owned_tombstones" }
    )) {
        $prop = $Manifest.PSObject.Properties[$spec.Prop]
        if ($null -eq $prop) { continue }
        foreach ($entry in @($prop.Value)) {
            $relStr = ([string]$entry).Replace('/', '\')
            if ([string]::IsNullOrWhiteSpace($relStr)) {
                throw "Refusing unsafe manifest $($spec.Label) entry: '$entry'"
            }
            if (-not (Test-BloodPathInsideRoot -RootFull $Root -RelativePath $relStr)) {
                throw "Refusing unsafe manifest $($spec.Label) entry: '$entry'"
            }
            $fullPath = [System.IO.Path]::GetFullPath((Join-Path $Root $relStr))
            Assert-BloodDestinationPathChainSafe -Root $Root -Path $fullPath
        }
    }
    $slotProp = $Manifest.PSObject.Properties['std_store_slot']
    if ($null -ne $slotProp -and -not [string]::IsNullOrWhiteSpace([string]$slotProp.Value)) {
        $slotLeaf = ([string]$slotProp.Value).Trim()
        $invalidChars = [System.IO.Path]::GetInvalidFileNameChars()
        if ($slotLeaf -eq "." -or $slotLeaf -eq ".." -or $slotLeaf.Contains('\') -or $slotLeaf.Contains('/') -or $slotLeaf.Contains(':') -or $slotLeaf.IndexOfAny($invalidChars) -ge 0) {
            throw "Refusing unsafe manifest std_store_slot entry: '$($slotProp.Value)'"
        }
        $slotRel = "share\blood\$slotLeaf"
        if (-not (Test-BloodPathInsideRoot -RootFull $Root -RelativePath $slotRel)) {
            throw "Refusing unsafe manifest std_store_slot entry: '$($slotProp.Value)'"
        }
        $slotFull = [System.IO.Path]::GetFullPath((Join-Path $Root $slotRel))
        Assert-BloodDestinationPathChainSafe -Root $Root -Path $slotFull
    }
}

function Remove-BloodPathForce {
    <#
    .SYNOPSIS
        Removes an owned file or directory tree, including paths deeper than MAX_PATH
        under Windows PowerShell 5.1. Refuses (fails closed, no changes) when Path is
        outside Root or when Root or any intermediate ancestor before Path is a reparse
        point. Unlinks junctions/reparse points at or below Path instead of traversing
        them, treats missing paths as a no-op, clears ReadOnly attributes, and lets
        locked-file errors propagate so callers keep their defer/reap semantics.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [AllowNull()][AllowEmptyString()][string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    Assert-BloodOwnedPathChainSafe -Root $Root -Path $Path
    $ext = Get-BloodNormalizedExtendedPath -Path $Path
    if ([System.IO.Directory]::Exists($ext)) {
        $attrs = [System.IO.File]::GetAttributes($ext)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            [System.IO.Directory]::Delete($ext, $false)
            return
        }
        foreach ($child in [System.IO.Directory]::GetFileSystemEntries($ext)) {
            $childExt = if ($child.StartsWith('\\?\')) { $child } else { ConvertTo-BloodExtendedPath -Path $child }
            $childAttrs = [System.IO.File]::GetAttributes($childExt)
            if (($childAttrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
                if (($childAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    [System.IO.Directory]::Delete($childExt, $false)
                } else {
                    Remove-BloodPathForce -Root $Root -Path $childExt
                }
            } else {
                if (($childAttrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                    $childAttrs = $childAttrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)
                    [System.IO.File]::SetAttributes($childExt, $childAttrs)
                }
                [System.IO.File]::Delete($childExt)
            }
        }
        if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            $attrs = $attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)
            [System.IO.File]::SetAttributes($ext, $attrs)
        }
        [System.IO.Directory]::Delete($ext, $false)
        return
    }
    if ([System.IO.File]::Exists($ext)) {
        $attrs = [System.IO.File]::GetAttributes($ext)
        if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            $attrs = $attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)
            [System.IO.File]::SetAttributes($ext, $attrs)
        }
        [System.IO.File]::Delete($ext)
    }
}

function Send-BloodUninstallSettingChange {
    if (-not ("Blood.Win32Native" -as [type])) {
        $sig = @'
using System;
using System.Runtime.InteropServices;

namespace Blood {
    public static class Win32Native {
        public const uint WM_SETTINGCHANGE = 0x001A;
        public const uint SMTO_ABORTIFHUNG = 0x0002;
        public static readonly IntPtr HWND_BROADCAST = new IntPtr(0xFFFF);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern IntPtr SendMessageTimeoutW(
            IntPtr hWnd,
            uint Msg,
            UIntPtr wParam,
            string lParam,
            uint fuFlags,
            uint uTimeout,
            out UIntPtr lpdwResult
        );
    }
}
'@
        Add-Type -TypeDefinition $sig -Language CSharp | Out-Null
    }
    $result = [UIntPtr]::Zero
    [void][Blood.Win32Native]::SendMessageTimeoutW(
        [Blood.Win32Native]::HWND_BROADCAST,
        [Blood.Win32Native]::WM_SETTINGCHANGE,
        [UIntPtr]::Zero,
        "Environment",
        [Blood.Win32Native]::SMTO_ABORTIFHUNG,
        2000,
        [ref]$result
    )
}

function Test-BloodUninstallOwnedStdStoreDirName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Name.Equals("std-store", [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return ($Name -match '^std-store-[A-Za-z0-9._-]+-[0-9a-fA-F]{12}$')
}

function Test-BloodUninstallOwnedTombstoneItem {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][bool]$IsDirectory,
        [Parameter(Mandatory = $true)][string]$Scope,
        [string[]]$OwnedFiles = @(),
        [string[]]$OwnedDirs = @()
    )

    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Scope -eq "share-blood") {
        if (-not $IsDirectory) { return $false }
        if ($Name -notmatch '^\.(.+)\.old-\d{8}T\d{9}Z(?:-[0-9a-fA-F]{6})?$') { return $false }
        $slotName = $Matches[1]
        if (Test-BloodUninstallOwnedStdStoreDirName -Name $slotName) { return $true }
        $relDir = "share\blood\$slotName"
        foreach ($od in $OwnedDirs) {
            if (([string]$od).Replace('/', '\').Equals($relDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        return $false
    }

    if ($IsDirectory) { return $false }
    if ($Name -notmatch '^\.(.+)\.old-\d{8}T\d{9}Z(?:-[0-9a-fA-F]{6})?(\.[^.\\/:*?"<>|]+)?$') { return $false }
    $origName = $Matches[1] + $(if ($Matches.ContainsKey(2) -and $null -ne $Matches[2]) { $Matches[2] } else { "" })
    $relFile = if ($Scope -eq "bin") { "bin\$origName" } else { $origName }
    foreach ($of in $OwnedFiles) {
        if (([string]$of).Replace('/', '\').Equals($relFile, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Test-BloodShouldRemoveUserPath {
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [switch]$NoPathUpdate
    )

    return (-not $NoPathUpdate) -and (($null -eq $Manifest.PSObject.Properties['path_updated']) -or [bool]$Manifest.path_updated)
}

function Test-BloodUninstallBloodBinaryRelPath {
    <#
    .SYNOPSIS
        Returns $true when an install-root-relative path identifies a Blood compiler
        executable (bin\blood.exe or bin\blood-<suffix>.exe) or its installer/uninstaller
        tombstone (bin\.blood[...].old-<utc>[-<hex6>].exe) that may still read std-store.
    #>
    param([AllowNull()][AllowEmptyString()][string]$RelativePath)

    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }
    $rel = $RelativePath.Replace('/', '\').TrimEnd('\')
    if (-not $rel.StartsWith("bin\", [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    $leaf = $rel.Substring(4)
    if ($leaf.Contains('\')) { return $false }
    if ($leaf -imatch '^blood(?:-[^\\/:*?"<>|]+)?\.exe$') { return $true }
    return ($leaf -imatch '^\.blood(?:-[^\\/:*?"<>|]+)?\.old-\d{8}T\d{9}Z(?:-[0-9a-fA-F]{6})?\.exe$')
}

function Test-BloodUninstallStdStoreDirRelPath {
    <#
    .SYNOPSIS
        Returns $true when a canonical install-root-relative directory path refers to
        the manifest's active std_store_slot or an installer-owned share\blood\std-store
        directory (legacy std-store or versioned std-store-<ver>-<sha12>).
    #>
    param(
        [AllowNull()][AllowEmptyString()][string]$RelativePath,
        [AllowNull()][AllowEmptyString()][string]$ActiveSlotName = ""
    )

    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }
    $rel = $RelativePath.Replace('/', '\').TrimEnd('\')
    if (-not $rel.StartsWith("share\blood\", [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    $leaf = $rel.Substring(12)
    if ($leaf.Contains('\')) { return $false }
    if (-not [string]::IsNullOrWhiteSpace($ActiveSlotName) -and $leaf.Equals($ActiveSlotName.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    return (Test-BloodUninstallOwnedStdStoreDirName -Name $leaf)
}

function Remove-BloodTrailingSeparators {
    <#
    .SYNOPSIS
        Trims trailing backslashes from a normalized Windows path while keeping the
        rooted separator on both X:\ and \\?\X:\ drive roots.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrEmpty($Path) -or -not $Path.EndsWith('\')) { return $Path }
    if ($Path -match '^(?:\\\\\?\\)?[A-Za-z]:\\$') { return $Path }
    $trimmed = $Path.TrimEnd('\')
    if ($trimmed -match '^(?:\\\\\?\\)?[A-Za-z]:$') { return $trimmed + '\' }
    if ([string]::IsNullOrEmpty($trimmed)) { return $Path }
    return $trimmed
}

function Test-BloodUninstallLockException {
    param([Parameter(Mandatory = $true)]$ErrorRecord)

    $seen = New-Object System.Collections.Generic.List[object]
    $queue = New-Object System.Collections.Generic.Queue[object]
    if ($null -ne $ErrorRecord.Exception) { $queue.Enqueue($ErrorRecord.Exception) }
    $sawLock = $false
    while ($queue.Count -gt 0) {
        $ex = $queue.Dequeue()
        if ($null -eq $ex) { continue }
        $alreadySeen = $false
        foreach ($s in $seen) {
            if ([object]::ReferenceEquals($s, $ex)) {
                $alreadySeen = $true
                break
            }
        }
        if ($alreadySeen) { continue }
        $seen.Add($ex)
        if ($ex -is [System.IO.PathTooLongException] -or $ex -is [System.IO.FileNotFoundException] -or $ex -is [System.IO.DirectoryNotFoundException]) {
            return $false
        }
        if ($ex -is [System.IO.IOException] -or $ex -is [System.UnauthorizedAccessException]) {
            $sawLock = $true
        }
        if ($null -ne $ex.InnerException) { $queue.Enqueue($ex.InnerException) }
        $erProp = $ex.PSObject.Properties['ErrorRecord']
        if ($null -ne $erProp -and $null -ne $erProp.Value -and $null -ne $erProp.Value.Exception) {
            $queue.Enqueue($erProp.Value.Exception)
        }
    }
    return $sawLock
}

function Test-BloodPathMissingExtended {
    param([Parameter(Mandatory = $true)][string]$ExtendedPath)

    try {
        return ($null -eq (Get-BloodAttributesOrNull -Path $ExtendedPath))
    } catch {
        if (Test-BloodUninstallLockException -ErrorRecord $_) {
            return $false
        }
        throw
    }
}

function Get-BloodDirectoryEntriesExtended {
    param([Parameter(Mandatory = $true)][string]$DirPath)

    $ext = Get-BloodNormalizedExtendedPath -Path $DirPath
    $attrs = Get-BloodAttributesOrNull -Path $ext
    if ($null -eq $attrs) { return @() }
    if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) { return @() }
    return @([System.IO.Directory]::GetFileSystemEntries($ext))
}

function Remove-BloodDirectoryItem {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$DirPath
    )

    try {
        Remove-BloodPathForce -Root $Root -Path $DirPath
        return $true
    } catch {
        if (Test-BloodUninstallLockException -ErrorRecord $_) {
            return $false
        }
        throw
    }
}

function Remove-BloodStdStoreDirectoryAtomic {
    <#
    .SYNOPSIS
        Removes an owned std-store directory all-or-nothing from its live path: renames
        it to a hidden sibling tombstone first so NTFS rejects the move if any descendant
        file is open or memory-mapped, then deletes the tombstone. Reparse points and
        non-directories are removed directly without renaming.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$DirPath
    )

    Assert-BloodOwnedPathChainSafe -Root $Root -Path $DirPath
    $ext = Get-BloodNormalizedExtendedPath -Path $DirPath
    $attrs = Get-BloodAttributesOrNull -Path $ext
    if ($null -eq $attrs) {
        return [pscustomobject]@{ Removed = $true; DeferredPath = "" }
    }
    $isDir = (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0)
    $isReparse = (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    if (-not $isDir -or $isReparse) {
        if (Remove-BloodDirectoryItem -Root $Root -DirPath $DirPath) {
            return [pscustomobject]@{ Removed = $true; DeferredPath = "" }
        }
        if (Test-BloodPathMissingExtended -ExtendedPath $ext) {
            return [pscustomobject]@{ Removed = $true; DeferredPath = "" }
        }
        return [pscustomobject]@{ Removed = $false; DeferredPath = $DirPath }
    }

    $parentExt = [System.IO.Path]::GetDirectoryName($ext)
    $leaf = [System.IO.Path]::GetFileName($ext)
    $stamp = [DateTime]::UtcNow.ToString("yyyyMMddTHHmmssfffZ") + "-" + ([guid]::NewGuid().ToString('N').Substring(0, 6))
    $tombName = ".$leaf.old-$stamp"
    if ($tombName.Length -gt 255) {
        throw (New-Object System.IO.PathTooLongException("Cannot create tombstone name longer than 255 characters: '$tombName'"))
    }
    $tombExt = if ($parentExt.EndsWith('\')) { $parentExt + $tombName } else { $parentExt + '\' + $tombName }
    $normalizedDir = if ($DirPath.StartsWith('\\?\') -or $DirPath.StartsWith('\\.\')) {
        $DirPath.TrimEnd('\')
    } else {
        $DirPath.Replace('/', '\').TrimEnd('\')
    }
    $parentNormal = [System.IO.Path]::GetDirectoryName($normalizedDir)
    $tombNormal = if ([string]::IsNullOrEmpty($parentNormal)) {
        $tombExt
    } elseif ($parentNormal.EndsWith('\')) {
        $parentNormal + $tombName
    } else {
        $parentNormal + '\' + $tombName
    }

    try {
        [System.IO.Directory]::Move($ext, $tombExt)
    } catch {
        if (Test-BloodPathMissingExtended -ExtendedPath $ext) {
            return [pscustomobject]@{ Removed = $true; DeferredPath = "" }
        }
        if (Test-BloodUninstallLockException -ErrorRecord $_) {
            return [pscustomobject]@{ Removed = $false; DeferredPath = $DirPath }
        }
        throw
    }

    try {
        Remove-BloodPathForce -Root $Root -Path $tombExt
        return [pscustomobject]@{ Removed = $true; DeferredPath = "" }
    } catch {
        if (Test-BloodPathMissingExtended -ExtendedPath $tombExt) {
            return [pscustomobject]@{ Removed = $true; DeferredPath = "" }
        }
        if (Test-BloodUninstallLockException -ErrorRecord $_) {
            return [pscustomobject]@{ Removed = $false; DeferredPath = $tombNormal }
        }
        throw
    }
}

function Remove-BloodUserPathRegistry {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$EntriesToRemove,
        [string]$RegistrySubKey = "Environment"
    )

    $subKey = if ([string]::IsNullOrWhiteSpace($RegistrySubKey)) { "Environment" } else { $RegistrySubKey }
    $readRights = [System.Security.AccessControl.RegistryRights]::QueryValues
    $writeRights = [System.Security.AccessControl.RegistryRights]::QueryValues -bor [System.Security.AccessControl.RegistryRights]::SetValue
    $readKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subKey, [Microsoft.Win32.RegistryKeyPermissionCheck]::Default, $readRights)
    if ($null -eq $readKey) {
        return [pscustomobject]@{ Changed = $false; NewValue = "" }
    }
    $res = $null
    try {
        $peekRaw = [string]$readKey.GetValue(
            "Path",
            "",
            [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
        )
        $peekRes = Remove-BloodUserPathEntry -RawPath $peekRaw -EntriesToRemove $EntriesToRemove
        if (-not $peekRes.Changed) {
            $res = $peekRes
        }
    } finally {
        $readKey.Dispose()
    }

    if ($null -eq $res) {
        $envKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subKey, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, $writeRights)
        if ($null -eq $envKey) {
            return [pscustomobject]@{ Changed = $false; NewValue = "" }
        }
        try {
            $rawPath = [string]$envKey.GetValue(
                "Path",
                "",
                [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
            )
            $res = Remove-BloodUserPathEntry -RawPath $rawPath -EntriesToRemove $EntriesToRemove
            if ($res.Changed) {
                $envKey.SetValue("Path", $res.NewValue, [Microsoft.Win32.RegistryValueKind]::ExpandString)
                if ($subKey.Equals("Environment", [System.StringComparison]::OrdinalIgnoreCase)) {
                    Send-BloodUninstallSettingChange
                }
            }
        } finally {
            $envKey.Dispose()
        }
    }

    if ($subKey.Equals("Environment", [System.StringComparison]::OrdinalIgnoreCase)) {
        $procRes = Remove-BloodUserPathEntry -RawPath $env:Path -EntriesToRemove $EntriesToRemove
        if ($procRes.Changed) {
            $env:Path = $procRes.NewValue
        }
    }

    return $res
}

function Remove-BloodDirIfEmpty {
    param([Parameter(Mandatory = $true)][string]$DirPath)
    if (-not (Test-Path -LiteralPath $DirPath)) { return $false }
    $remaining = @(Get-ChildItem -LiteralPath $DirPath -Force -ErrorAction SilentlyContinue)
    if ($remaining.Count -eq 0) {
        try {
            Remove-Item -LiteralPath $DirPath -Force -ErrorAction Stop
            return $true
        } catch {
            # May be current working directory of caller; non-fatal.
            return $false
        }
    }
    return $false
}

function Invoke-BloodUninstall {
    param(
        [string]$InstallRoot = "",
        [switch]$NoPathUpdate,
        [switch]$PurgeCache,
        [string]$EnvRegistrySubKey = "Environment"
    )

    $defaultRoot = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        Join-Path $env:LOCALAPPDATA "Programs\Blood"
    } else {
        Join-Path ([System.Environment]::GetFolderPath("LocalApplicationData")) "Programs\Blood"
    }

    $resolvedRoot = ""
    if (-not [string]::IsNullOrWhiteSpace($InstallRoot)) {
        $resolvedRoot = [System.IO.Path]::GetFullPath($InstallRoot)
    } elseif ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot ".blood-install-manifest.json"))) {
        $resolvedRoot = [System.IO.Path]::GetFullPath($PSScriptRoot)
    } elseif ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot "bin\blood.exe"))) {
        throw "Refusing to uninstall: '$PSScriptRoot' looks like an unpacked portable archive (contains bin\blood.exe without .blood-install-manifest.json). Delete the portable folder manually, or pass -InstallRoot explicitly to target an installed Blood root."
    } else {
        $resolvedRoot = [System.IO.Path]::GetFullPath($defaultRoot)
    }
    $resolvedRoot = Remove-BloodTrailingSeparators -Path $resolvedRoot
    Assert-BloodSupportedInstallRoot -Root $resolvedRoot

    $manifestPath = Join-Path $resolvedRoot ".blood-install-manifest.json"
    $manifestExt = Get-BloodNormalizedExtendedPath -Path $manifestPath
    if ($null -eq (Get-BloodAttributesOrNull -Path $manifestExt)) {
        throw "Refusing to uninstall: ownership manifest not found at '$manifestPath'."
    }

    $manifestRaw = [System.IO.File]::ReadAllText($manifestExt)
    $manifest = $manifestRaw | ConvertFrom-Json
    $productProp = $manifest.PSObject.Properties['product']
    $productVal = if ($null -ne $productProp) { $productProp.Value } else { "" }
    if ($productVal -ne "blood") {
        throw "Refusing to uninstall: unexpected manifest product '$productVal'."
    }

    # Preflight bin, share\blood and every manifest-owned destination ancestor and build the
    # full validated removal plan BEFORE mutating user PATH or deleting any file or directory.
    Assert-BloodManifestDestinationsSafe -Root $resolvedRoot -Manifest $manifest

    $rootPrefix = if ($resolvedRoot.EndsWith('\')) { $resolvedRoot } else { $resolvedRoot + '\' }
    $binDir = Join-Path $resolvedRoot "bin"
    $shareBloodDir = Join-Path $resolvedRoot "share\blood"
    $currentPtrRel = "share\blood\std-store.current"
    $currentPtrPath = Join-Path $resolvedRoot $currentPtrRel

    $activeSlotName = ""
    $slotProp = $manifest.PSObject.Properties['std_store_slot']
    if ($null -ne $slotProp -and -not [string]::IsNullOrWhiteSpace([string]$slotProp.Value)) {
        $activeSlotName = ([string]$slotProp.Value).Trim()
    }
    $hasStdStoreSlot = (-not [string]::IsNullOrWhiteSpace($activeSlotName))

    $plannedFiles = New-Object System.Collections.Generic.List[object]
    $manifestOwnedFiles = New-Object System.Collections.Generic.List[string]
    $ownedFilesProp = $manifest.PSObject.Properties['owned_files']
    if ($null -ne $ownedFilesProp) {
        foreach ($rf in @($ownedFilesProp.Value)) {
            $rfStr = ([string]$rf).Replace('/', '\')
            if (-not (Test-BloodPathInsideRoot -RootFull $resolvedRoot -RelativePath $rfStr)) {
                throw "Refusing unsafe manifest owned_files entry: '$rf'"
            }
            $rfFull = Remove-BloodTrailingSeparators -Path ([System.IO.Path]::GetFullPath((Join-Path $resolvedRoot $rfStr)))
            $rfNorm = $rfFull.Substring($rootPrefix.Length)
            $manifestOwnedFiles.Add($rfNorm)
            $plannedFiles.Add([pscustomobject]@{ Raw = $rfStr; Full = $rfFull; RelNorm = $rfNorm })
        }
    }
    $manifestOwnedFilesArr = @($manifestOwnedFiles)

    $rawDirs = New-Object System.Collections.Generic.List[string]
    $ownedDirsProp = $manifest.PSObject.Properties['owned_dirs']
    if ($null -ne $ownedDirsProp) {
        foreach ($relDir in @($ownedDirsProp.Value)) {
            $rawDirs.Add(([string]$relDir).Replace('/', '\'))
        }
    }
    if ($hasStdStoreSlot) {
        $rawDirs.Add("share\blood\$activeSlotName")
    }
    $plannedDirs = New-Object System.Collections.Generic.List[object]
    $manifestOwnedDirs = New-Object System.Collections.Generic.List[string]
    $stdStorePrefixes = New-Object System.Collections.Generic.List[string]
    $stdStorePrefixSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rd in $rawDirs) {
        if (-not (Test-BloodPathInsideRoot -RootFull $resolvedRoot -RelativePath $rd)) {
            throw "Refusing unsafe manifest owned_dirs entry: '$rd'"
        }
        $rdFull = Remove-BloodTrailingSeparators -Path ([System.IO.Path]::GetFullPath((Join-Path $resolvedRoot $rd)))
        $rdNorm = $rdFull.Substring($rootPrefix.Length)
        $manifestOwnedDirs.Add($rdNorm)
        $isSlot = Test-BloodUninstallStdStoreDirRelPath -RelativePath $rdNorm -ActiveSlotName $activeSlotName
        if ($isSlot) {
            $pref = $rdNorm + '\'
            if ($stdStorePrefixSet.Add($pref)) { $stdStorePrefixes.Add($pref) }
        }
        $plannedDirs.Add([pscustomobject]@{ Raw = $rd; Full = $rdFull; RelNorm = $rdNorm; IsStdStore = $isSlot })
    }
    $manifestOwnedDirsArr = @($manifestOwnedDirs)

    $binTombstones = New-Object System.Collections.Generic.List[object]
    $otherTombstones = New-Object System.Collections.Generic.List[object]
    $ownedTombsProp = $manifest.PSObject.Properties['owned_tombstones']
    if ($null -ne $ownedTombsProp) {
        foreach ($tRel in @($ownedTombsProp.Value)) {
            $tStr = ([string]$tRel).Replace('/', '\')
            if (-not (Test-BloodPathInsideRoot -RootFull $resolvedRoot -RelativePath $tStr)) {
                throw "Refusing unsafe manifest owned_tombstones entry: '$tRel'"
            }
            $tFull = Remove-BloodTrailingSeparators -Path ([System.IO.Path]::GetFullPath((Join-Path $resolvedRoot $tStr)))
            $tNorm = $tFull.Substring($rootPrefix.Length)
            $tObj = [pscustomobject]@{ Full = $tFull; RelNorm = $tNorm }
            if ($tNorm.StartsWith("bin\", [System.StringComparison]::OrdinalIgnoreCase)) {
                $binTombstones.Add($tObj)
            } else {
                $otherTombstones.Add($tObj)
            }
        }
    }

    # 1. Remove HKCU\Environment\Path entry (preserving REG_EXPAND_SZ) BEFORE deleting any
    #    installed files, uninstall.ps1, or the ownership manifest so a failed registry write
    #    leaves the install intact and cleanly retryable once permissions are restored.
    $defaultRootFull = Remove-BloodTrailingSeparators -Path ([System.IO.Path]::GetFullPath($defaultRoot))
    $pathCandidates = New-Object System.Collections.Generic.List[string]
    if ($null -ne $manifest.PSObject.Properties['path_entry'] -and $manifest.path_entry) {
        $pathCandidates.Add([string]$manifest.path_entry)
    }
    $pathCandidates.Add($binDir)
    if ($resolvedRoot.Equals($defaultRootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $pathCandidates.Add("%LOCALAPPDATA%\Programs\Blood\bin")
    }

    $pathChanged = $false
    if (Test-BloodShouldRemoveUserPath -Manifest $manifest -NoPathUpdate:$NoPathUpdate) {
        $pRes = Remove-BloodUserPathRegistry -EntriesToRemove @($pathCandidates) -RegistrySubKey $EnvRegistrySubKey
        $pathChanged = [bool]$pRes.Changed
        if ($pathChanged) {
            Write-Host "Removed Blood bin entry from user PATH (REG_EXPAND_SZ preserved) and broadcast WM_SETTINGCHANGE."
        }
    } elseif ($NoPathUpdate) {
        Write-Host "Skipped user PATH update (-NoPathUpdate)."
    } else {
        Write-Host "Skipped user PATH removal (manifest records path_updated=false; pre-existing PATH entry preserved)."
    }

    $removedFiles = New-Object System.Collections.Generic.List[string]
    $deferredFiles = New-Object System.Collections.Generic.List[string]
    $deferredSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    $bloodBinaryDeferred = $false
    $ts = [DateTime]::UtcNow.ToString("yyyyMMddTHHmmssfffZ") + "-" + ([guid]::NewGuid().ToString('N').Substring(0, 6))

    # 2. Remove manifest-owned files only, deferring uninstall.ps1 until DeferredCount == 0,
    #    deferring share\blood\std-store.current until after Blood binaries and bin\ tombstones
    #    are checked, and collapsing any file strictly inside an owned std-store directory into
    #    Step 4's atomic slot operation so no slot file is deleted individually.
    $ownedUninstallRel = $null
    $ownedCurrentPtr = $false
    foreach ($pf in $plannedFiles) {
        $relStr = $pf.Raw
        $fullPath = $pf.Full
        $relNorm = $pf.RelNorm
        if ($relNorm.Equals("uninstall.ps1", [System.StringComparison]::OrdinalIgnoreCase)) {
            $ownedUninstallRel = $relStr
            continue
        }
        if ($relNorm.Equals($currentPtrRel, [System.StringComparison]::OrdinalIgnoreCase)) {
            $ownedCurrentPtr = $true
            continue
        }
        $insideStdStore = $false
        foreach ($pref in $stdStorePrefixes) {
            if ($relNorm.StartsWith($pref, [System.StringComparison]::OrdinalIgnoreCase)) {
                $insideStdStore = $true
                break
            }
        }
        if ($insideStdStore) { continue }
        $fullExt = Get-BloodNormalizedExtendedPath -Path $fullPath
        if ($null -eq (Get-BloodAttributesOrNull -Path $fullExt)) { continue }
        $isBloodBin = Test-BloodUninstallBloodBinaryRelPath -RelativePath $relNorm
        try {
            Remove-BloodPathForce -Root $resolvedRoot -Path $fullExt
            $removedFiles.Add($relStr)
        } catch {
            if (Test-BloodPathMissingExtended -ExtendedPath $fullExt) { continue }
            if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
            # If executable is currently locked/running, leaf-rename to tombstone so bin\ is clear.
            $dirExt = [System.IO.Path]::GetDirectoryName($fullExt)
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($fullExt)
            $ext = [System.IO.Path]::GetExtension($fullExt)
            $tombName = ".$stem.old-$ts$ext"
            if ($tombName.Length -gt 255) {
                throw (New-Object System.IO.PathTooLongException("Cannot create tombstone name longer than 255 characters: '$tombName'"))
            }
            $tombExt = if ($dirExt.EndsWith('\')) { $dirExt + $tombName } else { $dirExt + '\' + $tombName }
            $dirNormal = [System.IO.Path]::GetDirectoryName($fullPath)
            $tombstone = if ([string]::IsNullOrEmpty($dirNormal)) { $tombExt } elseif ($dirNormal.EndsWith('\')) { $dirNormal + $tombName } else { $dirNormal + '\' + $tombName }
            try {
                [System.IO.File]::Move($fullExt, $tombExt)
                if ($deferredSet.Add($tombExt)) { $deferredFiles.Add($tombstone) }
                Write-Warning "File '$relStr' is in use; renamed to '$tombstone' for post-exit cleanup."
            } catch {
                if (Test-BloodPathMissingExtended -ExtendedPath $fullExt) { continue }
                if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
                if ($deferredSet.Add($fullExt)) { $deferredFiles.Add($fullPath) }
                Write-Warning "Could not remove locked file '$relStr': $_"
            }
            if ($isBloodBin) {
                $bloodBinaryDeferred = $true
            }
        }
    }

    # 3. Clean up unlocked installer-owned bin\ tombstones BEFORE touching std-store.current
    #    or std-store slots, so a rerun while a previously renamed bin\.blood.old-*.exe is
    #    still running preserves the active std-store until that process exits.
    foreach ($tb in $binTombstones) {
        $tFull = $tb.Full
        $tRelNorm = $tb.RelNorm
        $tExt = Get-BloodNormalizedExtendedPath -Path $tFull
        if ($null -eq (Get-BloodAttributesOrNull -Path $tExt)) { continue }
        if ($deferredSet.Contains($tExt)) {
            if (Test-BloodUninstallBloodBinaryRelPath -RelativePath $tRelNorm) { $bloodBinaryDeferred = $true }
            continue
        }
        try {
            Remove-BloodPathForce -Root $resolvedRoot -Path $tExt
        } catch {
            if (Test-BloodPathMissingExtended -ExtendedPath $tExt) { continue }
            if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
            if ($deferredSet.Add($tExt)) { $deferredFiles.Add($tFull) }
            if (Test-BloodUninstallBloodBinaryRelPath -RelativePath $tRelNorm) { $bloodBinaryDeferred = $true }
            Write-Warning "Could not remove '$tFull': $_"
        }
    }
    try {
        foreach ($entryExt in (Get-BloodDirectoryEntriesExtended -DirPath $binDir)) {
            $leaf = [System.IO.Path]::GetFileName($entryExt)
            if (-not ($leaf.StartsWith('.') -and $leaf.Contains('.old-'))) { continue }
            $entryAttrs = Get-BloodAttributesOrNull -Path $entryExt
            if ($null -eq $entryAttrs) { continue }
            $isDir = (($entryAttrs -band [System.IO.FileAttributes]::Directory) -ne 0)
            if (-not (Test-BloodUninstallOwnedTombstoneItem -Name $leaf -IsDirectory $isDir -Scope "bin" -OwnedFiles $manifestOwnedFilesArr -OwnedDirs $manifestOwnedDirsArr)) {
                continue
            }
            $itemFull = Join-Path $binDir $leaf
            $itemRelNorm = "bin\$leaf"
            if ($deferredSet.Contains($entryExt)) {
                if (Test-BloodUninstallBloodBinaryRelPath -RelativePath $itemRelNorm) { $bloodBinaryDeferred = $true }
                continue
            }
            try {
                Remove-BloodPathForce -Root $resolvedRoot -Path $entryExt
            } catch {
                if (Test-BloodPathMissingExtended -ExtendedPath $entryExt) { continue }
                if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
                if ($deferredSet.Add($entryExt)) { $deferredFiles.Add($itemFull) }
                if (Test-BloodUninstallBloodBinaryRelPath -RelativePath $itemRelNorm) { $bloodBinaryDeferred = $true }
                Write-Warning "Could not remove '$itemFull': $_"
            }
        }
    } catch {
        if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
        $binExt = Get-BloodNormalizedExtendedPath -Path $binDir
        if (-not (Test-BloodPathMissingExtended -ExtendedPath $binExt)) {
            if ($deferredSet.Add($binExt)) { $deferredFiles.Add($binDir) }
            $bloodBinaryDeferred = $true
            Write-Warning "Could not inspect '$binDir' for running Blood tombstones; deferring std-store cleanup: $_"
        }
    }

    # Remove or defer share\blood\std-store.current once Blood executable status is known.
    $currentPtrExt = Get-BloodNormalizedExtendedPath -Path $currentPtrPath
    if (($ownedCurrentPtr -or $hasStdStoreSlot) -and ($null -ne (Get-BloodAttributesOrNull -Path $currentPtrExt))) {
        if ($bloodBinaryDeferred) {
            if ($deferredSet.Add($currentPtrExt)) { $deferredFiles.Add($currentPtrPath) }
            Write-Warning "Deferred removal of '$currentPtrRel' because a Blood executable is still in use. Close running blood processes and re-run uninstall.ps1 to finish cleanup."
        } else {
            try {
                Remove-BloodPathForce -Root $resolvedRoot -Path $currentPtrExt
                $removedFiles.Add($currentPtrRel)
            } catch {
                if (Test-BloodPathMissingExtended -ExtendedPath $currentPtrExt) {
                    # Already removed concurrently.
                } elseif (Test-BloodUninstallLockException -ErrorRecord $_) {
                    if ($deferredSet.Add($currentPtrExt)) { $deferredFiles.Add($currentPtrPath) }
                    Write-Warning "Could not remove '$currentPtrPath': $_"
                } else {
                    throw
                }
            }
        }
    }

    # 4. Remove ONLY manifest-owned directories (never blindly sweeping unrelated share\blood\std-store*
    #    directories absent from the manifest). Defer owned std-store directories while a Blood
    #    executable is still deferred, collapse nested descendants into their enclosing std-store
    #    slot, and remove unlocked std-store directories all-or-nothing via rename-to-tombstone
    #    so a mapped pack leaves the slot intact instead of partially deleted.
    $sweptDirs = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($pd in $plannedDirs) {
        $relDir = $pd.Raw
        $fullDir = $pd.Full
        $relNorm = $pd.RelNorm
        $insideStdStore = $false
        foreach ($pref in $stdStorePrefixes) {
            if ($relNorm.StartsWith($pref, [System.StringComparison]::OrdinalIgnoreCase)) {
                $insideStdStore = $true
                break
            }
        }
        if ($insideStdStore) { continue }
        if (-not $sweptDirs.Add($fullDir)) { continue }
        $fullDirExt = Get-BloodNormalizedExtendedPath -Path $fullDir
        if ($null -eq (Get-BloodAttributesOrNull -Path $fullDirExt)) { continue }
        $isStdStoreDir = $pd.IsStdStore
        if ($bloodBinaryDeferred -and $isStdStoreDir) {
            if ($deferredSet.Add($fullDirExt)) { $deferredFiles.Add($fullDir) }
            Write-Warning "Deferred removal of directory '$relDir' because a Blood executable is still in use. Close running blood processes and re-run uninstall.ps1 to finish cleanup."
            continue
        }
        if ($isStdStoreDir) {
            $rmRes = Remove-BloodStdStoreDirectoryAtomic -Root $resolvedRoot -DirPath $fullDir
            if ($rmRes.Removed) {
                $removedFiles.Add($relDir)
            } else {
                $defKey = Get-BloodNormalizedExtendedPath -Path $rmRes.DeferredPath
                if ($deferredSet.Add($defKey)) { $deferredFiles.Add($rmRes.DeferredPath) }
                Write-Warning "Directory '$relDir' is locked by a running process (e.g. mapped std-store pack). Close running blood processes and re-run uninstall.ps1 to finish cleanup."
            }
        } elseif (Remove-BloodDirectoryItem -Root $resolvedRoot -DirPath $fullDir) {
            $removedFiles.Add($relDir)
        } else {
            if ($deferredSet.Add($fullDirExt)) { $deferredFiles.Add($fullDir) }
            Write-Warning "Directory '$relDir' is locked by a running process (e.g. mapped std-store pack). Close running blood processes and re-run uninstall.ps1 to finish cleanup."
        }
    }

    # 5. Clean up remaining unlocked installer-owned tombstones outside bin\ (never arbitrary
    #    user files/dirs such as '.notes.old-draft\'); remove the manifest and uninstall.ps1
    #    ONLY when no items were deferred. Delete the manifest first so a locked manifest
    #    preserves uninstall.ps1 for retry, and restore it if removing uninstall.ps1 fails.
    foreach ($tb in $otherTombstones) {
        $tFull = $tb.Full
        $tExt = Get-BloodNormalizedExtendedPath -Path $tFull
        if ($null -eq (Get-BloodAttributesOrNull -Path $tExt)) { continue }
        if ($deferredSet.Contains($tExt)) { continue }
        try {
            Remove-BloodPathForce -Root $resolvedRoot -Path $tExt
        } catch {
            if (Test-BloodPathMissingExtended -ExtendedPath $tExt) { continue }
            if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
            if ($deferredSet.Add($tExt)) { $deferredFiles.Add($tFull) }
            Write-Warning "Could not remove '$tFull': $_"
        }
    }
    foreach ($t in @(
        @{ Dir = $shareBloodDir; Scope = "share-blood" },
        @{ Dir = $resolvedRoot; Scope = "root" }
    )) {
        try {
            foreach ($entryExt in (Get-BloodDirectoryEntriesExtended -DirPath $t.Dir)) {
                $leaf = [System.IO.Path]::GetFileName($entryExt)
                if (-not ($leaf.StartsWith('.') -and $leaf.Contains('.old-'))) { continue }
                $entryAttrs = Get-BloodAttributesOrNull -Path $entryExt
                if ($null -eq $entryAttrs) { continue }
                $isDir = (($entryAttrs -band [System.IO.FileAttributes]::Directory) -ne 0)
                if (-not (Test-BloodUninstallOwnedTombstoneItem -Name $leaf -IsDirectory $isDir -Scope $t.Scope -OwnedFiles $manifestOwnedFilesArr -OwnedDirs $manifestOwnedDirsArr)) {
                    continue
                }
                if ($deferredSet.Contains($entryExt)) { continue }
                $itemFull = Join-Path $t.Dir $leaf
                try {
                    Remove-BloodPathForce -Root $resolvedRoot -Path $entryExt
                } catch {
                    if (Test-BloodPathMissingExtended -ExtendedPath $entryExt) { continue }
                    if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
                    if ($deferredSet.Add($entryExt)) { $deferredFiles.Add($itemFull) }
                    Write-Warning "Could not remove '$itemFull': $_"
                }
            }
        } catch {
            if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) { throw }
            $scanExt = Get-BloodNormalizedExtendedPath -Path $t.Dir
            if (-not (Test-BloodPathMissingExtended -ExtendedPath $scanExt)) {
                if ($deferredSet.Add($scanExt)) { $deferredFiles.Add($t.Dir) }
                Write-Warning "Could not inspect '$($t.Dir)' for tombstones: $_"
            }
        }
    }
    if ($deferredFiles.Count -eq 0) {
        $manifestDeleted = $false
        if ($null -ne (Get-BloodAttributesOrNull -Path $manifestExt)) {
            try {
                Remove-BloodPathForce -Root $resolvedRoot -Path $manifestExt
                $manifestDeleted = $true
            } catch {
                if (Test-BloodPathMissingExtended -ExtendedPath $manifestExt) {
                    $manifestDeleted = $true
                } elseif (Test-BloodUninstallLockException -ErrorRecord $_) {
                    if ($deferredSet.Add($manifestExt)) { $deferredFiles.Add($manifestPath) }
                    Write-Warning "Could not remove '$manifestPath': $_"
                } else {
                    throw
                }
            }
        }
        if ($deferredFiles.Count -eq 0 -and $null -ne $ownedUninstallRel) {
            $unFull = Remove-BloodTrailingSeparators -Path ([System.IO.Path]::GetFullPath((Join-Path $resolvedRoot $ownedUninstallRel)))
            $unExt = Get-BloodNormalizedExtendedPath -Path $unFull
            if ($null -ne (Get-BloodAttributesOrNull -Path $unExt)) {
                try {
                    Remove-BloodPathForce -Root $resolvedRoot -Path $unExt
                    $removedFiles.Add($ownedUninstallRel)
                } catch {
                    if (-not (Test-BloodPathMissingExtended -ExtendedPath $unExt)) {
                        if (-not (Test-BloodUninstallLockException -ErrorRecord $_)) {
                            if ($manifestDeleted) {
                                try { [System.IO.File]::WriteAllText($manifestExt, $manifestRaw, (New-Object System.Text.UTF8Encoding($false))) } catch {}
                            }
                            throw
                        }
                        if ($deferredSet.Add($unExt)) { $deferredFiles.Add($unFull) }
                        if ($manifestDeleted) {
                            try {
                                [System.IO.File]::WriteAllText($manifestExt, $manifestRaw, (New-Object System.Text.UTF8Encoding($false)))
                            } catch {
                                Write-Warning "Could not restore '$manifestPath' after failing to remove '$ownedUninstallRel': $_"
                            }
                        }
                        Write-Warning "Could not remove '$ownedUninstallRel': $_"
                    }
                }
            }
        }
    }

    # 6. Prune empty owned parent directories (never delete user-added files!)
    [void](Remove-BloodDirIfEmpty $binDir)
    [void](Remove-BloodDirIfEmpty $shareBloodDir)
    [void](Remove-BloodDirIfEmpty (Join-Path $resolvedRoot "share"))
    $rootRemoved = Remove-BloodDirIfEmpty $resolvedRoot

    # 7. User cache/data preservation (%LOCALAPPDATA%\blood kept unless -PurgeCache)
    $cacheDir = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        Join-Path $env:LOCALAPPDATA "blood"
    } else {
        Join-Path ([System.Environment]::GetFolderPath("LocalApplicationData")) "blood"
    }
    $cachePurged = $false
    if ($PurgeCache) {
        if (Test-Path -LiteralPath $cacheDir) {
            Remove-Item -LiteralPath $cacheDir -Recurse -Force
            $cachePurged = $true
            Write-Host "Purged Blood cache/data directory: $cacheDir"
        } else {
            Write-Host "No Blood cache/data directory found at: $cacheDir"
        }
    } else {
        Write-Host "Preserved user caches/keys in '$cacheDir' (pass -PurgeCache to remove)."
    }

    if ($rootRemoved) {
        Write-Host "Blood uninstalled cleanly from: $resolvedRoot"
    } elseif ($deferredFiles.Count -gt 0) {
        Write-Host "Partially uninstalled Blood from: $resolvedRoot ($($deferredFiles.Count) locked item(s) deferred; kept uninstall.ps1 and .blood-install-manifest.json; close running blood processes and re-run uninstall.ps1 to finish cleanup)."
    } else {
        $remainingEntries = @(Get-ChildItem -LiteralPath $resolvedRoot -Force -ErrorAction SilentlyContinue)
        if ($remainingEntries.Count -gt 0) {
            Write-Host "Removed Blood-owned files from: $resolvedRoot (preserved non-owned user files)."
        } else {
            Write-Host "Removed Blood-owned files from: $resolvedRoot (directory could not be removed; it may be in use as a working directory)."
        }
    }

    return [pscustomobject]@{
        InstallRoot   = $resolvedRoot
        RemovedCount  = $removedFiles.Count
        DeferredCount = $deferredFiles.Count
        RootRemoved   = $rootRemoved
        PathChanged   = $pathChanged
        CachePurged   = $cachePurged
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    [void](Invoke-BloodUninstall `
        -InstallRoot $InstallRoot `
        -NoPathUpdate:$NoPathUpdate `
        -PurgeCache:$PurgeCache `
        -EnvRegistrySubKey $EnvRegistrySubKey)
}
