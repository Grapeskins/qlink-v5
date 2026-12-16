using System;
using System.Collections;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Threading;
using Microsoft.Win32;

internal static class SetupSupport
{
    private const string ServiceName = "SideLanternService";
    private const string SetupKey = @"SOFTWARE\SideLantern";
    private const string SetupIdentifier = "SideLantern.Windows.x64";
    private const string FirewallGroup = "SideLantern Windows Host";
    private const string TcpRule = "SideLantern-Host-In-TCP";
    private const string UdpRule = "SideLantern-Host-In-UDP";
    private const string TsnetUdpRule = "SideLantern-Tsnet-In-UDP";
    private const string EasytierUdpRule = "SideLantern-EasyTier-In-UDP";
    private const string EasytierTcpRule = "SideLantern-EasyTier-In-TCP";
    private const string DesktopMdnsRule = "SideLantern-Desktop-In-UDP-5353";
    private const string DesktopMdnsBlockRule = "SideLantern-Desktop-Block-Public-UDP-5353";
    private const string TsnetUdpPorts = "41642-41649";
    private const string MdnsUdpPort = "5353";
    private const int AllNetworkProfiles = 0x7fffffff; // NET_FW_PROFILE2_ALL
    private const int PrivateDomainProfiles = 0x00000003; // NET_FW_PROFILE2_DOMAIN | NET_FW_PROFILE2_PRIVATE
    private const int PublicProfile = 0x00000004; // NET_FW_PROFILE2_PUBLIC
    private const int ActionAllow = 1; // NET_FW_ACTION_ALLOW
    private const int ActionBlock = 0; // NET_FW_ACTION_BLOCK
    private const string ViGemSha256 = "89220a7865076b342892f98865f3499fb7c4cfd673159e89d352c360fd014c6a";

