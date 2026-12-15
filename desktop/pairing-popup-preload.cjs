'use strict';

const { contextBridge, ipcRenderer } = require('electron');

const invoke = (action, input) => ipcRenderer.invoke(`side-lantern-pairing:${action}`, input);

contextBridge.exposeInMainWorld('sideLanternPairing', {
  getState: () => invoke('getState'),
  approvePairing: value => invoke('approvePairing', value),
  cancelPairing: id => invoke('cancelPairing', id),
  dismiss: () => invoke('dismiss'),
  onState(callback) {
    const listener = (_event, state) => callback(state);
    ipcRenderer.on('side-lantern-pairing:state', listener);
    return () => ipcRenderer.removeListener('side-lantern-pairing:state', listener);
  }
});
