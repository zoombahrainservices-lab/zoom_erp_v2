'use strict';

const { app, BrowserWindow, dialog, session } = require('electron');
const fs = require('fs');
const path = require('path');

const { listen } = require('./gateway');

function packagedServer() {
  try {
    const parsed = JSON.parse(fs.readFileSync(path.join(__dirname, 'default-server.json'), 'utf8'));
    return typeof parsed.server === 'string' ? parsed.server : '';
  } catch {
    return '';
  }
}

const BLOCKED_DOWNLOAD = new Set([
  '.exe', '.bat', '.cmd', '.com', '.scr', '.msi', '.ps1', '.vbs', '.js',
  '.jse', '.hta', '.dll', '.lnk', '.reg',
]);

app.setPath('userData', path.join(app.getPath('appData'), 'ZoomAccountingClient'));

const userData = app.getPath('userData');
const shellFile = path.join(userData, 'shell.json');

app.whenReady().then(async () => {
  session.defaultSession.setPermissionRequestHandler((_contents, _permission, callback) => {
    callback(false);
  });
  session.defaultSession.setPermissionCheckHandler(() => false);

  const shell = await listen({
    webRoot: path.join(__dirname, 'web'),
    settingsPath: path.join(userData, 'server.json'),
    defaultServer: packagedServer(),
    recoveryPath: path.join(userData, 'recovery.json'),
    instancePath: path.join(userData, 'instance.json'),
    preferredPort: 8091,
  });
  fs.mkdirSync(userData, { recursive: true });
  fs.writeFileSync(shellFile, `${JSON.stringify({
    origin: shell.origin,
    port: shell.port,
  })}\n`);

  const window = new BrowserWindow({
    width: 1280,
    height: 840,
    show: true,
    title: 'Zoom Accounting',
    autoHideMenuBar: true,
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      nodeIntegration: false,
      contextIsolation: true,
      sandbox: true,
      webSecurity: true,
      allowRunningInsecureContent: false,
      webviewTag: false,
      navigateOnDragDrop: false,
      nodeIntegrationInWorker: false,
      nodeIntegrationInSubFrames: false,
      devTools: process.env.ZOOM_CLIENT_DEVTOOLS === '1',
    },
  });

  const allowed = shell.origin;
  const allowNavigation = (event, url) => {
    let next;
    try {
      next = new URL(url);
    } catch {
      event.preventDefault();
      return;
    }
    if (next.origin !== allowed) {
      event.preventDefault();
    }
  };
  const lockedWeb = {
    nodeIntegration: false,
    contextIsolation: true,
    sandbox: true,
    webSecurity: true,
    allowRunningInsecureContent: false,
    webviewTag: false,
    nodeIntegrationInWorker: false,
    nodeIntegrationInSubFrames: false,
  };
  window.webContents.setWindowOpenHandler(({ url }) => {
    if (url.startsWith('blob:')) {
      return { action: 'allow', overrideBrowserWindowOptions: { webPreferences: lockedWeb } };
    }
    return { action: 'deny' };
  });
  window.webContents.on('will-navigate', allowNavigation);
  window.webContents.on('will-redirect', allowNavigation);

  window.webContents.session.on('will-download', (_event, item) => {
    const name = path.basename(item.getFilename() || 'download');
    const extension = path.extname(name).toLowerCase();
    if (
      !name
      || name !== item.getFilename()
      || name.includes('..')
      || BLOCKED_DOWNLOAD.has(extension)
    ) {
      item.cancel();
      return;
    }
    dialog.showSaveDialog(window, { defaultPath: name, title: 'Save file' }).then((result) => {
      if (result.canceled || !result.filePath) {
        item.cancel();
        return;
      }
      const chosen = path.extname(result.filePath).toLowerCase();
      if (BLOCKED_DOWNLOAD.has(chosen)) {
        item.cancel();
        return;
      }
      item.setSavePath(result.filePath);
    });
  });

  window.on('closed', async () => {
    await shell.close();
  });
  await window.loadURL(`${shell.origin}/`);
}).catch((error) => {
  dialog.showErrorBox('Zoom Accounting', 'The desktop client could not open.');
  console.error(error);
  app.exit(1);
});

app.on('window-all-closed', () => {
  app.quit();
});
