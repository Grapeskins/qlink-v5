using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Reflection;

public static class SetupFirewallTest
{
    private const string FirewallGroup = "QLink Windows Host";
    private const string LegacyFirewallGroup = "SideLantern Windows Host";
    private const string EasytierUdpRule = "QLink-EasyTier-In-UDP";
    private const string EasytierTcpRule = "QLink-EasyTier-In-TCP";

    // Receive the real Windows firewall rule object without registering it with the firewall.
    public sealed class RecordingRules
    {
        public object Rule { get; private set; }
        public List<object> Rules { get; private set; }
        public RecordingRules() { Rules = new List<object>(); }
        public void Add(object rule) { Rules.Add(rule); Rule = rule; }
    }

    public sealed class MockRule
    {
        public string Name { get; set; }
        public string Grouping { get; set; }
        public string ApplicationName { get; set; }
        public bool Enabled { get; set; }

        public MockRule(string name, string grouping, string applicationName, bool enabled)
        {
            Name = name;
            Grouping = grouping;
            ApplicationName = applicationName;
            Enabled = enabled;
        }
    }

    public sealed class MockRules : IEnumerable
    {
        public List<MockRule> Items { get; private set; }
        public bool RefuseRemoval { get; set; }

        public MockRules()
        {
            Items = new List<MockRule>();
        }

        public void Add(MockRule rule)
        {
            Items.Add(rule);
        }

        // Mirror INetFwRules.Remove(string): removes at most one matching rule per call.
        public void Remove(string name)
        {
            if (RefuseRemoval) return;
            for (int i = 0; i < Items.Count; i++)
            {
                if (String.Equals(Items[i].Name, name, StringComparison.Ordinal))
                {
                    Items.RemoveAt(i);
                    return;
                }
            }
        }

        public IEnumerator GetEnumerator()
        {
            return Items.GetEnumerator();
        }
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
            var inspectAppRule = setupType.GetMethod("InspectAppRule", BindingFlags.Static | BindingFlags.NonPublic);
            var removeAllRules = setupType.GetMethod("RemoveAllRulesByName", BindingFlags.Static | BindingFlags.NonPublic);
            var removeLegacyRules = setupType.GetMethod("RemoveOwnedLegacyFirewallRules", BindingFlags.Static | BindingFlags.NonPublic);
            if (add == null || addApp == null || addDesktop == null || addDesktopBlock == null ||
                inspectAppRule == null || removeAllRules == null || removeLegacyRules == null)
                throw new InvalidOperationException("Required SetupSupport firewall methods were not found.");

            string resourcesDir = Path.GetDirectoryName(setup.Location);
            string engineDir = Path.Combine(resourcesDir, "engine");
            string engine = Path.Combine(engineDir, "sunshine.exe");
            string tsnet = Path.Combine(engineDir, "side-lantern-tsnet.exe");
            string easytier = Path.Combine(engineDir, "side-lantern-easytier.exe");
            string app = Path.Combine(Path.GetDirectoryName(resourcesDir), "QLink.exe");

            Verify(add, engine, "QLink-Host-In-TCP", 6, "47984,47989,48010");
            Verify(add, engine, "QLink-Host-In-UDP", 17, "47998-48000,48002");
            VerifyApp(addApp, tsnet, "QLink-Tsnet-In-UDP", 17, "41642-41649");
            VerifyApp(addApp, easytier, EasytierUdpRule, 17, "*");
            VerifyApp(addApp, easytier, EasytierTcpRule, 6, "*");
            VerifyDesktop(addDesktop, app, "QLink-Desktop-In-UDP-5353", 1, 0x3, "LocalSubnet");
            VerifyDesktop(addDesktopBlock, app, "QLink-Desktop-Block-Public-UDP-5353", 0, 0x4, "*");

            VerifyOwnershipAndRemoval(inspectAppRule, removeAllRules, removeLegacyRules, easytier);

            Console.WriteLine("All QLink firewall rules and ownership reclamation tests passed.");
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
        if (rule.Name != name || rule.Grouping != FirewallGroup || rule.ApplicationName != appPath ||
            rule.Protocol != protocol || rule.LocalPorts != ports || rule.Direction != 1 || rule.Action != 1 ||
            rule.RemoteAddresses != "*" || rule.Profiles != 0x7fffffff || !rule.Enabled)
            throw new InvalidOperationException("Unexpected firewall defaults for " + name + " (remote addresses: " + rule.RemoteAddresses + ", profiles: " + rule.Profiles + ").");
    }

    private static void VerifyDesktop(MethodInfo add, string appPath, string name, int action, int profiles, string remoteAddresses)
    {
        var rules = new RecordingRules();
        add.Invoke(null, new object[] { rules, appPath });
        dynamic rule = rules.Rule;
        if (rule.Name != name || rule.Grouping != FirewallGroup || rule.ApplicationName != appPath ||
            rule.Protocol != 17 || rule.LocalPorts != "5353" || rule.Direction != 1 || rule.Action != action ||
            rule.RemoteAddresses != remoteAddresses || rule.Profiles != profiles || !rule.Enabled)
            throw new InvalidOperationException("Unexpected desktop LAN discovery firewall defaults for " + name + " (action: " + rule.Action + ", remote addresses: " + rule.RemoteAddresses + ", profiles: " + rule.Profiles + ").");
    }

