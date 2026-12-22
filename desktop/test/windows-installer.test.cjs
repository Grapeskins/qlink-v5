const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

const desktopDir = path.resolve(__dirname, '..');
const nsiPath = path.join(desktopDir, 'installer', 'SideLantern.nsi');
const setupSupportPath = path.join(desktopDir, 'installer', 'SetupSupport.cs');
const protectedPathFile = path.join(desktopDir, 'native', 'ProtectedInstallPath.cs');
const installVddPath = path.join(desktopDir, 'installer', 'InstallVirtualDisplay.cs');
const buildScriptPath = path.join(desktopDir, 'installer', 'build.ps1');

const nsi = fs.readFileSync(nsiPath, 'utf8');
const setupSupport = fs.readFileSync(setupSupportPath, 'utf8');
const protectedPath = fs.readFileSync(protectedPathFile, 'utf8');
const installVdd = fs.readFileSync(installVddPath, 'utf8');
const buildScript = fs.readFileSync(buildScriptPath, 'utf8');

test('NSIS installer supports custom directory selection and safe in-place upgrades', () => {
  assert.match(nsi, /^Unicode true$/m);
  assert.match(nsi, /^RequestExecutionLevel admin$/m);
  assert.match(nsi, /^InstallDir "\$PROGRAMFILES64\\QLink"$/m);
  assert.match(nsi, /^!define MUI_DIRECTORYPAGE_TEXT_TOP "\$DirectoryPageText"$/m);
  assert.match(nsi, /^!define MUI_PAGE_CUSTOMFUNCTION_SHOW DirectoryPageShow$/m);
  assert.match(nsi, /^!define MUI_PAGE_CUSTOMFUNCTION_LEAVE VerifyDirectory$/m);
  assert.match(nsi, /^!insertmacro MUI_PAGE_DIRECTORY$/m);

  // Upgrade reads 64-bit HKLM InstallLocation and locks the directory widgets on the directory page.
  const onInitFn = nsi.match(/Function \.onInit[\s\S]*?FunctionEnd/);
  const unOnInitFn = nsi.match(/Function un\.onInit[\s\S]*?FunctionEnd/);
  assert.ok(onInitFn, 'Function .onInit must exist');
  assert.ok(unOnInitFn, 'Function un.onInit must exist');
  assert.match(onInitFn[0], /^\s*SetRegView 64$/m);
  assert.match(unOnInitFn[0], /^\s*SetRegView 64$/m);
  assert.match(nsi, /ReadRegStr \$1 HKLM "\$\{SETUP_KEY\}" "InstallLocation"/);
  assert.match(nsi, /StrCpy \$INSTDIR \$1/);
  assert.match(nsi, /Function DirectoryPageShow[\s\S]*?EnableWindow \$mui\.DirectoryPage\.Directory 0[\s\S]*?EnableWindow \$mui\.DirectoryPage\.BrowseButton 0[\s\S]*?FunctionEnd/);

  // .onInit must not abort before MUI_PAGE_DIRECTORY just because the default $INSTDIR exists unregistered.
  assert.doesNotMatch(nsi, /\$\{ElseIf\}\s+\$\{FileExists\}\s+"\$INSTDIR"/);
});

test('NSIS installer quotes all $INSTDIR paths safely for spaces and Unicode', () => {
  const lines = nsi.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    if (!line || line.startsWith(';')) continue;
    if (!line.includes('$INSTDIR')) continue;
    // Allow pure register assignments/comparisons that pass $INSTDIR as a single NSIS variable token.
    if (/^(StrCpy|\$\{(If|OrIf|AndIf)\})\s/.test(line) && !line.includes('$INSTDIR\\')) continue;
    const quoted = /"[^"]*\$INSTDIR[^"]*"/.test(line) || /'[^']*\$INSTDIR[^']*'/.test(line);
    assert.ok(quoted, `Line ${i + 1} has an unquoted $INSTDIR reference: ${line}`);
  }
  assert.match(nsi, /File "\/oname=\$SetupHelper"/);
});

