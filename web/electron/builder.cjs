// electron-builder's settings for the desktop app (build.sh electron-linux / electron-macos).
// build.sh passes the server binary (TL_SERVER_BIN) and the built React app (TL_WEB_DIST);
// name, id and version are package.json's. The id (menu entry, icon name, window class) stays as it is:
// it is the Flutter Linux app's, where an upgrade finds the library.
const path = require('node:path');
const product = require('./package.json');

module.exports = {
  appId: product.appId,
  productName: product.productName,
  // what main.cjs reads at run time: the repository a GitHub build looks for updates in
  extraMetadata: { updateRepo: process.env.TL_UPDATE_REPO || '' },
  directories: { output: process.env.TL_ELECTRON_OUT || path.join(__dirname, 'release') },
  files: ['main.cjs', 'preload.cjs', 'icon.png'],
  extraResources: [
    { from: process.env.TL_SERVER_BIN, to: 'server/twimshelf-server' },
    { from: process.env.TL_WEB_DIST, to: 'web' },
    ...(process.env.TL_LLAMA_DIR ? [{ from: process.env.TL_LLAMA_DIR, to: 'server/llama' }] : []),
  ],
  asar: true,
  // the Electron this repository installed (no second download on this computer)
  electronDist: path.join(__dirname, '..', 'node_modules', 'electron', 'dist'),
  linux: {
    target: ['AppImage'],
    // the program's file name on Linux (the Mac's app is named after productName)
    executableName: 'twimshelf',
    category: 'Graphics',
    icon: path.join(__dirname, 'icon.png'),
    artifactName: 'TwimShelf-${version}-linux-${arch}.${ext}',
  },
  // the macOS build is for testing the Linux app's UI on a Mac only: unsigned, never published
  mac: {
    target: ['dir'],
    identity: null,
    icon: path.join(__dirname, 'icon.png'),
    artifactName: 'TwimShelf-Electron-${version}-macOS-${arch}.${ext}',
  },
};
