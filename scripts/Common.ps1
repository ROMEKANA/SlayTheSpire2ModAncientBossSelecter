Set-StrictMode -Version Latest

function Invoke-SelectModNativeProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$ReportPath
    )
    # Windows PowerShell 5.1 turns redirected native stderr into ErrorRecords.
    # Read both pipes directly, concurrently, and let the exit code decide success.
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $FilePath
    $info.WorkingDirectory = (Get-Location).ProviderPath
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $info.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    # Arguments (rather than ArgumentList) also works on .NET Framework / PS5.1.
    $info.Arguments = (@($Arguments | ForEach-Object {
        '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
    }) -join ' ')
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        if (!$process.Start()) { throw 'Could not start native process.' }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $exitCode = $process.ExitCode
        $report = "=== stdout ===`n$stdout`n=== stderr ===`n$stderr`nEXIT_CODE=$exitCode`n"
        [IO.File]::WriteAllText($ReportPath, $report, [Text.UTF8Encoding]::new($false))
        if ($stdout) { Write-Host $stdout.TrimEnd() }
        if ($stderr) { Write-Host $stderr.TrimEnd() }
        return $exitCode
    } finally { $process.Dispose() }
}

function Invoke-SelectModUtf8 {
    param([Parameter(Mandatory)][scriptblock]$Action)
    # Windows PowerShell 5.1 otherwise decodes UTF-8 dotnet output using its
    # legacy console code page before Tee-Object can save the text correctly.
    $consoleEncoding = [Console]::OutputEncoding
    $pipelineEncoding = $OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $OutputEncoding = [Text.UTF8Encoding]::new($false)
        & $Action
    } finally {
        [Console]::OutputEncoding = $consoleEncoding
        $OutputEncoding = $pipelineEncoding
    }
}

function ConvertTo-SelectModIoPath {
    param([Parameter(Mandatory)][string]$Path)
    # Explicit extended paths avoid legacy MAX_PATH handling in Windows PowerShell's
    # .NET Framework file reads. Keep display/relative paths in their original form.
    if ($Path.StartsWith('\\?\')) { return $Path }
    if ($Path -match '^[A-Za-z]:\\') { return '\\?\' + $Path }
    if ($Path.StartsWith('\\')) { return '\\?\UNC\' + $Path.Substring(2) }
    return $Path
}

function Get-SelectModPaths {
    param([string]$PathsFile, [switch]$ReadOnly)
    $repo = Split-Path $PSScriptRoot -Parent
    if (!$PathsFile) { $PathsFile = Join-Path $repo 'local/paths.txt' }
    $PathsFile = [IO.Path]::GetFullPath($PathsFile)
    if (!(Test-Path -LiteralPath $PathsFile -PathType Leaf)) {
        if (!${env:ProgramFiles(x86)} -or !$env:APPDATA -or !$env:LOCALAPPDATA) {
            throw 'Automatic defaults require Windows. Supply -PathsFile with three non-empty absolute paths.'
        }
        if ($ReadOnly -and $PSBoundParameters.ContainsKey('PathsFile') -and $PathsFile -ne (Join-Path $repo 'local/paths.txt')) {
            throw 'The supplied paths file does not exist.'
        }
        $lines = [string[]]@(
            (Join-Path ${env:ProgramFiles(x86)} 'Steam/steamapps/common/Slay the Spire 2'),
            (Join-Path $env:APPDATA 'SlayTheSpire2'),
            (Join-Path $env:LOCALAPPDATA 'SelectMOD')
        )
        if (!$ReadOnly) {
            New-Item -ItemType Directory -Path (Split-Path $PathsFile -Parent) -Force | Out-Null
            [IO.File]::WriteAllLines($PathsFile, $lines, [Text.UTF8Encoding]::new($false))
            Write-Host "Created paths file: $PathsFile"
        }
    } else { $lines = [IO.File]::ReadAllLines($PathsFile) }
    if ($lines.Count -ne 3 -or @($lines | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count) {
        throw "Expected exactly three non-empty lines: game root, save root, config directory. Check $PathsFile"
    }
    $resolved = @($lines | ForEach-Object {
        $expanded = [Environment]::ExpandEnvironmentVariables($_.Trim())
        if (![IO.Path]::IsPathRooted($expanded)) { throw 'Paths must be absolute.' }
        [IO.Path]::GetFullPath($expanded)
    })
    # Diagnostics deliberately do not open or create the save/config directories.
    [pscustomobject]@{ Game = $resolved[0]; Save = $resolved[1]; Config = $resolved[2]; File = $PathsFile }
}

function Get-SelectModGameAssembly {
    param([Parameter(Mandatory)][string]$Game)
    if (!(Test-Path -LiteralPath $Game -PathType Container)) {
        throw "Game root not found: $Game. Edit line 1 of local/paths.txt (or your -PathsFile)."
    }
    $preferred = Join-Path $Game 'data_sts2_windows_x86_64/sts2.dll'
    if (Test-Path -LiteralPath $preferred -PathType Leaf) { return $preferred }
    # Avoid recursively scanning mods, saves or stale backup DLLs.
    $candidates = @()
    $direct = Join-Path $Game 'sts2.dll'
    if (Test-Path -LiteralPath $direct -PathType Leaf) { $candidates += $direct }
    foreach ($dir in @(Get-ChildItem -LiteralPath $Game -Directory -Filter 'data_sts2_*')) {
        $candidate = Join-Path $dir.FullName 'sts2.dll'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidates += $candidate }
    }
    if ($candidates.Count -ne 1) { throw "Expected one game sts2.dll; found $($candidates.Count). Check game layout and paths file." }
    $candidates[0]
}

function Build-SelectModRelease {
    param([Parameter(Mandatory)][string]$GameDataDir, [switch]$BaseLib)
    $repo = Split-Path $PSScriptRoot -Parent
    # Fingerprints only detect reference files being replaced during this operation.
    $snapshot = @{}
    foreach ($name in @('sts2.dll', '0Harmony.dll', 'GodotSharp.dll')) {
        $file = Join-Path $GameDataDir $name
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing game-owned reference: $name" }
        $snapshot[$name] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    }
    & (Join-Path $PSScriptRoot 'Build.ps1') -GameDataDir $GameDataDir -BaseLib:$BaseLib
    $output = if ($BaseLib) { 'bin/BaseLib/Release' } else { 'bin/Release' }
    $mod = Join-Path $repo "src/SelectMOD/$output/net9.0/SelectMOD.dll"
    Push-Location $repo
    try {
        Invoke-SelectModUtf8 {
            & dotnet run --project (Join-Path $repo 'tools/SelectMOD.GameCheck') -c Release -- $GameDataDir $mod |
                Tee-Object -FilePath (Join-Path $repo 'local/game-contract-output.txt')
            if ($LASTEXITCODE -ne 0) { throw 'Game compatibility check failed. See local/game-contract-output.txt.' }
        }
    } finally { Pop-Location }
    foreach ($name in $snapshot.Keys) {
        if ((Get-FileHash -LiteralPath (Join-Path $GameDataDir $name) -Algorithm SHA256).Hash -ne $snapshot[$name]) {
            throw "Game reference changed during build or compatibility check: $name. Retry after the game finishes updating."
        }
    }
}
