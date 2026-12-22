'use strict';
const {contextBridge, ipcRenderer} = require('electron');
const topics = new Set(['state','log','logs-cleared','camera-frame','library.changed','library.progress']);
contextBridge.exposeInMainWorld('g1', {
  async call(action, ...args) {
    const result = await ipcRenderer.invoke('g1:call', action, args);
    if (!result.ok) throw new Error(result.error);
    return result.value;
  },
  on(topic, handler) {
    if (!topics.has(topic) || typeof handler !== 'function') throw new Error('无效的事件。');
    const name = 'g1:' + topic;
    const listener = (_event, data) => handler(data);
    ipcRenderer.on(name, listener);
    return () => ipcRenderer.removeListener(name,listener);
  }
});