test('NSIS Finish page offers a default-checked de-elevated launch option skipped in silent mode', () => {
  const instFilesIdx = nsi.indexOf('!insertmacro MUI_PAGE_INSTFILES');
  const finishIdx = nsi.indexOf('!insertmacro MUI_PAGE_FINISH');
  const langIdx = nsi.indexOf('!insertmacro MUI_LANGUAGE');
  assert.ok(instFilesIdx > 0 && finishIdx > instFilesIdx, 'MUI_PAGE_FINISH must follow MUI_PAGE_INSTFILES');
  assert.ok(langIdx > finishIdx, 'MUI_PAGE_FINISH must precede MUI_LANGUAGE');

  assert.match(nsi, /^!define MUI_FINISHPAGE_RUN$/m);
  assert.match(nsi, /^!define MUI_FINISHPAGE_RUN_TEXT "启动 QLink"$/m);
  assert.match(nsi, /^!define MUI_FINISHPAGE_RUN_FUNCTION LaunchQLink$/m);
  assert.doesNotMatch(nsi, /MUI_FINISHPAGE_RUN_NOTCHECKED/);

  const launchFn = nsi.match(/Function LaunchQLink[\s\S]*?FunctionEnd/);
  assert.ok(launchFn, 'LaunchQLink function must exist');
  assert.match(launchFn[0], /\$\{IfNot\} \$\{Silent\}/);
  assert.match(launchFn[0], /nsExec::Exec '"\$INSTDIR\\resources\\SetupSupport\.exe" launch-app'/);
  assert.doesNotMatch(launchFn[0], /ExecShell|ExecWait.*(?:SideLantern|QLink)\.exe/);
});

