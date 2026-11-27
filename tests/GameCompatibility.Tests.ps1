$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repo = Split-Path $PSScriptRoot -Parent
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('selectmod-compat-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture | Out-Null
Push-Location $repo
try {
    $source = [Security.SecurityElement]::Escape((Join-Path $PSScriptRoot 'SelectMOD.ContractTests/GameContracts.cs'))
    $gameProject = Join-Path $fixture 'GameFixture.csproj'
    # Use independently written game types and the same public Godot/Harmony APIs as the compile checks.
    $project = @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net9.0</TargetFramework>
    <AssemblyName>sts2</AssemblyName>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <EnableDefaultCompileItems>false</EnableDefaultCompileItems>
    <DefineConstants>ACTUAL_GODOT;$(GameFixtureChange)</DefineConstants>
    <CopyLocalLockFileAssemblies>true</CopyLocalLockFileAssemblies>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="__SOURCE__" />
    <PackageReference Include="GodotSharp" Version="4.5.1" />
    <PackageReference Include="Lib.Harmony" Version="2.4.2" />
  </ItemGroup>
</Project>
'@
    [IO.File]::WriteAllText($gameProject, $project.Replace('__SOURCE__', $source))
    $normal = Join-Path $fixture 'normal'
    $hashOnly = Join-Path $fixture 'hash-only'
    $api = Join-Path $fixture 'api'
    $route = Join-Path $fixture 'route'
    foreach ($case in @(@{ Directory = $normal; Change = '' },
        @{ Directory = $api; Change = 'CHANGED_GAME_API' }, @{ Directory = $route; Change = 'CHANGED_GAME_ROUTE' })) {
        & dotnet build $gameProject -c Release -t:Rebuild --nologo -o $case.Directory "-p:GameFixtureChange=$($case.Change)"
        if ($LASTEXITCODE -ne 0) { throw 'Could not compile game fixture.' }
    }

    Copy-Item -LiteralPath $normal -Destination $hashOnly -Recurse
    $original = Join-Path $normal 'sts2.dll'
    $overlaid = Join-Path $hashOnly 'sts2.dll'
    # An overlay changes the PE fingerprint without changing the loaded metadata or IL.
    $stream = [IO.File]::Open($overlaid, 'Append', 'Write')
    try { $stream.WriteByte(42) } finally { $stream.Dispose() }
    if ((Get-FileHash $original).Hash -eq (Get-FileHash $overlaid).Hash) { throw 'Hash-only test input did not change.' }

    $output = Join-Path $fixture 'mod'
    & dotnet build (Join-Path $repo 'src/SelectMOD') -c Release --nologo -o $output --artifacts-path (Join-Path $fixture 'artifacts') "-p:GameDataDir=$normal"
    if ($LASTEXITCODE -ne 0) { throw 'Production MOD could not compile against independent fixtures.' }
    $mod = Join-Path $output 'SelectMOD.dll'
    $checker = Join-Path $repo 'tools/SelectMOD.GameCheck'
    $checkOutput = Join-Path $fixture 'checker'
    & dotnet build $checker -c Release --nologo -o $checkOutput
    if ($LASTEXITCODE -ne 0) { throw 'Compatibility check tool did not compile.' }
    $checkDll = Join-Path $checkOutput 'SelectMOD.GameCheck.dll'
    foreach ($case in @(@{ Directory = $normal; Expected = 'GAME_CONTRACTS_PASSED'; Exit = 0 },
        @{ Directory = $hashOnly; Expected = 'GAME_CONTRACTS_PASSED'; Exit = 0 },
        @{ Directory = $api; Expected = 'AllBossEncounters'; Exit = 1 },
        @{ Directory = $route; Expected = 'no longer calls RunManager.SetUpNewMultiplayer'; Exit = 1 })) {
        $log = @(& dotnet $checkDll $case.Directory $mod)
        if ($LASTEXITCODE -ne $case.Exit -or (($log -join "`n") -notmatch $case.Expected)) {
            throw "Unexpected compatibility result for $($case.Directory): $log"
        }
    }
    $probeDir = Join-Path $fixture 'startup-probe'
    New-Item -ItemType Directory -Path $probeDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $probeDir 'Probe.csproj'),
        '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net9.0</TargetFramework><ImplicitUsings>enable</ImplicitUsings></PropertyGroup></Project>')
    [IO.File]::WriteAllText((Join-Path $probeDir 'Program.cs'), @'
using System.Reflection;
using System.Runtime.Loader;

var gameDirectory = args[0];
var context = AssemblyLoadContext.Default;
context.Resolving += (_, name) =>
{
    var path = Path.Combine(gameDirectory, name.Name + ".dll");
    return File.Exists(path) ? context.LoadFromAssemblyPath(path) : null;
};
var config = args[2];
Environment.SetEnvironmentVariable("SELECTMOD_CONFIG_DIR", config);
Directory.CreateDirectory(config);
File.WriteAllText(Path.Combine(config, "config.json"), "user preferences");
var mod = context.LoadFromAssemblyPath(args[1]);
var entry = mod.GetType("SelectMOD.ModEntry", throwOnError: true);
try
{
    entry.GetMethod("Initialize").Invoke(null, null);
    throw new Exception("An incompatible fixture initialized");
}
catch (TargetInvocationException e) when (e.InnerException is InvalidOperationException) { }
var harmony = context.LoadFromAssemblyPath(Path.Combine(gameDirectory, "0Harmony.dll")).GetType("HarmonyLib.Harmony");
var patched = (IEnumerable<MethodBase>)harmony.GetMethod("GetAllPatchedMethods").Invoke(null, null);
if ((bool)entry.GetProperty("IsActive").GetValue(null) || patched.Any() ||
    !File.ReadAllText(Path.Combine(config, "selectmod.log")).Contains("COMPATIBILITY_FAILED") ||
    File.ReadAllText(Path.Combine(config, "config.json")) != "user preferences" ||
    Directory.GetFiles(config).Length != 2)
    throw new Exception("Failed startup installed patches, changed preferences or omitted diagnostics");
'@)
    $probeOutput = Join-Path $fixture 'probe-output'
    & dotnet build $probeDir -c Release --nologo -o $probeOutput
    if ($LASTEXITCODE -ne 0) { throw 'Startup fixture harness did not compile.' }
    foreach ($candidate in @($api, $route)) {
        & dotnet (Join-Path $probeOutput 'Probe.dll') $candidate $mod (Join-Path $candidate 'config')
        if ($LASTEXITCODE -ne 0) { throw 'Incompatible fixture mutated startup state.' }
    }
    Write-Host 'PASS: one MOD binary accepts a changed game hash and rejects a changed API or multiplayer call route before patching or changing preferences.'
} finally {
    Pop-Location
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
