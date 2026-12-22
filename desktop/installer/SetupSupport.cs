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
    private const string BootTaskName = "QLink-EasyTier-Boot";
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
    private static readonly string BootConfigPath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "QLink", "easytier-boot.json");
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

    private static void RegisterEasyTierBootTask()
    {
        string schtasks = Path.Combine(Environment.SystemDirectory, "schtasks.exe");
        string taskRun = Quote(SetupPath) + " easytier-boot";
        int code = Run(schtasks, 15000, "/Create", "/TN", BootTaskName, "/SC", "ONSTART", "/RU", "SYSTEM", "/RL", "HIGHEST", "/F", "/TR", taskRun);
        if (code != 0) throw new Win32Exception(code, "Failed to register " + BootTaskName + " boot task (" + code + ").");
    }

    private static void RemoveEasyTierBootTask()
    {
        string schtasks = Path.Combine(Environment.SystemDirectory, "schtasks.exe");
        Run(schtasks, 15000, "/End", "/TN", BootTaskName);
        Run(schtasks, 15000, "/Delete", "/TN", BootTaskName, "/F");
    }

    private static bool IsDesktopAppRunning()
    {
        foreach (var process in Process.GetProcessesByName("SideLantern"))
        {
            using (process)
            {
                try
                {
                    if (String.Equals(process.MainModule.FileName, AppPath, StringComparison.OrdinalIgnoreCase))
                        return true;
                }
                catch (Exception)
                {
                }
            }
        }
        return false;
    }

    private static void RunEasyTierBoot()
    {
        if (!File.Exists(EasytierPath) || !File.Exists(BootConfigPath)) return;
        if (IsDesktopAppRunning()) return;
        string raw = File.ReadAllText(BootConfigPath, Encoding.UTF8).Trim();
        if (String.IsNullOrWhiteSpace(raw)) return;
        if (raw.IndexOf("\"enabled\":true", StringComparison.OrdinalIgnoreCase) < 0 &&
            raw.IndexOf("\"enabled\": true", StringComparison.OrdinalIgnoreCase) < 0)
            return;
        string singleLine = raw.Replace("\r", " ").Replace("\n", " ");
        var psi = new ProcessStartInfo(EasytierPath)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            WorkingDirectory = Path.GetDirectoryName(EasytierPath)
        };
        using (var proc = Process.Start(psi))
        {
            if (proc == null) return;
            proc.StandardInput.WriteLine(singleLine);
            proc.StandardInput.Flush();
            while (!proc.WaitForExit(3000))
            {
                if (IsDesktopAppRunning())
                {
                    try
                    {
                        proc.StandardInput.WriteLine("{\"type\":\"stop\"}");
                        proc.StandardInput.Flush();
                        proc.StandardInput.Close();
                    }
                    catch (Exception)
                    {
                    }
                    if (!proc.WaitForExit(3000))
                    {
                        try { proc.Kill(); } catch (Exception) {}
                    }
                    return;
                }
            }
        }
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

    private enum RuleOwnership
    {
        Absent,
        OwnedExact,
        OwnedStale
    }

    private static string NormalizeRulePath(string path)
    {
        if (String.IsNullOrWhiteSpace(path)) return "";
        string expanded = Environment.ExpandEnvironmentVariables(path.Trim());
        try
        {
            return Path.GetFullPath(expanded);
        }
        catch (ArgumentException)
        {
            return expanded;
        }
        catch (NotSupportedException)
        {
            return expanded;
        }
        catch (PathTooLongException)
        {
            return expanded;
        }
    }

    private static bool IsOwnedBySideLantern(dynamic rule, string expectedAppPath)
    {
        if (String.Equals((string)rule.Grouping, FirewallGroup, StringComparison.Ordinal))
            return true;
        if (String.IsNullOrWhiteSpace(expectedAppPath))
            return false;
        string normalizedExpected = NormalizeRulePath(expectedAppPath);
        if (String.IsNullOrWhiteSpace(normalizedExpected))
            return false;
        return String.Equals(NormalizeRulePath((string)rule.ApplicationName), normalizedExpected, StringComparison.OrdinalIgnoreCase);
    }

    private static RuleOwnership InspectRule(dynamic rules, string name, bool allowExactReuse)
    {
        return InspectAppRule(rules, name, EnginePath, allowExactReuse);
    }

    private static RuleOwnership InspectAppRule(dynamic rules, string name, string appPath, bool allowExactReuse)
    {
        string expectedNormalized = NormalizeRulePath(appPath);
        int ownedCount = 0;
        bool exactPath = true;
        bool exactGrouping = true;
        bool allEnabled = true;
        foreach (dynamic rule in (IEnumerable)rules)
        {
            if (!String.Equals((string)rule.Name, name, StringComparison.OrdinalIgnoreCase)) continue;
            if (!IsOwnedBySideLantern(rule, appPath))
            {
                string ruleApp = (string)rule.ApplicationName;
                string ruleGroup = (string)rule.Grouping;
                throw new InvalidOperationException(
                    "A different application owns the firewall rule " + name +
                    " (application: " + (String.IsNullOrEmpty(ruleApp) ? "<none>" : ruleApp) +
                    ", grouping: " + (String.IsNullOrEmpty(ruleGroup) ? "<none>" : ruleGroup) + ").");
            }
            ownedCount++;
            if (String.IsNullOrEmpty(expectedNormalized) ||
                !String.Equals(NormalizeRulePath((string)rule.ApplicationName), expectedNormalized, StringComparison.OrdinalIgnoreCase))
                exactPath = false;
            if (!String.Equals((string)rule.Grouping, FirewallGroup, StringComparison.Ordinal))
                exactGrouping = false;
            if (!(bool)rule.Enabled)
                allEnabled = false;
        }
        if (ownedCount == 0) return RuleOwnership.Absent;
        if (allowExactReuse && ownedCount == 1 && exactPath && exactGrouping && allEnabled)
            return RuleOwnership.OwnedExact;
        return RuleOwnership.OwnedStale;
    }

    /// @brief Return the stored spelling of the first matching rule, or null if absent.
    private static string FindRuleName(dynamic rules, string name)
    {
        foreach (dynamic rule in (IEnumerable)rules)
        {
            string storedName = (string)rule.Name;
            if (String.Equals(storedName, name, StringComparison.OrdinalIgnoreCase))
                return storedName;
        }
        return null;
    }

    /// @brief Remove each match by its exact name after enumeration has ended.
    private static void RemoveAllRulesByName(dynamic rules, string name)
    {
        for (int i = 0; i < 64; i++)
        {
            string matchedName = FindRuleName(rules, name);
            if (matchedName == null) return;
            rules.Remove(matchedName);
        }
        if (FindRuleName(rules, name) != null)
            throw new InvalidOperationException("Unable to remove existing firewall rule " + name + ".");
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
        RuleOwnership tcpRuleState = InspectRule(rules, TcpRule, isUpgrade);
        RuleOwnership udpRuleState = InspectRule(rules, UdpRule, isUpgrade);
        RuleOwnership tsnetRuleState = InspectAppRule(rules, TsnetUdpRule, TsnetPath, isUpgrade);
        RuleOwnership easytierUdpRuleState = InspectAppRule(rules, EasytierUdpRule, EasytierPath, isUpgrade);
        RuleOwnership easytierTcpRuleState = InspectAppRule(rules, EasytierTcpRule, EasytierPath, isUpgrade);
        RuleOwnership desktopMdnsRuleState = InspectAppRule(rules, DesktopMdnsRule, AppPath, isUpgrade);
        RuleOwnership desktopMdnsBlockRuleState = InspectAppRule(rules, DesktopMdnsBlockRule, AppPath, isUpgrade);
        bool createdService = false, createdBootTask = false, createdTcp = false, createdUdp = false, createdTsnet = false,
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
            if (File.Exists(EasytierPath))
            {
                RegisterEasyTierBootTask();
                createdBootTask = true;
            }
            if (tcpRuleState != RuleOwnership.OwnedExact)
            {
                if (tcpRuleState == RuleOwnership.OwnedStale)
                    RemoveAllRulesByName(rules, TcpRule);
                AddRule(rules, TcpRule, 6, "47984,47989,48010");
                createdTcp = true;
            }
            if (udpRuleState != RuleOwnership.OwnedExact)
            {
                if (udpRuleState == RuleOwnership.OwnedStale)
                    RemoveAllRulesByName(rules, UdpRule);
                AddRule(rules, UdpRule, 17, "47998-48000,48002");
                createdUdp = true;
            }
            if (tsnetRuleState != RuleOwnership.OwnedExact)
            {
                if (tsnetRuleState == RuleOwnership.OwnedStale)
                    RemoveAllRulesByName(rules, TsnetUdpRule);
                if (File.Exists(TsnetPath))
                {
                    AddAppRule(rules, TsnetUdpRule, TsnetPath, 17, TsnetUdpPorts);
                    createdTsnet = true;
                }
            }
            if (easytierUdpRuleState != RuleOwnership.OwnedExact)
            {
                if (easytierUdpRuleState == RuleOwnership.OwnedStale)
                    RemoveAllRulesByName(rules, EasytierUdpRule);
                if (File.Exists(EasytierPath))
                {
                    AddAppRule(rules, EasytierUdpRule, EasytierPath, 17, "*");
                    createdEasytierUdp = true;
                }
            }
            if (easytierTcpRuleState != RuleOwnership.OwnedExact)
            {
                if (easytierTcpRuleState == RuleOwnership.OwnedStale)
                    RemoveAllRulesByName(rules, EasytierTcpRule);
                if (File.Exists(EasytierPath))
                {
                    AddAppRule(rules, EasytierTcpRule, EasytierPath, 6, "*");
                    createdEasytierTcp = true;
                }
            }
            if (desktopMdnsRuleState != RuleOwnership.OwnedExact)
            {
                if (desktopMdnsRuleState == RuleOwnership.OwnedStale)
                    RemoveAllRulesByName(rules, DesktopMdnsRule);
                AddDesktopMdnsRule(rules, AppPath);
                createdDesktopMdns = true;
            }
            if (desktopMdnsBlockRuleState != RuleOwnership.OwnedExact)
            {
                if (desktopMdnsBlockRuleState == RuleOwnership.OwnedStale)
                    RemoveAllRulesByName(rules, DesktopMdnsBlockRule);
                AddDesktopMdnsBlockRule(rules, AppPath);
                createdDesktopMdnsBlock = true;
            }
        }
        catch (Exception cause)
        {
            bool rolledBack = true;
            if (createdDesktopMdnsBlock) rolledBack &= TryCleanup(() => RemoveAllRulesByName(rules, DesktopMdnsBlockRule));
            if (createdDesktopMdns) rolledBack &= TryCleanup(() => RemoveAllRulesByName(rules, DesktopMdnsRule));
            if (createdEasytierTcp) rolledBack &= TryCleanup(() => RemoveAllRulesByName(rules, EasytierTcpRule));
            if (createdEasytierUdp) rolledBack &= TryCleanup(() => RemoveAllRulesByName(rules, EasytierUdpRule));
            if (createdTsnet) rolledBack &= TryCleanup(() => RemoveAllRulesByName(rules, TsnetUdpRule));
            if (createdUdp) rolledBack &= TryCleanup(() => RemoveAllRulesByName(rules, UdpRule));
            if (createdTcp) rolledBack &= TryCleanup(() => RemoveAllRulesByName(rules, TcpRule));
            if (createdBootTask) rolledBack &= TryCleanup(RemoveEasyTierBootTask);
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
        RuleOwnership tcpRuleState = InspectRule(rules, TcpRule, true);
        RuleOwnership udpRuleState = InspectRule(rules, UdpRule, true);
        RuleOwnership tsnetRuleState = InspectAppRule(rules, TsnetUdpRule, TsnetPath, true);
        RuleOwnership easytierUdpRuleState = InspectAppRule(rules, EasytierUdpRule, EasytierPath, true);
        RuleOwnership easytierTcpRuleState = InspectAppRule(rules, EasytierTcpRule, EasytierPath, true);
        RuleOwnership desktopMdnsRuleState = InspectAppRule(rules, DesktopMdnsRule, AppPath, true);
        RuleOwnership desktopMdnsBlockRuleState = InspectAppRule(rules, DesktopMdnsBlockRule, AppPath, true);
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
        RemoveEasyTierBootTask();
        StopProcessesUnder(InstallPath, "side-lantern-tsnet");
        StopProcessesUnder(InstallPath, "side-lantern-easytier");
        if (tcpRuleState != RuleOwnership.Absent) RemoveAllRulesByName(rules, TcpRule);
        if (udpRuleState != RuleOwnership.Absent) RemoveAllRulesByName(rules, UdpRule);
        if (tsnetRuleState != RuleOwnership.Absent) RemoveAllRulesByName(rules, TsnetUdpRule);
        if (easytierUdpRuleState != RuleOwnership.Absent) RemoveAllRulesByName(rules, EasytierUdpRule);
        if (easytierTcpRuleState != RuleOwnership.Absent) RemoveAllRulesByName(rules, EasytierTcpRule);
        if (desktopMdnsRuleState != RuleOwnership.Absent) RemoveAllRulesByName(rules, DesktopMdnsRule);
        if (desktopMdnsBlockRuleState != RuleOwnership.Absent) RemoveAllRulesByName(rules, DesktopMdnsBlockRule);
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
        VerifyDigest(Path.Combine(package, "vdd_settings.xml"), "A04A450AC87E18A4434C9AF509FCFCAD59F8B2EBFCDE2B76DDBB0C21A39CAA58");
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

    private static void CleanupLegacyQLinkV4()
    {
        Console.WriteLine("Checking for legacy QLink v4 / Apollo / Moonlight installations...");

        // 1. Preserve legacy QLink v4 config.json for first-run v5.0 migration before running any uninstaller.
        TryCleanup(() =>
        {
            string sessionUserProfile = ResolveActiveUserProfile();
            if (!String.IsNullOrWhiteSpace(sessionUserProfile))
            {
                string legacyCfg = Path.Combine(sessionUserProfile, "AppData", "Roaming", "QLink", "config.json");
                if (File.Exists(legacyCfg))
                {
                    string backupDir = Path.Combine(
                        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "QLink");
                    Directory.CreateDirectory(backupDir);
                    File.Copy(legacyCfg, Path.Combine(backupDir, "legacy-v4-config.json"), true);
                    Console.WriteLine("Preserved legacy QLink v4 config.json for automatic migration.");
                }
            }
        });

        // 2. Stop legacy processes outside our current $INSTDIR.
        foreach (string procName in new[] { "QLink", "apollo", "Moonlight", "easytier-core" })
        {
            TryCleanup(() =>
            {
                foreach (var proc in Process.GetProcessesByName(procName))
                {
                    using (proc)
                    {
                        try
                        {
                            string exe = proc.MainModule != null ? proc.MainModule.FileName : "";
                            if (!String.IsNullOrEmpty(exe) &&
                                exe.StartsWith(InstallPath, StringComparison.OrdinalIgnoreCase))
                                continue;
                            proc.Kill();
                            proc.WaitForExit(3000);
                        }
                        catch {}
                    }
                }
            });
        }

        // 3. Remove legacy scheduled tasks & Apollo service if present.
        foreach (string taskName in new[] { "QLink-EasyTier-AutoStart", "QLink-AutoStart", "QLink-EasyTier", "QLinkBoot" })
        {
            TryCleanup(() => RunCommandIgnoreExit("schtasks.exe", "/Delete /TN \"" + taskName + "\" /F"));
        }
        TryCleanup(() =>
        {
            using (var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\ApolloService"))
            {
                if (key != null)
                {
                    RunCommandIgnoreExit("sc.exe", "stop ApolloService");
                    RunCommandIgnoreExit("sc.exe", "delete ApolloService");
                }
            }
        });

        // 4. Silently uninstall legacy QLink v4, Apollo, and Moonlight.
        string userProfile = ResolveActiveUserProfile();
        if (!String.IsNullOrWhiteSpace(userProfile))
        {
            string legacyQLinkDir = Path.Combine(userProfile, "AppData", "Local", "Programs", "QLink");
            string legacyQLinkUninst = Path.Combine(legacyQLinkDir, "Uninstall QLink.exe");
            if (File.Exists(legacyQLinkUninst))
                TryCleanup(() => RunCommandIgnoreExit(legacyQLinkUninst, "/S"));
            if (Directory.Exists(legacyQLinkDir))
                TryCleanup(() => Directory.Delete(legacyQLinkDir, true));
        }

        string programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        foreach (string uninst in new[]
        {
            Path.Combine(programFiles, "Apollo", "Uninstall.exe"),
            Path.Combine(programFiles, "Moonlight Game Streaming", "Uninstall.exe")
        })
        {
            if (File.Exists(uninst))
                TryCleanup(() => RunCommandIgnoreExit(uninst, "/S"));
        }

        // 5. Remove leftover legacy shortcuts (Apollo, Moonlight, SideLantern, duplicate user Desktop QLink.lnk).
        var shortcutPaths = new System.Collections.Generic.List<string>
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonDesktopDirectory), "Apollo.lnk"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonDesktopDirectory), "Moonlight.lnk"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonDesktopDirectory), "SideLantern.lnk")
        };
        if (!String.IsNullOrWhiteSpace(userProfile))
        {
            shortcutPaths.Add(Path.Combine(userProfile, "Desktop", "Apollo.lnk"));
            shortcutPaths.Add(Path.Combine(userProfile, "Desktop", "Moonlight.lnk"));
            shortcutPaths.Add(Path.Combine(userProfile, "Desktop", "SideLantern.lnk"));
            shortcutPaths.Add(Path.Combine(userProfile, "Desktop", "QLink.lnk"));
        }
        foreach (string lnk in shortcutPaths)
        {
            if (File.Exists(lnk))
                TryCleanup(() => File.Delete(lnk));
        }
    }

    private static string ResolveActiveUserProfile()
    {
        try
        {
            int session = Process.GetCurrentProcess().SessionId;
            string name = SessionValue(session, 5);
            if (!String.IsNullOrWhiteSpace(name))
            {
                string candidate = Path.Combine(
                    Path.GetPathRoot(Environment.SystemDirectory) ?? @"C:\", "Users", name);
                if (Directory.Exists(candidate))
                    return candidate;
            }
        }
        catch {}
        return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    }

    private static void RunCommandIgnoreExit(string fileName, string arguments)
    {
        var psi = new ProcessStartInfo(fileName, arguments)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            WindowStyle = ProcessWindowStyle.Hidden
        };
        using (var proc = Process.Start(psi))
        {
            if (proc != null) proc.WaitForExit(15000);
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
                case "cleanup-legacy": CleanupLegacyQLinkV4(); return 0;
                case "launch-app": LaunchApp(); return 0;
                case "easytier-boot": RunEasyTierBoot(); return 0;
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
