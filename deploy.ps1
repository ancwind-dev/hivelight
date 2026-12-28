<#
.SYNOPSIS
    Copies Hivelight into the game's mod folders.

.DESCRIPTION
    .\deploy.ps1             copy mod\ to %USERPROFILE%\Zomboid\mods\Hivelight for testing
    .\deploy.ps1 -Workshop   stage it in %USERPROFILE%\Zomboid\Workshop\Hivelight for upload

    The game loads mods from BOTH Zomboid\mods and Zomboid\Workshop\*\Contents\mods, and two copies of
    the same mod id conflict. Each mode therefore removes the other copy.
    A dedicated server started on this PC from the same Windows user reads the same Zomboid\mods folder.

    The staged copy has no test checklist (Panel.CHECKS in DebugPanel.lua): it is for the author's tests only.
    The game writes id=<number> into the staged workshop.txt at the first upload. Both modes first copy that
    line into workshop\workshop.txt here: without it the next upload would make a second Workshop item.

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
$utf8 = New-Object System.Text.UTF8Encoding($false)

# keep the Workshop id the game wrote at the first upload
$wsTxt = Join-Path $root 'workshop\workshop.txt'
$stagedTxt = Join-Path $wsItem 'workshop.txt'
if (Test-Path -LiteralPath $stagedTxt) {
    $id = [regex]::Match([IO.File]::ReadAllText($stagedTxt, $utf8), '(?m)^id=(\d+)').Groups[1].Value
    $text = [IO.File]::ReadAllText($wsTxt, $utf8)
    if ($id -and $text -notmatch '(?m)^id=\d') {
        [IO.File]::WriteAllText($wsTxt, ([regex]'(?m)^version=1(\r?\n)').Replace($text, "version=1`$1id=$id`$1", 1), $utf8)
        Write-Host "Workshop id $id copied into $wsTxt"
    }
}

# Steam takes at most 8000 bytes of description (k_cchPublishedDocumentDescriptionMax); a Cyrillic letter is
# 2 bytes, and the game adds the Workshop and mod ids at the end
if ($Workshop) {
    $lines = [IO.File]::ReadAllLines($wsTxt, $utf8) | Where-Object { $_.StartsWith('description=') } | ForEach-Object { $_.Substring(12) }
    $bytes = $utf8.GetByteCount($lines -join "`n")
    if ($bytes -gt 7900) { throw "The description in workshop.txt is $bytes bytes, Steam takes 8000 with the ids the game adds" }
    Write-Host "Description: $bytes bytes of 8000"
}

if ($Workshop) {
    if (Test-Path -LiteralPath $local) { Remove-Item -Recurse -Force -LiteralPath $local; Write-Host "Removed local copy $local" }
    $staged = Join-Path $wsItem "Contents\mods\$modId"
    Mirror $src $staged
    $panel = Join-Path $staged '42\media\lua\client\Hivelight\DebugPanel.lua'
    $lua = [IO.File]::ReadAllText($panel, $utf8)
    $checks = [regex]'(?m)^    CHECKS = \{[^}\r\n]*\},'
    if ($checks.Matches($lua).Count -ne 1) { throw 'CHECKS not found in DebugPanel.lua, the checklist would be uploaded' }
    [IO.File]::WriteAllText($panel, $checks.Replace($lua, '    CHECKS = {},'), $utf8)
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
