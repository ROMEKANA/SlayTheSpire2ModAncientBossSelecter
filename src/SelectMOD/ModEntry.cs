using System.Runtime.CompilerServices;
using Environment = System.Environment;
using System.Text.Json;
using Godot;
using HarmonyLib;
using MegaCrit.Sts2.Core.Modding;

namespace SelectMOD;

[ModInitializer(nameof(Initialize))]
public static class ModEntry
{
    public const string Owner = "ROMEKANA.SelectMOD";
    private static SelectFeature enabled;
    public static bool IsActive => Has(SelectFeature.Core);
    internal static bool Has(SelectFeature feature) => (enabled & feature) == feature;
    internal static bool OwnsPatch(string owner) => owner == Owner || owner.StartsWith(Owner + ".", StringComparison.Ordinal);
    public static string ConfigDirectory
    {
        get
        {
            var configured = Environment.GetEnvironmentVariable("SELECTMOD_CONFIG_DIR");
            if (!string.IsNullOrWhiteSpace(configured)) return Path.GetFullPath(configured);
            var pathFile = Path.Combine(Path.GetDirectoryName(typeof(ModEntry).Assembly.Location)!, "SelectMOD.paths.txt");
            return File.Exists(pathFile) ? Path.GetFullPath(File.ReadAllText(pathFile).Trim())
                : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SelectMOD");
        }
    }

    public static void Initialize() => InitializeFeatures(presentation: true);

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static void InitializeFeatures(bool presentation)
    {
        if (IsActive) return;
        try
        {
            // Delay game/model discovery until the loader has registered this assembly.
            enabled = GameCompatibility.Evaluate(offline: false, LogCompatibility, Activate, presentation);
            var version = typeof(ModEntry).Assembly.GetName().Version?.ToString(3);
            LogCompatibility($"INITIALIZED version={version} features={enabled}");
        }
        catch (Exception e)
        {
            ResetPatches();
            enabled = SelectFeature.None;
            LogCompatibility("INITIALIZATION_FAILED " + e.Message);
            throw;
        }
    }

    private static void Activate(GameCompatibility.Feature feature)
    {
        var harmony = new Harmony(Owner + "." + feature.Id);
        try
        {
            foreach (var patch in feature.Patches) harmony.CreateClassProcessor(patch).Patch();
            if (feature.Id == SelectFeature.Panel) EncounterSelectionPanel.Install();
            if (feature.Id == SelectFeature.Icons) AscensionIcon.Install(harmony);
        }
        catch
        {
            if (feature.Id == SelectFeature.Panel) EncounterSelectionPanel.Uninstall();
            RemovePatches(harmony);
            throw;
        }
    }

    private static void ResetPatches()
    {
        if (Has(SelectFeature.Panel)) EncounterSelectionPanel.Uninstall();
        var owners = Harmony.GetAllPatchedMethods().SelectMany(method => Harmony.GetPatchInfo(method)?.Owners.AsEnumerable() ?? Enumerable.Empty<string>())
            .Where(OwnsPatch).Distinct().ToArray();
        foreach (var owner in owners) RemovePatches(new Harmony(owner));
    }

    private static void RemovePatches(Harmony harmony)
    {
        foreach (var method in Harmony.GetAllPatchedMethods().ToArray())
            if (Harmony.GetPatchInfo(method)?.Owners.Contains(harmony.Id) == true)
                harmony.Unpatch(method, HarmonyPatchType.All, harmony.Id);
    }

    private static void LogCompatibility(string message)
    {
        try { WriteLog(message); }
        catch (Exception logError) { Console.Error.WriteLine("SelectMOD log failed: " + logError.Message); }
        if (message.StartsWith("COMPATIBILITY_FAILED", StringComparison.Ordinal) ||
            message.StartsWith("INITIALIZATION_FAILED", StringComparison.Ordinal))
            Console.Error.WriteLine("SelectMOD " + message);
    }

    public static int ReadNextValue()
    {
        using var json = JsonDocument.Parse(File.ReadAllText(Path.Combine(ConfigDirectory, "config.json")));
        var value = json.RootElement.GetProperty("ProbeValue").GetInt32();
        new ProbeSettings(ProbeSettings.CurrentSchema, value).Validate();
        return value;
    }

    public static bool ReadSelectionDialog()
    {
        // Workshop subscribers have no installer-generated config; keep the panel available.
        var path = Path.Combine(ConfigDirectory, "config.json");
        if (!File.Exists(path)) return true;
        using var json = JsonDocument.Parse(File.ReadAllText(path));
        return !json.RootElement.TryGetProperty("SelectionDialog", out var field) || field.GetBoolean();
    }

    public static void WriteLog(string message)
    {
        Directory.CreateDirectory(ConfigDirectory);
        var path = Path.Combine(ConfigDirectory, "selectmod.log");
        if (File.Exists(path) && new FileInfo(path).Length > 256 * 1024)
            File.Move(path, path + ".previous", overwrite: true);
        File.AppendAllText(path, $"{DateTime.UtcNow:O} {message}{Environment.NewLine}");
    }

    public static void Reject(string message)
    {
        WriteLog("START_BLOCKED " + message);
        GD.PushWarning(message);
        if (Engine.GetMainLoop() is SceneTree tree)
        {
            var dialog = new AcceptDialog { Title = "SelectMOD", DialogText = message };
            tree.Root.AddChild(dialog);
            dialog.Confirmed += dialog.QueueFree;
            dialog.CloseRequested += dialog.QueueFree;
            dialog.PopupCentered();
        }
    }
}
