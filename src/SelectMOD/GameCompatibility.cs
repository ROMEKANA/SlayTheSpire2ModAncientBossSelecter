using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;
using Godot;
using HarmonyLib;
using MegaCrit.Sts2.Core.Entities.Ascension;
using MegaCrit.Sts2.Core.Models;
using MegaCrit.Sts2.Core.Multiplayer.Game.Lobby;
using MegaCrit.Sts2.Core.Multiplayer.Messages.Lobby;
using MegaCrit.Sts2.Core.Odds;
using MegaCrit.Sts2.Core.Runs;

namespace SelectMOD;

[Flags]
internal enum SelectFeature
{
    None = 0,
    Core = 1,
    Encounters = 2,
    Ascension = 4,
    Solo = 8,
    Multiplayer = 16,
    MultiplayerGuard = 32,
    Panel = 64,
    LobbyRefresh = 128,
    Icons = 256,
    AscensionPanel = 512
}

internal static class GameCompatibility
{
    private const BindingFlags Declared = BindingFlags.Public | BindingFlags.NonPublic |
        BindingFlags.Static | BindingFlags.Instance | BindingFlags.DeclaredOnly;

    internal sealed record Feature(SelectFeature Id, Type[] Patches, Type[] Code, Action? Check = null,
        SelectFeature Requires = SelectFeature.Core);

    private static IEnumerable<Feature> Features()
    {
        yield return new(SelectFeature.Core, [typeof(NeowRewardPatch), typeof(SavedSettingsGuard), typeof(EncounterReplayGuard),
            typeof(ProbeLabelPatch)], [typeof(ProbeRules), typeof(ProbeText), typeof(SelectSettingsProbe),
            typeof(SelectEncounterSettings), typeof(SelectAscensionSettings), typeof(SelectLobbySettings)], VerifyCore, SelectFeature.None);
        yield return new(SelectFeature.Encounters, [typeof(EncounterGeneratePatch), typeof(EncounterCleanupPatch)],
            [typeof(EncounterRuntime), typeof(EncounterCatalog), typeof(SoloEncounterSelection)], VerifyEncounters);
        yield return new(SelectFeature.Ascension, [typeof(IndependentLevelPatch), typeof(IndependentRunQueryPatch),
            typeof(AscensionBindingPatch), typeof(AscensionCleanupPatch)], [typeof(AscensionRuntime), typeof(AscensionPreference)], VerifyAscension);
        yield return new(SelectFeature.Solo, [typeof(EncounterStartPatch), typeof(SoloNewGuard), typeof(SoloLoadGuard),
            typeof(AscensionSetupPatch), typeof(AscensionLoadFailurePatch)], [], VerifySolo);
        // Admission is checked even when the rest of the network feature cannot run.
        yield return new(SelectFeature.MultiplayerGuard, [typeof(IncompatibleMultiplayerGuard)], []);
        yield return new(SelectFeature.Multiplayer, [typeof(NewLobbyGuard), typeof(LoadLobbyGuard), typeof(NewMultiplayerGuard),
            typeof(SavedMultiplayerGuard), typeof(MultiplayerStartPatch), typeof(MultiplayerRunCleanupPatch),
            typeof(MultiplayerAscensionSetupPatch), typeof(MultiplayerAscensionLoadPatch), typeof(MultiplayerRejoinGuard),
            typeof(MultiplayerHostInitializePatch), typeof(MultiplayerEditPatch), typeof(StandardLobbyModifierNotificationPatch),
            typeof(MultiplayerJoinPatch), typeof(MultiplayerReceivePatch), typeof(MultiplayerReceiveStartPatch),
            typeof(MultiplayerLobbyCleanupPatch), typeof(MultiplayerAscensionPreviewPatch), typeof(MultiplayerModePatch),
            typeof(MultiplayerReceiveModePatch)], [typeof(MultiplayerSelection), typeof(MultiplayerContract)], VerifyMultiplayer,
            SelectFeature.Core | SelectFeature.Encounters | SelectFeature.Ascension | SelectFeature.MultiplayerGuard);
        yield return new(SelectFeature.Panel, [], [typeof(EncounterSelectionPanel), typeof(PanelPosition)], VerifyLobbyAccess);
        yield return new(SelectFeature.AscensionPanel, [], [typeof(AscensionPanel)], Requires: SelectFeature.Panel | SelectFeature.Ascension);
        yield return new(SelectFeature.LobbyRefresh, [typeof(MultiplayerScreenLifecyclePatch)], [],
            Requires: SelectFeature.Panel);
        yield return new(SelectFeature.Icons, [], [typeof(AscensionIcon)], () => AscensionIcon.Target());
    }

