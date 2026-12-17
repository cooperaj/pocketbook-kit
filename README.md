# pocketbook-kit

Build Qt6/QML apps for PocketBook e-readers, and run them on your Linux PC in an
emulator window, using the official PocketBook SDK.

Targets firmware **6.10**, with the **B288** SDK by default. That covers Touch Lux 5, Verse,
Verse Pro, Touch HD 3, Color, Era, InkPad 3/3 Pro/Color/4/Lite and InkPad X. The **B300** SDK
can be selected instead; see [Choosing the SDK](#choosing-the-sdk). The SDK's readme lists it
only for the InkPad Color 2, but the Era Color (PB700K3) is a B300 device too. B288 builds run
on B300 devices, but the B300 SDK matches their firmware's libraries.

Firmware **6.11** is supported with the **RK3566** SDK, for the 1030. Its builds target that
device's processor and won't run on 6.10 devices. SDKs for other devices and firmware can be
added in `sdks.conf`; see [Where the SDKs come from](#where-the-sdks-come-from). To check your
firmware, go to Settings → Software → Version on the device.

## Requirements

- Linux with `git` and either `podman` or `docker`. podman is used if both are
  installed; run with `PB_ENGINE=docker` to use docker instead.
- An X11 or XWayland display, to run the emulator
- About 4-6 GB of disk space per SDK: each is a 0.6-1.3 GB download that unpacks to 3.3-4.2 GB

Nothing else needs to be installed on the host. The compilers and libraries run in a
container.

## Installing

Clone the kit anywhere and put `pb.sh` on your PATH as `pb`:

```sh
git clone https://github.com/cooperaj/pocketbook-kit.git
ln -s "$PWD/pocketbook-kit/pb.sh" ~/.local/bin/pb
pb setup     # one-off: container image, SDK and emulator files (verified by SHA-256)
```

SDKs, the selected SDK, the emulator's files and your device's files go in
`~/.local/share/pocketbook-kit` (set `PB_HOME` to use another folder). Every app you build
shares them. The first `pb setup` adds `sdks.conf` there, the list of where they come from.

## Quick start

```sh
pb new my-app          # a new app from the skeleton, with a Makefile
cd my-app
make run               # build it and open it in the emulator
make arm               # cross-compile it -> build/my-app/B288-6.10/arm/my-app.app
```

Run `pb` with no arguments to list all commands. They take the app's folder (any folder
containing one `.pro` file) and default to the current folder. Builds go to `build/` in the
current folder. The kit's own apps and the official examples (from
[Sean-on-Git/Pocketbook-SDK-Examples](https://github.com/Sean-on-Git/Pocketbook-SDK-Examples),
a branch per SDK version) build the same way:

```sh
pb run ~/pocketbook-kit/apps/hello-pocketbook
git clone -b 6.10 https://github.com/Sean-on-Git/Pocketbook-SDK-Examples.git
pb run Pocketbook-SDK-Examples/orientation
```

### Keeping the kit with your app

Instead of using the `pb` on your PATH, an app can pin a version of the kit as a submodule
in `kit/`. The Makefile from `pb new` uses `kit/pb.sh` when there is one:

```sh
git submodule add https://github.com/cooperaj/pocketbook-kit.git kit
git submodule update --init --recursive
make setup run
```

`make PB_KIT=/path/to/pocketbook-kit run` builds with another checkout of the kit, for
working on the kit and an app together.

## Layout

| Path | What it is |
|---|---|
| `pb.sh` | The only script you need. It runs every build inside the container. |
| `qmake/pocketbook.pri` | The qmake settings every app needs, for both the emulator and the device |
| `container/Containerfile.<debian>` | The image SDKs run in: `bookworm` (Debian 12) for firmware 6.10, `trixie` (Debian 13) for 6.11 and later |
| `apps/hello-pocketbook/` | The skeleton app that `pb new` copies |
| `apps/device-export/` | Copies a device's screen config, theme and fonts for the emulator; see below |
| `template/` | The Makefile and `.gitignore` that `pb new` adds |
| `sdks.conf.example` | Where the SDKs and the emulator's files come from; the first `pb setup` copies it to `sdks.conf` |

In `~/.local/share/pocketbook-kit`:

| Path | What it is |
|---|---|
| `sdks/<sdk>/` | Toolchain, Qt6 and PocketBook libraries, e.g. `sdks/B288-6.10/SDK-B288-6.10/`: the archive's own top folder. Downloaded by `pb setup` from where `sdks.conf` says. |
| `system/` | The emulator's `system` folder (config, fonts, theme, keyboards), from the `system` line in `sdks.conf` |
| `downloads/` | The SDK archives. Safe to delete after `setup`. |
| `sdks.conf` | Where the SDKs and the emulator's files come from; see [Where the SDKs come from](#where-the-sdks-come-from) |
| `device/` | Files from your own PocketBook, made by `pb device` |
| `sdk` | The SDK chosen with `pb use` |

## Why a container?

The SDK's prebuilt tools (qmake, the desktop Qt6 and `libinkview`) only work from the path
they were built in, the folder at the top of the SDK's archive in `/BUILD`, e.g.
`/BUILD/SDK-B288-6.10`. They are also linked against one Debian release's libraries: Debian 12
for 6.10, Debian 13 for 6.11 and later. `pb` mounts the SDK
at that path inside a container of that release, with the kit at `/kit`, the app at `/src`
and its build folder at `/out`. That works on any distro, and the paths compiled into the
binaries stay valid.

## How the builds work

- **PC build:** uses the desktop Qt6 in the SDK's `local/qt6`. `libinkview` draws a
  simulated device screen in an X11 window. Right-click inside it to choose a different
  device model. The emulator reads and writes settings in `./system`, so each PC build
  gets its own copy of `system/` from `~/.local/share/pocketbook-kit`.
- **Drawing:** Qt Quick draws in software. The 6.10 Qt has no OpenGL, and the 6.11 one is
  built with OpenGL ES, which neither the emulator nor the device's platform plugin provides,
  so a window would stay blank. The skeleton app calls
  `QQuickWindow::setGraphicsApi(QSGRendererInterface::Software)` before creating its
  `QGuiApplication`; `pb` also runs apps with `QT_QUICK_BACKEND=software`, for those that
  don't.
- **ARM build:** uses the ARM Qt6 in the SDK sysroot and its clang cross-compiler
  (`arm-obreey-linux-gnueabi` for 6.10, the Buildroot `arm-buildroot-linux-gnueabihf` for
  6.11).
- **Any app:** `main.cpp` calls `InitInkview()` and selects the `pocketbook2` Qt platform
  plugin. After that it's a normal QML app.

## Writing an app

`pb new <dir>` copies `apps/hello-pocketbook`, names the `.pro` file and target after the
folder, and adds a Makefile. Add C++ files to `SOURCES`/`HEADERS` in the `.pro` file, and QML
files to `qml.qrc`. Keep the line that includes the kit's settings:

```qmake
include($$(PB_KIT)/qmake/pocketbook.pri)
```

To pass a build-time setting to qmake, set `PB_QMAKE_ARGS`, e.g.
`PB_QMAKE_ARGS="SERVER=example.com" pb arm`.

Every build writes `pb_build.h` to its build folder, for the app to include. `PB_SDK` is the
SDK it was built with (`"B288-6.10"`), and `PB_APP_VERSION` is `git describe --tags --always
--dirty` of the app's repo (`"1.2.0"`, or `"1.2.0-3-gabc1234"` three commits after that tag),
empty outside git. Set `PB_APP_VERSION` to build as another version, such as an older one to
try an app's updates.

To set environment variables for the app in `pb run`, `pb test` and `pb drive`, set `PB_ENV` to
`NAME=value` pairs separated by spaces, e.g. `PB_ENV="MYAPP_DEBUG=1" pb run`.

## Making the emulator match your device

The emulator uses the SDK's own theme, fonts and screen size, so it doesn't look exactly like
your device. To copy those from your device:

1. Connect the device over USB and run `pb device export /run/media/$USER/<device>` (where
   its storage is mounted). That builds `device-export.app` and copies it to the device's
   `applications/` folder. Without a path it just builds it, and prints where to find it.
2. On the device, open Applications and run device-export. It copies the hardware config,
   themes, fonts, file associations and language file to `pb-device/` on its storage.
3. Connect USB again and run `pb device import /run/media/$USER/<device>`. That copies the
   files to `~/.local/share/pocketbook-kit/device/`, and saves every icon in the device's
   theme to `device/icons/`, as PNGs and labelled contact sheets, for picking icon names.
4. Run `pb clean` in any app built before, so its next PC build starts fresh. From now on
   every PC build copies the device's files over the emulator's and selects that device, so
   the emulator has the device's screen size, dpi, status bar, icons and fonts.

device-export copies only configuration, themes and fonts, never the firmware's programs.
The files are PocketBook's own, so keep them out of your app's repo. `pb device` shows which
device the files came from, and `pb device remove` goes back to the SDK's emulator.

## Tests

`pb test [app-dir]` builds the app for PC, then builds the qmake project in the app's
`tests/tests.pro` and runs `make check` in it, on Qt's offscreen platform. It prints each
test's result and exits non-zero if any failed. `tests/tests.pro` is usually a `subdirs`
project with one test program per folder, each with `CONFIG += testcase` (Qt Test) or
`CONFIG += qmltestcase` (Qt Quick Test, which runs every `tst_*.qml` in its folder). The SDK's
desktop Qt has both.

The tests build in `build/<app>/<sdk>/tests`, with the app's folder at `/src`, so a test
project can use the app's own files, e.g. `INCLUDEPATH += $$PWD/../src` or a `.pri` listing
its sources. Include the kit's `pocketbook.pri` in a test that links code calling inkview. The
tests don't call `InitInkview()`, and on PC inkview's storage paths (`FLASHDIR`,
`CONFIGPATH`) are relative to the working directory.

A minimal Qt Test program:

```qmake
# tests/tests.pro
TEMPLATE = subdirs
SUBDIRS = unit

# tests/unit/unit.pro
CONFIG += testcase c++17
QT += testlib
SOURCES += tst_unit.cpp
```

```cpp
// tests/unit/tst_unit.cpp
#include <QTest>

class TestUnit : public QObject
{
    Q_OBJECT
private slots:
    void adds() { QCOMPARE(1 + 1, 2); }
};

QTEST_GUILESS_MAIN(TestUnit)
#include "tst_unit.moc"
```

## Driving the app on a virtual display

`pb drive <app-dir> <script>` builds the app for PC and runs a bash script in the container
on a virtual display, so it doesn't take over your screen. The script starts the app
itself, drives it with `xdotool` and takes screenshots with ImageMagick's `import`. The
script's folder is mounted at `/test`, so it can save them there:

```sh
"$PB_APP" &
sleep 5
xdotool mousemove 300 400 click 1
import -window root /test/screenshot.png
```

The emulator ignores SIGTERM. It is stopped with the container when the script ends.

## Installing on the device

Copy the `.app` file from `build/<app>/<sdk>/arm/` into the `applications/` folder on the
device. It then shows up in the apps list.

The official SDK readme also says to copy a `qt6.conf` file into `applications/`. The kit's
apps run on 6.10 devices without one. Qt reads it from the folder the app's binary is in, and
the one in PocketBook's later examples points Qt at the firmware's own libraries, plugins and
QML modules:

```ini
[Paths]
Prefix=/ebrmain
Libraries=lib
LibraryExecutables=libexec
Binaries=bin
Plugins=plugins
QmlImports=qml
```

## Updating

```sh
git pull
```

`pb setup` fetches the emulator's files again when the `system` line in `sdks.conf` changes.
Compare `sdks.conf` with a newer `sdks.conf.example` for new SDKs or hashes.

## Choosing the SDK

```sh
pb sdks              # list the SDKs, which are downloaded, and which is selected (*)
pb use B300-6.10     # select one for later commands
pb setup             # download the selected SDK if needed
PB_SDK=B288-6.10 pb arm   # or pick one for a single command
```

Each SDK is unpacked into its own `sdks/<sdk>/` folder, and builds go into
`build/<app>/<sdk>/`, so builds from different SDKs don't overwrite each other.

### Where the SDKs come from

`~/.local/share/pocketbook-kit/sdks.conf` (`PB_SDKS_CONF` points at another file) lists them,
one per line. The first `pb setup` copies it from the kit's `sdks.conf.example`, which has
the SDKs published on GitHub. Add lines for others, or change a line to get that SDK from
somewhere else:

```
# <name>     <url or path of its archive>                  [sha256=<hash>] [debian=<release>]
B300-6.12    https://example.com/sdk/SDK-B300-6.12.tar.gz  sha256=a2b8ff6e…
B300-6.10    ~/Downloads/SDK-B300-6.10.7z
system       ~/src/pocketbook-sdk
```

- The name is what `pb use`, `PB_SDK` and the build folders use. Name an SDK
  `<platform>-<firmware>`, as `pb_build.h`'s `PB_SDK` reports it to the app. The first SDK
  is the default until `pb use` picks another.
- The archive can be anything `bsdtar` unpacks (`.7z`, `.tar.gz`, ...), with one folder at
  the top holding the SDK. That folder is where its tools expect to be in `/BUILD`, and the kit
  finds the rest: `usr/local` and the toolchain's `usr/<triplet>/sysroot`.
- The `system` line is the emulator's `system` folder: an archive, or a folder on disk, with
  a `system/` folder (holding `config/global.cfg`) somewhere in it.
- Without `sha256`, `pb setup` prints the archive's hash, to add to the line.
- `debian` picks `container/Containerfile.<release>`. Without it, SDKs for firmware 6.10 and
  earlier use `bookworm` and later ones `trixie`. An SDK built on another Debian release
  needs a Containerfile for it, with the libraries its tools load (`ldd` on its
  `local/qt6/bin/qmake`, `local/lib/*.so` and `local/qt6/plugins/platforms/*.so` lists the
  missing ones).

## Credits

The SDK, the emulator's `system` folder and the examples are PocketBook's, published by
[Sean-on-Git/PocketBook-SDK](https://github.com/Sean-on-Git/PocketBook-SDK) and
[Sean-on-Git/Pocketbook-SDK-Examples](https://github.com/Sean-on-Git/Pocketbook-SDK-Examples).
This kit doesn't include them: `pb setup` downloads the SDK and the `system` folder from where
`sdks.conf` says.
