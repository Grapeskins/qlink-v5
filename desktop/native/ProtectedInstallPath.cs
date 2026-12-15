using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;

internal static class ProtectedInstallPath
{
    private static readonly SecurityIdentifier Administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
    private static readonly SecurityIdentifier SystemAccount = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
    private static readonly SecurityIdentifier TrustedInstaller = new SecurityIdentifier("S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464");
    private static readonly SecurityIdentifier Users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
    private const uint GenericWriteOrAll = 0x50000000;
    private const uint ReadControl = 0x00020000;
    private const uint WriteDac = 0x00040000;
    private const uint WriteOwner = 0x00080000;
    private const uint FileShareRead = 0x00000001;
    private const uint FileShareWrite = 0x00000002;
    private const uint FileShareDelete = 0x00000004;
    private const uint OpenExisting = 3;
    private const uint FileFlagBackupSemantics = 0x02000000;
    private const uint FileFlagOpenReparsePoint = 0x00200000;
    private const uint FileAttributeDirectory = 0x00000010;
    private const uint FileAttributeReparsePoint = 0x00000400;
    private const int ErrorFileNotFound = 2;
    private const int ErrorPathNotFound = 3;
    private const int SeFileObject = 1;
    private const uint OwnerSecurityInformation = 0x00000001;
    private const uint DaclSecurityInformation = 0x00000004;
    private const uint ProtectedDaclSecurityInformation = 0x80000000;
    private const uint SddlRevision1 = 1;
    private static readonly IntPtr InvalidHandleValue = new IntPtr(-1);
    private const FileSystemRights RedirectRights = FileSystemRights.Delete | FileSystemRights.DeleteSubdirectoriesAndFiles |
        FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership | FileSystemRights.WriteAttributes | FileSystemRights.WriteExtendedAttributes;

    [StructLayout(LayoutKind.Sequential)]
    private struct FileTime
    {
        public uint LowDateTime;
        public uint HighDateTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ByHandleFileInformation
    {
        public uint FileAttributes;
        public FileTime CreationTime;
        public FileTime LastAccessTime;
        public FileTime LastWriteTime;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint QueryDosDevice(string device, StringBuilder path, int size);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(string fileName, uint desiredAccess, uint shareMode,
        IntPtr securityAttributes, uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(IntPtr fileHandle, out ByHandleFileInformation fileInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string stringSecurityDescriptor,
        uint stringSDRevision, out IntPtr securityDescriptor, out uint securityDescriptorSize);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSecurityDescriptorOwner(IntPtr securityDescriptor, out IntPtr owner,
        [MarshalAs(UnmanagedType.Bool)] out bool ownerDefaulted);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSecurityDescriptorDacl(IntPtr securityDescriptor,
        [MarshalAs(UnmanagedType.Bool)] out bool daclPresent, out IntPtr dacl,
        [MarshalAs(UnmanagedType.Bool)] out bool daclDefaulted);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint SetSecurityInfo(IntPtr handle, int objectType, uint securityInfo,
        IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LocalFree(IntPtr memory);

    private static bool Trusted(SecurityIdentifier sid)
    {
        return sid.Equals(Administrators) || sid.Equals(SystemAccount) || sid.Equals(TrustedInstaller);
    }

    private static string LocalPath(string path)
    {
        if (String.IsNullOrWhiteSpace(path) || path.Length < 4 || path[1] != ':' || path[2] != '\\' || path.IndexOf(':', 2) >= 0 || path.IndexOf('/') >= 0)
            throw new IOException("Choose a folder on a fixed local NTFS volume.");
        string full = Path.GetFullPath(path);
        if (!String.Equals(full, path, StringComparison.OrdinalIgnoreCase) || full.EndsWith("\\", StringComparison.Ordinal) || full.Length < 4 || full.Length > 160)
            throw new IOException("Choose a normal installation folder with a shorter, fully qualified path.");
        foreach (var component in full.Substring(3).Split('\\'))
        {
            if (component.Length == 0 || component.TrimEnd(' ', '.') != component)
                throw new IOException("Choose a folder name without trailing spaces or periods.");
        }
        string root = Path.GetPathRoot(full);
        var device = new StringBuilder(2048);
        var drive = new DriveInfo(root);
        if (drive.DriveType != DriveType.Fixed || !String.Equals(drive.DriveFormat, "NTFS", StringComparison.OrdinalIgnoreCase) ||
            QueryDosDevice(root.Substring(0, 2), device, device.Capacity) == 0 || !device.ToString().StartsWith(@"\Device\HarddiskVolume", StringComparison.OrdinalIgnoreCase))
            throw new IOException("Choose a folder on a fixed local NTFS volume.");
        string windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        if (String.Equals(full, windows, StringComparison.OrdinalIgnoreCase) || full.StartsWith(windows + "\\", StringComparison.OrdinalIgnoreCase))
            throw new IOException("Choose a folder outside the Windows directory.");
        return full;
    }

    private static void CheckParentDirectory(string path, bool requireExisting)
    {
        FileAttributes attributes;
        try
        {
            attributes = File.GetAttributes(path);
        }
        catch (FileNotFoundException)
        {
            if (requireExisting) throw;
            return;
        }
        catch (DirectoryNotFoundException)
        {
            if (requireExisting) throw;
            return;
        }
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != FileAttributes.Directory)
            throw new IOException("Installation paths cannot use junctions, links, or mount points.");
    }

    private static void CheckDirectory(string path)
    {
        var attributes = File.GetAttributes(path);
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != FileAttributes.Directory)
            throw new IOException("Installation paths cannot use junctions, links, or mount points.");

        var security = Directory.GetAccessControl(path, AccessControlSections.Access | AccessControlSections.Owner);
        if (!Trusted((SecurityIdentifier)security.GetOwner(typeof(SecurityIdentifier))))
            throw new IOException("The installation folder must be owned by an administrator or system account.");
        var forbidden = (uint)(RedirectRights | FileSystemRights.Write) | GenericWriteOrAll;
        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (rule.AccessControlType == AccessControlType.Allow && (rule.PropagationFlags & PropagationFlags.InheritOnly) == 0 &&
                !Trusted((SecurityIdentifier)rule.IdentityReference) && (unchecked((uint)rule.FileSystemRights) & forbidden) != 0)
                throw new IOException("A regular user can modify this installation folder.");
        }
    }

