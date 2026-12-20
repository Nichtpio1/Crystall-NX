using System;
using System.Runtime.InteropServices;
using System.Diagnostics;
using Ryujinx.Common.Logging;
using static Ryujinx.Memory.MemoryManagerUnixHelper;
using System.Runtime.Versioning;

namespace Ryujinx.Memory
{
    /// <summary>
    /// Class for JIT memory allocation on iOS.
    /// Intended to allocate memory with both r/x and r/w permissions,
    /// as a workaround for stricter W^X (Write XOR Execute) enforcement introduced in iOS 26.
    /// 
    /// Specifically targets iOS 26, where the traditional method of reprotecting
    /// memory from writable to executable (RX) no longer works for JIT code.
    /// </summary>
    ///     
    [SupportedOSPlatform("macos")]
    [SupportedOSPlatform("ios")]
    public class DualMappedJitAllocator : IDisposable
    {

        public nint RwPtr { get; private set; }
        public nint RxPtr { get; private set; }
        public ulong Size { get; private set; }

        [DllImport("BreakpointJIT.framework/BreakpointJIT", EntryPoint = "BreakGetJITMapping")]
        public static extern unsafe byte* BreakGetJITMappingPub(byte* addr, nuint bytes);

        [DllImport("BreakpointJIT.framework/BreakpointJIT", EntryPoint = "BreakMarkJITMapping")]
        public static extern unsafe byte* BreakMarkJITMapping(nuint bytes);

        [DllImport("BreakpointJIT.framework/BreakpointJIT", EntryPoint = "BreakJITDetach")]
        public static extern unsafe void BreakJITDetach();

        static public bool hasTXM => Environment.GetEnvironmentVariable("HAS_TXM") == "1"; 

        static public bool dualMappingEnabled => Environment.GetEnvironmentVariable("DUAL_MAPPED_JIT") == "1"; 

        static private bool usingNewMapping = true;

        public DualMappedJitAllocator(ulong size, nint? mapping = null)
        {
            var stackTrace = new StackTrace(1, false);
            var callingMethod = stackTrace.GetFrame(0)?.GetMethod();

            Logger.Info?.Print(LogClass.Cpu,
                $"Allocating dual-mapped JIT memory of size {size} bytes, called by {callingMethod?.DeclaringType?.FullName}.{callingMethod?.Name} with {hasTXM}, {dualMappingEnabled}");
            Size = size;
            AllocateDualMapping(mapping);
        }

        nint? BreakGetJITMapping(nuint bytes)
        {
            unsafe
            {
                byte* ptr = usingNewMapping ? (byte*)0 : (byte*)BreakMarkJITMapping(bytes);
                Logger.Info?.Print(LogClass.Cpu, $"testing for BreakGetJITMapping, got {(ulong)ptr}");
                if (ptr == null || ptr == (byte*)0 || ptr == (byte*)-1 || ptr == (byte*)14757395257293275360 || ptr == (byte*)1761607904)
                {
                    ptr = BreakGetJITMappingPub(null, bytes);
                    Logger.Info?.Print(LogClass.Cpu, $"testing for BreakGetJITMapping Again, got {(ulong)ptr}");
                    if (ptr == null || ptr == (byte*)0 || ptr == (byte*)-1)
                    {
                        Logger.Info?.Print(LogClass.Cpu, "Failed to get JIT mapping from BreakGetJITMapping.");
                        return null;
                    } else { usingNewMapping = true; }
                }

                return (nint)ptr;
            }
        }

        // StikDebug's prepare_memory_region only reaches addresses below this (9 hex digits)
        private const ulong DebuggerAddressLimit = 0x10_0000_0000UL;

        // Crystall reserves room below 64 GB before it loads the engine (the .NET runtime and the emulator's
        // own reservations take that space later): "address:size", PROT_NONE. Large JIT regions are carved from it.
        private static ulong _poolNext, _poolEnd;
        private static bool _poolRead;
        private static readonly object _poolLock = new();

        [DllImport("libc", EntryPoint = "getenv")]
        private static extern nint PoolGetEnv(string name);

        private static nint MapFromCrystallPool(ulong size)
        {
            lock (_poolLock)
            {
                if (!_poolRead)
                {
                    _poolRead = true;
                    // Through libc: Crystall NX may give the room back (unsetenv) before the first JIT region
                    string pool = Marshal.PtrToStringUTF8(PoolGetEnv("CRYSTALLNX_JIT_POOL"));
                    string[] parts = pool?.Split(':');
                    if (parts?.Length == 2 &&
                        ulong.TryParse(parts[0], System.Globalization.NumberStyles.HexNumber, null, out ulong start) &&
                        ulong.TryParse(parts[1], System.Globalization.NumberStyles.HexNumber, null, out ulong length))
                    {
                        _poolNext = start;
                        _poolEnd = start + length;
                    }
                }
                ulong rounded = (size + 0x3FFFUL) & ~0x3FFFUL;
                if (_poolNext == 0 || _poolNext + rounded > _poolEnd)
                {
                    return MAP_FAILED;
                }
                nint p = Mmap((nint)_poolNext, size, MmapProts.PROT_READ | MmapProts.PROT_EXEC, MmapFlags.MAP_ANONYMOUS | MmapFlags.MAP_PRIVATE | MmapFlags.MAP_FIXED, -1, 0);
                if (p == MAP_FAILED || (ulong)p != _poolNext)
                {
                    return MAP_FAILED;
                }
                _poolNext += rounded;
                return p;
            }
        }

