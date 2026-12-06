<#
.SYNOPSIS
    Copies Hivelight into the game's mod folders.

.DESCRIPTION
    .\deploy.ps1             copy mod\ to %USERPROFILE%\Zomboid\mods\Hivelight for testing
    .\deploy.ps1 -Workshop   stage it in %USERPROFILE%\Zomboid\Workshop\Hivelight for upload

    The game loads mods from BOTH Zomboid\mods and Zomboid\Workshop\*\Contents\mods, and two copies of
    the same mod id conflict. Each mode therefore removes the other copy.
    A dedicated server started on this PC from the same Windows user reads the same Zomboid\mods folder.

    PZ_USER_DIR overrides the Zomboid user folder (default: %USERPROFILE%\Zomboid).
#>
param([switch]$Workshop)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$modId = 'Hivelight'
$src = Join-Path $root 'mod'
$userDir = if ($env:PZ_USER_DIR) { $env:PZ_USER_DIR } else { Join-Path $env:USERPROFILE 'Zomboid' }

function Mirror([string]$from, [string]$to) {
    New-Item -ItemType Directory -Force -Path $to | Out-Null
    robocopy $from $to /MIR /NJH /NJS /NFL /NDL /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE): $from -> $to" }
    $global:LASTEXITCODE = 0
}

# Lua syntax check with the game's own compiler (tools\LuaCheck.java). Skipped with a warning if
# JDK 25+ (HIVELIGHT_JDK, JAVA_HOME or %USERPROFILE%\tools\jdk-25) or the game (PZ_DIR) is not found.
$java = @($env:HIVELIGHT_JDK, $env:JAVA_HOME, (Join-Path $env:USERPROFILE 'tools\jdk-25')) |
    Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'bin\java.exe')) } |
    ForEach-Object { Join-Path $_ 'bin\java.exe' } | Select-Object -First 1
$pzDir = if ($env:PZ_DIR) { $env:PZ_DIR } else { 'C:\Program Files (x86)\Steam\steamapps\common\ProjectZomboid' }
$pzJar = Join-Path $pzDir 'projectzomboid.jar'
if ($java -and (Test-Path -LiteralPath $pzJar)) {
    & $java -cp $pzJar (Join-Path $root 'tools\LuaCheck.java') (Join-Path $src '42\media\lua') (Join-Path $root 'tools\lua-globals.txt')
    if ($LASTEXITCODE -ne 0) { throw 'Lua check failed, nothing was copied' }
} else {
    Write-Warning 'Lua check skipped: JDK 25+ or projectzomboid.jar not found'
}

$local = Join-Path $userDir "mods\$modId"
$wsItem = Join-Path $userDir "Workshop\$modId"

if ($Workshop) {
    if (Test-Path -LiteralPath $local) { Remove-Item -Recurse -Force -LiteralPath $local; Write-Host "Removed local copy $local" }
    Mirror $src (Join-Path $wsItem "Contents\mods\$modId")
    foreach ($f in @('workshop.txt', 'preview.png')) {
        $file = Join-Path $root "workshop\$f"
        if (Test-Path -LiteralPath $file) { Copy-Item -Force -LiteralPath $file -Destination $wsItem }
        else { Write-Warning "workshop\$f is missing" }
    }
    Write-Host "Staged for upload in $wsItem"
} else {
    if (Test-Path -LiteralPath $wsItem) { Remove-Item -Recurse -Force -LiteralPath $wsItem; Write-Host "Removed staged Workshop copy $wsItem" }
    Mirror $src $local
    Write-Host "Deployed to $local"
}
