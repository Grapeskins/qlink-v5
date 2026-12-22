const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

const desktopDir = path.resolve(__dirname, '..');
const repoRoot = path.resolve(desktopDir, '..');

function readRepoFile(...segments) {
  return fs.readFileSync(path.join(repoRoot, ...segments), 'utf8');
}

test('Windows NSIS installer uses QLink branding, default C:\\Program Files\\QLink path, Chinese copy, and v5.0.0 migration', () => {
  const nsi = readRepoFile('desktop', 'installer', 'SideLantern.nsi');

  assert.match(nsi, /^Name "QLink"$/m);
  assert.match(nsi, /^InstallDir "\$PROGRAMFILES64\\QLink"$/m);
  assert.match(nsi, /^!define UNINSTALL_KEY "SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\QLink"$/m);
  assert.match(nsi, /^!define SETUP_KEY "SOFTWARE\\QLink"$/m);
  assert.match(nsi, /WriteRegStr HKLM "\$\{UNINSTALL_KEY\}" "DisplayIcon" "\$INSTDIR\\QLink\.exe"/);
  assert.match(nsi, /CreateShortCut "\$SMPROGRAMS\\QLink\\QLink\.lnk" "\$INSTDIR\\QLink\.exe"/);
  assert.match(nsi, /CreateShortCut "\$DESKTOP\\QLink\.lnk" "\$INSTDIR\\QLink\.exe"/);

  // Installer UI must be Simplified Chinese only (no mixed English fallback pages).
  assert.match(nsi, /^!insertmacro MUI_LANGUAGE "SimpChinese"$/m);
  assert.doesNotMatch(nsi, /MUI_LANGUAGE "English"/);

  // Legacy v5.0.0 migration hooks must remain present.
  assert.match(nsi, /!define LEGACY_SETUP_KEY "SOFTWARE\\SideLantern"/);
  assert.match(nsi, /!define LEGACY_UNINSTALL_KEY "SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\SideLantern"/);
  assert.match(nsi, /prepare-legacy-migration/);
  assert.match(nsi, /DeleteRegKey HKLM "\$\{LEGACY_UNINSTALL_KEY\}"/);

  // No user-visible NSIS dialog, section title, description, or directory text may mention SideLantern.
  const userVisibleDirective = /^\s*(?:MessageBox|Abort|DetailPrint|Section\b|SectionSetText|!insertmacro MUI_DESCRIPTION_TEXT|StrCpy \$DirectoryPageText)/;
  for (const [idx, line] of nsi.split(/\r?\n/).entries()) {
    if (userVisibleDirective.test(line)) {
      assert.doesNotMatch(
        line,
        /sidelantern/i,
        `NSIS user-visible line ${idx + 1} leaks SideLantern branding: ${line.trim()}`
      );
    }
  }
});

test('Windows SetupSupport, ProtectedInstallPath, build.ps1, and SideLanternService use QLink.exe and QLink display branding', () => {
  const setupSupport = readRepoFile('desktop', 'installer', 'SetupSupport.cs');
  const protectedPath = readRepoFile('desktop', 'native', 'ProtectedInstallPath.cs');
  const buildPs1 = readRepoFile('desktop', 'installer', 'build.ps1');
  const serviceBuildPs1 = readRepoFile('desktop', 'native', 'service', 'build.ps1');
  const serviceCs = readRepoFile('desktop', 'native', 'service', 'SideLanternService.cs');

  assert.match(setupSupport, /private const string ServiceDisplayName = "QLink 串流服务";/);
  assert.match(setupSupport, /private const string FirewallGroup = "QLink Windows Host";/);
  assert.match(setupSupport, /private static readonly string AppPath = Path\.Combine\(InstallPath, "QLink\.exe"\);/);
  assert.match(setupSupport, /args\[0\] == "prepare-legacy-migration"/);
  assert.doesNotMatch(protectedPath, /sidelantern/i, 'ProtectedInstallPath.cs must not leak SideLantern in user-facing validation errors');
  assert.match(buildPs1, /Join-Path \$payload 'QLink\.exe'/);
  assert.match(buildPs1, /\/codepage:65001/, 'build.ps1 must pass /codepage:65001 to csc.exe so Chinese strings do not mojibake on CP1252 CI runners');
  assert.match(serviceBuildPs1, /\/codepage:65001/, 'native/service/build.ps1 must pass /codepage:65001 to csc.exe');
  assert.match(serviceCs, /Path\.Combine\(InstallDirectory, "QLink\.exe"\)/);
  assert.match(serviceCs, /private const string FirewallGroup = "QLink Windows Host";/);
});

