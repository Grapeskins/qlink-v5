const path = require('node:path');
const { app } = require('electron');
const pkg = require('./package.json');
const { beginHotPatchBoot, markHotPatchFailed, resolveStartupEntry } = require('./lib/hot-patch.cjs');

const coreVersion = String(pkg.version || '5.0.0').trim();
const builtinMain = path.join(__dirname, 'main.cjs');
const isPackaged = !process.defaultApp && !process.argv.includes('--smoke-test');

process.env.QLINK_CORE_VERSION = coreVersion;

if (!isPackaged) {
  process.env.QLINK_ACTIVE_APP_VERSION = coreVersion;
  require(builtinMain);
} else {
  const hasLock = app.requestSingleInstanceLock();
  if (!hasLock) {
    app.quit();
  } else {
    const entry = resolveStartupEntry({ coreVersion, builtinMain });
    process.env.QLINK_ACTIVE_APP_VERSION = entry.version;
    if (entry.isHotPatch) {
      beginHotPatchBoot(entry.version);
      try {
        require(entry.mainPath);
      } catch (err) {
        console.error(`[hot-patch] failed to load v${entry.version}, rolling back to built-in v${coreVersion}:`, err);
        markHotPatchFailed(entry.version);
        app.relaunch();
        app.exit(1);
      }
    } else {
      require(builtinMain);
    }
  }
}
