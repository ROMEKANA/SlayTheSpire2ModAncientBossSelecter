using System.Buffers.Binary;
using System.Reflection;
using System.Reflection.Emit;

namespace SelectMOD;

internal static class ManagedIl
{
    internal readonly record struct Instruction(OpCode Code, int Operand);
    private static readonly Dictionary<ushort, OpCode> Codes = typeof(OpCodes)
        .GetFields(BindingFlags.Public | BindingFlags.Static)
        .Where(field => field.FieldType == typeof(OpCode))
        .Select(field => (OpCode)field.GetValue(null)!)
        .ToDictionary(code => unchecked((ushort)code.Value));

    internal static IEnumerable<Instruction> Read(MethodBase method)
    {
        var bytes = method.GetMethodBody()?.GetILAsByteArray();
        if (bytes == null) yield break;
        var offset = 0;
        while (offset < bytes.Length)
        {
            ushort value = bytes[offset++];
            if (value == 0xfe) value = (ushort)(0xfe00 | bytes[offset++]);
            var code = Codes[value];
            var size = code.OperandType switch
            {
                OperandType.InlineNone => 0,
                OperandType.ShortInlineBrTarget or OperandType.ShortInlineI or OperandType.ShortInlineVar => 1,
                OperandType.InlineVar => 2,
                OperandType.InlineI8 or OperandType.InlineR => 8,
                OperandType.InlineSwitch => checked(4 + 4 * ReadInt32(bytes, offset)),
                _ => 4
            };
            int operand = size == 4 ? ReadInt32(bytes, offset) : 0;
            yield return new Instruction(code, operand);
            offset = checked(offset + size);
        }
        if (offset != bytes.Length) throw new BadImageFormatException("Truncated IL in " + method.Name);
    }

    internal static MemberInfo Resolve(MethodBase method, int token) =>
        method.Module.ResolveMember(token, method.DeclaringType?.GetGenericArguments(),
            method.IsGenericMethod ? method.GetGenericArguments() : null)
        ?? throw new MissingMemberException($"Cannot resolve metadata token 0x{token:x8}");

    private static int ReadInt32(byte[] bytes, int offset) =>
        BinaryPrimitives.ReadInt32LittleEndian(bytes.AsSpan(offset));
}
