using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace AiGym;

internal sealed record GraphicsAdapter(string Name, uint Vendor, ulong DedicatedBytes)
{
    public bool Nvidia => Vendor == 0x10de;
}

internal sealed record LlamaDevice(string Id, string Name, double TotalMiB, double FreeMiB);

internal static partial class GraphicsAdapters
{
    public static bool VulkanAvailable =>
        File.Exists(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "vulkan-1.dll"));

    public static GraphicsAdapter[] Detect()
    {
        if (!OperatingSystem.IsWindows()) return [];
        var iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
        if (CreateDXGIFactory1(in iid, out nint factory) < 0) return [];
        var adapters = new List<GraphicsAdapter>();
        try
        {
            // IDXGIFactory1::EnumAdapters1 and IDXGIAdapter1::GetDesc1, including inherited COM methods.
            var enumerate = Method<EnumAdapters1>(factory, 12);
            for (uint index = 0; index < 32 && enumerate(factory, index, out nint adapter) >= 0; index++)
            {
                try
                {
                    if (Method<GetDesc1>(adapter, 10)(adapter, out var desc) >= 0 &&
                        (desc.Flags & 3) == 0 && desc.VendorId != 0 && !string.IsNullOrWhiteSpace(desc.Description))
                        adapters.Add(new(desc.Description.Trim(), desc.VendorId, desc.DedicatedVideoMemory.ToUInt64()));
                }
                finally { Marshal.Release(adapter); }
            }
        }
        finally { Marshal.Release(factory); }
        return adapters.OrderByDescending(a => a.DedicatedBytes).ToArray();
    }

    public static string? Recommend(GraphicsAdapter? adapter, Version? nvidiaDriver, bool vulkan, string? preference = null)
    {
        if (adapter == null) return null;
        if (vulkan && preference == ManagedLlamaRuntime.Vulkan) return ManagedLlamaRuntime.Vulkan;
        if (adapter.Nvidia)
        {
            // CUDA 12.4 predates Blackwell support. Vulkan remains available for driver/backend mismatches.
            bool olderCuda = nvidiaDriver?.Major >= 528 && !Blackwell().IsMatch(adapter.Name);
            if (olderCuda && preference == ManagedLlamaRuntime.Cuda12) return ManagedLlamaRuntime.Cuda12;
            if (nvidiaDriver?.Major >= 580) return ManagedLlamaRuntime.Cuda13;
            if (olderCuda) return ManagedLlamaRuntime.Cuda12;
        }
        return vulkan ? ManagedLlamaRuntime.Vulkan : null;
    }

    static string Key(string name) => string.Concat(name.Replace("(R)", "", StringComparison.OrdinalIgnoreCase)
        .Replace("(TM)", "", StringComparison.OrdinalIgnoreCase).Where(char.IsLetterOrDigit)).ToUpperInvariant();

    public static string? MatchName(string name, IEnumerable<string> names)
    {
        string key = Key(name);
        var matches = names.Where(candidate => Key(candidate) == key).Take(2).ToArray();
        return matches.Length == 1 ? matches[0] : null;
    }

    public static Version? WindowsDriverVersion(GraphicsAdapter adapter)
    {
        if (!OperatingSystem.IsWindows()) return null;
        try
        {
            using var graphicsClass = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}");
            if (graphicsClass == null) return null;
            foreach (var subKey in graphicsClass.GetSubKeyNames())
            {
                if (subKey.Length != 4 || !subKey.All(char.IsAsciiDigit)) continue;
                using var driver = graphicsClass.OpenSubKey(subKey);
                if (driver?.GetValue("DriverDesc") is string name && Key(name) == Key(adapter.Name) &&
                    Version.TryParse(driver.GetValue("DriverVersion") as string, out var version)) return version;
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException) { }
        return null;
    }

    public static LlamaDevice[] ParseLlamaDevices(string output) => DeviceLine().Matches(output)
        .Select(match => new LlamaDevice(match.Groups["id"].Value, match.Groups["name"].Value.Trim(),
            double.Parse(match.Groups["total"].Value, CultureInfo.InvariantCulture),
            double.Parse(match.Groups["free"].Value, CultureInfo.InvariantCulture)))
        .ToArray();

    public static LlamaDevice? SelectDevice(LlamaDevice[] devices, GraphicsAdapter? adapter, string? backend)
    {
        var candidates = devices.Where(device => backend switch
        {
            ManagedLlamaRuntime.Vulkan => device.Id.StartsWith("Vulkan", StringComparison.Ordinal),
            ManagedLlamaRuntime.Cuda13 or ManagedLlamaRuntime.Cuda12 => device.Id.StartsWith("CUDA", StringComparison.Ordinal),
            _ => true
        }).ToArray();
        if (adapter == null) return candidates.OrderByDescending(device => device.TotalMiB).FirstOrDefault();
        string? match = MatchName(adapter.Name, candidates.Select(device => device.Name));
        return match == null ? null : candidates.First(device => device.Name == match);
    }

    public static GpuSample? ReportedBudget(LlamaDevice device)
    {
        // Drivers without VK_EXT_memory_budget report heap size as both total and free.
        if (device.TotalMiB <= 0 || device.FreeMiB < 0 || device.FreeMiB >= device.TotalMiB) return null;
        return new(DateTimeOffset.UtcNow, [new(device.Id, device.Name, null, device.TotalMiB,
            null, device.FreeMiB)], [], null, null, MatchedServingDevice: true);
    }

    static T Method<T>(nint obj, int index) where T : Delegate =>
        Marshal.GetDelegateForFunctionPointer<T>(Marshal.ReadIntPtr(Marshal.ReadIntPtr(obj), index * IntPtr.Size));

    [DllImport("dxgi.dll", ExactSpelling = true)]
    static extern int CreateDXGIFactory1(in Guid riid, out nint factory);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int EnumAdapters1(nint instance, uint index, out nint adapter);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetDesc1(nint instance, out AdapterDescription description);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct AdapterDescription
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        public uint LuidLow;
        public int LuidHigh;
        public uint Flags;
    }

    [GeneratedRegex(@"\b(?:RTX\s+50\d\d|RTX\s+PRO\s+\d+.*Blackwell)\b", RegexOptions.IgnoreCase)]
    private static partial Regex Blackwell();

    [GeneratedRegex(@"^\s*(?<id>(?:CUDA|Vulkan|ROCm|HIP|SYCL|OpenCL|MUSA)\d+)\s*:\s*(?<name>.+?)\s*\((?<total>\d+)\s+MiB,\s*(?<free>\d+)\s+MiB free\)\s*$", RegexOptions.Multiline)]
    private static partial Regex DeviceLine();
}
