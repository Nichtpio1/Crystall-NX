using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;

namespace Ryujinx.Common
{
    /// <summary>
    /// Crystall NX: inside Crystall the emulator's frameworks are in Crystall.app/NXFrameworks
    /// (CRYSTALLNX_FRAMEWORKS). A library asked for by name is looked up in Crystall's own Frameworks folder
    /// and not found, so these load it by its full path.
    /// </summary>
    public static class CrystallLibraries
    {
        public static string[] Folders()
        {
            string crystall = Environment.GetEnvironmentVariable("CRYSTALLNX_FRAMEWORKS");
            string own = Path.Combine(AppContext.BaseDirectory, "Frameworks");
            return string.IsNullOrEmpty(crystall) ? new[] { own } : new[] { crystall, own };
        }

        public static string[] Candidates(string name)
        {
            string[] folders = Folders();
            string[] paths = new string[folders.Length];
            for (int i = 0; i < folders.Length; i++)
            {
                paths[i] = Path.Combine(folders[i], name);
            }
            return paths;
        }

        public static nint Resolve(string name, Assembly assembly, DllImportSearchPath? searchPath)
        {
            foreach (string path in Candidates(name))
            {
                if (File.Exists(path) && NativeLibrary.TryLoad(path, out nint handle))
                {
                    return handle;
                }
            }

            return nint.Zero; // the usual lookup
        }

        public static void Register(Assembly assembly)
        {
            try
            {
                NativeLibrary.SetDllImportResolver(assembly, Resolve);
            }
            catch (InvalidOperationException)
            {
                // That assembly has its own already
            }
        }
    }
}
