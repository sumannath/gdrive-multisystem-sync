# ============================================================
#   Redirect Documents, Pictures, Desktop → Google Drive
#   v3.0 — Ignore System Files, Ignore Junctions, Safe Copy
# ============================================================

# ── 1. Admin check ───────────────────────────────────────────
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "Please run this script as Administrator (right-click PowerShell → Run as Administrator)"
    exit 1
}

# ── 2. Detect Google Drive letter dynamically ────────────────
$gDriveLetter = (Get-PSDrive -PSProvider FileSystem | Where-Object {
    $_.DisplayRoot -like "*Google Drive*" -or $_.Description -like "*Google Drive*"
} | Select-Object -First 1).Root

if (-not $gDriveLetter) {
    foreach ($letter in @("G","H","I","F")) {
        $candidate = "${letter}:\My Drive"
        if (Test-Path $candidate) {
            $gDriveLetter = "${letter}:\"
            break
        }
    }
}

if (-not $gDriveLetter) {
    Write-Error "Could not detect Google Drive virtual drive. Ensure Drive for Desktop is running."
    exit 1
}

$gDriveBase = Join-Path $gDriveLetter "My Drive\Synced Workspace"
Write-Host "Google Drive detected at: $gDriveLetter" -ForegroundColor Cyan
Write-Host "Sync target base:         $gDriveBase`n" -ForegroundColor Cyan

# ── 3. Folders to redirect ───────────────────────────────────
$folders = @{
    "Personal"    = "Documents"
    "Desktop"     = "Desktop"
    "My Pictures" = "Pictures"
}

$regPathUser   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders"
$regPathShell  = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders"

# ── 4. SHSetKnownFolderPath helper ──────────────────────────
$knownFolderGUIDs = @{
    "Personal"    = "{FDD39AD0-238F-46AF-ADB4-6C85480369C7}"
    "Desktop"     = "{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}"
    "My Pictures" = "{33E28130-4E1E-4676-835A-98395C3BC3BB}"
}

$shellFolderCode = @"
using System;
using System.Runtime.InteropServices;
public class ShellFolder {
    [DllImport("shell32.dll")]
    public static extern int SHSetKnownFolderPath(
        ref Guid folderId, uint flags, IntPtr token,
        [MarshalAs(UnmanagedType.LPWStr)] string path);
}
"@
try { Add-Type -TypeDefinition $shellFolderCode -ErrorAction SilentlyContinue } catch {}

# ── 5. Process each folder ───────────────────────────────────
$anyFailed = $false

foreach ($key in $folders.Keys) {
    $folderName = $folders[$key]
    $targetPath = Join-Path $gDriveBase $folderName

    $currentPathRaw = (Get-ItemProperty -Path $regPathUser -Name $key -ErrorAction SilentlyContinue).$key
    if (-not $currentPathRaw) { continue }
    
    $currentPath = [System.Environment]::ExpandEnvironmentVariables($currentPathRaw)

    Write-Host "── $folderName ──────────────────────────────" -ForegroundColor Cyan
    Write-Host "  From : $currentPath"
    Write-Host "  To   : $targetPath"

    if ($currentPath -ieq $targetPath) {
        Write-Host "  Already redirected. Skipping.`n" -ForegroundColor Green
        continue
    }

    if (-not (Test-Path $targetPath)) {
        New-Item -ItemType Directory -Path $targetPath -Force | Out-Null
        Write-Host "  Created target folder."
    }

    if (Test-Path $currentPath) {
        Write-Host "  Copying files (Robocopy)..."
        
        # ADDED /XJ (Exclude Junctions) and /XF (Exclude Files) for desktop.ini / thumbs.db
        $roboArgs = @($currentPath, $targetPath, "/E", "/COPY:DAT", "/XJ", "/XF", "desktop.ini", "thumbs.db", "/R:3", "/W:5", "/NFL", "/NDL", "/NJH", "/NJS", "/nc", "/ns", "/np")
        $roboResult = robocopy @roboArgs
        $roboExit = $LASTEXITCODE

        if ($roboExit -ge 8) {
            Write-Warning "  Robocopy reported errors (exit code $roboExit). Skipping delete for safety."
            $anyFailed = $true
            continue
        }

        # ADDED filter to ignore desktop.ini and thumbs.db in the validation math
        $sourceFiles = Get-ChildItem -Path $currentPath -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin @("desktop.ini", "thumbs.db") }
        $destFiles   = Get-ChildItem -Path $targetPath  -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin @("desktop.ini", "thumbs.db") }
        
        $sourceCount = [int]($sourceFiles.Count)
        $destCount   = [int]($destFiles.Count)

        if ($sourceCount -ne $destCount) {
            Write-Warning "  File count mismatch (source: $sourceCount, dest: $destCount). Skipping delete."
            $anyFailed = $true
            continue
        }

        Write-Host "  Verified: $destCount files copied successfully."
        Write-Host "  Clearing out old local directory contents..."
        Remove-Item -Path (Join-Path $currentPath "*") -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Host "  Updating registry..."
    Set-ItemProperty -Path $regPathUser  -Name $key -Value $targetPath
    Set-ItemProperty -Path $regPathShell -Name $key -Value $targetPath

    if ($knownFolderGUIDs.ContainsKey($key)) {
        try {
            $guid = [Guid]$knownFolderGUIDs[$key]
            [ShellFolder]::SHSetKnownFolderPath([ref]$guid, 0, [IntPtr]::Zero, $targetPath) | Out-Null
        } catch {}
    }

    Write-Host "  $folderName redirected successfully.`n" -ForegroundColor Green
}

# ── 6. Summary and Explorer restart ─────────────────────────
if ($anyFailed) {
    Write-Host "⚠  Some folders had issues — check warnings above before proceeding." -ForegroundColor Yellow
} else {
    Write-Host "✔  All folders redirected successfully!" -ForegroundColor Green
}

Write-Host "`nExplorer needs to restart to apply changes. Save all open work." -ForegroundColor Yellow
$confirm = Read-Host "Press Enter to restart Explorer now, or Ctrl+C to cancel"
Stop-Process -Name explorer -Force