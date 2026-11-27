using System.Reflection;
using System.Runtime.Loader;

if (args.Length != 2)
{
    Console.Error.WriteLine("Usage: SelectMOD.GameCheck <game reference directory> <SelectMOD.dll>");
    return 2;
}
try
{
    var context = new GameReferences(Path.GetFullPath(args[0]));
    var mod = context.LoadFromAssemblyPath(Path.GetFullPath(args[1]));
    var check = mod.GetType("SelectMOD.GameCompatibility", throwOnError: true)!
        .GetMethod("Verify", BindingFlags.NonPublic | BindingFlags.Static)!;
    var features = check.Invoke(null, [true]);
    Console.WriteLine($"GAME_CONTRACTS_PASSED (static metadata and call routes) features={features}");
    return 0;
}
catch (Exception e)
{
    Console.WriteLine("GAME_CONTRACTS_FAILED " + (e is TargetInvocationException { InnerException: { } inner } ? inner : e));
    return 1;
}

sealed class GameReferences(string directory) : AssemblyLoadContext
{
    protected override Assembly? Load(AssemblyName name)
    {
        if (name.Name is null || name.Name.StartsWith("System.", StringComparison.Ordinal) ||
            name.Name is "System" or "Microsoft.CSharp" or "netstandard") return null;
        var path = Path.Combine(directory, name.Name + ".dll");
        return File.Exists(path) ? LoadFromAssemblyPath(path) : null;
    }
}