    private static string InvokeInspect(MethodInfo inspectAppRule, MockRules rules, string name, string appPath, bool allowExactReuse)
    {
        object state = inspectAppRule.Invoke(null, new object[] { rules, name, appPath, allowExactReuse });
        return state == null ? "" : state.ToString();
    }

    private static void AssertState(string scenario, string actual, string expected)
    {
        if (!String.Equals(actual, expected, StringComparison.Ordinal))
            throw new InvalidOperationException("Ownership test failed for '" + scenario + "': expected " + expected + ", got " + actual + ".");
    }

    private static void AssertForeignRejected(MethodInfo inspectAppRule, MockRules rules, string name, string appPath, bool allowExactReuse, string expectedApp, string expectedGroup)
    {
        try
        {
            inspectAppRule.Invoke(null, new object[] { rules, name, appPath, allowExactReuse });
        }
        catch (TargetInvocationException error)
        {
            var invalidOp = error.InnerException as InvalidOperationException;
            if (invalidOp == null)
                throw new InvalidOperationException("Expected InvalidOperationException for foreign rule, got " + (error.InnerException == null ? "null" : error.InnerException.GetType().Name) + ".");
            string message = invalidOp.Message ?? "";
            if (message.IndexOf("A different application owns the firewall rule", StringComparison.Ordinal) < 0 ||
                message.IndexOf(name, StringComparison.Ordinal) < 0 ||
                message.IndexOf(expectedApp, StringComparison.Ordinal) < 0 ||
                message.IndexOf(expectedGroup, StringComparison.Ordinal) < 0)
                throw new InvalidOperationException("Foreign rule diagnostic message missing details: " + message);
            return;
        }
        throw new InvalidOperationException("Expected foreign rule '" + name + "' to throw InvalidOperationException (allowExactReuse=" + allowExactReuse + ").");
    }