    private static void CheckParents(string path, bool requireExisting)
    {
        for (string parent = Path.GetDirectoryName(path); !String.IsNullOrEmpty(parent); parent = Path.GetDirectoryName(parent))
            CheckParentDirectory(parent, requireExisting);
    }

    private static void EnsureEmpty(string path)
    {
        using (var entries = Directory.EnumerateFileSystemEntries(path).GetEnumerator())
        {
            if (entries.MoveNext())
                throw new IOException("Choose a new or empty folder. To upgrade an existing SideLantern installation, run Setup against its registered folder.");
        }
    }

    private static bool TryApplySecurityToExistingDirectory(string path, DirectorySecurity security)
    {
        IntPtr handle = CreateFileW(path, ReadControl | WriteDac | WriteOwner,
            FileShareRead | FileShareWrite | FileShareDelete, IntPtr.Zero, OpenExisting,
            FileFlagBackupSemantics | FileFlagOpenReparsePoint, IntPtr.Zero);
        if (handle == InvalidHandleValue)
        {
            int error = Marshal.GetLastWin32Error();
            if (error == ErrorFileNotFound || error == ErrorPathNotFound)
                return false;
            throw new Win32Exception(error);
        }

        IntPtr securityDescriptor = IntPtr.Zero;
        try
        {
            ByHandleFileInformation info;
            if (!GetFileInformationByHandle(handle, out info))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if ((info.FileAttributes & (FileAttributeDirectory | FileAttributeReparsePoint)) != FileAttributeDirectory)
                throw new IOException("Choose a new or empty installation folder. Junctions, links, and existing files cannot be used.");

            string sddl = security.GetSecurityDescriptorSddlForm(AccessControlSections.Owner | AccessControlSections.Access);
            uint sdSize;
            if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, SddlRevision1, out securityDescriptor, out sdSize))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            IntPtr owner;
            bool ownerDefaulted;
            if (!GetSecurityDescriptorOwner(securityDescriptor, out owner, out ownerDefaulted) || owner == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());

            bool daclPresent;
            IntPtr dacl;
            bool daclDefaulted;
            if (!GetSecurityDescriptorDacl(securityDescriptor, out daclPresent, out dacl, out daclDefaulted) || !daclPresent || dacl == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());

            uint status = SetSecurityInfo(handle, SeFileObject,
                OwnerSecurityInformation | DaclSecurityInformation | ProtectedDaclSecurityInformation,
                owner, IntPtr.Zero, dacl, IntPtr.Zero);
            if (status != 0)
                throw new Win32Exception(unchecked((int)status));
            return true;
        }
        finally
        {
            if (securityDescriptor != IntPtr.Zero) LocalFree(securityDescriptor);
            CloseHandle(handle);
        }
    }

    internal static string ValidateNew(string path)
    {
        string full = LocalPath(path);
        CheckParents(full, false);
        FileAttributes attributes;
        try { attributes = File.GetAttributes(full); }
        catch (FileNotFoundException) { return full; }
        catch (DirectoryNotFoundException) { return full; }
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != FileAttributes.Directory)
            throw new IOException("Choose a new or empty installation folder. Junctions, links, and existing files cannot be used.");
        EnsureEmpty(full);
        return full;
    }

    internal static void Create(string path)
    {
        string full = ValidateNew(path);
        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(true, false);
        security.SetOwner(Administrators);
        foreach (var account in new[] {Administrators, SystemAccount, Users})
            security.AddAccessRule(new FileSystemAccessRule(account, account.Equals(Users) ? FileSystemRights.ReadAndExecute : FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        string parent = Path.GetDirectoryName(full);
        if (!String.IsNullOrEmpty(parent) && !Directory.Exists(parent))
            Directory.CreateDirectory(parent);
        if (!TryApplySecurityToExistingDirectory(full, security))
            Directory.CreateDirectory(full, security);
        Verify(full);
        EnsureEmpty(full);
    }

    internal static void Verify(string path)
    {
        string full = LocalPath(path);
        CheckParents(full, true);
        CheckDirectory(full);
    }
}
