using System;
using System.Globalization;
using System.Runtime.InteropServices;

namespace Ryujinx.Memory
{
    /// <summary>
    /// Crystall NX inside Crystall: the app has a small address space (no Extended Virtual Addressing), and
    /// Crystall's own libraries and the launcher fill the part where the standalone app has room for the
    /// game's 1 GB page table. Crystall reserves that much right at launch (CRYSTALLNX_PT_RESERVE =
    /// "address:size", hex, no access) and the first large no-access reservation takes it over.
    /// </summary>
    static class CrystallReserve
    {
        private const ulong MinimumSize = 512UL * 1024 * 1024;
        private const string Name = "CRYSTALLNX_PT_RESERVE";

        private static readonly object _lock = new();

        [DllImport("libc", EntryPoint = "getenv")]
        private static extern nint GetEnv(string name);

        [DllImport("libc", EntryPoint = "unsetenv")]
        private static extern int UnsetEnv(string name);

        [DllImport("libc", EntryPoint = "munmap", SetLastError = true)]
        private static extern int Munmap(nint address, ulong length);

        public static nint TryTake(ulong size)
        {
            if (!OperatingSystem.IsIOS() || size < MinimumSize)
            {
                return nint.Zero;
            }

            lock (_lock)
            {
                // Read it from the C environment each time: Crystall gives it back (and removes it) when
                // Minecraft Java or the PC game engine starts
                string value = Marshal.PtrToStringUTF8(GetEnv(Name));
                if (string.IsNullOrEmpty(value))
                {
                    return nint.Zero;
                }

                string[] parts = value.Split(':');
                if (parts.Length != 2 ||
                    !ulong.TryParse(parts[0], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out ulong address) ||
                    !ulong.TryParse(parts[1], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out ulong reserved) ||
                    address == 0 || reserved < size)
                {
                    return nint.Zero;
                }

                // It is ours now: Crystall must not give it back any more
                UnsetEnv(Name);

                ulong pageSize = (ulong)Environment.SystemPageSize;
                ulong used = (size + pageSize - 1) & ~(pageSize - 1);
                if (reserved > used)
                {
                    Munmap((nint)(address + used), reserved - used);
                }

                Console.WriteLine($"Crystall NX: using the {used / (1024 * 1024)} MB Crystall reserved at launch");
                return (nint)address;
            }
        }
    }
}
