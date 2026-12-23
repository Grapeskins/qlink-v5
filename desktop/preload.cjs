const { contextBridge, ipcRenderer } = require('electron');

const invoke = (action, input) => ipcRenderer.invoke(`side-lantern:${action}`, input);

contextBridge.exposeInMainWorld('sideLantern', {
  getState: () => invoke('getState'),
  start: () => invoke('start'),
  stop: () => invoke('stop'),
  restartHost: () => invoke('restartHost'),
  setAllowRemoteControl: value => invoke('setAllowRemoteControl', value),
  revealAppInFinder: () => invoke('revealAppInFinder'),
  startAppDrag: () => ipcRenderer.send('side-lantern:startAppDrag'),
  saveSettings: value => invoke('saveSettings', value),
  setHostPort: value => invoke('setHostPort', value),
  applyVirtualDisplay: value => invoke('applyVirtualDisplay', value),
  installVirtualMic: () => invoke('installVirtualMic'),
  uninstallVirtualMic: () => invoke('uninstallVirtualMic'),
  setRemoteAccessEnabled: value => invoke('setRemoteAccessEnabled', value),
  loginRemoteAccess: () => invoke('loginRemoteAccess'),
  logoutRemoteAccess: () => invoke('logoutRemoteAccess'),
  setEasyTierEnabled: value => invoke('easytier:set-enabled', value),
  getEasyTierInvite: () => invoke('easytier:get-invite'),
  importEasyTierInvite: token => invoke('easytier:import-invite', token),
  regenerateEasyTier: () => invoke('easytier:regenerate'),
  setEasyTierPeers: peers => invoke('easytier:set-peers', peers),
  autoSelectEasyTierPeers: () => invoke('easytier:auto-select-peers'),
  probeTailscaleHost: value => invoke('probeTailscaleHost', value),
  warmupRemoteDevices: () => invoke('warmupRemoteDevices'),
  refreshRemoteDevices: () => invoke('refreshRemoteDevices'),
  addRemoteHost: value => invoke('addRemoteHost', value),
  setRemoteHostRoute: value => invoke('setRemoteHostRoute', value),
  removeRemoteHost: id => invoke('removeRemoteHost', id),
  pairRemoteHost: value => invoke('pairRemoteHost', value),
  cancelRemotePairing: () => invoke('cancelRemotePairing'),
  unpairRemoteHost: id => invoke('unpairRemoteHost', id),
  getRemoteHostDetails: id => invoke('getRemoteHostDetails', id),
  startRemoteStream: value => invoke('startRemoteStream', value),
  stopRemoteStream: value => invoke('stopRemoteStream', value),
  setClientStreamSettings: value => invoke('setClientStreamSettings', value),
  copyText: value => invoke('copyText', value),
  setPreferences: value => invoke('setPreferences', value),
  approvePairing: value => invoke('approvePairing', value),
  cancelPairing: id => invoke('cancelPairing', id),
  unpair: id => invoke('unpair', id),
  requestPermission: id => invoke('requestPermission', id),
  openPermissionSettings: id => invoke('openPermissionSettings', id),
  getApplications: () => invoke('getApplications'),
  saveApplication: input => invoke('saveApplication', input),
  deleteApplication: input => invoke('deleteApplication', input),
  openLogs: () => invoke('openLogs'),
  getLogs: options => invoke('getLogs', options),
  exportLogs: () => invoke('exportLogs'),
  pickCoverImage: current => invoke('pickCoverImage', current),
  powerGetConfigs: () => invoke('powerGetConfigs'),
  powerSaveConfig: input => invoke('powerSaveConfig', input),
  powerDiscoverBemfa: input => invoke('powerDiscoverBemfa', input),
  powerVerifyBemfa: input => invoke('powerVerifyBemfa', input),
  powerCheckOnline: input => invoke('powerCheckOnline', input),
  powerExecuteAction: input => invoke('powerExecuteAction', input),
  powerCheckWolReadiness: () => invoke('powerCheckWolReadiness'),
  refreshPublicWan: () => invoke('refreshPublicWan'),
  setPublicWanConfig: value => invoke('setPublicWanConfig', value),
  updaterCheck: () => invoke('updaterCheck'),
  updaterDownloadAndInstall: () => invoke('updaterDownloadAndInstall'),
  fileManagerListLocal: input => invoke('fileManagerListLocal', input),
  fileManagerListRemote: input => invoke('fileManagerListRemote', input),
  fileManagerUpload: input => invoke('fileManagerUpload', input),
  fileManagerDownload: input => invoke('fileManagerDownload', input),
  fileManagerCancel: () => invoke('fileManagerCancel'),
  onFileManagerProgress(callback) {
    const listener = (_event, progress) => callback(progress);
    ipcRenderer.on('side-lantern:file-manager-progress', listener);
    return () => ipcRenderer.removeListener('side-lantern:file-manager-progress', listener);
  },
  onUpdaterProgress(callback) {
    const listener = (_event, progress) => callback(progress);
    ipcRenderer.on('side-lantern:updater-progress', listener);
    return () => ipcRenderer.removeListener('side-lantern:updater-progress', listener);
  },
  onState(callback) {
    const listener = (_event, state) => callback(state);
    ipcRenderer.on('side-lantern:state', listener);
    return () => ipcRenderer.removeListener('side-lantern:state', listener);
  },
  onOpenPairingPrompt(callback) {
    const listener = (_event, payload) => callback(payload);
    ipcRenderer.on('side-lantern:open-pairing-prompt', listener);
    return () => ipcRenderer.removeListener('side-lantern:open-pairing-prompt', listener);
  }
});
