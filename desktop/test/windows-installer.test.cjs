const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

const desktopDir = path.resolve(__dirname, '..');
const nsiPath = path.join(desktopDir, 'installer', 'SideLantern.nsi');
const setupSupportPath = path.join(desktopDir, 'installer', 'SetupSupport.cs');
const protectedPathFile = path.join(desktopDir, 'native', 'ProtectedInstallPath.cs');
const installVddPath = path.join(desktopDir, 'installer', 'InstallVirtualDisplay.cs');

const nsi = fs.readFileSync(nsiPath, 'utf8');
const setupSupport = fs.readFileSync(setupSupportPath, 'utf8');
const protectedPath = fs.readFileSync(protectedPathFile, 'utf8');
const installVdd = fs.readFileSync(installVddPath, 'utf8');

test('NSIS installer supports custom directory selection and safe in-place upgrades', () => {
  assert.match(nsi, /^Unicode true$/m);
  assert.match(nsi, /^RequestExecutionLevel admin$/m);
  assert.match(nsi, /^InstallDir "\$PROGRAMFILES64\\SideLantern"$/m);
  assert.match(nsi, /^!define MUI_DIRECTORYPAGE_TEXT_TOP "\$DirectoryPageText"$/m);
  assert.match(nsi, /^!define MUI_PAGE_CUSTOMFUNCTION_SHOW DirectoryPageShow$/m);
  assert.match(nsi, /^!define MUI_PAGE_CUSTOMFUNCTION_LEAVE VerifyDirectory$/m);
  assert.match(nsi, /^!insertmacro MUI_PAGE_DIRECTORY$/m);

  // Upgrade reads 64-bit HKLM InstallLocation and locks the directory widgets on the directory page.
  assert.match(nsi, /SetRegView 64/);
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
  assert.ok(instFilesIdx > 0 && finishIdx > instFilesIdx, 'MUI_PAGE_FINISH must follow MUI_PAGE_INSTFILES');

  assert.match(nsi, /^!define MUI_FINISHPAGE_RUN$/m);
  assert.match(nsi, /^!define MUI_FINISHPAGE_RUN_TEXT "Launch SideLantern"$/m);
  assert.match(nsi, /^!define MUI_FINISHPAGE_RUN_FUNCTION LaunchSideLantern$/m);
  assert.doesNotMatch(nsi, /MUI_FINISHPAGE_RUN_NOTCHECKED/);

  const launchFn = nsi.match(/Function LaunchSideLantern[\s\S]*?FunctionEnd/);
  assert.ok(launchFn, 'LaunchSideLantern function must exist');
  assert.match(launchFn[0], /\$\{IfNot\} \$\{Silent\}/);
  assert.match(launchFn[0], /nsExec::Exec '"\$INSTDIR\\resources\\SetupSupport\.exe" launch-app'/);
  assert.doesNotMatch(launchFn[0], /ExecShell|ExecWait.*SideLantern\.exe/);
});

test('SetupSupport launch-app de-elevates via the interactive desktop shell token and environment', () => {
  assert.match(setupSupport, /case "launch-app": LaunchApp\(\); return 0;/);
  const launchMethod = setupSupport.match(/private static void LaunchApp\(\)[\s\S]*?\n    \}/);
  assert.ok(launchMethod, 'LaunchApp method must exist in SetupSupport.cs');
  assert.match(launchMethod[0], /VerifyPackage\(true\);/);
  assert.match(launchMethod[0], /GetShellWindow\(\)/);
  assert.match(launchMethod[0], /DuplicateTokenEx\(/);
  assert.match(launchMethod[0], /CreateEnvironmentBlock\(/);
  assert.match(launchMethod[0], /CreateProcessWithTokenW\(/);
  assert.match(launchMethod[0], /DestroyEnvironmentBlock\(/);
});

test('ProtectedInstallPath allows custom local NTFS folders while hardening $INSTDIR itself', () => {
  // Parents are checked for reparse points (no junctions/links/mount points) without rejecting user-owned drives/folders.
  assert.match(protectedPath, /private static void CheckParentDirectory\(string path, bool requireExisting\)/);
  assert.match(protectedPath, /FileAttributes\.ReparsePoint/);
  assert.doesNotMatch(protectedPath, /A parent folder is owned by a regular user/);

  // Target install directory itself still enforces strict owner and ACL protection.
  assert.match(protectedPath, /private static void CheckDirectory\(string path\)/);
  assert.match(protectedPath, /Directory\.GetAccessControl\(path, AccessControlSections\.Access \| AccessControlSections\.Owner\)/);
  assert.match(protectedPath, /Directory\.SetAccessControl\(full, security\)/);

  // Allows existing empty folders and creates missing parent folders with default ACLs before hardening $INSTDIR.
  assert.match(protectedPath, /Directory\.EnumerateFileSystemEntries\(full\)/);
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