test('Desktop renderer i18n, HTML templates, and app.js contain zero user-visible SideLantern strings', () => {
  const i18nSource = readRepoFile('desktop', 'renderer', 'i18n.js');
  for (const [idx, line] of i18nSource.split(/\r?\n/).entries()) {
    if (line.includes('window.sideLanternI18n')) continue;
    assert.doesNotMatch(
      line,
      /sidelantern/i,
      `desktop/renderer/i18n.js line ${idx + 1} leaks SideLantern branding: ${line.trim()}`
    );
  }

  for (const htmlFile of ['index.html', 'pairing-popup.html']) {
    const html = readRepoFile('desktop', 'renderer', htmlFile);
    assert.doesNotMatch(html, /sidelantern/i, `desktop/renderer/${htmlFile} leaks SideLantern branding`);
  }

  const appJs = readRepoFile('desktop', 'renderer', 'app.js');
  assert.doesNotMatch(appJs, /['"`][^'"`]*SideLantern[^'"`]*['"`]/, 'desktop/renderer/app.js leaks SideLantern string literal');
});

test('Desktop main process and user-facing lib modules use QLink branding', () => {
  const mainCjs = readRepoFile('desktop', 'main.cjs');
  const diagLog = readRepoFile('desktop', 'lib', 'diagnostics-log.cjs');
  const vdisplay = readRepoFile('desktop', 'lib', 'virtual-display.cjs');
  const playerCtrl = readRepoFile('desktop', 'lib', 'player-controller.cjs');
  const winSvc = readRepoFile('desktop', 'lib', 'windows-service.cjs');
  const gsClient = readRepoFile('desktop', 'lib', 'gamestream-client.cjs');
  const easytierLib = readRepoFile('desktop', 'lib', 'easytier.cjs');
  const tailscaleLib = readRepoFile('desktop', 'lib', 'tailscale.cjs');

  assert.match(mainCjs, /label:\s*'QLink'/);
  assert.match(mainCjs, /tray\.setToolTip\('QLink'\)/);
  assert.match(mainCjs, /QLink-diagnostics-/);
  assert.match(diagLog, /=== QLink Diagnostic Report ===/);
  assert.doesNotMatch(vdisplay, /SideLantern/, 'virtual-display.cjs leaks SideLantern branding');
  assert.doesNotMatch(playerCtrl, /sidelantern-player/, 'player-controller.cjs error leaks sidelantern-player');
  assert.doesNotMatch(winSvc, /new (?:Range)?Error\([^)]*SideLantern/, 'windows-service.cjs error leaks SideLantern');
  assert.doesNotMatch(gsClient, /'SideLantern'/, 'gamestream-client.cjs fallback deviceName leaks SideLantern');
  assert.doesNotMatch(easytierLib, /'SideLantern'/, 'easytier.cjs fallback hostname leaks SideLantern');
  assert.doesNotMatch(tailscaleLib, /'SideLantern'/, 'tailscale.cjs fallback hostname leaks SideLantern');
});

test('Android string resources and UI Java strings contain zero user-visible SideLantern references', () => {
  const resDir = path.join(repoRoot, 'clients', 'android', 'app', 'src', 'main', 'res');
  for (const entry of fs.readdirSync(resDir, { withFileTypes: true })) {
    if (!entry.isDirectory() || !entry.name.startsWith('values')) continue;
    const valuesDir = path.join(resDir, entry.name);
    for (const file of fs.readdirSync(valuesDir)) {
      if (!file.endsWith('.xml')) continue;
      const xml = fs.readFileSync(path.join(valuesDir, file), 'utf8');
      const stringTagRegex = /<(?:string|item)\b[^>]*>([\s\S]*?)<\/(?:string|item)>/g;
      let match;
      while ((match = stringTagRegex.exec(xml)) !== null) {
        const text = match[1];
        assert.doesNotMatch(
          text,
          /sidelantern/i,
          `Android resource ${entry.name}/${file} leaks SideLantern in string value: ${match[0]}`
        );
      }
    }
  }

  const aboutActivity = readRepoFile('clients', 'android', 'app', 'src', 'main', 'java', 'com', 'limelight', 'preferences', 'AppSettingsActivity.java');
  const langMgr = readRepoFile('clients', 'android', 'app', 'src', 'main', 'java', 'com', 'limelight', 'preferences', 'AppLanguageManager.java');
  const diagExporter = readRepoFile('clients', 'android', 'app', 'src', 'main', 'java', 'com', 'limelight', 'utils', 'DiagnosticsLogExporter.java');

  assert.doesNotMatch(aboutActivity, /"SideLantern/);
  assert.doesNotMatch(langMgr, /"SideLantern/);
  assert.doesNotMatch(diagExporter, /=== SideLantern|App: SideLantern|sidelantern-android-/);
});

test('Native player uses QLink as default window title', () => {
  const playerApp = readRepoFile('player', 'src', 'player_app.cpp');
  const ipcCpp = readRepoFile('player', 'src', 'ipc.cpp');

  assert.match(playerApp, /cmd\.title\.empty\(\)\s*\?\s*"QLink"\s*:\s*cmd\.title/);
  assert.match(ipcCpp, /read_optional_string\(parsed,\s*"title",\s*"QLink",\s*cmd\.start\.title\)/);
});
