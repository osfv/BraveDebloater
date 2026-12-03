using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace BraveDebloater
{
    // Keep both sides of the final rename anchored while working in a profile owned by another user.
    public static class UnixFileWriter
    {
        private static readonly bool Mac = RuntimeInformation.IsOSPlatform(OSPlatform.OSX);
        private static readonly Architecture Arch = RuntimeInformation.ProcessArchitecture;
        private static readonly bool ArmOrPower = Arch == Architecture.Arm || Arch == Architecture.Arm64 || Arch.ToString() == "Ppc64le";
        private static readonly int NoFollow = Mac ? 0x100 : (ArmOrPower ? 0x8000 : 0x20000);
        // Darwin O_SEARCH, Linux O_PATH | O_DIRECTORY. Traversal does not require listing a directory.
        private static readonly int SearchFlags = Mac ? 0x41100000 : 0x280000 | (ArmOrPower ? 0x4000 : 0x10000);
        private static readonly int ReadFlags = NoFollow | (Mac ? 0x1000004 : 0x80800); // O_CLOEXEC | O_NONBLOCK
        private static readonly int CreateFlags = Mac ? 0x1000a01 : 0x800c1; // O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC
        private const int Directory = 0x4000, Regular = 0x8000, TypeMask = 0xf000;
        private const int OwnerOnly = 448; // 0700

        // The PowerShell runtime's POSIX shim normalizes the OS-specific stat layout.
        // Only the stable mode, uid and gid prefix is needed here.
        [StructLayout(LayoutKind.Sequential, Size = 256)]
        private struct Status { public int Flags, Mode; public uint Uid, Gid; }
        [DllImport("System.Native", EntryPoint = "SystemNative_FStat", SetLastError = true)]
        private static extern int FStat(SafeFileHandle fd, out Status status);
        [DllImport("libc", SetLastError = true)] private static extern int open(string path, int flags);
        [DllImport("libc", SetLastError = true)] private static extern IntPtr readlink(string path, byte[] buffer, UIntPtr size);
        [DllImport("libc", SetLastError = true)] private static extern int openat(SafeFileHandle dir, string path, int flags);
        [DllImport("libc", SetLastError = true)] private static extern int mkdirat(SafeFileHandle dir, string path, uint mode);
        [DllImport("libc", SetLastError = true)] private static extern int renameat(SafeFileHandle from, string oldName, SafeFileHandle to, string newName);
        [DllImport("libc", SetLastError = true)] private static extern int fsync(SafeFileHandle fd);
        [DllImport("libc", SetLastError = true)] private static extern int syncfs(SafeFileHandle fd);
        [DllImport("libc", SetLastError = true)] private static extern int unlinkat(SafeFileHandle dir, string name, int flags);
        [DllImport("libc", SetLastError = true)] private static extern int fchmod(SafeFileHandle fd, uint mode);
        [DllImport("libc", SetLastError = true)] private static extern int fchown(SafeFileHandle fd, uint uid, uint gid);
        [DllImport("libc")] private static extern uint geteuid();
        [DllImport("libc", SetLastError = true)] private static extern IntPtr acl_init(int count);
        [DllImport("libc", SetLastError = true)] private static extern int acl_set_fd(SafeFileHandle fd, IntPtr acl);
        [DllImport("libc")] private static extern int acl_free(IntPtr acl);

        // Darwin arm64 passes openat's variadic mode on the stack. The first eight integer
        // arguments use registers; the ninth supplies that same mode on the stack.
        [DllImport("libc", EntryPoint = "openat", SetLastError = true)]
        private static extern int CreateAt(SafeFileHandle dir, string name, int flags, uint mode,
            int unused4, int unused5, int unused6, int unused7, uint stackMode);

        private static IOException Error(string operation) =>
            new IOException(operation + ": " + new Win32Exception(Marshal.GetLastWin32Error()).Message);

        private static SafeFileHandle Handle(int fd, string path)
        {
            if (fd < 0) throw Error(path);
            return new SafeFileHandle((IntPtr)fd, true);
        }

        private static Status Stat(SafeFileHandle fd)
        {
            if (FStat(fd, out var status) != 0) throw Error("Reading file metadata");
            return status;
        }

        private static string ExpandMacSystemAlias(string path)
        {
            // Walk the fixed destination of macOS's system aliases with O_NOFOLLOW as well.
            foreach (string alias in new[] { "/var", "/tmp", "/etc" })
            {
                if (path != alias && !path.StartsWith(alias + "/", StringComparison.Ordinal)) continue;
                var name = new byte[64];
                int length = (int)readlink(alias, name, (UIntPtr)name.Length);
                if (length > 0 && length < name.Length)
                {
                    string target = Encoding.UTF8.GetString(name, 0, length);
                    if (target == "private" + alias || target == "/private" + alias) return "/private" + path;
                }
            }
            return path;
        }

        private static SafeFileHandle OpenParent(string root, string parent)
        {
            var relative = String.IsNullOrEmpty(root) ? "." : Path.GetRelativePath(root, parent);
            if (relative == ".." || relative.StartsWith("../", StringComparison.Ordinal))
                throw new IOException("Destination is outside the selected profile root.");
            bool privileged = geteuid() == 0;
            if (privileged && Mac) parent = ExpandMacSystemAlias(parent);
            var parts = parent.Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
            int rootDepth = relative == "." ? parts.Length : parts.Length - relative.Split('/').Length;
            var dir = Handle(open("/", SearchFlags), "/");
            try
            {
                for (int i = 0; i < parts.Length; i++)
                {
                    string part = parts[i];
                    bool follow = !privileged && i < rootDepth;
                    int flags = follow ? SearchFlags : SearchFlags | NoFollow;
                    int fd = openat(dir, part, flags);
                    if (fd < 0 && Marshal.GetLastWin32Error() == 2 && String.IsNullOrEmpty(root))
                    {
                        if (mkdirat(dir, part, 511) != 0 && Marshal.GetLastWin32Error() != 17) throw Error(part);
                        fd = openat(dir, part, SearchFlags | NoFollow);
                    }
                    var next = Handle(fd, part);
                    dir.Dispose();
                    dir = next;
                }
                return dir;
            }
            catch { dir.Dispose(); throw; }
        }

        public static void CheckProfileRoot(string root)
        {
            using (OpenParent(root, root)) { }
        }

        public static byte[] ReadProfileBytes(string path, string root)
        {
            using (var dir = OpenParent(root, Path.GetDirectoryName(path)))
            using (var file = Handle(openat(dir, Path.GetFileName(path), ReadFlags), path))
            {
                if ((Stat(file).Mode & TypeMask) != Regular) throw new IOException("Expected a regular file: " + path);
                using (var stream = new FileStream(file, FileAccess.Read))
                using (var copy = new MemoryStream())
                {
                    stream.CopyTo(copy);
                    return copy.ToArray();
                }
            }
        }

        private static void SecurePrivateDirectory(SafeFileHandle dir, string path)
        {
            var status = Stat(dir);
            if (status.Uid != geteuid() || (status.Mode & (TypeMask | 511)) != (Directory | OwnerOnly))
                throw new IOException("Could not verify the private directory for " + path);
            if (Mac)
            {
                // Inherited Darwin ACLs can grant access through a mode-0700 directory.
                var acl = acl_init(0);
                if (acl == IntPtr.Zero) throw Error("Preparing a private ACL");
                try { if (acl_set_fd(dir, acl) != 0) throw Error("Securing directory for " + path); }
                finally { acl_free(acl); }
            }
        }

        private static void SyncRecoveryDirectory(SafeFileHandle dir, SafeFileHandle file, string path)
        {
            // Search handles need no read permission during traversal. Linux cannot fsync an O_PATH fd.
            using (var readable = new SafeFileHandle((IntPtr)openat(dir, ".", ReadFlags), true))
            {
                if (readable.IsInvalid && Marshal.GetLastWin32Error() != 13) throw Error("Opening directory for sync: " + path);
                if (fsync(readable.IsInvalid ? dir : readable) == 0) return;
                int error = Marshal.GetLastWin32Error();
                // For Linux search-only directories (EBADF) or missing fsync support, flush the same filesystem.
                if (Mac || !(error == 22 || error == 38 || error == 95 || (readable.IsInvalid && error == 9)))
                    throw Error("Syncing recovery directory " + path);
                if (syncfs(file) != 0) throw Error("Syncing recovery filesystem " + path);
            }
        }

        public static string CreatePrivateCopy(string path, byte[] bytes)
        {
            string parent = Path.GetDirectoryName(path), name = Path.GetFileName(path);
            string subdir = "undo-recovery-" + Guid.NewGuid().ToString("N");
            string result = Path.Combine(parent, subdir, name);
            using (var dir = OpenParent(parent, parent))
            {
                if (mkdirat(dir, subdir, OwnerOnly) != 0) throw Error("Creating recovery directory for " + path);
                try
                {
                    using (var folder = Handle(openat(dir, subdir, ReadFlags), subdir))
                    {
                        SecurePrivateDirectory(folder, result);
                        const uint mode = 384; // 0600
                        using (var output = Handle(CreateAt(folder, name, CreateFlags, mode, 0, 0, 0, 0, mode), result))
                        {
                            try
                            {
                                if (fchmod(output, mode) != 0 || (Stat(output).Mode & 511) != mode)
                                    throw new IOException("Could not restrict the recovery file to its owner: " + result);
                                using (var stream = new FileStream(output, FileAccess.Write))
                                {
                                    stream.Write(bytes, 0, bytes.Length);
                                    stream.Flush(true);
                                    SyncRecoveryDirectory(folder, output, result);
                                    SyncRecoveryDirectory(dir, output, parent);
                                }
                            }
                            catch { unlinkat(folder, name, 0); throw; }
                        }
                    }
                }
                catch { unlinkat(dir, subdir, Mac ? 0x80 : 0x200); throw; } // AT_REMOVEDIR
            }
            return result;
        }

        public static void Write(string path, string root, string content, Encoding encoding)
        {
            string parent = Path.GetDirectoryName(path), name = Path.GetFileName(path);
            using (var dir = OpenParent(root, parent))
            {
                int sourceFd = openat(dir, name, ReadFlags);
                if (sourceFd < 0 && Marshal.GetLastWin32Error() != 2) throw Error(path);
                using (var source = new SafeFileHandle((IntPtr)sourceFd, true))
                {
                    if (source.IsInvalid && !String.IsNullOrEmpty(root)) throw new FileNotFoundException("Missing profile file.", path);
                    var original = source.IsInvalid ? default(Status) : Stat(source);
                    if (!source.IsInvalid && (original.Mode & TypeMask) != Regular) throw new IOException("Expected a regular file: " + path);
                    string stageName = ".bravedebloater-" + Guid.NewGuid().ToString("N");
                    if (mkdirat(dir, stageName, OwnerOnly) != 0) throw Error("Creating staging directory for " + path);
                    try
                    {
                        using (var stage = Handle(openat(dir, stageName, ReadFlags), stageName))
                        {
                            SecurePrivateDirectory(stage, path);

                            uint mode = source.IsInvalid ? 438u : 384u; // 0666 minus umask for new files, 0600 for replacements
                            using (var output = Handle(CreateAt(stage, "content", CreateFlags, mode, 0, 0, 0, 0, mode), path))
                            {
                                try
                                {
                                    using (var stream = new FileStream(output, FileAccess.Write))
                                    {
                                        using (var writer = new StreamWriter(stream, encoding, 4096, true)) writer.Write(content);
                                        if (!source.IsInvalid) CopyAccess(source, original, output);
                                        else if (Mac)
                                        {
                                            // A new file must inherit its ACL from the destination, not the private stage.
                                            string aclName = stageName + ".acl";
                                            using (var template = Handle(CreateAt(dir, aclName, CreateFlags, mode, 0, 0, 0, 0, mode), aclName))
                                            {
                                                if (unlinkat(dir, aclName, 0) != 0) throw Error("Removing the empty ACL template");
                                                CopyAccess(template, Stat(template), output);
                                            }
                                        }
                                        if (renameat(stage, "content", dir, name) != 0) throw Error("Replacing " + path);
                                    }
                                }
                                finally { unlinkat(stage, "content", 0); }
                            }
                        }
                    }
                    finally { unlinkat(dir, stageName, Mac ? 0x80 : 0x200); } // AT_REMOVEDIR
                }
            }
        }

        [DllImport("libc", SetLastError = true)] private static extern int fcopyfile(SafeFileHandle src, SafeFileHandle dst, IntPtr state, uint flags);
        [DllImport("libc", SetLastError = true)] private static extern IntPtr fgetxattr(SafeFileHandle fd, string name, byte[] value, UIntPtr size);
        [DllImport("libc", SetLastError = true)] private static extern int fsetxattr(SafeFileHandle fd, string name, byte[] value, UIntPtr size, int flags);
        [DllImport("libc", SetLastError = true)] private static extern int fremovexattr(SafeFileHandle fd, string name);

        private static void CopyAccess(SafeFileHandle source, Status original, SafeFileHandle output)
        {
            if (Mac)
            {
                // COPYFILE_ACL | COPYFILE_XATTR; ownership and mode are checked below.
                if (fcopyfile(source, output, IntPtr.Zero, 5) != 0) throw Error("Preserving file metadata");
            }
            else
            {
                const string acl = "system.posix_acl_access";
                long length = fgetxattr(source, acl, null, UIntPtr.Zero).ToInt64();
                if (length >= 0)
                {
                    var bytes = new byte[checked((int)length)];
                    var size = new UIntPtr((uint)length);
                    if (fgetxattr(source, acl, bytes, size).ToInt64() != length || fsetxattr(output, acl, bytes, size, 0) != 0)
                        throw Error("Preserving the file ACL");
                }
                else
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error != 61 && error != 95) throw Error("Reading the file ACL"); // ENODATA, ENOTSUP
                    if (fremovexattr(output, acl) != 0)
                    {
                        error = Marshal.GetLastWin32Error();
                        if (error != 61 && error != 95) throw Error("Removing an inherited file ACL");
                    }
                }
            }
            var current = Stat(output);
            if ((current.Uid != original.Uid || current.Gid != original.Gid) && fchown(output, original.Uid, original.Gid) != 0)
                throw Error("Preserving file ownership");
            if (fchmod(output, (uint)(original.Mode & 4095)) != 0) throw Error("Preserving file permissions");
            current = Stat(output);
            if (current.Uid != original.Uid || current.Gid != original.Gid || current.Mode != original.Mode)
                throw new IOException("The filesystem did not preserve the original owner, group, and permissions.");
        }
    }
}
