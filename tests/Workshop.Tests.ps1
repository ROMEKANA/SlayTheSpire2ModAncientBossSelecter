$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repo = Split-Path $PSScriptRoot -Parent
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('selectmod-workshop-' + [guid]::NewGuid().ToString('N'))
function Assert-True($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Expect-Failure([scriptblock]$Action, [string]$Pattern) {
    $failed = $false
    try { & $Action } catch { $failed = $true; Assert-True ($_.Exception.Message -match $Pattern) "Unexpected failure: $_" }
    Assert-True $failed "Expected failure: $Pattern"
}
$global:selectModWorkshopFailContract = $false
function global:dotnet {
    $global:LASTEXITCODE = 0
    if ($args -like '*SelectMOD.GameCheck' -and $global:selectModWorkshopFailContract) {
        'GAME_CONTRACTS_FAILED fixture route changed'
        $global:LASTEXITCODE = 18
    } else { 'Fixture contract runner only; no production build.' }
}
try {
    New-Item -ItemType Directory -Path $fixture | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'scripts') -Destination (Join-Path $fixture 'scripts') -Recurse
    # Orchestration double only; NativeProcess.Tests.ps1 exercises real child pipes.
    [IO.File]::AppendAllText((Join-Path $fixture 'scripts/Common.ps1'), @'

function Invoke-SelectModNativeProcess {
    param($FilePath, $Arguments, $ReportPath)
    & $FilePath @Arguments | Out-File -LiteralPath $ReportPath -Encoding utf8
    return $global:LASTEXITCODE
}
'@)
    Copy-Item -LiteralPath (Join-Path $repo 'workshop') -Destination (Join-Path $fixture 'workshop') -Recurse
    $src = Join-Path $fixture 'src/SelectMOD'
    New-Item -ItemType Directory -Path $src -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'src/SelectMOD/SelectMOD.json') -Destination $src
    $game = Join-Path $fixture 'game with spaces'
    New-Item -ItemType Directory -Path $game -Force | Out-Null
    foreach ($name in @('sts2.dll', '0Harmony.dll', 'GodotSharp.dll')) {
        $file = Join-Path $game $name
        [IO.File]::WriteAllText($file, 'independent fixture, not game binary')
    }
    [IO.File]::WriteAllText((Join-Path $fixture 'scripts/Build.ps1'), @'
param($GameDataDir)
if (Test-Path (Join-Path $PSScriptRoot 'fail-build')) { throw 'fixture build failure' }
$out = Join-Path (Split-Path $PSScriptRoot -Parent) 'src/SelectMOD/bin/Release/net9.0'
New-Item -ItemType Directory -Path $out -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $out 'SelectMOD.dll'), 'fixture payload, never production')
[IO.File]::WriteAllText((Join-Path $out 'SelectMOD.paths.txt'), 'PRIVATE MUST NOT SHIP')
[IO.File]::WriteAllText((Join-Path $out 'sts2.dll'), 'GAME MUST NOT SHIP')
'@)
    $paths = Join-Path $fixture 'paths.txt'
    [IO.File]::WriteAllLines($paths, [string[]]@($game, (Join-Path $fixture 'save'), (Join-Path $fixture 'config')))
    $prepare = Join-Path $fixture 'scripts/Prepare-Workshop.ps1'
    $publish = Join-Path $fixture 'scripts/Publish-Workshop.ps1'
    $legacy = New-Item -ItemType Directory -Path (Join-Path $fixture 'local/workshop/SelectMOD') -Force
    [IO.File]::WriteAllText((Join-Path $legacy.FullName 'mod_id.txt'), '3842017022')
    $newRoot = New-Item -ItemType Directory -Path (Join-Path $fixture 'local/workshop-selectmod') -Force
    # Keep the process fixture independent of the production cover and its file size.
    $fixtureCover = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=')
    [IO.File]::WriteAllBytes((Join-Path $newRoot.FullName 'cover.png'), $fixtureCover)
    & $publish -PathsFile $paths -PrepareOnly -NoOpen
    $workspace = Join-Path $fixture 'local/workshop-selectmod/SelectMOD'
    Assert-True (!(Test-Path (Join-Path $workspace 'mod_id.txt'))) 'Retired item ID reused'
    $content = Join-Path $workspace 'content'
    Assert-True ((@(Get-ChildItem $content).Name | Sort-Object) -join '|' -eq 'SelectMOD.dll|SelectMOD.json') 'Non-allowlisted payload leaked'
    $metadata = Get-Content (Join-Path $workspace 'workshop.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-True ($metadata.visibility -eq 'unlisted' -and !$metadata.dependencies.Count) 'Unexpected visibility/dependencies'
    Assert-True (!$metadata.PSObject.Properties['minBranch'] -and !$metadata.PSObject.Properties['maxBranch']) 'Workshop package pins the game version'
    $manifest = Get-Content (Join-Path $content 'SelectMOD.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-True (!$manifest.PSObject.Properties['min_game_version'] -and !$manifest.PSObject.Properties['max_game_version']) 'Manifest pins the game version'
    Assert-True ($metadata.description.Contains('実際の動作確認はまだ')) 'Description encoding damaged'
    Assert-True (!(Test-Path (Join-Path $fixture 'config')) -and !(Test-Path (Join-Path $fixture 'save'))) 'Preparation touched config/save'
    $original = [IO.File]::ReadAllText((Join-Path $content 'SelectMOD.dll'))
    New-Item -ItemType File -Path (Join-Path $fixture 'scripts/fail-build') | Out-Null
    Expect-Failure { & $prepare -PathsFile $paths -NoOpen } 'fixture build failure'
    Assert-True ([IO.File]::ReadAllText((Join-Path $content 'SelectMOD.dll')) -eq $original) 'Failed build replaced prepared payload'
    Remove-Item (Join-Path $fixture 'scripts/fail-build')
    $uploader = Join-Path $fixture 'fake-uploader.ps1'
    [IO.File]::WriteAllText($uploader, @'
$Workspace = $args[2]
if ($args[0] -ne 'upload' -or $args[1] -ne '-w') { throw 'Incorrect uploader arguments' }
if (Test-Path (Join-Path $PSScriptRoot 'upload-fails')) { $global:LASTEXITCODE = 7; 'simulated partial failure'; return }
[IO.File]::WriteAllText((Join-Path $Workspace 'mod_id.txt'), '123456789')
$global:LASTEXITCODE = 0
'@)
    New-Item -ItemType File -Path (Join-Path $fixture 'upload-fails') | Out-Null
    Expect-Failure { & $publish -PathsFile $paths -UploaderPath $uploader -NoOpen } 'exit 7'
    Assert-True (Test-Path (Join-Path $fixture 'local/workshop-selectmod/upload-pending.txt')) 'Failed attempt lost duplicate-prevention marker'
    Remove-Item (Join-Path $fixture 'upload-fails')
    Expect-Failure { & $publish -PathsFile $paths -UploaderPath $uploader -NoOpen } 'previous upload may have created'
    & $publish -PathsFile $paths -UploaderPath $uploader -WorkshopItemId '123456789' -NoOpen
    Assert-True (!(Test-Path (Join-Path $fixture 'local/workshop-selectmod/upload-pending.txt'))) 'Successful upload retained pending marker'
    [IO.File]::WriteAllText((Join-Path $fixture 'workshop/title.txt'), '新版のタイトル')
    [IO.File]::WriteAllText((Join-Path $fixture 'workshop/description.txt'), '新版の説明')
    [IO.File]::WriteAllText((Join-Path $workspace 'image.png'), 'stale preview')
    Remove-Item (Join-Path $workspace 'mod_id.txt')
    & $publish -PathsFile $paths -UploaderPath $uploader -NoOpen
    Assert-True ([IO.File]::ReadAllText((Join-Path $workspace 'mod_id.txt')) -eq '123456789') 'Durable ID backup was not restored'
    $updated = Get-Content (Join-Path $workspace 'workshop.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-True ($updated.title -ceq '新版のタイトル' -and $updated.description -ceq '新版の説明') 'Stale listing on repeat upload'
    Assert-True ((Get-FileHash (Join-Path $workspace 'image.png')).Hash -eq (Get-FileHash (Join-Path $newRoot.FullName 'cover.png')).Hash) 'Stale cover on repeat upload'
    Expect-Failure { & $publish -PathsFile $paths -UploaderPath $uploader -WorkshopItemId '987654321' -NoOpen } 'Conflicting Workshop item IDs'
    [IO.File]::AppendAllText((Join-Path $game 'sts2.dll'), 'different file hash')
    & $prepare -PathsFile $paths -NoOpen
    $global:selectModWorkshopFailContract = $true
    Expect-Failure { & $prepare -PathsFile $paths -NoOpen } 'Game compatibility check failed'
    Assert-True ([IO.File]::ReadAllText((Join-Path $content 'SelectMOD.dll')) -eq $original) 'Failed game contract replaced prepared payload'
    Assert-True ([IO.File]::ReadAllText((Join-Path $workspace 'mod_id.txt')) -eq '123456789') 'Preparation lost item identity'
    Write-Host 'PASS: Workshop fixture orchestration, allowlist, fresh workspace, failure preservation and item-ID recovery. Not Steam/game acceptance.'
} finally {
    Remove-Item Function:/dotnet -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