        private static nint MapBelowDebuggerLimit(ulong size)
        {
            if (size >= 0x100_0000UL)
            {
                nint pooled = MapFromCrystallPool(size);
                if (pooled != MAP_FAILED)
                {
                    return pooled;
                }
            }

            // A hint makes mmap search upward from it; whatever lands too high is given back and the next
            // hint tried. With no room below the limit it maps anywhere, as before.
            for (ulong hint = 0x1_0000_0000UL; hint + size <= DebuggerAddressLimit; hint += 0x4000_0000UL)
            {
                nint p = Mmap((nint)hint, size, MmapProts.PROT_READ | MmapProts.PROT_EXEC, MmapFlags.MAP_ANONYMOUS | MmapFlags.MAP_PRIVATE, -1, 0);
                if (p == MAP_FAILED)
                {
                    continue;
                }
                if ((ulong)p >= hint && (ulong)p + size <= DebuggerAddressLimit)
                {
                    return p;
                }
                munmap(p, size);
                if ((ulong)p < hint)
                {
                    // It searched from the bottom and found nothing low enough: no point in higher hints
                    break;
                }
            }

            Logger.Warning?.Print(LogClass.Cpu, $"Crystall NX: no room below 64 GB for {size / (1024 * 1024)} MB of JIT memory");
            return Mmap(0, size, MmapProts.PROT_READ | MmapProts.PROT_EXEC, MmapFlags.MAP_ANONYMOUS | MmapFlags.MAP_PRIVATE, -1, 0);
        }

        private void AllocateDualMapping(nint? mapping = null)
        {
            nint? _mmapPtr = null;

            if (hasTXM)
            {
                if (mapping is not null) 
                {
                    unsafe 
                    {
                        byte* pByte = (byte*)mapping.Value;
                        _mmapPtr = (nint)BreakGetJITMappingPub(pByte, (nuint)Size);
                    }
                }
                else if (Environment.GetEnvironmentVariable("CRYSTALLNX_DATA") != null)
                {
                    // Inside Crystall: map the region here and have the debugger only prepare it, as Crystall
                    // does for Java's code. It has to lie below 64 GB: StikDebug's prepare_memory_region writes
                    // each page's address with 9 hex digits, so above that it prepares the wrong pages and the
                    // game crashes (SIGBUS) at its first code. Crystall's address space is larger than the
                    // standalone app's, where a plain mmap lands low by itself.
                    nint own = MapBelowDebuggerLimit(Size);
                    if (own != MAP_FAILED)
                    {
                        unsafe
                        {
                            byte* prepared = BreakGetJITMappingPub((byte*)own, (nuint)Size);
                            Logger.Info?.Print(LogClass.Cpu, $"Crystall NX: JIT region 0x{own:X} ({Size / (1024 * 1024)} MB) prepared: {(nint)prepared == own}");
                            if ((nint)prepared == own)
                            {
                                _mmapPtr = own;
                            }
                            else
                            {
                                munmap(own, Size);
                            }
                        }
                    }
                }
                else
                {
                    _mmapPtr = BreakGetJITMapping((nuint)Size);
                } 

            }
            else
            {
                _mmapPtr = mapping ?? Mmap(0, Size, MmapProts.PROT_READ | MmapProts.PROT_EXEC, MmapFlags.MAP_ANONYMOUS | MmapFlags.MAP_PRIVATE, -1, 0);
            }

             if (_mmapPtr == null || _mmapPtr == MAP_FAILED)
                throw new Exception("Failed to mmap memory");

            var bufRX = (ulong)_mmapPtr;
            ulong bufRW = 0;
            uint curProt = 0, maxProt = 0;

            int remapResult = vm_remap(mach_task_self(), ref bufRW, Size, 0, VM_FLAGS_ANYWHERE,
                                      mach_task_self(), bufRX, 0, ref curProt, ref maxProt, VM_INHERIT_NONE);
            if (remapResult != KERN_SUCCESS)
                throw new Exception($"Failed to remap RX region: {remapResult}");

            int protectRWResult = vm_protect(mach_task_self(), bufRW, Size, 0, VM_PROT_READ | VM_PROT_WRITE);
            if (protectRWResult != KERN_SUCCESS)
                throw new Exception($"Failed to set RW protection: {protectRWResult}");

            RwPtr = (nint)bufRW;
            RxPtr = (nint)_mmapPtr;
        }

        public void Dispose()
        {
            if (RxPtr != IntPtr.Zero)
            {
                munmap(RxPtr, Size);
                RxPtr = IntPtr.Zero;

                munmap(RwPtr, Size);
                RwPtr = IntPtr.Zero;
            }
        }

        private const int MAP_ANON = 0x1000;
        private const int MAP_PRIVATE = 0x2;

        private const int VM_FLAGS_ANYWHERE = 1 << 0;
        private const int VM_INHERIT_NONE = 2;
        private const int KERN_SUCCESS = 0;
        private const int VM_PROT_READ = 1;
        private const int VM_PROT_WRITE = 2;

        [DllImport("libc")]
        private static extern ulong mach_task_self();

        [DllImport("libc")]
        private static extern int vm_remap(
            ulong target_task,
            ref ulong target_address,
            ulong size,
            ulong mask,
            int anywhere,
            ulong src_task,
            ulong src_address,
            int copy,
            ref uint cur_protection,
            ref uint max_protection,
            int inheritance
        );

        [DllImport("libc")]
        private static extern int vm_protect(
            ulong task,
            ulong address,
            ulong size,
            int set_maximum,
            int new_protection
        );
    }
}
