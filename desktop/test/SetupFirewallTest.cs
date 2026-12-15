using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;

public static class SetupFirewallTest
{
    // Receive the real Windows firewall rule object without registering it with the firewall.
    public sealed class RecordingRules
    {
        public object Rule { get; private set; }
        public List<object> Rules { get; private set; }
        public RecordingRules() { Rules = new List<object>(); }
        public void Add(object rule) { Rules.Add(rule); Rule = rule; }
    }

    public static int Main(string[] args)
    {
        if (args.Length != 1)
        {
            Console.Error.WriteLine("Usage: SetupFirewallTest.exe <path to SetupSupport.exe>");
            return 2;
        }
        try
        {
            var setup = Assembly.LoadFrom(Path.GetFullPath(args[0]));
            var setupType = setup.GetType("SetupSupport", true);
            var add = setupType.GetMethod("AddRule", BindingFlags.Static | BindingFlags.NonPublic);
            var addApp = setupType.GetMethod("AddAppRule", BindingFlags.Static | BindingFlags.NonPublic);
            var addDesktop = setupType.GetMethod("AddDesktopMdnsRule", BindingFlags.Static | BindingFlags.NonPublic);
            var addDesktopBlock = setupType.GetMethod("AddDesktopMdnsBlockRule", BindingFlags.Static | BindingFlags.NonPublic);
            string resourcesDir = Path.GetDirectoryName(setup.Location);
            string engineDir = Path.Combine(resourcesDir, "engine");
            string engine = Path.Combine(engineDir, "sunshine.exe");
            string tsnet = Path.Combine(engineDir, "side-lantern-tsnet.exe");
            string app = Path.Combine(Path.GetDirectoryName(resourcesDir), "SideLantern.exe");
            Verify(add, engine, "SideLantern-Host-In-TCP", 6, "47984,47989,48010");
            Verify(add, engine, "SideLantern-Host-In-UDP", 17, "47998-48000,48002");
            VerifyApp(addApp, tsnet, "SideLantern-Tsnet-In-UDP", 17, "41642-41649");
            VerifyDesktop(addDesktop, app, "SideLantern-Desktop-In-UDP-5353", 1, 0x3, "LocalSubnet");
            VerifyDesktop(addDesktopBlock, app, "SideLantern-Desktop-Block-Public-UDP-5353", 0, 0x4, "*");
            Console.WriteLine("All SideLantern firewall rules allow direct streaming and tsnet UDP hole punching on all profiles, and desktop LAN discovery on private/domain profiles only.");
            return 0;
        }
        catch (Exception error)
        {
            var cause = error.InnerException ?? error;
            Console.Error.WriteLine(cause.GetType().Name + ": " + cause.Message);
            return 1;
        }
    }

    private static void Verify(MethodInfo add, string engine, string name, int protocol, string ports)
    {
        var rules = new RecordingRules();
        add.Invoke(null, new object[] { rules, name, protocol, ports });
        AssertRule(rules.Rule, engine, name, protocol, ports);
    }

    private static void VerifyApp(MethodInfo addApp, string appPath, string name, int protocol, string ports)
    {
        var rules = new RecordingRules();
        addApp.Invoke(null, new object[] { rules, name, appPath, protocol, ports });
        AssertRule(rules.Rule, appPath, name, protocol, ports);
    }

    private static void AssertRule(dynamic rule, string appPath, string name, int protocol, string ports)
    {
        if (rule.Name != name || rule.Grouping != "SideLantern Windows Host" || rule.ApplicationName != appPath ||
            rule.Protocol != protocol || rule.LocalPorts != ports || rule.Direction != 1 || rule.Action != 1 ||
            rule.RemoteAddresses != "*" || rule.Profiles != 0x7fffffff || !rule.Enabled)
            throw new InvalidOperationException("Unexpected firewall defaults for " + name + " (remote addresses: " + rule.RemoteAddresses + ", profiles: " + rule.Profiles + ").");
    }

    private static void VerifyDesktop(MethodInfo add, string appPath, string name, int action, int profiles, string remoteAddresses)
    {
        var rules = new RecordingRules();
        add.Invoke(null, new object[] { rules, appPath });
        dynamic rule = rules.Rule;
        if (rule.Name != name || rule.Grouping != "SideLantern Windows Host" || rule.ApplicationName != appPath ||
            rule.Protocol != 17 || rule.LocalPorts != "5353" || rule.Direction != 1 || rule.Action != action ||
            rule.RemoteAddresses != remoteAddresses || rule.Profiles != profiles || !rule.Enabled)
            throw new InvalidOperationException("Unexpected desktop LAN discovery firewall defaults for " + name + " (action: " + rule.Action + ", remote addresses: " + rule.RemoteAddresses + ", profiles: " + rule.Profiles + ").");
    }
}