    // The developer tool uses the same decisions without applying Harmony patches or running game methods.
    internal static string Verify(bool offline = false) => Evaluate(offline, Console.WriteLine).ToString();

    internal static SelectFeature Evaluate(bool offline, Action<string> log, Action<Feature>? activate = null,
        bool presentation = true)
    {
        var enabled = SelectFeature.None;
        foreach (var feature in Features())
        {
            var id = feature.Id;
            if (id is SelectFeature.Panel or SelectFeature.AscensionPanel or SelectFeature.LobbyRefresh or SelectFeature.Icons)
            {
                if (!presentation || (enabled & (SelectFeature.Solo | SelectFeature.Multiplayer)) == 0) continue;
            }

            var missing = feature.Requires & ~enabled;
            if (missing != SelectFeature.None || (id == SelectFeature.Solo && !HasMechanics(enabled)))
            {
                log($"FEATURE_DISABLED feature={id}: unavailable dependency ({(missing == SelectFeature.None ? "Encounters/Ascension" : missing.ToString())})");
                continue;
            }

            try
            {
                VerifyReferences(feature.Code.Concat(feature.Patches).SelectMany(WithNestedTypes), offline);
                foreach (var patch in feature.Patches) VerifyPatch(patch);
                feature.Check?.Invoke();
                activate?.Invoke(feature);
            }
            catch (Exception e)
            {
                var reason = $"feature={id}: {e.Message}";
                log("COMPATIBILITY_FAILED " + reason);
                if (id == SelectFeature.Core) throw new InvalidOperationException(reason, e);
                continue;
            }

            enabled |= id;
            log($"FEATURE_ENABLED feature={id}");
        }

        if ((enabled & (SelectFeature.Solo | SelectFeature.Multiplayer)) == 0)
            throw new InvalidOperationException("SelectMOD has no compatible playable mode.");
        return enabled;
    }

    private static bool HasMechanics(SelectFeature enabled) => (enabled & (SelectFeature.Encounters | SelectFeature.Ascension)) != 0;

