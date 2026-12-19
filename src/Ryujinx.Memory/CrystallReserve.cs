using System;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;

namespace Ryujinx.Memory
{
    /// <summary>
    /// Crystall NX inside Crystall: the app has a small address space (no Extended Virtual Addressing), and
    /// Crystall's own libraries and launcher fill the room the standalone app has for the guest RAM (4 GB)
    /// and the page table (1 GB). Crystall reserves that room right at launch (CRYSTALLNX_RESERVE =
    /// "address:size", hex, no access) and the large allocations here are placed inside it.
    /// Crystall takes it back (unmaps it and removes the variable) when Minecraft Java or the PC engine starts.
    /// </summary>
    static class CrystallReserve
    {
        private const ulong MinimumSize = 512UL * 1024 * 1024;
        private const string Name = "CRYSTALLNX_RESERVE";

        private const int PROT_NONE = 0;
        private const int MAP_PRIVATE = 0x0002;
        private const int MAP_FIXED = 0x0010;
        private const int MAP_NORESERVE = 0x0040;
        private const int MAP_ANON = 0x1000;

        private static readonly object _lock = new();
        private static readonly Dictionary<ulong, ulong> _used = new();
        private static ulong _next;

        [DllImport("libc", EntryPoint = "getenv")]
        private static extern nint GetEnv(string name);

        [DllImport("libc", EntryPoint = "mmap", SetLastError = true)]
        private static extern nint Mmap(nint address, ulong length, int prot, int flags, int fd, long offset);

        private static bool TryRead(out ulong address, out ulong size)
        {
            address = 0;
            size = 0;
            if (!OperatingSystem.IsIOS())
            {
                return false;
            }

            string value = Marshal.PtrToStringUTF8(GetEnv(Name));
            if (string.IsNullOrEmpty(value))
            {
                return false;
            }

            string[] parts = value.Split(':');
            return parts.Length == 2 &&
                ulong.TryParse(parts[0], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out address) &&
                ulong.TryParse(parts[1], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out size) &&
                address != 0 && size != 0;
        }

        /// <summary>
        /// Places an allocation of the given size and protection inside the reserved room. Zero if there is
        /// no room left there (the caller then maps it anywhere, as usual).
        /// </summary>
        public static nint TryTake(ulong size, int prot)
        {
            if (size < MinimumSize)
            {
                return nint.Zero;
            }

            lock (_lock)
            {
                if (!TryRead(out ulong address, out ulong reserved))
                {
                    _used.Clear();
                    _next = 0;
                    return nint.Zero;
                }

                if (_used.Count == 0)
                {
                    _next = 0;
                }

                ulong pageSize = (ulong)Environment.SystemPageSize;
                ulong length = (size + pageSize - 1) & ~(pageSize - 1);
                if (_next + length > reserved)
                {
                    return nint.Zero;
                }

                ulong at = address + _next;
                int flags = MAP_PRIVATE | MAP_ANON | MAP_FIXED | (prot == PROT_NONE ? MAP_NORESERVE : 0);
                nint ptr = Mmap((nint)at, length, prot, flags, -1, 0);
                if (ptr != (nint)at)
                {
                    return nint.Zero;
                }

                _used[at] = length;
                _next += length;
                Console.WriteLine($"Crystall NX: {length / (1024 * 1024)} MB placed in the room Crystall reserved at launch");
                return ptr;
            }
        }

        /// <summary>
        /// Gives an allocation placed by TryTake back to the reserved room (kept reserved, no access).
        /// </summary>
        public static bool TryGiveBack(nint ptr)
        {
            lock (_lock)
            {
                if (!_used.Remove((ulong)ptr, out ulong length))
                {
                    return false;
                }

                if (TryRead(out _, out _))
                {
                    Mmap(ptr, length, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_FIXED | MAP_NORESERVE, -1, 0);
                    return true;
                }

                return false; // Crystall took the room back: unmap it as usual
            }
        }

        /// <summary>The size of the reserved room, 0 if there is none.</summary>
        public static ulong Size => TryRead(out _, out ulong size) ? size : 0;
    }
}