    private static void VerifyOwnershipAndRemoval(MethodInfo inspectAppRule, MethodInfo removeAllRules, MethodInfo removeLegacyRules, string easytier)
    {
        // 1. Absent when no rule matches.
        var emptyRules = new MockRules();
        emptyRules.Add(new MockRule("Unrelated-Rule", "OtherGroup", @"C:\Other\unrelated.exe", true));
        AssertState("absent-upgrade", InvokeInspect(inspectAppRule, emptyRules, EasytierUdpRule, easytier, true), "Absent");
        AssertState("absent-fresh", InvokeInspect(inspectAppRule, emptyRules, EasytierUdpRule, easytier, false), "Absent");

        // 2. OwnedExact on upgrade with 1 enabled rule matching appPath and FirewallGroup,
        //    including case-insensitive path and %SystemDrive% environment variable expansion.
        var exactRules = new MockRules();
        exactRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, true));
        AssertState("owned-exact-direct", InvokeInspect(inspectAppRule, exactRules, EasytierUdpRule, easytier, true), "OwnedExact");

        string systemDrive = Environment.GetEnvironmentVariable("SystemDrive");
        if (String.IsNullOrEmpty(systemDrive)) systemDrive = "C:";
        string expectedEnvPath = systemDrive + @"\Program Files\SideLantern\resources\engine\side-lantern-easytier.exe";
        string ruleEnvPath = @"%SystemDrive%\program files\sidelantern\resources\engine\side-lantern-easytier.exe";
        var envRules = new MockRules();
        envRules.Add(new MockRule(EasytierUdpRule.ToLowerInvariant(), FirewallGroup, ruleEnvPath, true));
        AssertState("owned-exact-env-case", InvokeInspect(inspectAppRule, envRules, EasytierUdpRule, expectedEnvPath, true), "OwnedExact");

        // 3. OwnedStale on fresh install (allowExactReuse=false) with orphaned SideLantern rule.
        var orphanRules = new MockRules();
        orphanRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, true));
        AssertState("owned-stale-fresh-orphan", InvokeInspect(inspectAppRule, orphanRules, EasytierUdpRule, easytier, false), "OwnedStale");

        // 4. OwnedStale on upgrade when rule points to an old install directory.
        var movedRules = new MockRules();
        movedRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, @"D:\OldSideLantern\resources\engine\side-lantern-easytier.exe", true));
        AssertState("owned-stale-moved-path", InvokeInspect(inspectAppRule, movedRules, EasytierUdpRule, easytier, true), "OwnedStale");

        // 5. OwnedStale when duplicate SideLantern rules exist (count == 2) and RemoveAllRulesByName removes ALL duplicates.
        var duplicateRules = new MockRules();
        duplicateRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, true));
        duplicateRules.Add(new MockRule("Keep-Other-Rule", "OtherGroup", @"C:\Other\keep.exe", true));
        duplicateRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, @"D:\OldSideLantern\resources\engine\side-lantern-easytier.exe", true));
        AssertState("owned-stale-duplicates", InvokeInspect(inspectAppRule, duplicateRules, EasytierUdpRule, easytier, true), "OwnedStale");
        removeAllRules.Invoke(null, new object[] { duplicateRules, EasytierUdpRule });
        if (duplicateRules.Items.Count != 1 || !String.Equals(duplicateRules.Items[0].Name, "Keep-Other-Rule", StringComparison.Ordinal))
            throw new InvalidOperationException("RemoveAllRulesByName failed to remove all duplicates while preserving unrelated rules (remaining: " + duplicateRules.Items.Count + ").");

        var mixedCaseRules = new MockRules();
        mixedCaseRules.Add(new MockRule(EasytierUdpRule.ToLowerInvariant(), FirewallGroup, easytier, true));
        mixedCaseRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, true));
        AssertState("owned-stale-mixed-case", InvokeInspect(inspectAppRule, mixedCaseRules, EasytierUdpRule, easytier, true), "OwnedStale");
        removeAllRules.Invoke(null, new object[] { mixedCaseRules, EasytierUdpRule });
        if (mixedCaseRules.Items.Count != 0)
            throw new InvalidOperationException("RemoveAllRulesByName left a mixed-case duplicate behind.");

        var stubbornRules = new MockRules();
        stubbornRules.RefuseRemoval = true;
        stubbornRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, true));
        bool stubbornThrew = false;
        try
        {
            removeAllRules.Invoke(null, new object[] { stubbornRules, EasytierUdpRule });
        }
        catch (TargetInvocationException error)
        {
            var invalidOp = error.InnerException as InvalidOperationException;
            if (invalidOp != null && (invalidOp.Message ?? "").IndexOf("Unable to remove existing firewall rule", StringComparison.Ordinal) >= 0)
                stubbornThrew = true;
        }
        if (!stubbornThrew)
            throw new InvalidOperationException("Expected RemoveAllRulesByName to throw when a rule cannot be removed.");

        // 6. OwnedStale when rule is disabled (Enabled == false) or Grouping == "" with exact appPath.
        var disabledRules = new MockRules();
        disabledRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, false));
        AssertState("owned-stale-disabled", InvokeInspect(inspectAppRule, disabledRules, EasytierUdpRule, easytier, true), "OwnedStale");

        var clearedGroupRules = new MockRules();
        clearedGroupRules.Add(new MockRule(EasytierUdpRule, "", easytier, true));
        AssertState("owned-stale-empty-group", InvokeInspect(inspectAppRule, clearedGroupRules, EasytierUdpRule, easytier, true), "OwnedStale");

        // 7. Foreign rule MUST throw InvalidOperationException with app path and grouping diagnostics.
        var foreignRules = new MockRules();
        foreignRules.Add(new MockRule(EasytierUdpRule, "OtherApp", @"C:\Other\app.exe", true));
        AssertForeignRejected(inspectAppRule, foreignRules, EasytierUdpRule, easytier, true, @"C:\Other\app.exe", "OtherApp");
        AssertForeignRejected(inspectAppRule, foreignRules, EasytierUdpRule, easytier, false, @"C:\Other\app.exe", "OtherApp");

        var mixedRules = new MockRules();
        mixedRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, true));
        mixedRules.Add(new MockRule(EasytierUdpRule, "OtherApp", @"C:\Other\app.exe", true));
        AssertForeignRejected(inspectAppRule, mixedRules, EasytierUdpRule, easytier, true, @"C:\Other\app.exe", "OtherApp");

        // 8. Legacy SideLantern-* rules owned by LegacyFirewallGroup are removed, foreign rules preserved.
        var legacyCleanupRules = new MockRules();
        legacyCleanupRules.Add(new MockRule("SideLantern-Host-In-TCP", LegacyFirewallGroup, @"C:\Program Files\SideLantern\resources\engine\sunshine.exe", true));
        legacyCleanupRules.Add(new MockRule("SideLantern-Desktop-In-UDP-5353", LegacyFirewallGroup, @"C:\Program Files\SideLantern\SideLantern.exe", true));
        legacyCleanupRules.Add(new MockRule("SideLantern-Host-In-UDP", "ForeignGroup", @"C:\Other\app.exe", true));
        legacyCleanupRules.Add(new MockRule(EasytierUdpRule, FirewallGroup, easytier, true));
        removeLegacyRules.Invoke(null, new object[] { legacyCleanupRules });
        if (legacyCleanupRules.Items.Count != 2 ||
            !String.Equals(legacyCleanupRules.Items[0].Name, "SideLantern-Host-In-UDP", StringComparison.Ordinal) ||
            !String.Equals(legacyCleanupRules.Items[1].Name, EasytierUdpRule, StringComparison.Ordinal))
            throw new InvalidOperationException("RemoveOwnedLegacyFirewallRules did not clean up legacy rules cleanly (remaining: " + legacyCleanupRules.Items.Count + ").");
    }
}