    private static readonly string InstallPath = Path.GetDirectoryName(Path.GetDirectoryName(typeof(SetupSupport).Assembly.Location));
    private static readonly string AppPath = Path.Combine(InstallPath, "SideLantern.exe");
    private static readonly string ServicePath = Path.Combine(InstallPath, "resources", "SideLanternService.exe");
    private static readonly string EnginePath = Path.Combine(InstallPath, "resources", "engine", "sunshine.exe");
    private static readonly string TsnetPath = Path.Combine(InstallPath, "resources", "engine", "side-lantern-tsnet.exe");
    private static readonly string EasytierPath = Path.Combine(InstallPath, "resources", "engine", "side-lantern-easytier.exe");
    private static readonly string SetupPath = Path.Combine(InstallPath, "resources", "SetupSupport.exe");
    private static readonly string ViGemInstaller = Path.Combine(InstallPath, "resources", "ViGEmBusSetup.exe");

    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool WTSQuerySessionInformation(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);

    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr buffer);

    private const uint ProcessQueryInformation = 0x0400;
    private const uint TokenAssignPrimary = 0x0001;
    private const uint TokenDuplicate = 0x0002;
    private const uint TokenQuery = 0x0008;
    private const uint TokenAdjustPrivileges = 0x0020;
    private const uint TokenAdjustDefault = 0x0080;
    private const uint TokenAdjustSessionId = 0x0100;
    private const uint SePrivilegeEnabled = 0x00000002;
    private const int SecurityImpersonation = 2;
    private const int TokenPrimary = 1;
    private const uint CreateUnicodeEnvironment = 0x00000400;
    private const int SwcDesktop = 0x08;
    private const int SwfoNeedDispatch = 0x01;
    private const uint SvgioBackground = 0;
    private const int SwShowNormal = 1;
    private static readonly Guid ClsidShellWindows = new Guid("9BA05972-F6A8-11CF-A442-00A0C90A8F39");
    private static readonly Guid SidTopLevelBrowser = new Guid("4C96BE40-915C-11CF-99D3-00AA004AE837");
    private static readonly Guid IidShellBrowser = new Guid("000214E2-0000-0000-C000-000000000046");
    private static readonly Guid IidDispatch = new Guid("00020400-0000-0000-C000-000000000046");

    [ComImport]
    [Guid("85CB6900-4D95-11CF-960C-0080C7F4EE85")]
    [InterfaceType(ComInterfaceType.InterfaceIsDual)]
    private interface IShellWindows
    {
        void _Slot0();
        void _Slot1();
        void _Slot2();
        void _Slot3();
        void _Slot4();
        void _Slot5();
        void _Slot6();
        void _Slot7();
        [return: MarshalAs(UnmanagedType.IDispatch)]
        object FindWindowSW(
            [MarshalAs(UnmanagedType.Struct)] ref object pvarLoc,
            [MarshalAs(UnmanagedType.Struct)] ref object pvarLocRoot,
            int swClass,
            out int pHWND,
            int swfwOptions);
    }

    [ComImport]
    [Guid("6D5140C1-7436-11CE-8034-00AA006009FA")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IServiceProvider
    {
        [return: MarshalAs(UnmanagedType.IUnknown)]
        object QueryService(ref Guid guidService, ref Guid riid);
    }

    [ComImport]
    [Guid("000214E2-0000-0000-C000-000000000046")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellBrowser
    {
        void _Slot0();
        void _Slot1();
        void _Slot2();
        void _Slot3();
        void _Slot4();
        void _Slot5();
        void _Slot6();
        void _Slot7();
        void _Slot8();
        void _Slot9();
        void _Slot10();
        void _Slot11();
        [return: MarshalAs(UnmanagedType.Interface)]
        IShellView QueryActiveShellView();
    }

    [ComImport]
    [Guid("000214E3-0000-0000-C000-000000000046")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellView
    {
        void _Slot0();
        void _Slot1();
        void _Slot2();
        void _Slot3();
        void _Slot4();
        void _Slot5();
        void _Slot6();
        void _Slot7();
        void _Slot8();
        void _Slot9();
        void _Slot10();
        void _Slot11();
        [return: MarshalAs(UnmanagedType.IUnknown)]
        object GetItemObject(uint uItem, ref Guid riid);
    }

    [ComImport]
    [Guid("E7A1AF80-4D96-11CF-960C-0080C7F4EE85")]
    [InterfaceType(ComInterfaceType.InterfaceIsDual)]
    private interface IShellFolderViewDual
    {
        object Application { [return: MarshalAs(UnmanagedType.IDispatch)] get; }
    }

    [ComImport]
    [Guid("A4C6892C-3BA9-11D2-9DEA-00C04FB16162")]
    [InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
    private interface IShellDispatch2
    {
        void ShellExecute(
            [MarshalAs(UnmanagedType.BStr)] string file,
            [MarshalAs(UnmanagedType.Struct)] object vArgs,
            [MarshalAs(UnmanagedType.Struct)] object vDir,
            [MarshalAs(UnmanagedType.Struct)] object vOperation,
            [MarshalAs(UnmanagedType.Struct)] object vShow);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Luid
    {
        public uint LowPart;
        public int HighPart;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct LuidAndAttributes
    {
        public Luid Luid;
        public uint Attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenPrivileges
    {
        public uint PrivilegeCount;
        public LuidAndAttributes Privileges;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo
    {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public uint dwProcessId;
        public uint dwThreadId;
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("user32.dll")]
    private static extern IntPtr GetShellWindow();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint desiredAccess, [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, uint processId);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LookupPrivilegeValue(string systemName, string name, out Luid luid);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AdjustTokenPrivileges(IntPtr tokenHandle, [MarshalAs(UnmanagedType.Bool)] bool disableAllPrivileges,
        ref TokenPrivileges newState, uint bufferLength, IntPtr previousState, IntPtr returnLength);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DuplicateTokenEx(IntPtr existingToken, uint desiredAccess, IntPtr tokenAttributes,
        int impersonationLevel, int tokenType, out IntPtr newToken);

    [DllImport("userenv.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr token, [MarshalAs(UnmanagedType.Bool)] bool inherit);

    [DllImport("userenv.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyEnvironmentBlock(IntPtr environment);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateProcessWithTokenW(IntPtr token, uint logonFlags, string applicationName,
        StringBuilder commandLine, uint creationFlags, IntPtr environment, string currentDirectory,
        ref StartupInfo startupInfo, out ProcessInformation processInformation);

    private static string SessionValue(int session, int infoClass)
    {
        IntPtr buffer;
        int bytes;
        if (!WTSQuerySessionInformation(IntPtr.Zero, session, infoClass, out buffer, out bytes))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try { return Marshal.PtrToStringUni(buffer) ?? ""; }
        finally { WTSFreeMemory(buffer); }
    }

    private static string OwnerSid()
    {
        int session = Process.GetCurrentProcess().SessionId;
        string name = SessionValue(session, 5); // WTSUserName
        string domain = SessionValue(session, 7); // WTSDomainName
        if (session == 0 || String.IsNullOrWhiteSpace(name))
            throw new InvalidOperationException("Run Setup from the desktop account that will use SideLantern.");
        return new NTAccount(domain, name).Translate(typeof(SecurityIdentifier)).Value;
    }

    private static string Quote(string argument)
    {
        var result = new StringBuilder("\"");
        int slashes = 0;
        foreach (char value in argument)
        {
            if (value == '\\') { slashes++; continue; }
            if (value == '"') result.Append('\\', slashes * 2 + 1);
            else result.Append('\\', slashes);
            result.Append(value);
            slashes = 0;
        }
        result.Append('\\', slashes * 2);
        return result.Append('"').ToString();
    }

    private static int Run(string executable, int timeoutMilliseconds, params string[] args)
    {
        using (var process = Process.Start(new ProcessStartInfo(executable, String.Join(" ", args.Select(Quote)))
        {
            UseShellExecute = false, CreateNoWindow = true,
            WorkingDirectory = Environment.SystemDirectory
        }))
        {
            if (!process.WaitForExit(timeoutMilliseconds))
                throw new System.TimeoutException(Path.GetFileName(executable) + " did not finish.");
            return process.ExitCode;
        }
    }

    private static void Sc(params string[] args)
    {
        int code = Run(Path.Combine(Environment.SystemDirectory, "sc.exe"), 15000, args);
        if (code != 0) throw new Win32Exception(code, "Windows service command " + args[0] + " failed (" + code + ").");
    }

    private static string ServiceCommand(string sid)
    {
        return Quote(ServicePath) + " --owner-sid " + new SecurityIdentifier(sid).Value;
    }

    private static string ServiceImage()
    {
        using (var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\" + ServiceName))
        {
            if (key == null) return null;
            return (key.GetValue("ImagePath", "", RegistryValueOptions.DoNotExpandEnvironmentNames) as string) ?? "";
        }
    }

    private static void RequirePath(string path)
    {
        if (!File.Exists(path) && !Directory.Exists(path))
            throw new FileNotFoundException("SideLantern Setup input is missing.", path);
        if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
            throw new InvalidOperationException("SideLantern Setup cannot use a redirected installation path.");
    }

    private static void VerifyPackage(bool requirePayload)
    {
        if (!String.Equals(Path.GetFullPath(typeof(SetupSupport).Assembly.Location), SetupPath, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Unexpected path for the SideLantern Setup helper.");
        ProtectedInstallPath.Verify(InstallPath);
        RequirePath(InstallPath);
        RequirePath(Path.Combine(InstallPath, "resources"));
        if (requirePayload)
        {
            RequirePath(AppPath);
            RequirePath(ServicePath);
            RequirePath(Path.GetDirectoryName(EnginePath));
            RequirePath(EnginePath);
        }
    }

    private static dynamic Rules()
    {
        dynamic policy = Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FwPolicy2", true));
        return policy.Rules;
    }

    private static bool VerifyRule(dynamic rules, string name, bool allowOwned)
    {
        return VerifyAppRule(rules, name, EnginePath, allowOwned);
    }

    private static bool VerifyAppRule(dynamic rules, string name, string appPath, bool allowOwned)
    {
        bool found = false;
        foreach (dynamic rule in (IEnumerable)rules)
        {
            if (!String.Equals((string)rule.Name, name, StringComparison.OrdinalIgnoreCase)) continue;
            if (!allowOwned || !String.Equals((string)rule.ApplicationName, appPath, StringComparison.OrdinalIgnoreCase) ||
                !String.Equals((string)rule.Grouping, FirewallGroup, StringComparison.Ordinal))
                throw new InvalidOperationException("A different application owns the firewall rule " + name + ".");
            found = true;
        }
        return found;
    }

    private static void AddRule(dynamic rules, string name, int protocol, string ports)
    {
        AddAppRule(rules, name, EnginePath, protocol, ports);
    }

    private static void AddAppRule(dynamic rules, string name, string appPath, int protocol, string ports)
    {
        AddScopedAppRule(rules, name, appPath, protocol, ports, AllNetworkProfiles, ActionAllow, "*",
            "Allow paired SideLantern streaming over local and public networks.");
    }

    private static void AddScopedAppRule(dynamic rules, string name, string appPath, int protocol, string ports,
        int profiles, int action, string remoteAddresses, string description)
    {
        dynamic rule = Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FWRule", true));
        rule.Name = name;
        rule.Grouping = FirewallGroup;
        rule.Description = description;
        rule.ApplicationName = appPath;
        rule.Protocol = protocol;
        rule.LocalPorts = ports;
        rule.RemoteAddresses = remoteAddresses;
        rule.Direction = 1; // inbound
        rule.Action = action;
        rule.Profiles = profiles;
        rule.Enabled = true;
        rules.Add(rule);
    }

    private static void AddDesktopMdnsRule(dynamic rules, string appPath)
    {
        AddScopedAppRule(rules, DesktopMdnsRule, appPath, 17, MdnsUdpPort, PrivateDomainProfiles, ActionAllow,
            "LocalSubnet", "Allow SideLantern desktop LAN host discovery (mDNS) on private and domain networks.");
    }

    private static void AddDesktopMdnsBlockRule(dynamic rules, string appPath)
    {
        AddScopedAppRule(rules, DesktopMdnsBlockRule, appPath, 17, MdnsUdpPort, PublicProfile, ActionBlock,
            "*", "Block SideLantern desktop LAN host discovery on public networks without prompting.");
    }

    private static string ValidateUpgradeDir(string path)
    {
        string full = Path.GetFullPath(path);
        ProtectedInstallPath.Verify(full);
        using (var marker = Registry.LocalMachine.OpenSubKey(SetupKey))
        {
            if (marker == null || !String.Equals(marker.GetValue("SetupIdentifier") as string, SetupIdentifier, StringComparison.Ordinal) ||
                !String.Equals(marker.GetValue("InstallLocation") as string, full, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The selected folder does not match the registered SideLantern installation.");
        }
        return full;
    }

    private static void StopProcessesUnder(string installDir, string processName)
    {
        string prefix = installDir.EndsWith("\\", StringComparison.Ordinal) ? installDir : installDir + "\\";
        foreach (var process in Process.GetProcessesByName(processName))
        {
            using (process)
            {
                string fileName;
                try { fileName = process.MainModule.FileName; }
                catch (Win32Exception) { continue; }
                catch (InvalidOperationException) { continue; }
                if (!fileName.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) continue;
                try
                {
                    if (process.CloseMainWindow() && process.WaitForExit(3000)) continue;
                }
                catch (InvalidOperationException) { continue; }
                try
                {
                    if (!process.HasExited)
                    {
                        process.Kill();
                        process.WaitForExit(5000);
                    }
                }
                catch (InvalidOperationException) { }
            }
        }
    }

    private static void PrepareUpgrade(string path)
    {
        string full = ValidateUpgradeDir(path);
        string expectedService = Quote(Path.Combine(full, "resources", ServiceName + ".exe"));
        string image = ServiceImage();
        if (image != null)
        {
            if (!image.StartsWith(expectedService, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The registered Windows service is not owned by this SideLantern installation.");
            using (var service = new ServiceController(ServiceName))
            {
                if (service.Status != ServiceControllerStatus.Stopped)
                {
                    if (service.Status != ServiceControllerStatus.StopPending) service.Stop();
                    service.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(20));
                }
            }
        }
        StopProcessesUnder(full, "SideLantern");
        StopProcessesUnder(full, "sunshine");
        StopProcessesUnder(full, "side-lantern-tsnet");
        StopProcessesUnder(full, "side-lantern-easytier");
        StopProcessesUnder(full, "sidelantern-player");
    }

    private static void Install()
    {
        VerifyPackage(true);
        bool isUpgrade = false;
        string existingOwner = null;
        string existingImage = ServiceImage();
        using (var marker = Registry.LocalMachine.OpenSubKey(SetupKey))
        {
            if (marker != null)
            {
                if (!String.Equals(marker.GetValue("SetupIdentifier") as string, SetupIdentifier, StringComparison.Ordinal) ||
                    !String.Equals(marker.GetValue("InstallLocation") as string, InstallPath, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("An installation already uses the SideLantern service or Setup registration.");
                if (existingImage != null && !existingImage.StartsWith(Quote(ServicePath), StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("The registered Windows service is not owned by this SideLantern installation.");
                existingOwner = marker.GetValue("OwnerSid") as string;
                isUpgrade = true;
            }
            else if (existingImage != null)
            {
                throw new InvalidOperationException("An installation already uses the SideLantern service or Setup registration.");
            }
        }
        string owner = String.IsNullOrWhiteSpace(existingOwner) ? OwnerSid() : new SecurityIdentifier(existingOwner).Value;
        dynamic rules = Rules();
        bool hasTcpRule = VerifyRule(rules, TcpRule, isUpgrade);
        bool hasUdpRule = VerifyRule(rules, UdpRule, isUpgrade);
        bool hasTsnetRule = VerifyAppRule(rules, TsnetUdpRule, TsnetPath, isUpgrade);
        bool hasEasytierUdpRule = VerifyAppRule(rules, EasytierUdpRule, EasytierPath, isUpgrade);
        bool hasEasytierTcpRule = VerifyAppRule(rules, EasytierTcpRule, EasytierPath, isUpgrade);
        bool hasDesktopMdnsRule = VerifyAppRule(rules, DesktopMdnsRule, AppPath, isUpgrade);
        bool hasDesktopMdnsBlockRule = VerifyAppRule(rules, DesktopMdnsBlockRule, AppPath, isUpgrade);
        bool createdService = false, createdTcp = false, createdUdp = false, createdTsnet = false,
            createdEasytierUdp = false, createdEasytierTcp = false,
            createdDesktopMdns = false, createdDesktopMdnsBlock = false, createdMarker = false;
        try
        {
            using (var marker = Registry.LocalMachine.CreateSubKey(SetupKey))
            {
                createdMarker = !isUpgrade;
                marker.SetValue("SetupIdentifier", SetupIdentifier);
                marker.SetValue("OwnerSid", owner);
                marker.SetValue("InstallLocation", InstallPath);
            }
            if (existingImage == null)
            {
                Sc("create", ServiceName, "binPath=", ServiceCommand(owner), "start=", "demand",
                    "obj=", "LocalSystem", "DisplayName=", "SideLantern Streaming Service");
                createdService = true;
            }
            else
            {
                Sc("config", ServiceName, "binPath=", ServiceCommand(owner), "start=", "demand",
                    "obj=", "LocalSystem", "DisplayName=", "SideLantern Streaming Service");
            }
            // LC is QUERY_STATUS and RP is START. Only SYSTEM and Administrators have full control.
            Sc("sdset", ServiceName, "D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;LCRP;;;" + owner + ")");
            if (!hasTcpRule)
            {
                AddRule(rules, TcpRule, 6, "47984,47989,48010");
                createdTcp = true;
            }
            if (!hasUdpRule)
            {
                AddRule(rules, UdpRule, 17, "47998-48000,48002");
                createdUdp = true;
            }
            if (!hasTsnetRule && File.Exists(TsnetPath))
            {
                AddAppRule(rules, TsnetUdpRule, TsnetPath, 17, TsnetUdpPorts);
                createdTsnet = true;
            }
            if (!hasEasytierUdpRule && File.Exists(EasytierPath))
            {
                AddAppRule(rules, EasytierUdpRule, EasytierPath, 17, "*");
                createdEasytierUdp = true;
            }
            if (!hasEasytierTcpRule && File.Exists(EasytierPath))
            {
                AddAppRule(rules, EasytierTcpRule, EasytierPath, 6, "*");
                createdEasytierTcp = true;
            }
            if (!hasDesktopMdnsRule)
            {
                AddDesktopMdnsRule(rules, AppPath);
                createdDesktopMdns = true;
            }
            if (!hasDesktopMdnsBlockRule)
            {
                AddDesktopMdnsBlockRule(rules, AppPath);
                createdDesktopMdnsBlock = true;
            }
        }
        catch (Exception cause)
        {
            bool rolledBack = true;
            if (createdDesktopMdnsBlock) rolledBack &= TryCleanup(() => rules.Remove(DesktopMdnsBlockRule));
            if (createdDesktopMdns) rolledBack &= TryCleanup(() => rules.Remove(DesktopMdnsRule));
            if (createdEasytierTcp) rolledBack &= TryCleanup(() => rules.Remove(EasytierTcpRule));
            if (createdEasytierUdp) rolledBack &= TryCleanup(() => rules.Remove(EasytierUdpRule));
            if (createdTsnet) rolledBack &= TryCleanup(() => rules.Remove(TsnetUdpRule));
            if (createdUdp) rolledBack &= TryCleanup(() => rules.Remove(UdpRule));
            if (createdTcp) rolledBack &= TryCleanup(() => rules.Remove(TcpRule));
            if (createdService) rolledBack &= TryCleanup(() => Sc("delete", ServiceName));
            if (rolledBack && createdMarker)
                rolledBack = TryCleanup(() => Registry.LocalMachine.DeleteSubKey(SetupKey, false));
            if (!rolledBack)
                throw new RecoveryRequiredException("Setup could not roll back all components. Run SideLantern Uninstall before retrying.", cause);
            throw;
        }
    }

    private sealed class RecoveryRequiredException : Exception
    {
        public RecoveryRequiredException(string message, Exception inner) : base(message, inner) {}
    }

    private static bool TryCleanup(Action cleanup)
    {
        try { cleanup(); return true; }
        catch (Exception error) { Console.Error.WriteLine(error.Message); return false; }
    }

    private static void Uninstall()
    {
        VerifyPackage(false);
        foreach (var process in Process.GetProcessesByName("SideLantern"))
        {
            using (process)
            {
                if (String.Equals(process.MainModule.FileName, AppPath, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("Exit SideLantern from the tray before uninstalling.");
            }
        }
        string owner;
        using (var marker = Registry.LocalMachine.OpenSubKey(SetupKey))
        {
            if (marker == null || !String.Equals(marker.GetValue("SetupIdentifier") as string, SetupIdentifier, StringComparison.Ordinal) ||
                !String.Equals(marker.GetValue("InstallLocation") as string, InstallPath, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("SideLantern setup registration could not be verified.");
            owner = marker.GetValue("OwnerSid") as string;
        }
        string image = ServiceImage();
        if (image != null && !String.Equals(image, ServiceCommand(owner), StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("The registered Windows service is not owned by this SideLantern installation.");
        dynamic rules = Rules();
        bool hasTcpRule = VerifyRule(rules, TcpRule, true);
        bool hasUdpRule = VerifyRule(rules, UdpRule, true);
        bool hasTsnetRule = VerifyAppRule(rules, TsnetUdpRule, TsnetPath, true);
        bool hasEasytierUdpRule = VerifyAppRule(rules, EasytierUdpRule, EasytierPath, true);
        bool hasEasytierTcpRule = VerifyAppRule(rules, EasytierTcpRule, EasytierPath, true);
        bool hasDesktopMdnsRule = VerifyAppRule(rules, DesktopMdnsRule, AppPath, true);
        bool hasDesktopMdnsBlockRule = VerifyAppRule(rules, DesktopMdnsBlockRule, AppPath, true);
        if (image != null)
        {
            using (var service = new ServiceController(ServiceName))
            {
                if (service.Status != ServiceControllerStatus.Stopped)
                {
                    if (service.Status != ServiceControllerStatus.StopPending) service.Stop();
                    service.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(20));
                }
            }
            Sc("delete", ServiceName);
        }
        StopProcessesUnder(InstallPath, "side-lantern-tsnet");
        StopProcessesUnder(InstallPath, "side-lantern-easytier");
        if (hasTcpRule) rules.Remove(TcpRule);
        if (hasUdpRule) rules.Remove(UdpRule);
        if (hasTsnetRule) rules.Remove(TsnetUdpRule);
        if (hasEasytierUdpRule) rules.Remove(EasytierUdpRule);
        if (hasEasytierTcpRule) rules.Remove(EasytierTcpRule);
        if (hasDesktopMdnsRule) rules.Remove(DesktopMdnsRule);
        if (hasDesktopMdnsBlockRule) rules.Remove(DesktopMdnsBlockRule);
        Registry.LocalMachine.DeleteSubKey(SetupKey, false);
    }

    private static int ViGemBusStatus()
    {
        string driver = Path.Combine(Environment.SystemDirectory, "drivers", "ViGEmBus.sys");
        using (var existing = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\ViGEmBus"))
        {
            if (existing != null || File.Exists(driver))
            {
                if (existing != null && File.Exists(driver))
                {
                    var version = FileVersionInfo.GetVersionInfo(driver);
                    if (version.FileMajorPart > 1 || (version.FileMajorPart == 1 && version.FileMinorPart >= 17))
                        return 0;
                }
                return 21; // No unattended replacement of an existing shared driver.
            }
        }
        return 10; // The service and driver file are both absent.
    }

    private static int InstallViGemBus()
    {
        VerifyPackage(true);
        int status = ViGemBusStatus();
        if (status != 10) return status;
        VerifyDigest(ViGemInstaller, ViGemSha256);
        // ViGEmBus 1.22.0 deployment switches published in its Windows Package Manager manifest.
        return Run(ViGemInstaller, 150000, "/exenoui", "/qn", "/norestart");
    }

    private static int InstallVdd()
    {
        VerifyPackage(true);
        var package = Path.Combine(InstallPath, "resources", "vdd-driver");
        RequirePath(package);
        VerifyDigest(Path.Combine(package, "MttVDD.inf"), "550D211FE481E74DFE3F9D724ED78BE48B3A9113405965D683D9373E8D672F5D");
        VerifyDigest(Path.Combine(package, "MttVDD.dll"), "C9CA837F57A98FBD43BC416A7F535A95843626E7759EAF85CF0CD7CE334DBB05");
        VerifyDigest(Path.Combine(package, "MttVDD.cat"), "08A0093FC9B2E32B287A6F8A77CA4DE0A31830D29FC33D2B13A918DC859468F6");
        VerifyDigest(Path.Combine(package, "vdd_settings.xml"), "99D5E8A9B8A0D2741F6281C988F7A87E1EAEE738FF8D3A7C14363D915094A6C5");
        return InstallVirtualDisplay.Install(package);
    }

    private static void VerifyDigest(string path, string expected)
    {
        RequirePath(path);
        using (var file = File.OpenRead(path))
        using (var sha = SHA256.Create())
        {
            string digest = BitConverter.ToString(sha.ComputeHash(file)).Replace("-", "");
            if (!String.Equals(digest, expected, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException(Path.GetFileName(path) + " did not pass verification.");
        }
    }

    private static void ReleaseComObject(object comObject)
    {
        if (comObject != null && Marshal.IsComObject(comObject))
            Marshal.FinalReleaseComObject(comObject);
    }

    private static void LaunchViaShellOnSta()
    {
        object shellWindowsObj = null;
        object desktopDispatch = null;
        object shellBrowserObj = null;
        IShellView shellView = null;
        object backgroundDispatch = null;
        object applicationObj = null;
        try
        {
            Type shellWindowsType = Type.GetTypeFromCLSID(ClsidShellWindows, true);
            shellWindowsObj = Activator.CreateInstance(shellWindowsType);
            var shellWindows = (IShellWindows)shellWindowsObj;

            object loc = 0; // CSIDL_DESKTOP
            object locRoot = null;
            int hwnd;
            desktopDispatch = shellWindows.FindWindowSW(ref loc, ref locRoot, SwcDesktop, out hwnd, SwfoNeedDispatch);
            if (desktopDispatch == null)
                throw new InvalidOperationException("No active desktop shell view was found.");

            var serviceProvider = (IServiceProvider)desktopDispatch;
            Guid serviceId = SidTopLevelBrowser;
            Guid browserIid = IidShellBrowser;
            shellBrowserObj = serviceProvider.QueryService(ref serviceId, ref browserIid);
            if (shellBrowserObj == null)
                throw new InvalidOperationException("The desktop shell browser could not be queried.");

            var shellBrowser = (IShellBrowser)shellBrowserObj;
            shellView = shellBrowser.QueryActiveShellView();
            if (shellView == null)
                throw new InvalidOperationException("The active desktop shell view could not be queried.");

            Guid dispatchIid = IidDispatch;
            backgroundDispatch = shellView.GetItemObject(SvgioBackground, ref dispatchIid);
            if (backgroundDispatch == null)
                throw new InvalidOperationException("The desktop folder view could not be queried.");

            var folderView = (IShellFolderViewDual)backgroundDispatch;
            applicationObj = folderView.Application;
            if (applicationObj == null)
                throw new InvalidOperationException("The desktop shell application object could not be queried.");

            var shellDispatch = (IShellDispatch2)applicationObj;
            shellDispatch.ShellExecute(AppPath, "", InstallPath, "open", SwShowNormal);
        }
        finally
        {
            ReleaseComObject(applicationObj);
            ReleaseComObject(backgroundDispatch);
            ReleaseComObject(shellView);
            ReleaseComObject(shellBrowserObj);
            ReleaseComObject(desktopDispatch);
            ReleaseComObject(shellWindowsObj);
        }
    }

    private static void LaunchViaShell()
    {
        Exception staError = null;
        var thread = new Thread(() =>
        {
            try { LaunchViaShellOnSta(); }
            catch (Exception error) { staError = error; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (staError != null)
            throw staError;
    }

    private static void TryEnablePrivilege(IntPtr tokenHandle, string privilegeName)
    {
        Luid luid;
        if (!LookupPrivilegeValue(null, privilegeName, out luid))
            return;
        var privileges = new TokenPrivileges
        {
            PrivilegeCount = 1,
            Privileges = new LuidAndAttributes
            {
                Luid = luid,
                Attributes = SePrivilegeEnabled
            }
        };
        AdjustTokenPrivileges(tokenHandle, false, ref privileges, 0, IntPtr.Zero, IntPtr.Zero);
    }

    private static void EnableTokenLaunchPrivileges()
    {
        IntPtr currentToken;
        if (!OpenProcessToken(GetCurrentProcess(), TokenAdjustPrivileges | TokenQuery, out currentToken))
            return;
        try
        {
            TryEnablePrivilege(currentToken, "SeIncreaseQuotaPrivilege");
            TryEnablePrivilege(currentToken, "SeImpersonatePrivilege");
        }
        finally
        {
            CloseHandle(currentToken);
        }
    }

    private static void LaunchViaShellToken()
    {
        EnableTokenLaunchPrivileges();
        IntPtr shellWindow = GetShellWindow();
        if (shellWindow == IntPtr.Zero)
            throw new InvalidOperationException("No active desktop shell was found to launch SideLantern.");
        uint shellPid;
        GetWindowThreadProcessId(shellWindow, out shellPid);
        if (shellPid == 0)
            throw new Win32Exception(Marshal.GetLastWin32Error());

        IntPtr shellProcess = IntPtr.Zero;
        IntPtr shellToken = IntPtr.Zero;
        IntPtr primaryToken = IntPtr.Zero;
        IntPtr environment = IntPtr.Zero;
        var processInfo = new ProcessInformation();
        try
        {
            shellProcess = OpenProcess(ProcessQueryInformation, false, shellPid);
            if (shellProcess == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (!OpenProcessToken(shellProcess, TokenDuplicate | TokenQuery, out shellToken))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            uint access = TokenQuery | TokenAssignPrimary | TokenDuplicate | TokenAdjustDefault | TokenAdjustSessionId;
            if (!DuplicateTokenEx(shellToken, access, IntPtr.Zero, SecurityImpersonation, TokenPrimary, out primaryToken))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (!CreateEnvironmentBlock(out environment, primaryToken, false))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            var startup = new StartupInfo { cb = Marshal.SizeOf(typeof(StartupInfo)) };
            var commandLine = new StringBuilder(Quote(AppPath));
            if (!CreateProcessWithTokenW(primaryToken, 0, AppPath, commandLine, CreateUnicodeEnvironment,
                environment, InstallPath, ref startup, out processInfo))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally
        {
            if (processInfo.hThread != IntPtr.Zero) CloseHandle(processInfo.hThread);
            if (processInfo.hProcess != IntPtr.Zero) CloseHandle(processInfo.hProcess);
            if (environment != IntPtr.Zero) DestroyEnvironmentBlock(environment);
            if (primaryToken != IntPtr.Zero) CloseHandle(primaryToken);
            if (shellToken != IntPtr.Zero) CloseHandle(shellToken);
            if (shellProcess != IntPtr.Zero) CloseHandle(shellProcess);
        }
    }

    private static void LaunchApp()
    {
        VerifyPackage(true);
        try
        {
            LaunchViaShell();
        }
        catch (Exception shellError)
        {
            try
            {
                LaunchViaShellToken();
            }
            catch (Exception tokenError)
            {
                throw new InvalidOperationException(
                    "SideLantern could not be launched via the desktop shell (" + shellError.Message +
                    ") or shell token fallback (" + tokenError.Message + ").", tokenError);
            }
        }
    }

    private static int Main(string[] args)
    {
        try
        {
            if (args.Length == 2 && args[0] == "validate-dir") { ProtectedInstallPath.ValidateNew(args[1]); return 0; }
            if (args.Length == 2 && args[0] == "validate-upgrade-dir") { ValidateUpgradeDir(args[1]); return 0; }
            if (args.Length == 2 && args[0] == "prepare-upgrade") { PrepareUpgrade(args[1]); return 0; }
            if (args.Length == 2 && args[0] == "create-dir") { ProtectedInstallPath.Create(args[1]); return 0; }
            if (args.Length != 1) return 2;
            switch (args[0])
            {
                case "install": Install(); return 0;
                case "uninstall": Uninstall(); return 0;
                case "launch-app": LaunchApp(); return 0;
                case "vigem-status": return ViGemBusStatus();
                case "vigem": return InstallViGemBus();
                case "vdd-status": return InstallVirtualDisplay.Status();
                case "vdd": return InstallVdd();
                default: return 2;
            }
        }
        catch (RecoveryRequiredException error)
        {
            Console.Error.WriteLine(error.InnerException.Message);
            Console.Error.WriteLine(error.Message);
            return 3;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error.Message);
            return 1;
        }
    }
}
