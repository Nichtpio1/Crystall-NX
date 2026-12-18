using System;
using System.Security.Cryptography;

namespace Ryujinx.Library
{
    // Crystall NX: checks that SHA-256 gives correct results in this build. LibHac verifies game data
    // (FS integrity checks) with SHA256.Create + TransformBlock; if that path is broken on this runtime,
    // every game fails to load with "Hash error!" although the data is fine.
    internal static class CrystallSelfTest
    {
        private const string Expected4000 = "ab571d12466f75ae481bdbbbfec70a0c53bf78e2849862addfa9a049d8f6fbc0";
        private const string Expected1234 = "2322097be7d4b5eda49dc5b03c23902e355d1077ab6accde8351b3b328194452";

        public static bool Sha256Works(out string detail)
        {
            try
            {
                byte[] data = new byte[0x4000];
                for (int i = 0; i < data.Length; i++)
                {
                    data[i] = (byte)((i * 7 + 3) & 0xff);
                }

                string oneShot = Hex(SHA256.HashData(data));
                string incremental = Incremental(data, 0x4000);
                string partial = Incremental(data, 0x1234);
                string reused = IncrementalReused(data);

                bool ok = oneShot == Expected4000 && incremental == Expected4000 &&
                          partial == Expected1234 && reused == Expected1234;

                detail = ok
                    ? "OK"
                    : $"FAILED (oneShot {Ok(oneShot, Expected4000)}, incremental {Ok(incremental, Expected4000)}, " +
                      $"partial {Ok(partial, Expected1234)}, reused {Ok(reused, Expected1234)})";
                return ok;
            }
            catch (Exception e)
            {
                detail = $"FAILED ({e.GetType().Name}: {e.Message})";
                return false;
            }
        }

        private static string Incremental(byte[] data, int length)
        {
            using SHA256 sha = SHA256.Create();
            sha.TransformBlock(data, 0, length, null, 0);
            sha.TransformFinalBlock(Array.Empty<byte>(), 0, 0);
            return Hex(sha.Hash);
        }

        // Same instance used twice, like LibHac's Sha256Generator does
        private static string IncrementalReused(byte[] data)
        {
            using SHA256 sha = SHA256.Create();
            sha.TransformBlock(data, 0, 0x4000, null, 0);
            sha.TransformFinalBlock(Array.Empty<byte>(), 0, 0);
            sha.Initialize();
            sha.TransformBlock(data, 0, 0x1234, null, 0);
            sha.TransformFinalBlock(Array.Empty<byte>(), 0, 0);
            return Hex(sha.Hash);
        }

        private static string Ok(string actual, string expected) => actual == expected ? "ok" : "wrong";

        private static string Hex(byte[] bytes) => bytes == null ? "null" : Convert.ToHexString(bytes).ToLowerInvariant();
    }
}