test('SetupSupport launch-app de-elevates via COM IShellDispatch2 with token-privilege fallback', () => {
  assert.match(setupSupport, /case "launch-app": LaunchApp\(\); return 0;/);

  // Primary path: COM Shell de-elevation on an STA thread via IShellWindows -> IShellDispatch2.ShellExecute.
  assert.match(setupSupport, /9BA05972-F6A8-11CF-A442-00A0C90A8F39/);
  assert.match(setupSupport, /interface IShellWindows/);
  assert.match(setupSupport, /interface IShellBrowser/);
  assert.match(setupSupport, /interface IShellFolderViewDual/);
  assert.match(setupSupport, /interface IShellDispatch2/);
  assert.match(setupSupport, /FindWindowSW\(/);
  assert.match(setupSupport, /QueryActiveShellView\(/);
  assert.match(setupSupport, /shellDispatch\.ShellExecute\(AppPath, "", InstallPath, "open", SwShowNormal\)/);
  assert.match(setupSupport, /ApartmentState\.STA/);
  assert.match(setupSupport, /Marshal\.FinalReleaseComObject\(/);

  // Fallback path: explicitly enable required privileges before CreateProcessWithTokenW.
  assert.match(setupSupport, /LookupPrivilegeValue\(/);
  assert.match(setupSupport, /AdjustTokenPrivileges\(/);
  assert.match(setupSupport, /"SeIncreaseQuotaPrivilege"/);
  assert.match(setupSupport, /"SeImpersonatePrivilege"/);
  assert.match(setupSupport, /GetShellWindow\(\)/);
  assert.match(setupSupport, /DuplicateTokenEx\(/);
  assert.match(setupSupport, /CreateEnvironmentBlock\(/);
  assert.match(setupSupport, /CreateProcessWithTokenW\(/);
  assert.match(setupSupport, /DestroyEnvironmentBlock\(/);

  const launchMethod = setupSupport.match(/private static void LaunchApp\(\)[\s\S]*?\n    \}/);
  assert.ok(launchMethod, 'LaunchApp method must exist in SetupSupport.cs');
  assert.match(launchMethod[0], /VerifyPackage\(true\);/);
  const shellIdx = launchMethod[0].indexOf('LaunchViaShell();');
  const tokenIdx = launchMethod[0].indexOf('LaunchViaShellToken();');
  assert.ok(shellIdx > 0 && tokenIdx > shellIdx, 'LaunchApp must try COM Shell launch before token fallback');
});

test('ProtectedInstallPath allows custom local NTFS folders while hardening $INSTDIR without TOCTOU races', () => {
  // Parents are checked for reparse points (no junctions/links/mount points) without rejecting user-owned drives/folders.
  assert.match(protectedPath, /private static void CheckParentDirectory\(string path, bool requireExisting\)/);
  assert.match(protectedPath, /FileAttributes\.ReparsePoint/);
  assert.doesNotMatch(protectedPath, /A parent folder is owned by a regular user/);

  // Existing target directories are hardened via an open no-follow handle + SetSecurityInfo (not Directory.SetAccessControl).
  assert.doesNotMatch(protectedPath, /Directory\.SetAccessControl\(/);
  assert.match(protectedPath, /CreateFileW\(/);
  assert.match(protectedPath, /FileFlagBackupSemantics \| FileFlagOpenReparsePoint/);
  assert.match(protectedPath, /GetFileInformationByHandle\(/);
  assert.match(protectedPath, /SetSecurityInfo\(/);
  assert.match(protectedPath, /OwnerSecurityInformation \| DaclSecurityInformation \| ProtectedDaclSecurityInformation/);

  // Target install directory itself still enforces strict owner and ACL protection.
  assert.match(protectedPath, /private static void CheckDirectory\(string path\)/);
  assert.match(protectedPath, /Directory\.GetAccessControl\(path, AccessControlSections\.Access \| AccessControlSections\.Owner\)/);

  // Create re-verifies emptiness AFTER ACL lockdown and Verify(full).
  const createMethod = protectedPath.match(/internal static void Create\(string path\)[\s\S]*?\n    \}/);
  assert.ok(createMethod, 'Create method must exist in ProtectedInstallPath.cs');
  const verifyIdx = createMethod[0].indexOf('Verify(full);');
  const emptyIdx = createMethod[0].indexOf('EnsureEmpty(full);');
  assert.ok(verifyIdx > 0 && emptyIdx > verifyIdx, 'Create must re-check directory emptiness after Verify(full)');
  assert.match(protectedPath, /Directory\.EnumerateFileSystemEntries\(path\)/);
  assert.match(protectedPath, /if \(!String\.IsNullOrEmpty\(parent\) && !Directory\.Exists\(parent\)\)/);

  // Preserves fixed local NTFS and outside-Windows checks.
  assert.match(protectedPath, /drive\.DriveType != DriveType\.Fixed/);
  assert.match(protectedPath, /"NTFS"/);
  assert.match(protectedPath, /Environment\.SpecialFolder\.Windows/);
});

test('MttVDD default C:\\VirtualDisplayDriver lossless preset provisioning remains intact', () => {
  assert.match(installVdd, /private const string DefaultConfigDirectory = @"C:\\VirtualDisplayDriver";/);
  assert.match(installVdd, /ProvisionDefaultConfig\(/);
  assert.match(installVdd, /ProtectedInstallPath\.ValidateNew\(path\)/);
  assert.match(installVdd, /ProtectedInstallPath\.Verify\(/);
});

test('SetupSupport provisions narrow desktop LAN discovery firewall rules and removes them on uninstall', () => {
  assert.match(setupSupport, /private const string DesktopMdnsRule = "QLink-Desktop-In-UDP-5353";/);
  assert.match(setupSupport, /private const string DesktopMdnsBlockRule = "QLink-Desktop-Block-Public-UDP-5353";/);
  assert.match(setupSupport, /private const string MdnsUdpPort = "5353";/);
  assert.match(setupSupport, /private const int PrivateDomainProfiles = 0x00000003;/);
  assert.match(setupSupport, /private const int PublicProfile = 0x00000004;/);

  const allowFn = setupSupport.match(/private static void AddDesktopMdnsRule\(dynamic rules, string appPath\)[\s\S]*?\n    \}/);
  const blockFn = setupSupport.match(/private static void AddDesktopMdnsBlockRule\(dynamic rules, string appPath\)[\s\S]*?\n    \}/);
  const scopedFn = setupSupport.match(/private static void AddScopedAppRule\(dynamic rules, string name, string appPath, int protocol, string ports,[\s\S]*?\n    \}/);
  assert.ok(allowFn && blockFn && scopedFn, 'Desktop LAN discovery firewall helpers must exist');
  assert.match(allowFn[0], /AddScopedAppRule\(rules, DesktopMdnsRule, appPath, 17, MdnsUdpPort, PrivateDomainProfiles, ActionAllow,\s*"LocalSubnet",/);
  assert.match(blockFn[0], /AddScopedAppRule\(rules, DesktopMdnsBlockRule, appPath, 17, MdnsUdpPort, PublicProfile, ActionBlock,\s*"\*",/);
  assert.match(scopedFn[0], /rule\.ApplicationName = appPath;/);
  assert.match(scopedFn[0], /rule\.Protocol = protocol;/);
  assert.match(scopedFn[0], /rule\.LocalPorts = ports;/);
  assert.match(scopedFn[0], /rule\.RemoteAddresses = remoteAddresses;/);
  assert.match(scopedFn[0], /rule\.Direction = 1;/);
  assert.match(scopedFn[0], /rule\.Action = action;/);
  assert.match(scopedFn[0], /rule\.Profiles = profiles;/);
  assert.match(scopedFn[0], /rule\.Enabled = true;/);

  const installFn = setupSupport.match(/private static void Install\(\)[\s\S]*?\n    \}/);
  assert.ok(installFn, 'Install method must exist in SetupSupport.cs');
  const installTryIdx = installFn[0].search(/\btry\r?\n/);
  assert.ok(installTryIdx > 0, 'Install must wrap mutations in a try block');
  const installPreMutation = installFn[0].slice(0, installTryIdx);
  const installTryBody = installFn[0].slice(installTryIdx);

  // Phase 1 validates all 7 firewall rules before mutating registry/service/firewall state.
  assert.match(installPreMutation, /RuleOwnership tcpRuleState = InspectRule\(rules, TcpRule, isUpgrade\);/);
  assert.match(installPreMutation, /RuleOwnership udpRuleState = InspectRule\(rules, UdpRule, isUpgrade\);/);
  assert.match(installPreMutation, /RuleOwnership tsnetRuleState = InspectAppRule\(rules, TsnetUdpRule, TsnetPath, isUpgrade\);/);
  assert.match(installPreMutation, /RuleOwnership easytierUdpRuleState = InspectAppRule\(rules, EasytierUdpRule, EasytierPath, isUpgrade\);/);
  assert.match(installPreMutation, /RuleOwnership easytierTcpRuleState = InspectAppRule\(rules, EasytierTcpRule, EasytierPath, isUpgrade\);/);
  assert.match(installPreMutation, /RuleOwnership desktopMdnsRuleState = InspectAppRule\(rules, DesktopMdnsRule, AppPath, isUpgrade\);/);
  assert.match(installPreMutation, /RuleOwnership desktopMdnsBlockRuleState = InspectAppRule\(rules, DesktopMdnsBlockRule, AppPath, isUpgrade\);/);

  // Phase 2 reclaims stale SideLantern-owned rules via RemoveAllRulesByName before recreating them.
  assert.match(installTryBody, /if \(easytierUdpRuleState != RuleOwnership\.OwnedExact\)\s*\{\s*if \(easytierUdpRuleState == RuleOwnership\.OwnedStale\)\s*RemoveAllRulesByName\(rules, EasytierUdpRule\);\s*if \(File\.Exists\(EasytierPath\)\)\s*\{\s*AddAppRule\(rules, EasytierUdpRule, EasytierPath, 17, "\*"\);\s*createdEasytierUdp = true;\s*\}\s*\}/);
  assert.match(installTryBody, /if \(easytierTcpRuleState != RuleOwnership\.OwnedExact\)\s*\{\s*if \(easytierTcpRuleState == RuleOwnership\.OwnedStale\)\s*RemoveAllRulesByName\(rules, EasytierTcpRule\);\s*if \(File\.Exists\(EasytierPath\)\)\s*\{\s*AddAppRule\(rules, EasytierTcpRule, EasytierPath, 6, "\*"\);\s*createdEasytierTcp = true;\s*\}\s*\}/);
  assert.match(installTryBody, /if \(desktopMdnsRuleState != RuleOwnership\.OwnedExact\)\s*\{\s*if \(desktopMdnsRuleState == RuleOwnership\.OwnedStale\)\s*RemoveAllRulesByName\(rules, DesktopMdnsRule\);\s*AddDesktopMdnsRule\(rules, AppPath\);\s*createdDesktopMdns = true;\s*\}/);
  assert.match(installTryBody, /if \(desktopMdnsBlockRuleState != RuleOwnership\.OwnedExact\)\s*\{\s*if \(desktopMdnsBlockRuleState == RuleOwnership\.OwnedStale\)\s*RemoveAllRulesByName\(rules, DesktopMdnsBlockRule\);\s*AddDesktopMdnsBlockRule\(rules, AppPath\);\s*createdDesktopMdnsBlock = true;\s*\}/);
  assert.match(installTryBody, /if \(createdDesktopMdnsBlock\) rolledBack &= TryCleanup\(\(\) => RemoveAllRulesByName\(rules, DesktopMdnsBlockRule\)\);/);
  assert.match(installTryBody, /if \(createdDesktopMdns\) rolledBack &= TryCleanup\(\(\) => RemoveAllRulesByName\(rules, DesktopMdnsRule\)\);/);
  assert.match(installTryBody, /if \(createdEasytierTcp\) rolledBack &= TryCleanup\(\(\) => RemoveAllRulesByName\(rules, EasytierTcpRule\)\);/);
  assert.match(installTryBody, /if \(createdEasytierUdp\) rolledBack &= TryCleanup\(\(\) => RemoveAllRulesByName\(rules, EasytierUdpRule\)\);/);

  const uninstallFn = setupSupport.match(/private static void Uninstall\(\)[\s\S]*?\n    \}/);
  assert.ok(uninstallFn, 'Uninstall method must exist in SetupSupport.cs');
  const uninstallDeleteIdx = uninstallFn[0].indexOf('Sc("delete", ServiceName);');
  assert.ok(uninstallDeleteIdx > 0, 'Uninstall must delete the service');
  const uninstallPreMutation = uninstallFn[0].slice(0, uninstallDeleteIdx);
  assert.match(uninstallPreMutation, /RuleOwnership tcpRuleState = InspectRule\(rules, TcpRule, true\);/);
  assert.match(uninstallPreMutation, /RuleOwnership udpRuleState = InspectRule\(rules, UdpRule, true\);/);
  assert.match(uninstallPreMutation, /RuleOwnership tsnetRuleState = InspectAppRule\(rules, TsnetUdpRule, TsnetPath, true\);/);
  assert.match(uninstallPreMutation, /RuleOwnership easytierUdpRuleState = InspectAppRule\(rules, EasytierUdpRule, EasytierPath, true\);/);
  assert.match(uninstallPreMutation, /RuleOwnership easytierTcpRuleState = InspectAppRule\(rules, EasytierTcpRule, EasytierPath, true\);/);
  assert.match(uninstallPreMutation, /RuleOwnership desktopMdnsRuleState = InspectAppRule\(rules, DesktopMdnsRule, AppPath, true\);/);
  assert.match(uninstallPreMutation, /RuleOwnership desktopMdnsBlockRuleState = InspectAppRule\(rules, DesktopMdnsBlockRule, AppPath, true\);/);
  assert.match(uninstallFn[0], /if \(easytierUdpRuleState != RuleOwnership\.Absent\) RemoveAllRulesByName\(rules, EasytierUdpRule\);/);
  assert.match(uninstallFn[0], /if \(easytierTcpRuleState != RuleOwnership\.Absent\) RemoveAllRulesByName\(rules, EasytierTcpRule\);/);
  assert.match(uninstallFn[0], /if \(desktopMdnsRuleState != RuleOwnership\.Absent\) RemoveAllRulesByName\(rules, DesktopMdnsRule\);/);
  assert.match(uninstallFn[0], /if \(desktopMdnsBlockRuleState != RuleOwnership\.Absent\) RemoveAllRulesByName\(rules, DesktopMdnsBlockRule\);/);

  // Existing streaming and tsnet rules keep their all-profile allow behavior.
  assert.match(setupSupport, /AddScopedAppRule\(rules, name, appPath, protocol, ports, AllNetworkProfiles, ActionAllow, "\*",/);

  // EasyTier process stop & firewall allow rules parallel tsnet.
  assert.match(setupSupport, /private const string EasytierUdpRule = "QLink-EasyTier-In-UDP";/);
  assert.match(setupSupport, /private const string EasytierTcpRule = "QLink-EasyTier-In-TCP";/);
  assert.match(setupSupport, /StopProcessesUnder\(full, "side-lantern-easytier"\);/);
  assert.match(buildScript, /\[string\] \$EasytierExecutable,/);
  assert.match(buildScript, /side-lantern-easytier\.exe/);
});

test('SetupSupport reclaims stale SideLantern firewall rules while rejecting foreign-owned rules with diagnostics', () => {
  assert.doesNotMatch(setupSupport, /private static bool Verify(App)?Rule\(/);
  assert.match(setupSupport, /private enum RuleOwnership\s*\{\s*Absent,\s*OwnedExact,\s*OwnedStale\s*\}/);

  const normalizeFn = setupSupport.match(/private static string NormalizeRulePath\(string path\)[\s\S]*?\n    \}/);
  assert.ok(normalizeFn, 'NormalizeRulePath helper must exist in SetupSupport.cs');
  assert.match(normalizeFn[0], /Environment\.ExpandEnvironmentVariables\(path\.Trim\(\)\)/);
  assert.match(normalizeFn[0], /Path\.GetFullPath\(expanded\)/);

  const isOwnedFn = setupSupport.match(/private static bool IsOwnedByQLink\(dynamic rule, string expectedAppPath\)[\s\S]*?\n    \}/);
  assert.ok(isOwnedFn, 'IsOwnedByQLink helper must exist in SetupSupport.cs');
  assert.match(isOwnedFn[0], /String\.Equals\(grouping, FirewallGroup, StringComparison\.Ordinal\)/);
  assert.match(isOwnedFn[0], /String\.Equals\(grouping, LegacyFirewallGroup, StringComparison\.Ordinal\)/);
  assert.match(isOwnedFn[0], /NormalizeRulePath\(\(string\)rule\.ApplicationName\)/);

  const inspectFn = setupSupport.match(/private static RuleOwnership InspectAppRule\(dynamic rules, string name, string appPath, bool allowExactReuse\)[\s\S]*?\n    \}/);
  assert.ok(inspectFn, 'InspectAppRule helper must exist in SetupSupport.cs');
  assert.match(inspectFn[0], /"A different application owns the firewall rule " \+ name/);
  assert.match(inspectFn[0], /" \(application: "/);
  assert.match(inspectFn[0], /", grouping: "/);
  assert.match(inspectFn[0], /return RuleOwnership\.Absent;/);
  assert.match(inspectFn[0], /return RuleOwnership\.OwnedExact;/);
  assert.match(inspectFn[0], /return RuleOwnership\.OwnedStale;/);

  const removeAllFn = setupSupport.match(/private static void RemoveAllRulesByName\(dynamic rules, string name\)[\s\S]*?\n    \}/);
  assert.ok(removeAllFn, 'RemoveAllRulesByName helper must exist in SetupSupport.cs');
  assert.match(removeAllFn[0], /for \(int i = 0; i < 64; i\+\+\)/);
  assert.match(removeAllFn[0], /string matchedName = FindRuleName\(rules, name\);\s*if \(matchedName == null\) return;\s*rules\.Remove\(matchedName\);/);
  assert.match(removeAllFn[0], /if \(FindRuleName\(rules, name\) != null\)/);
  assert.match(removeAllFn[0], /"Unable to remove existing firewall rule " \+ name \+ "\."/);
});

test('Windows desktop executable branding replaces Electron version metadata before packaging', () => {
  const rcedit = buildScript.match(/& \$ResourceEditor \$appExecutable[\s\S]*?if \(\$LASTEXITCODE -ne 0\)/);
  assert.ok(rcedit, 'rcedit invocation must exist in build.ps1');
  assert.match(rcedit[0], /--set-icon \$appIcon/);
  assert.match(rcedit[0], /--set-version-string 'ProductName' 'QLink'/);
  assert.match(rcedit[0], /--set-version-string 'FileDescription' 'QLink'/);
  assert.match(rcedit[0], /--set-version-string 'CompanyName' 'QLink'/);
  assert.match(rcedit[0], /--set-version-string 'OriginalFilename' 'QLink\.exe'/);
  assert.doesNotMatch(rcedit[0], /GitHub/);
  assert.match(buildScript, /\$branding = \(Get-Item -LiteralPath \$appExecutable\)\.VersionInfo/);
  assert.match(buildScript, /\$branding\.ProductName -ne 'QLink'/);
  assert.match(buildScript, /\$branding\.FileDescription -ne 'QLink'/);
  assert.match(buildScript, /\$branding\.CompanyName -ne 'QLink'/);
  assert.match(buildScript, /\$branding\.OriginalFilename -ne 'QLink\.exe'/);
});

test('SetupSupport registers and cleans up QLink-EasyTier-Boot SYSTEM lockscreen boot task', () => {
  assert.match(setupSupport, /private const string BootTaskName = "QLink-EasyTier-Boot";/);
  assert.match(setupSupport, /case "easytier-boot": RunEasyTierBoot\(\); return 0;/);
  assert.match(setupSupport, /RegisterEasyTierBootTask\(\);/);
  assert.match(setupSupport, /RemoveEasyTierBootTask\(\);/);
  assert.match(setupSupport, /"\/SC", "ONSTART", "\/RU", "SYSTEM", "\/RL", "HIGHEST"/);
  assert.match(setupSupport, /"\/End", "\/TN", BootTaskName/);
  assert.match(setupSupport, /IsDesktopAppRunning\(\)/);
  assert.match(buildScript, /'\/INPUTCHARSET', 'UTF8'/);
});
