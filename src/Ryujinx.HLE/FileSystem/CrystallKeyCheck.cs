using LibHac.Common.Keys;
using LibHac.Crypto;
using Ryujinx.Common.Logging;
using System;
using System.Collections.Generic;
using System.IO;

namespace Ryujinx.HLE.FileSystem
{
    // Crystall NX: after LibHac loads prod.keys it derives master keys again from KEKs and sources, which can
    // overwrite the master keys given in the file. If that derivation is wrong for a newer key generation,
    // every game of that generation decrypts to garbage ("Hash error!") although the same keys work in other
    // emulators. This compares LibHac's keys with the master keys in prod.keys, logs which generations differ
    // (never the keys), and puts the file's master keys and the keys made from them back.
    internal static class CrystallKeyCheck
    {
        public static void VerifyAndRepair(KeySet keySet, string prodKeyFile)
        {
            try
            {
                if (prodKeyFile == null || !File.Exists(prodKeyFile))
                {
                    return;
                }

                Dictionary<int, byte[]> fileMasterKeys = ReadMasterKeys(prodKeyFile);

                if (fileMasterKeys.Count == 0)
                {
                    Logger.Info?.Print(LogClass.Loader, "Crystall NX keys: prod.keys has no master_key lines, nothing to check");
                    return;
                }

                List<int> masterFixed = new();
                List<int> titleKekFixed = new();
                List<int> keyAreaFixed = new();

                bool haveTitleKekSource = !IsZeros(keySet.TitleKekSource.DataRo);
                bool haveKekSource = !IsZeros(keySet.AesKekGenerationSource.DataRo);

                int lowest = int.MaxValue;
                int highest = -1;

                foreach ((int index, byte[] masterKey) in fileMasterKeys)
                {
                    if (index >= keySet.MasterKeys.Length)
                    {
                        continue;
                    }

                    lowest = Math.Min(lowest, index);
                    highest = Math.Max(highest, index);

                    if (!keySet.MasterKeys[index].DataRo.SequenceEqual(masterKey))
                    {
                        masterKey.CopyTo(keySet.MasterKeys[index].Data);
                        masterFixed.Add(index);
                    }

                    if (haveTitleKekSource)
                    {
                        byte[] titleKek = new byte[0x10];
                        Aes.DecryptEcb128(keySet.TitleKekSource.DataRo, titleKek, masterKey);

                        if (!keySet.TitleKeks[index].DataRo.SequenceEqual(titleKek))
                        {
                            titleKek.CopyTo(keySet.TitleKeks[index].Data);
                            titleKekFixed.Add(index);
                        }
                    }

                    if (haveKekSource)
                    {
                        bool anyFixed = false;

                        anyFixed |= FixKeyAreaKey(keySet, index, 0, keySet.KeyAreaKeyApplicationSource.DataRo, masterKey);
                        anyFixed |= FixKeyAreaKey(keySet, index, 1, keySet.KeyAreaKeyOceanSource.DataRo, masterKey);
                        anyFixed |= FixKeyAreaKey(keySet, index, 2, keySet.KeyAreaKeySystemSource.DataRo, masterKey);

                        if (anyFixed)
                        {
                            keyAreaFixed.Add(index);
                        }
                    }
                }

                if (masterFixed.Count == 0 && titleKekFixed.Count == 0 && keyAreaFixed.Count == 0)
                {
                    Logger.Info?.Print(LogClass.Loader,
                        $"Crystall NX keys: generations {lowest:x2}-{highest:x2} from prod.keys, all keys match");
                }
                else
                {
                    Logger.Warning?.Print(LogClass.Loader,
                        $"Crystall NX keys: generations {lowest:x2}-{highest:x2} from prod.keys; repaired master keys [{Join(masterFixed)}], " +
                        $"title keks [{Join(titleKekFixed)}], key area keys [{Join(keyAreaFixed)}]");
                }
            }
            catch (Exception e)
            {
                Logger.Warning?.Print(LogClass.Loader, $"Crystall NX keys: check failed ({e.GetType().Name}: {e.Message})");
            }
        }

        private static bool FixKeyAreaKey(KeySet keySet, int index, int type, ReadOnlySpan<byte> source, byte[] masterKey)
        {
            if (IsZeros(source))
            {
                return false;
            }

            byte[] expected = new byte[0x10];
            GenerateKek(masterKey, source, expected, keySet.AesKekGenerationSource.DataRo, keySet.AesKeyGenerationSource.DataRo);

            Span<byte> current = keySet.KeyAreaKeys[index][type].Data;

            if (current.SequenceEqual(expected))
            {
                return false;
            }

            expected.CopyTo(current);
            return true;
        }

        // Same as LibHac's KeyDerivation.GenerateKek
        private static void GenerateKek(ReadOnlySpan<byte> key, ReadOnlySpan<byte> src, Span<byte> dest,
            ReadOnlySpan<byte> kekSeed, ReadOnlySpan<byte> keySeed)
        {
            byte[] kek = new byte[0x10];
            byte[] srcKek = new byte[0x10];

            Aes.DecryptEcb128(kekSeed, kek, key);
            Aes.DecryptEcb128(src, srcKek, kek);

            if (!IsZeros(keySeed))
            {
                Aes.DecryptEcb128(keySeed, dest, srcKek);
            }
            else
            {
                srcKek.CopyTo(dest);
            }
        }

        private static Dictionary<int, byte[]> ReadMasterKeys(string path)
        {
            Dictionary<int, byte[]> keys = new();

            foreach (string rawLine in File.ReadLines(path))
            {
                string line = rawLine.Trim();
                int separator = line.IndexOfAny(new[] { '=', ',' });

                if (separator <= 0)
                {
                    continue;
                }

                string name = line[..separator].Trim().ToLowerInvariant();
                string value = line[(separator + 1)..].Trim();

                if (!name.StartsWith("master_key_") || name.Length != "master_key_00".Length || value.Length != 32)
                {
                    continue;
                }

                try
                {
                    int index = Convert.ToInt32(name["master_key_".Length..], 16);
                    keys[index] = Convert.FromHexString(value);
                }
                catch (FormatException)
                {
                }
            }

            return keys;
        }

        private static bool IsZeros(ReadOnlySpan<byte> data)
        {
            foreach (byte b in data)
            {
                if (b != 0)
                {
                    return false;
                }
            }

            return true;
        }

        private static string Join(List<int> values) => string.Join(",", values.ConvertAll(v => v.ToString("x2")));
    }
}
