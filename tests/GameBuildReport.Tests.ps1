$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repo = Split-Path $PSScriptRoot -Parent
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('selectmod-report-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture | Out-Null
function Invoke-FixtureGit {
    & git @args
    if ($LASTEXITCODE -ne 0) { throw "Fixture git command failed: $args" }
}
function Assert-Report([bool]$Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Expect-ReportFailure([scriptblock]$Action, [string]$Message) {
    try { & $Action } catch {
        Assert-Report ($_.Exception.Message -match $Message) "Unexpected failure: $_"
        return
    }
    throw "Expected failure: $Message"
}
Push-Location $fixture
try {
    Copy-Item -LiteralPath (Join-Path $repo 'scripts') -Destination (Join-Path $fixture 'scripts') -Recurse
    $game = Join-Path $fixture 'game with spaces'
    New-Item -ItemType Directory -Path $game | Out-Null
    $dll = Join-Path $game 'sts2.dll'
    Copy-Item -LiteralPath ([psobject].Assembly.Location) -Destination $dll
    $version = [Reflection.AssemblyName]::GetAssemblyName($dll).Version
    $hash = (Get-FileHash -LiteralPath $dll).Hash
    $paths = Join-Path $fixture 'private-paths.txt'
    $save = Join-Path $fixture 'untouched-save'
    $config = Join-Path $fixture 'untouched-config'
    [IO.File]::WriteAllLines($paths, [string[]]@($game, $save, $config))
    $export = Join-Path $fixture 'scripts/Export-GameSources.ps1'
    $relative = 'diagnostics/game-build.txt'
    $report = Join-Path $fixture $relative

    & $export -PathsFile $paths -GitHubReport
    $lines = [IO.File]::ReadAllText($report)
    Assert-Report ($lines -ceq "Assembly version: $version`nAssembly SHA-256: $hash`n") 'Public report contained unexpected fields'
    Assert-Report ((Get-FileHash $dll).Hash -eq $hash) 'Report modified the DLL'
    Assert-Report (!(Test-Path $save) -and !(Test-Path $config)) 'Report touched saves or config'
    Assert-Report (!(Test-Path (Join-Path $fixture 'local/selectmod-sources.txt'))) 'Public report ran decompilation'
    [IO.File]::WriteAllText($dll, 'not a managed assembly')
    try { $null = [Reflection.AssemblyName]::GetAssemblyName($dll) } catch { $badImage = $_.Exception.InnerException.Message }
    Expect-ReportFailure { & $export -PathsFile $paths -GitHubReport } ([regex]::Escape($badImage))
    Assert-Report ([IO.File]::ReadAllText($report) -ceq $lines) 'Failed report replaced the previous metadata'
    Copy-Item -LiteralPath ([psobject].Assembly.Location) -Destination $dll -Force

    $remote = Join-Path $fixture 'origin.git'
    Invoke-FixtureGit init --bare $remote | Out-Null
    Invoke-FixtureGit init | Out-Null
    Invoke-FixtureGit symbolic-ref HEAD refs/heads/main
    Invoke-FixtureGit config user.name 'Fixture'
    Invoke-FixtureGit config user.email 'fixture@example.invalid'
    Invoke-FixtureGit config core.autocrlf false
    Invoke-FixtureGit remote add origin $remote
    [IO.File]::WriteAllText((Join-Path $fixture 'other.txt'), 'baseline')
    Invoke-FixtureGit add -- other.txt
    Invoke-FixtureGit commit -m 'Fixture baseline' | Out-Null
    Invoke-FixtureGit push origin HEAD:refs/heads/main
    [IO.File]::WriteAllText((Join-Path $fixture 'other.txt'), 'unrelated staged change')
    Invoke-FixtureGit add -- other.txt

    & $export -PathsFile $paths -GitHubReport -Push
    $first = Invoke-FixtureGit rev-parse HEAD
    Assert-Report ((Invoke-FixtureGit -C $remote rev-parse refs/heads/main) -eq $first) 'Report commit was not pushed'
    Assert-Report ((Invoke-FixtureGit -C $remote diff-tree --no-commit-id --name-only -r $first) -ceq $relative) 'Pushed other files'
    Assert-Report ((Invoke-FixtureGit diff --cached --name-only) -ceq 'other.txt') 'Unrelated staged changes were lost'
    & $export -PathsFile $paths -GitHubReport -Push
    Assert-Report ((Invoke-FixtureGit rev-parse HEAD) -eq $first) 'Unchanged metadata generated another commit'

    $stream = [IO.File]::Open($dll, 'Append', 'Write')
    try { $stream.WriteByte(42) } finally { $stream.Dispose() }
    Invoke-FixtureGit remote set-url --push origin (Join-Path $fixture 'missing.git')
    Expect-ReportFailure { & $export -PathsFile $paths -GitHubReport -Push } 'Push failed'
    $pending = Invoke-FixtureGit rev-parse HEAD
    Assert-Report ($pending -ne $first) 'Failed push lost the local report commit'
    Invoke-FixtureGit remote set-url --push origin $remote
    & $export -PathsFile $paths -GitHubReport -Push
    Assert-Report ((Invoke-FixtureGit -C $remote rev-parse refs/heads/main) -eq $pending) 'Retry failed to push the existing commit'
    Invoke-FixtureGit commit -m 'Unrelated local work' | Out-Null
    Expect-ReportFailure { & $export -PathsFile $paths -GitHubReport -Push } 'No push performed'
    Assert-Report ((Invoke-FixtureGit -C $remote rev-parse refs/heads/main) -eq $pending) 'Unrelated commit was pushed'
    Write-Host 'PASS: build metadata privacy, failed-export retention, report-only commit/push, unchanged report, retry and unrelated work protection.'
} finally {
    Pop-Location
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