    private static IEnumerable<Type> WithNestedTypes(Type type) =>
        new[] { type }.Concat(type.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic).SelectMany(WithNestedTypes));

    private static void VerifyReferences(IEnumerable<Type> types, bool offline)
    {
        foreach (var type in types)
        {
            foreach (var method in type.GetMethods(Declared).Cast<MethodBase>().Concat(type.GetConstructors(Declared)))
            {
                foreach (var instruction in ManagedIl.Read(method))
                {
                    if (instruction.Code.OperandType is not (OperandType.InlineMethod or OperandType.InlineField
                        or OperandType.InlineType or OperandType.InlineTok)) continue;
                    try
                    {
                        var member = ManagedIl.Resolve(method, instruction.Operand);
                        if (member is FieldInfo { IsInitOnly: true } field &&
                            field.DeclaringType?.Namespace?.StartsWith("MegaCrit.Sts2.", StringComparison.Ordinal) == true &&
                            (instruction.Code == OpCodes.Stsfld || instruction.Code == OpCodes.Stfld))
                            throw new InvalidOperationException(field.Name + " is now read-only");
                    }
                    // The frozen comparison variant resolves its optional MOD through the game loader.
                    catch (FileNotFoundException e) when (offline && e.FileName?.StartsWith("BaseLib,", StringComparison.Ordinal) == true)
                    {
                    }
                    catch (Exception e)
                    {
                        throw new InvalidOperationException($"API reference in {Describe(method)} changed: {e.Message}", e);
                    }
                }
            }
        }
    }

    private static void VerifyPatch(Type patch)
    {
        var declaration = patch.GetCustomAttribute<HarmonyPatch>()?.info;
        if (declaration?.declaringType != null)
        {
            VerifyTarget(patch, FindDeclaredTarget(patch, declaration));
            return;
        }

        IEnumerable<MethodBase> methods = patch == typeof(ProbeLabelPatch) ? ProbeLabelPatch.TargetMethods() :
            patch == typeof(MultiplayerScreenLifecyclePatch) ? MultiplayerScreenLifecyclePatch.TargetMethods() :
            patch == typeof(NeowRewardPatch) ? [NeowRewardPatch.TargetMethod()] :
            throw new InvalidOperationException("No target resolver for " + patch.Name);
        foreach (var method in methods) VerifyTarget(patch, method);
    }

    private static MethodInfo FindDeclaredTarget(Type patch, HarmonyMethod declaration)
    {
        var type = declaration.declaringType;
        var candidates = type.GetMethods(Declared)
            .Where(method => method.Name == declaration.methodName && (declaration.argumentTypes == null ||
                method.GetParameters().Select(parameter => parameter.ParameterType).SequenceEqual(declaration.argumentTypes)))
            .ToArray();
        if (candidates.Length != 1)
            throw new InvalidOperationException($"Patch {patch.Name}: expected one {type.FullName}.{declaration.methodName} target with the required signature, found {candidates.Length}");
        return candidates[0];
    }

    private static MethodInfo FindDeclaredTarget(Type patch) =>
        FindDeclaredTarget(patch, patch.GetCustomAttribute<HarmonyPatch>()!.info);

    private static void VerifyTarget(Type patch, MethodBase? method)
    {
        if (method is not MethodInfo target || target.ContainsGenericParameters || target.GetMethodBody() == null)
            throw new InvalidOperationException($"Patch {patch.Name}: missing target with a managed method body");

        if (patch == typeof(SavedSettingsGuard) && (!target.IsStatic || target.ReturnType != typeof(RunState)))
            throw new InvalidOperationException($"{Describe(target)} no longer restores a RunState from its static entry point");
        if ((target.DeclaringType == typeof(RunManager) && target.Name is "InitializeShared" or
            nameof(RunManager.GenerateRooms) or nameof(RunManager.CleanUp) or nameof(RunManager.SetUpNewSingleplayer) or
            nameof(RunManager.SetUpNewMultiplayer)) && (target.IsStatic || target.ReturnType != typeof(void)))
            throw new InvalidOperationException($"{Describe(target)} no longer provides its synchronous instance lifecycle hook");

        var parameters = target.GetParameters();
        foreach (var hook in patch.GetMethods(Declared).Where(method => method.Name is "Prefix" or "Postfix" or "Finalizer"))
        {
            foreach (var argument in hook.GetParameters())
            {
                var type = argument.ParameterType;
                if (argument.Name == "__instance")
                {
                    if (!target.IsStatic && type.IsAssignableFrom(target.DeclaringType)) continue;
                }
                else if (argument.Name == "__result")
                {
                    if (type == target.ReturnType || (type.IsByRef && type.GetElementType() == target.ReturnType)) continue;
                }
                else if (argument.Name is { } name && name.StartsWith("__", StringComparison.Ordinal) &&
                    int.TryParse(name.AsSpan(2), out var index))
                {
                    if (index >= 0 && index < parameters.Length && (type == parameters[index].ParameterType ||
                        (type.IsByRef && type.GetElementType() == parameters[index].ParameterType))) continue;
                }
                else continue;

                throw new InvalidOperationException($"Patch {patch.Name}: {Describe(target)} no longer provides {argument.Name} as {type}");
            }
        }
    }

    private static void VerifyLobbyAccess()
    {
        var startLobby = typeof(StartRunLobby);
        foreach (var name in EncounterSelectionPanel.Screens)
        {
            var screen = startLobby.Assembly.GetType(name, throwOnError: true)!;
            var lobby = AccessTools.Property(screen, "Lobby");
            var field = AccessTools.Field(screen, "_lobby");
            if (lobby?.GetMethod is { IsStatic: false } && startLobby.IsAssignableFrom(lobby.PropertyType)) continue;
            if (lobby == null && field is { IsStatic: false } && startLobby.IsAssignableFrom(field.FieldType)) continue;
            throw new InvalidOperationException($"{screen.FullName} no longer supplies the StartRunLobby used by its selection panel");
        }
    }

    private static void VerifyMultiplayerAccess()
    {
        var startLobby = typeof(StartRunLobby);
        Type?[] availableTypes;
        try { availableTypes = startLobby.Assembly.GetTypes(); }
        catch (ReflectionTypeLoadException e) { availableTypes = e.Types; }
        var client = availableTypes.SingleOrDefault(type => type?.Name == "NetClientGameService");
        if (client == null || AccessTools.PropertyGetter(client, "HostNetId") is not { IsStatic: false } hostId ||
            hostId.ReturnType != typeof(ulong))
            throw new InvalidOperationException("NetClientGameService.HostNetId no longer supplies the authoritative ulong host ID");

        var custom = AccessTools.PropertySetter(typeof(RunState), nameof(RunState.IsCustomGame));
        var backingField = AccessTools.DeclaredField(typeof(RunState), "<IsCustomGame>k__BackingField");
        if (custom is not { IsStatic: false } && (backingField is not { IsStatic: false } || backingField.FieldType != typeof(bool)))
            throw new InvalidOperationException("RunState.IsCustomGame no longer supports normal multiplayer run classification");
    }

    private static void VerifySolo() => VerifyRunRoutes(typeof(EncounterStartPatch),
        nameof(RunManager.SetUpNewSingleplayer), nameof(RunManager.SetUpSavedSingleplayer));

    private static void VerifyMultiplayer()
    {
        VerifyRunRoutes(typeof(MultiplayerStartPatch), nameof(RunManager.SetUpNewMultiplayer), nameof(RunManager.SetUpSavedMultiplayer));
        VerifyMultiplayerAccess();
        VerifyLobbyRoutes();
    }

    private static void VerifyRunRoutes(Type startPatch, string start, string load)
    {
        var manager = typeof(RunManager);
        RequireInOrder(FindDeclaredTarget(startPatch), (typeof(RunState), "CreateForNewRun"), (manager, start));

        if (HasCall(Instructions(manager, start), manager, nameof(RunManager.GenerateRooms)))
            RequireInOrder(manager, start, (manager, "InitializeShared"), (manager, "InitializeNewRun"),
                (manager, nameof(RunManager.GenerateRooms)));
        else
        {
            RequireInOrder(manager, start, (manager, "InitializeShared"), (manager, "InitializeNewRun"));
            RequireCalls(manager, "InitializeNewRun", manager, nameof(RunManager.GenerateRooms));
        }
        RequireInOrder(manager, load, (manager, "InitializeShared"), (manager, "InitializeSavedRun"));
    }

    private static void VerifyEncounters()
    {
        var manager = typeof(RunManager);
        RequireInOrder(manager, "InitializeSavedRun", (typeof(ActModel), "ValidateRoomsAfterLoad"), (typeof(ModifierModel), "OnRunLoaded"));
        RequireInOrder(manager, nameof(RunManager.GenerateRooms),
            (typeof(ActModel), "GenerateRooms"), (typeof(ActModel), nameof(ActModel.SetSecondBossEncounter)));
    }

    private static void VerifyCore()
    {
        RequireCalls(typeof(RunState), nameof(RunState.FromSerializable), typeof(ModifierModel), nameof(ModifierModel.FromSerializable));
        if (!Instructions(NeowRewardPatch.TargetMethod()).Any(instruction =>
            (instruction.Code == OpCodes.Call || instruction.Code == OpCodes.Callvirt) &&
            instruction.Member is MethodInfo getter && NeowRewardPatch.IsRunModifiersGetter(getter)))
            throw new InvalidOperationException("Neow.GenerateInitialOptions no longer reads the run's IReadOnlyList<ModifierModel>");
    }

    private static void VerifyLobbyRoutes()
    {
        var lobby = typeof(StartRunLobby);
        var send = Instructions(lobby, "BeginRunForAllPlayers");
        var receive = Instructions(lobby, "HandleLobbyBeginRunMessage");
        if (!send.Any(x => x.Code == OpCodes.Stfld && x.Member is FieldInfo f &&
                f.DeclaringType == typeof(LobbyBeginRunMessage) && f.Name == nameof(LobbyBeginRunMessage.modifiers)) ||
            !receive.Any(x => x.Code == OpCodes.Ldfld && x.Member is FieldInfo f &&
                f.DeclaringType == typeof(LobbyBeginRunMessage) && f.Name == nameof(LobbyBeginRunMessage.modifiers)) ||
            !HasCall(send, typeof(ModifierModel), "ToSerializable") ||
            !HasCall(receive, typeof(ModifierModel), nameof(ModifierModel.FromSerializable)) ||
            !HasCall(receive, lobby, "BeginRunLocally"))
            throw new InvalidOperationException("StartRunLobby no longer sends/restores LobbyBeginRunMessage.modifiers through the normal start route");
    }

    private static void VerifyAscension()
    {
        var manager = typeof(RunManager);
        RequireInOrder(manager, "InitializeNewRun", (typeof(ModifierModel), "OnRunCreated"), (manager, "ApplyAscensionEffects"));
        RequireCalls(manager, "ApplyAscensionEffects", typeof(AscensionManager), "ApplyEffectsTo");
        RequireCalls(manager, "InitializeSavedRun", typeof(ModifierModel), "OnRunLoaded");
        RequireCalls(manager, nameof(RunManager.GenerateRooms), manager, nameof(RunManager.HasAscension));

        var effects = new[] { "None", "SwarmingElites", "WearyTraveler", "Poverty", "TightBelt", "AscendersBane",
            "Inflation", "Scarcity", "ToughEnemies", "DeadlyEnemies", "DoubleBoss" };
        for (var index = 0; index < effects.Length; index++)
            if (Enum.GetName(typeof(AscensionLevel), index) != effects[index])
                throw new InvalidOperationException($"AscensionLevel value {index} must be {effects[index]}");

        RequireInOrder(FindDeclaredTarget(typeof(IndependentRunQueryPatch)), (typeof(AscensionManager), nameof(AscensionManager.HasLevel)));
        RequireCalls(typeof(AscensionManager), "ApplyEffectsTo", typeof(AscensionManager), nameof(AscensionManager.HasLevel));
        var odds = typeof(CardRarityOdds);
        var initializer = odds.TypeInitializer ?? throw new MissingMethodException(odds.FullName, ".cctor");
        var literals = ManagedIl.Read(initializer).Where(instruction => instruction.Code == OpCodes.Ldc_R4)
            .Select(instruction => BitConverter.Int32BitsToSingle(instruction.Operand)).ToArray();
        var storesCache = Instructions(initializer).Any(instruction => instruction.Code == OpCodes.Stsfld &&
            instruction.Member is FieldInfo field && field.DeclaringType == odds && field.Name == nameof(CardRarityOdds.regularCommonOdds));
        if (!storesCache || !literals.Contains(0.6f) || !literals.Contains(0.615f))
            throw new InvalidOperationException("CardRarityOdds initializer no longer uses the supported Scarcity cache odds (0.6/0.615)");
    }

    private static string Describe(MethodBase method) => $"{method.DeclaringType?.FullName}.{method.Name}";

    private static void RequireCalls(Type caller, string method, Type callee, string call) =>
        RequireInOrder(caller, method, (callee, call));

    private static void RequireInOrder(Type caller, string method, params (Type Type, string Name)[] calls) =>
        RequireInOrder(FindMethod(caller, method), calls);

    private static void RequireInOrder(MethodInfo caller, params (Type Type, string Name)[] calls)
    {
        var instructions = Instructions(caller).ToArray();
        var position = 0;
        foreach (var (type, name) in calls)
        {
            var match = Array.FindIndex(instructions, position, instruction => Matches(instruction.Member, type, name));
            if (match < 0)
                throw new InvalidOperationException($"{Describe(caller)} no longer calls {type.Name}.{name} in the required order");
            position = match + 1;
        }
    }

    private static bool HasCall(IEnumerable<(OpCode Code, MemberInfo Member)> instructions, Type type, string name) =>
        instructions.Any(instruction => Matches(instruction.Member, type, name));

    private static bool Matches(MemberInfo member, Type type, string name)
    {
        if (member is not MethodInfo method || method.Name != name || method.DeclaringType != type) return false;
        if ((type == typeof(AscensionManager) && name == nameof(AscensionManager.HasLevel)) ||
            (type == typeof(RunManager) && name == nameof(RunManager.HasAscension)))
            return method.ReturnType == typeof(bool) && method.GetParameters() is [{ ParameterType: var parameter }] &&
                parameter == typeof(AscensionLevel);
        return true;
    }

    private static MethodInfo FindMethod(Type type, string name) =>
        type.GetMethod(name, Declared) ?? throw new MissingMethodException(type.FullName, name);

    private static (OpCode Code, MemberInfo Member)[] Instructions(Type type, string name) =>
        Instructions(FindMethod(type, name)).ToArray();

    private static IEnumerable<(OpCode Code, MemberInfo Member)> Instructions(MethodBase method)
    {
        var machine = method.GetCustomAttribute<StateMachineAttribute>()?.StateMachineType;
        if (machine != null)
            method = machine.GetMethod("MoveNext", Declared) ?? throw new MissingMethodException(machine.FullName, "MoveNext");

        foreach (var instruction in ManagedIl.Read(method))
        {
            if (instruction.Code.OperandType is not (OperandType.InlineMethod or OperandType.InlineField)) continue;
            var member = ManagedIl.Resolve(method, instruction.Operand);
            // Follow compiler-generated delegate bodies used for serialization/restore.
            if ((instruction.Code == OpCodes.Ldftn || instruction.Code == OpCodes.Ldvirtftn) &&
                member is MethodInfo lambda && lambda.Name.StartsWith('<') && lambda.DeclaringType?.Assembly == method.Module.Assembly)
            {
                foreach (var inner in Instructions(lambda)) yield return inner;
            }
            yield return (instruction.Code, member);
        }
    }
}
