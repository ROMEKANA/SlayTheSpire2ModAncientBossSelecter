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
    $ascension = Join-Path $fixture 'ascension'
    $core = Join-Path $fixture 'core'
    foreach ($case in @(@{ Directory = $normal; Change = '' },
        @{ Directory = $api; Change = 'CHANGED_GAME_API' }, @{ Directory = $route; Change = 'CHANGED_GAME_ROUTE' },
        @{ Directory = $ascension; Change = 'CHANGED_ASCENSION' }, @{ Directory = $core; Change = 'CHANGED_CORE' })) {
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
        @{ Directory = $api; Expected = 'feature=Encounters:.*AllBossEncounters'; Exit = 0 },
        @{ Directory = $route; Expected = 'feature=Multiplayer:.*no longer calls RunManager.SetUpNewMultiplayer'; Exit = 0 },
        @{ Directory = $ascension; Expected = 'feature=Ascension:.*Scarcity cache odds'; Exit = 0 },
        @{ Directory = $core; Expected = 'feature=Core:.*Neow.GenerateInitialOptions'; Exit = 1 })) {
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
var prefs = Path.Combine(config, "config.json");
const string original = """{"ProbeValue":42,"SelectionDialog":true,"Sentinel":"keep"}""";
File.WriteAllText(prefs, original);
var mod = context.LoadFromAssemblyPath(args[1]);
var entry = mod.GetType("SelectMOD.ModEntry", throwOnError: true);
var initialize = entry.GetMethod("InitializeFeatures", BindingFlags.Static | BindingFlags.NonPublic);
var active = args[3] != "Core";
try
{
    initialize.Invoke(null, [false]); // Gameplay startup uses the production code; the fixture has no Godot scene tree.
    if (!active) throw new Exception("A core contract failure initialized");
}
catch (TargetInvocationException e) when (!active && e.InnerException is InvalidOperationException) { }
var harmony = context.LoadFromAssemblyPath(Path.Combine(gameDirectory, "0Harmony.dll")).GetType("HarmonyLib.Harmony");
var patched = (IEnumerable<MethodBase>)harmony.GetMethod("GetAllPatchedMethods").Invoke(null, null);
var originals = patched.ToArray();
var log = File.ReadAllText(Path.Combine(config, "selectmod.log"));
bool Enabled(string feature) => log.Contains("FEATURE_ENABLED feature=" + feature + Environment.NewLine);
if ((bool)entry.GetProperty("IsActive").GetValue(null) != active ||
    File.ReadAllText(prefs) != original || Directory.GetFiles(config).Length != 2)
    throw new Exception("Startup status or preferences changed unexpectedly");
if (args[3] != "None" && !log.Contains("COMPATIBILITY_FAILED feature=" + args[3]))
    throw new Exception("The failed feature was not logged");
if (!active)
{
    if (originals.Length != 0) throw new Exception("A core contract failure installed patches");
    return;
}
if (!Enabled("Solo") || Enabled("Encounters") != (args[3] != "Encounters") ||
    Enabled("Ascension") != (args[3] != "Ascension") || Enabled("Multiplayer") != (args[3] == "None"))
    throw new Exception("The wrong features were enabled");
bool Patched(string method) => originals.Any(original => original.Name == method);
if (!Patched("StartNewSingleplayerRun") || Patched("GenerateRooms") != Enabled("Encounters") ||
    Patched("HasLevel") != Enabled("Ascension") || Patched("HandleLobbyBeginRunMessage") != Enabled("Multiplayer"))
    throw new Exception("Partial startup left the wrong Harmony patches");

var game = context.LoadFromAssemblyPath(Path.Combine(gameDirectory, "sts2.dll"));
var nGame = game.GetType("MegaCrit.Sts2.Core.Nodes.NGame");
var model = game.GetType("MegaCrit.Sts2.Core.Models.ModifierModel");
var act = game.GetType("MegaCrit.Sts2.Core.Models.ActModel");
var player = Activator.CreateInstance(game.GetType("MegaCrit.Sts2.Core.Entities.Players.Player"));
var mode = Enum.Parse(game.GetType("MegaCrit.Sts2.Core.Runs.GameMode"), "Standard");
File.WriteAllText(Path.Combine(config, "ascension-mask.txt"), "1");
var task = (Task)nGame.GetMethod("StartNewSingleplayerRun").Invoke(Activator.CreateInstance(nGame),
    [player, true, Array.CreateInstance(act, 0), Array.CreateInstance(model, 0), "seed", mode, false, 5, null]);
task.GetAwaiter().GetResult();
var state = task.GetType().GetProperty("Result").GetValue(task);
var models = (System.Collections.IEnumerable)state.GetType().GetProperty("Modifiers").GetValue(state);
if (models.Cast<object>().Any(model => model.GetType().Name == "SelectAscensionSettings") != Enabled("Ascension"))
    throw new Exception("Solo start applied the wrong ascension settings");

if (!Enabled("Multiplayer"))
{
    var lobby = Activator.CreateInstance(game.GetType("MegaCrit.Sts2.Core.Multiplayer.Game.Lobby.StartRunLobby"));
    var players = Activator.CreateInstance(typeof(List<>).MakeGenericType(player.GetType()));
    var carrier = Activator.CreateInstance(mod.GetType("SelectMOD.SelectLobbySettings"));
    var selected = Array.CreateInstance(model, 1);
    selected.SetValue(carrier, 0);
    var multiplayer = nGame.GetMethod("StartNewMultiplayerRun");
    var instance = Activator.CreateInstance(nGame);
    try
    {
        multiplayer.Invoke(instance, [players, lobby, true, Array.CreateInstance(act, 0), selected, "seed", 0, null]);
        throw new Exception("A network marker survived disabled multiplayer admission");
    }
    catch (TargetInvocationException e) when (e.InnerException is InvalidOperationException) { }
    if ((int)nGame.GetField("Calls").GetValue(instance) != 0)
        throw new Exception("Disabled multiplayer admission entered the original start method");
    var native = (Task)multiplayer.Invoke(instance,
        [players, lobby, true, Array.CreateInstance(act, 0), Array.CreateInstance(model, 0), "seed", 0, null]);
    native.GetAwaiter().GetResult();
}
if (args[3] is "Encounters" or "Ascension")
{
    var run = game.GetType("MegaCrit.Sts2.Core.Saves.SerializableRun");
    var saved = Activator.CreateInstance(run);
    var fixtureModifier = Activator.CreateInstance(game.GetType("MegaCrit.Sts2.Core.Saves.SerializedModifier"));
    var disabled = mod.GetType(args[3] == "Encounters" ? "SelectMOD.SelectEncounterSettings" : "SelectMOD.SelectAscensionSettings");
    var db = game.GetType("MegaCrit.Sts2.Core.Models.ModelDb");
    fixtureModifier.GetType().GetProperty("Id").SetValue(fixtureModifier, db.GetMethod("GetId").MakeGenericMethod(disabled).Invoke(null, null));
    fixtureModifier.GetType().GetProperty("Value").SetValue(fixtureModifier, Activator.CreateInstance(disabled));
    ((System.Collections.IList)run.GetProperty("Modifiers").GetValue(saved)).Add(fixtureModifier);
    try
    {
        state.GetType().GetMethod("FromSerializable").Invoke(null, [saved]);
        throw new Exception("Save requiring disabled feature entered the game loader");
    }
    catch (TargetInvocationException e) when (e.InnerException is InvalidOperationException) { }
    if ((int)state.GetType().GetField("Restores").GetValue(null) != 0)
        throw new Exception("A save requiring a disabled feature was restored");
}

'@)
    $probeOutput = Join-Path $fixture 'probe-output'
    & dotnet build $probeDir -c Release --nologo -o $probeOutput
    if ($LASTEXITCODE -ne 0) { throw 'Startup fixture harness did not compile.' }
    foreach ($case in @(@{ Directory = $hashOnly; Disabled = 'None' },
        @{ Directory = $api; Disabled = 'Encounters' }, @{ Directory = $route; Disabled = 'Multiplayer' },
        @{ Directory = $ascension; Disabled = 'Ascension' }, @{ Directory = $core; Disabled = 'Core' })) {
        & dotnet (Join-Path $probeOutput 'Probe.dll') $case.Directory $mod (Join-Path $case.Directory 'config') $case.Disabled
        if ($LASTEXITCODE -ne 0) { throw "Unexpected startup behavior for $($case.Disabled)." }
    }
    Write-Host 'PASS: same MOD binary keeps compatible features, leaves native starts alone and blocks saves/packets that require disabled functionality.'
} finally {
    Pop-Location
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
