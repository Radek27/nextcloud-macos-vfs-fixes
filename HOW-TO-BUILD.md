# Building the fixed app yourself (macOS)

> **Unofficial.** Use at your own risk and keep a backup of your files.
> What is fixed: see [FIXES.md](FIXES.md).

The result is an app called **NextcloudDev** in your Applications folder. It runs **next to**
the official Nextcloud app without touching it: it has its own settings, its own account login
and its own Files-on-demand folder in Finder.

A **free Apple account is enough** — you don't need to pay for the Apple Developer Program.

Tested on one Mac only (Apple Silicon, macOS 27). Intel Macs have not been tried.

## Let an AI assistant do it

I'm not a programmer — the whole setup and build on my Mac was done by an AI coding assistant
(Claude Code), and you can do the same with Claude Code or a similar tool that can run commands
on your Mac. Open it in an empty folder and paste something like:

> Clone https://github.com/Radek27/nextcloud-macos-vfs-fixes, branch `vfs-fixes-35.0`.
> Read HOW-TO-BUILD.md and build the NextcloudDev app on this Mac. My Apple Team ID is `XXXXXXXXXX`.
> Check what is already installed, install what is missing, and tell me whenever I need to do
> something myself.

**A few things only you can do** — the assistant will stop and wait for you:

1. Install **Xcode** from the App Store (big download) and open it once to accept the license.
2. Sign in to Xcode with your Apple ID and create the signing certificate, and look up your
   Team ID — see step 2 below.
3. During the first build macOS asks for your **login password** to let the build use the
   certificate. Click **Always Allow**, otherwise the build waits.
4. When you open NextcloudDev, log in to your Nextcloud account, and allow the
   **File Provider extension** if macOS asks (System Settings → General → Login Items & Extensions).

## Doing it yourself, step by step

### 1. Install the tools

- **Xcode** from the App Store. Open it once and accept the license.
- **Homebrew** from https://brew.sh, then in Terminal:
  ```sh
  brew install python inkscape
  ```
- At least **10 GB free disk space** for the build (the build folder alone is ~5 GB), plus space for Xcode.

### 2. Apple ID, certificate and Team ID

Follow "Finding Your Apple Developer Team ID" in Nextcloud's own guide
[doc/macOS-development.md](doc/macOS-development.md#finding-your-apple-developer-team-id).
In short: Xcode → Settings → Accounts → add your Apple ID → select your *Personal Team* →
**Manage Certificates…** → **+** → **Apple Development**. Your 10-character Team ID is the
"Organizational Unit" of that certificate in the Keychain Access app.

### 3. Get the code

```sh
mkdir -p ~/Developer/nextcloud-fixes && cd ~/Developer/nextcloud-fixes
git clone --branch vfs-fixes-35.0 https://github.com/Radek27/nextcloud-macos-vfs-fixes.git desktop
cd desktop
```

### 4. Put in your Team ID

Replace `XXXXXXXXXX` with your Team ID:

```sh
TEAM=XXXXXXXXXX
grep -rl NKUJUXUJ3B NEXTCLOUD.cmake \
  shell_integration/MacOSX/NextcloudIntegration/NextcloudDev/Build.xcconfig \
  shell_integration/MacOSX/NextcloudIntegration/NextcloudIntegration.xcodeproj/project.pbxproj \
  | xargs sed -i '' "s/NKUJUXUJ3B/$TEAM/g"
grep -rn NKUJUXUJ3B NEXTCLOUD.cmake shell_integration/MacOSX/NextcloudIntegration || echo "Team ID set"
```

### 5. Build

```sh
cd admin/osx/mac-crafter
swift run mac-crafter --build-path="$HOME/Developer/nextcloud-fixes/build" \
  --product-path=/Applications --build-type=RelWithDebInfo --dev \
  --disable-auto-updater --build-file-provider-module \
  --code-sign-identity="Apple Development" "$HOME/Developer/nextcloud-fixes/desktop"
```

- The first build took about 13 minutes on an M3 Max; expect longer on slower Macs. Most
  dependencies are downloaded ready-made from Nextcloud's servers.
- For a few minutes near the end it prints nothing — that is normal.
- **It worked** if the output ends with `Placing Nextcloud Desktop Client in /Applications...`
  and `Done!`. If those lines are missing, the app was not installed.
- **Later rebuilds:** run `local/build.sh` from the `desktop` folder. It runs the same build,
  quits NextcloudDev first and starts it again afterwards, so the app and its File Provider
  extension always run the same version. It also re-registers the extension with macOS when an
  install left it unregistered (then the Finder location stops responding). The build log goes
  to `logs/` next to `desktop`.

### 6. First start

Open **NextcloudDev** from Applications, log in to your server and choose Files-on-demand
(virtual files). It appears in Finder's sidebar as a separate location, next to the official
app's one. Files are only downloaded when you open them, as with the official app.

## Removing it again

1. In NextcloudDev, open the account menu and **remove the account** — this also removes its
   Files-on-demand location from Finder.
2. Quit NextcloudDev and delete it from Applications.
3. Optionally delete the `~/Developer/nextcloud-fixes` folder.

The official Nextcloud app is not affected by any of this.
