#!/usr/bin/env bash
# Build/run helper for PocketBook Qt apps, with the SDKs listed in sdks.conf (see below).
#
#   pb setup                 download the selected SDK and the emulator's system folder, and
#                            build the container image
#   pb new   <dir>           start a new app in <dir>, from the hello-pocketbook skeleton
#   pb run   [app-dir]       build for PC and open it in the emulator window
#   pb pc    [app-dir]       build for PC             -> build/<app>/<sdk>/pc/<app>.app
#   pb arm   [app-dir]       cross-compile for device -> build/<app>/<sdk>/arm/<app>.app
#   pb test  [app-dir]       build for PC, then build the app's tests/tests.pro and run its
#                            tests (make check) on Qt's offscreen platform
#   pb drive <app-dir> <script> [args]
#                            build for PC, then run a bash script beside the emulator on a
#                            virtual display (Xvfb): the script starts "$PB_APP" itself and
#                            can drive it with xdotool and take screenshots with import;
#                            the script's folder is /test, for saving them
#   pb shell [app-dir]       shell inside the build container (SDK env vars set)
#   pb clean [app-dir]       remove build/<app>
#   pb sdks                  list the SDKs, which are downloaded and which is selected
#   pb use   <sdk>           select an SDK for later commands, e.g. pb use B300-6.10
#   pb device                make the emulator look like your PocketBook (see the README):
#   pb device export [mount]   build the export tool, copy it to the device if mounted
#   pb device import <mount>   take in what it exported and save the theme's icons
#   pb device remove           go back to the SDK's own emulator
#
# app-dir is any folder containing one .pro file, and defaults to the current folder.
# Builds go to build/ in the current folder; PB_BUILD_DIR=<dir> puts them elsewhere.
#
# PB_QMAKE_ARGS adds arguments to qmake, e.g. for a build with an app's build-time
# setting: PB_QMAKE_ARGS="SUGGESTED_SERVER=books.example.com" pb arm
#
# PB_APP_VERSION sets the app's version (pb_build.h's PB_APP_VERSION) instead of git
# describe, e.g. to try an app's updates with a build that seems older: PB_APP_VERSION=0.9.0
#
# PB_ENV sets environment variables for the app in pb run, pb test and pb drive, as NAME=value
# pairs separated by spaces (values can't contain spaces): PB_ENV="MYAPP_DEBUG=1" pb run
#
# SDKs, the selected SDK, the emulator's system folder and the device files are kept in
# PB_HOME, by default ~/.local/share/pocketbook-kit, and shared by every app. The SDK is the
# first in sdks.conf unless pb use picked another; PB_SDK=<sdk> overrides it for one command.
# Uses podman if installed, otherwise docker; set PB_ENGINE=docker to force docker.
#
# PB_HOME/sdks.conf (PB_SDKS_CONF=<file> to use another) says where the SDKs come from, one
# per line; pb setup starts it from the kit's sdks.conf.example:
#   <name> <url or path of its archive> [sha256=<hash>] [debian=<release>]
# The line named system gives the emulator's system folder (config, fonts, theme, keyboards):
# an archive or a folder with a system/ folder in it. Without sha256 setup prints the
# archive's hash, for pinning it. debian is the container/Containerfile.<release> an SDK's
# tools need; by default bookworm for firmware 6.10 and earlier, trixie after.
#
# The SDK's tools are hardcoded to the folder at the top of its archive, in /BUILD, and need
# the libraries of one Debian release, so everything runs in a container of that release
# with the SDK mounted there.
set -euo pipefail

# The kit: the folder this script is in, also when it's run through a symlink on PATH
KIT_DIR=$(dirname "$(realpath "$0")")
PB_HOME=${PB_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/pocketbook-kit}
SDKS_CONF=${PB_SDKS_CONF:-$PB_HOME/sdks.conf}
SDKS_DIR=$PB_HOME/sdks
SYSTEM_DIR=$PB_HOME/system
# The system line it was set up from
SYSTEM_SOURCE=$PB_HOME/system.source
SDK_CHOICE_FILE=$PB_HOME/sdk
DEVICE_DIR=$PB_HOME/device
BUILD_ROOT=$(realpath -m "${PB_BUILD_DIR:-$PWD/build}")

die() { echo "error: $*" >&2; exit 1; }

if [[ ${1:-} == setup && ! -f $SDKS_CONF && -z ${PB_SDKS_CONF:-} ]]; then
    mkdir -p "$PB_HOME"
    cp "$KIT_DIR/sdks.conf.example" "$SDKS_CONF"
    echo "Created $SDKS_CONF from the kit's sdks.conf.example"
fi

# From sdks.conf: each SDK's archive, its hash if pinned and its Debian release if given, and
# the same for the system folder (SDK_URL[system])
declare -A SDK_URL=() SDK_SHA256=() SDK_DEBIAN=()
KNOWN_SDKS=
load_sdks_conf() {
    [[ -f $SDKS_CONF ]] || return 0
    local n=0 line fields name field
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        read -ra fields <<< "${line%%#*}"
        [[ ${#fields[@]} -gt 0 ]] || continue
        name=${fields[0]}
        [[ $name =~ ^[A-Za-z0-9._-]+$ && -n ${fields[1]:-} ]] ||
            die "$SDKS_CONF:$n: expected <name> <url> [sha256=<hash>] [debian=<release>]"
        [[ -z ${SDK_URL[$name]:-} ]] || die "$SDKS_CONF:$n: $name is already listed"
        SDK_URL[$name]=${fields[1]}
        SDK_SHA256[$name]=
        SDK_DEBIAN[$name]=
        [[ $name == system ]] || KNOWN_SDKS+="${KNOWN_SDKS:+ }$name"
        for field in "${fields[@]:2}"; do
            case $field in
                sha256=*) [[ ${field#*=} =~ ^[0-9a-f]{64}$ ]] || die "$SDKS_CONF:$n: sha256 must be 64 hex digits"
                          SDK_SHA256[$name]=${field#*=} ;;
                debian=*) SDK_DEBIAN[$name]=${field#*=} ;;
                *)        die "$SDKS_CONF:$n: unknown field '$field'" ;;
            esac
        done
    done < "$SDKS_CONF"
}
load_sdks_conf

# The selected SDK: PB_SDK, else the one saved by pb use, else the first in sdks.conf
PB_SDK=${PB_SDK:-$(cat "$SDK_CHOICE_FILE" 2>/dev/null || echo "${KNOWN_SDKS%% *}")}

# sdk_top <sdk>: the folder at the top of the SDK's archive, which it's unpacked into in
# sdks/<sdk>/ and mounted as in /BUILD; fails if the SDK isn't set up
sdk_top() {
    local dirs=("$SDKS_DIR/$1"/*/)
    [[ ${#dirs[@]} -eq 1 && -d ${dirs[0]}usr/local ]] && basename "${dirs[0]}"
}

# The Debian release of the SDK's container: from sdks.conf, else by its firmware version
sdk_debian() {
    local version=${PB_SDK##*-}
    if [[ -n ${SDK_DEBIAN[$PB_SDK]:-} ]]; then
        echo "${SDK_DEBIAN[$PB_SDK]}"
    elif [[ $version =~ ^[0-9]+\.[0-9]+$ ]]; then
        [[ $(printf '%s\n' "$version" 6.10 | sort -V | tail -1) == 6.10 ]] && echo bookworm || echo trixie
    else
        die "no firmware version in the name $PB_SDK; add debian=<release> to its line in $SDKS_CONF"
    fi
}

# For every command that runs the container: checks the selected SDK and sets its image
# and, once it's set up, its paths in the container: the SDK, its usr tree (local/ with the
# desktop Qt and libinkview, and the toolchain; a Buildroot SDK's usr is a link to itself)
# and the device's sysroot
resolve_sdk() {
    [[ -f $SDKS_CONF ]] || die "no $SDKS_CONF; pb setup starts one from the kit's sdks.conf.example"
    [[ -n $PB_SDK && -n ${SDK_URL[$PB_SDK]:-} && $PB_SDK != system ]] ||
        die "unknown SDK '$PB_SDK'; $SDKS_CONF lists: $KNOWN_SDKS"
    DEBIAN=$(sdk_debian)
    CONTAINERFILE=$KIT_DIR/container/Containerfile.$DEBIAN
    [[ -f $CONTAINERFILE ]] || die "no container/Containerfile.$DEBIAN in the kit, for $PB_SDK"
    IMAGE=pocketbook-sdk:$DEBIAN
    SDK_TOP=$(sdk_top "$PB_SDK" || true)
    SDK=/BUILD/$SDK_TOP
    SDK_USR_DIR=$SDK/usr
    SYSROOT=
    if [[ -n $SDK_TOP ]]; then
        local sysroots=("$SDKS_DIR/$PB_SDK/$SDK_TOP/usr/"*/sysroot)
        [[ -d ${sysroots[0]} ]] || die "no toolchain sysroot in $SDKS_DIR/$PB_SDK/$SDK_TOP/usr"
        SYSROOT=$SDK_USR_DIR/${sysroots[0]#"$SDKS_DIR/$PB_SDK/$SDK_TOP/usr/"}
    fi

    # The environment the PC build runs in. LD_LIBRARY_PATH covers .pro files with a wrong
    # rpath (e.g. the browser-minimal example). The 6.11 desktop Qt is built with OpenGL ES,
    # which the emulator's platform plugin can't give it, so Qt Quick would draw nothing:
    # QT_QUICK_BACKEND=software draws as the 6.10 one does, which has no OpenGL, for apps
    # that don't call QQuickWindow::setGraphicsApi themselves (the examples). Then the app's
    # own, from PB_ENV.
    local user_env
    read -ra user_env <<< "${PB_ENV:-}"
    APP_ENV=(env LD_LIBRARY_PATH=$SDK_USR_DIR/local/lib FONTCONFIG_FILE=/out/pc/system/fonts.conf
        QT_QUICK_BACKEND=software "${user_env[@]}")
}

# Container paths: the kit at /kit, the SDK at /BUILD/<its top folder>, the emulator's system
# folder at /system, the device files at /device, and for app commands the app at /src and its
# build folder at /out
MOUNTS=()

# Sets ENGINE (podman or docker; override with PB_ENGINE=...) and USER_ARGS, the
# run options that make files written to the mounted folders belong to the host user
select_engine() {
    [[ -n "${ENGINE:-}" ]] && return
    ENGINE=${PB_ENGINE:-}
    if [[ -z $ENGINE ]]; then
        if command -v podman >/dev/null; then ENGINE=podman
        elif command -v docker >/dev/null; then ENGINE=docker
        else die "neither podman nor docker found"; fi
    fi
    command -v "$ENGINE" >/dev/null || die "$ENGINE not found"
    if [[ $ENGINE == podman ]]; then
        USER_ARGS=(--userns=keep-id)
    elif $ENGINE info -f '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
        USER_ARGS=()    # rootless docker: container root already maps to the host user
    else
        USER_ARGS=(--user "$(id -u):$(id -g)" -e HOME=/tmp)
    fi
}

ensure_image() {
    select_engine
    # Labelled with the Containerfile's hash, so a changed Containerfile rebuilds it
    local hash
    hash=$(sha256sum "$CONTAINERFILE" | cut -c1-16)
    [[ $($ENGINE image inspect -f '{{index .Config.Labels "pb.containerfile"}}' "$IMAGE" 2>/dev/null) == "$hash" ]] ||
        $ENGINE build --label "pb.containerfile=$hash" -t "$IMAGE" \
            -f "$CONTAINERFILE" "$KIT_DIR/container"
}

# in_container <workdir> <command...>, on the host's display if it has one. With
# HEADLESS=1 the command gets a virtual display of its own instead.
in_container() {
    local workdir=$1; shift
    local tty=(-i); [[ -t 0 && -t 1 ]] && tty=(-it)
    local x11=()
    if [[ -n "${HEADLESS:-}" ]]; then
        set -- bash -c 'Xvfb :99 -screen 0 2560x1600x24 -nolisten tcp 2>/dev/null &
            export DISPLAY=:99
            for _ in $(seq 50); do [ -e /tmp/.X11-unix/X99 ] && break; sleep 0.1; done
            exec "$@"' headless "$@"
    elif [[ -n "${DISPLAY:-}" ]]; then
        x11=(-e DISPLAY -v /tmp/.X11-unix:/tmp/.X11-unix:ro)
        if [[ -n "${XAUTHORITY:-}" && -f "$XAUTHORITY" ]]; then
            x11+=(-e XAUTHORITY=/tmp/.Xauthority -v "$XAUTHORITY:/tmp/.Xauthority:ro")
        fi
    fi
    ensure_image
    mkdir -p "$DEVICE_DIR"
    local sdk_mounts=()
    [[ -n $SDK_TOP ]] && sdk_mounts+=(-v "$SDKS_DIR/$PB_SDK/$SDK_TOP:$SDK")
    [[ -d $SYSTEM_DIR ]] && sdk_mounts+=(-v "$SYSTEM_DIR:/system:ro")
    $ENGINE run --rm "${tty[@]}" "${USER_ARGS[@]}" --security-opt label=disable \
        -v "$KIT_DIR:/kit" -v "$DEVICE_DIR:/device" "${sdk_mounts[@]}" "${MOUNTS[@]}" \
        -w "$workdir" "${x11[@]}" \
        -e PB_KIT=/kit \
        -e PB_SDK=$PB_SDK \
        -e PB_APP_VERSION="${APP_VERSION:-}" \
        -e PB_SDK_DIR=$SDK \
        -e PB_SDK_USR=$SDK_USR_DIR \
        -e PB_SDK_CFG=$SDK/config.cmake \
        -e FRSCSDK_DIR=$SDK_USR_DIR \
        -e PB_SYSROOT=$SYSROOT \
        -e PB_SYSTEM_PATH=/system \
        -e PB_DEVICE_DIR=/device \
        "$IMAGE" "$@"
}

require_sdk() {
    [[ -n $SDK_TOP ]] || die "$PB_SDK not set up; run pb setup first"
}

# The system line from sdks.conf, as recorded in SYSTEM_SOURCE
system_source() {
    echo "${SDK_URL[system]:-} ${SDK_SHA256[system]:-}"
}

# fetch <name>: gets an SDK, or with the name system the emulator's system folder, from
# where sdks.conf says. Downloads its archive to downloads/, or takes a local archive (or for
# system a folder), checks the hash and unpacks it into sdks/<sdk>/ or system/. In the
# container, so the host needs only podman or docker.
fetch() {
    local name=$1 url=${SDK_URL[$1]}
    local source=downloads/${url##*/}
    MOUNTS=(-v "$PB_HOME:/data")
    if [[ $url != *://* || $url == file://* ]]; then
        local path=${url#file://}
        path=${path/#\~/$HOME}
        [[ -f $path || ($name == system && -d $path) ]] ||
            die "no archive$([[ $name == system ]] && echo ' or folder') $path, for $name in $SDKS_CONF"
        source=/source/${path##*/}
        MOUNTS+=(-v "$(realpath "$path"):$source:ro")
        url=
    fi
    mkdir -p "$PB_HOME/downloads" "$SDKS_DIR"
    MOUNTS+=(-e "URL=$url" -e "SOURCE=$source" -e "SHA256=${SDK_SHA256[$name]}" -e "NAME=$name"
        -e "CONF=$SDKS_CONF")
    in_container /data bash -ec '
        verified() { echo "$SHA256  $SOURCE" | sha256sum -c --status 2>/dev/null; }
        if [ -n "$URL" ] && ! { [ -n "$SHA256" ] && verified || [ -z "$SHA256" ] && [ -f "$SOURCE" ]; }; then
            curl -fL --retry 3 -o "$SOURCE.part" "$URL"
            mv "$SOURCE.part" "$SOURCE"
        fi
        tmp=$NAME.tmp
        fail() { echo "error: $*" >&2; rm -rf "$tmp"; exit 1; }
        rm -rf "$tmp"
        if [ -d "$SOURCE" ]; then
            cp -r "$SOURCE" "$tmp"
        else
            if [ -n "$SHA256" ]; then
                echo "$SHA256  $SOURCE" | sha256sum -c
            else
                sha=$(sha256sum "$SOURCE" | cut -d" " -f1)
                echo "$SOURCE has SHA-256 $sha. Add sha256=$sha to the $NAME line in $CONF to check it next time."
            fi
            mkdir "$tmp"
            bsdtar -xf "$SOURCE" -C "$tmp"
        fi
        if [ "$NAME" = system ]; then
            # A system/ folder somewhere in it, or the folder itself
            cfg=$(find "$tmp" -maxdepth 4 -path "*/system/config/global.cfg" | head -1)
            [ -n "$cfg" ] || { [ -f "$tmp/config/global.cfg" ] && cfg=$tmp/config/global.cfg; } ||
                fail "$SOURCE has no system/config/global.cfg"
            rm -rf system.new && mv "${cfg%/config/global.cfg}" system.new
            rm -rf "$tmp" system && mv system.new system
        else
            [ "$(ls -A "$tmp" | wc -l)" = 1 ] && [ -d "$tmp"/*/usr/local ] ||
                fail "$SOURCE should hold one folder, an SDK with usr/local in it"
            rm -rf "sdks/$NAME" && mv "$tmp" "sdks/$NAME"
        fi'
    if [[ $name == system ]]; then
        system_source > "$SYSTEM_SOURCE"
        echo "The emulator's system folder is ready in $SYSTEM_DIR"
    else
        echo "$name ready in $SDKS_DIR/$name (its archive in $PB_HOME/downloads can be deleted)"
    fi
}

setup() {
    ensure_image
    [[ -n ${SDK_URL[system]:-} ]] || die "no system line in $SDKS_CONF; see the kit's sdks.conf.example"
    if [[ -d $SYSTEM_DIR/config && $(cat "$SYSTEM_SOURCE" 2>/dev/null) == "$(system_source)" ]]; then
        echo "The emulator's system folder is already set up in $SYSTEM_DIR"
    else
        fetch system
    fi
    if [[ -n $SDK_TOP ]]; then
        echo "$PB_SDK already set up in $SDKS_DIR/$PB_SDK"
    else
        fetch "$PB_SDK"
    fi
    if [[ ! -d "$DEVICE_DIR/system" ]]; then
        cat <<EOF

Next, to make the emulator look like your PocketBook (screen size, theme, fonts):
connect it over USB and run
    pb device export <where its storage is mounted>
then follow what it says. See "Making the emulator match your device" in the README.
EOF
    fi
}

list_sdks() {
    [[ -f $SDKS_CONF ]] || die "no $SDKS_CONF; pb setup starts one from the kit's sdks.conf.example"
    local sdk
    for sdk in $KNOWN_SDKS; do
        printf '%s %-12s %s\n' "$([[ $sdk == "$PB_SDK" ]] && echo '*' || echo ' ')" "$sdk" \
            "$(sdk_top "$sdk" >/dev/null && echo downloaded || echo 'not downloaded')"
    done
}

use_sdk() {
    local sdk=${1:-}
    [[ -n $sdk && $sdk != system && -n "${SDK_URL[$sdk]:-}" ]] ||
        die "usage: pb use <sdk>; $SDKS_CONF lists: $KNOWN_SDKS"
    mkdir -p "$PB_HOME"
    echo "$sdk" > "$SDK_CHOICE_FILE"
    echo "Using $sdk$(sdk_top "$sdk" >/dev/null || echo '; run pb setup to download it')"
}

# Sets APP_DIR (absolute), APP (target name), APP_VERSION and OUT_DIR (build/<app>/<sdk>), and
# mounts them at /src and /out
resolve_app() {
    local dir
    dir=$(realpath "${1:-.}") || die "no folder ${1:-.}"
    local pros=("$dir"/*.pro)
    [[ ${#pros[@]} -eq 1 && -f ${pros[0]} ]] || die "$dir must contain exactly one .pro file"
    APP_DIR=$dir
    APP=$(basename "${pros[0]}" .pro)
    # The container has no git, so the version comes from here
    APP_VERSION=${PB_APP_VERSION:-$(git -C "$dir" describe --tags --always --dirty 2>/dev/null || true)}
    OUT_DIR=$BUILD_ROOT/$APP/$PB_SDK
    MOUNTS=(-v "$APP_DIR:/src" -v "$OUT_DIR:/out")
}

build_pc() {
    require_sdk
    [[ -d $SYSTEM_DIR/config ]] || die "the emulator's system folder isn't set up; run pb setup first"
    mkdir -p "$OUT_DIR/pc"
    in_container /out/pc bash -ec "
        $SDK_USR_DIR/local/qt6/bin/qmake PLATFORM=linux ${PB_QMAKE_ARGS:-} /src/$APP.pro
        make -j\$(nproc)
        # The emulator reads (and writes) config, fonts and themes in ./system;
        # use a copy so the one in PB_HOME stays clean
        [ -d system ] || cp -r \$PB_SYSTEM_PATH system
        # Files exported from a real device by pb device (hardware config, theme, fonts)
        # make the emulator look like that device
        if [ -d /device/system ]; then
            cp -r /device/system/. system/
            ln -sf hwconfig_device system/config/hwconfig
            # emu_resmode=-1: the device's own screen size, not a fixed emulator one
            sed -i -e 's/^emu_device=.*/emu_device=device/' -e 's/^emu_resmode=.*/emu_resmode=-1/' \
                system/config/global.cfg
        fi
        # Qt finds fonts through fontconfig, which doesn't know the emulator's
        # system/fonts; on the device the firmware's fonts are set up for it
        cat > system/fonts.conf <<FONTS
<?xml version=\"1.0\"?>
<!DOCTYPE fontconfig SYSTEM \"fonts.dtd\">
<fontconfig>
  <dir>/out/pc/system/fonts</dir>
  <include ignore_missing=\"yes\">/etc/fonts/fonts.conf</include>
  <cachedir>/tmp/fontconfig</cachedir>
</fontconfig>
FONTS"
}

build_arm() {
    require_sdk
    mkdir -p "$OUT_DIR/arm"
    in_container /out/arm bash -ec "
        $SYSROOT/usr/local/qt6/bin/qmake PLATFORM=arm ${PB_QMAKE_ARGS:-} /src/$APP.pro
        make -j\$(nproc)"
}

run_pc() {
    in_container /out/pc "${APP_ENV[@]}" "./$APP.app"
}

# Builds tests/tests.pro in /out/tests and runs make check there. -k runs every test program
# even after one fails, and the exit code says whether any did. Offscreen, so no test opens
# a window; the virtual display is there in case one tries anyway.
run_tests() {
    [[ -f $APP_DIR/tests/tests.pro ]] || die "no tests/tests.pro in $APP_DIR (see Tests in the kit's README)"
    mkdir -p "$OUT_DIR/tests"
    HEADLESS=1 in_container /out/tests "${APP_ENV[@]}" QT_QPA_PLATFORM=offscreen bash -ec "
        $SDK_USR_DIR/local/qt6/bin/qmake PLATFORM=linux ${PB_QMAKE_ARGS:-} /src/tests/tests.pro
        make -j\$(nproc)
        make -k check"
}

# drive_pc <script> [args...]: runs the script in /out/pc with $PB_APP set
drive_pc() {
    local script
    script=$(realpath "${1:-}") && [[ -f $script ]] || die "usage: pb drive <app-dir> <script> [args]"
    shift
    MOUNTS+=(-v "$(dirname "$script"):/test")
    HEADLESS=1 in_container /out/pc "${APP_ENV[@]}" PB_APP="./$APP.app" \
        bash "/test/$(basename "$script")" "$@"
}

new_app() {
    local dir=${1:-}
    [[ -n $dir ]] || die "usage: pb new <dir>"
    [[ ! -e $dir ]] || die "$dir already exists"
    local name
    name=$(basename "$dir")
    [[ $name =~ ^[a-zA-Z][a-zA-Z0-9_-]*$ ]] || die "the app's name ($name) may only have letters, digits, - and _"
    local skeleton=$KIT_DIR/apps/hello-pocketbook
    mkdir -p "$dir"
    cp "$skeleton"/{main.cpp,main.qml,qml.qrc} "$dir/"
    sed "s/^TARGET = .*/TARGET = $name.app/" "$skeleton/hello-pocketbook.pro" > "$dir/$name.pro"
    cp "$KIT_DIR/template/Makefile" "$dir/Makefile"
    cp "$KIT_DIR/template/gitignore" "$dir/.gitignore"
    echo "Created $dir. To try it:"
    echo "    cd $dir && make run"
}

device() {
    case "${1:-}" in
        export) device_export "${2:-}" ;;
        import) device_import "${2:-}" ;;
        remove) rm -rf "$DEVICE_DIR"
                echo "Removed $DEVICE_DIR. Run pb clean <app> so its next PC build starts from the SDK's emulator files." ;;
        "")     if [[ -f $DEVICE_DIR/system/config/device.cfg ]]; then
                    echo "The emulator uses the files from a $(sed -n 's/^description=//p' "$DEVICE_DIR/system/config/device.cfg")"
                    echo "($DEVICE_DIR)"
                else
                    echo "No device files yet; the emulator uses the SDK's. To add them: pb device export"
                fi ;;
        *)      die "usage: pb device [export [mount] | import <mount> | remove]" ;;
    esac
}

# The kit's own tools build into PB_HOME, not into the current folder
device_tool() {
    resolve_sdk
    BUILD_ROOT=$PB_HOME/build
    resolve_app "$KIT_DIR/apps/device-export"
}

device_export() {
    local mount=$1
    device_tool
    build_arm
    local app=$OUT_DIR/arm/device-export.app
    if [[ -n $mount ]]; then
        [[ -d $mount/applications ]] || die "$mount doesn't look like a PocketBook's storage (no applications/ folder)"
        cp "$app" "$mount/applications/"
        echo "Copied device-export.app to $mount/applications/."
    else
        echo "Built $app. Copy it to the applications/ folder on the device."
    fi
    cat <<EOF

On the device, open Applications and run device-export. When it says Done, connect USB
again and run
    pb device import ${mount:-<where its storage is mounted>}
EOF
}

device_import() {
    local from=${1:-}
    [[ -n $from ]] || die "usage: pb device import <mount>, or the pb-device folder itself"
    [[ -d $from/pb-device ]] && from=$from/pb-device
    [[ -d $from/system/config ]] || die "no pb-device folder with system/config in $1; run device-export on the device first"
    [[ $(realpath "$from") != "$(realpath -m "$DEVICE_DIR")" ]] || die "$from is already the kit's device folder"
    rm -rf "$DEVICE_DIR"
    mkdir -p "$DEVICE_DIR"
    cp -r "$from"/. "$DEVICE_DIR/"
    echo "Copied $from to $DEVICE_DIR"
    # On the PC, device-export saves every icon in the device's theme, for picking names
    device_tool
    build_pc
    echo "Saving the theme's icons to $DEVICE_DIR/icons..."
    HEADLESS=1 in_container /out/pc "${APP_ENV[@]}" ./device-export.app
    echo "Done. Every PC build now copies these files into the emulator's system/ folder;"
    echo "run pb clean <app> first if an app was built before."
}

case "${1:-}" in
    setup)  resolve_sdk; setup ;;
    new)    new_app "${2:-}" ;;
    pc)     resolve_sdk; resolve_app "${2:-}"; build_pc ;;
    run)    resolve_sdk; resolve_app "${2:-}"; build_pc; run_pc ;;
    arm)    resolve_sdk; resolve_app "${2:-}"; build_arm ;;
    test)   resolve_sdk; resolve_app "${2:-}"; build_pc; run_tests ;;
    drive)  resolve_sdk; resolve_app "${2:-}"; build_pc; drive_pc "${@:3}" ;;
    shell)  resolve_sdk
            if [[ -n "${2:-}" ]]; then resolve_app "$2"; mkdir -p "$OUT_DIR"; in_container /src bash
            else in_container /kit bash; fi ;;
    clean)  resolve_app "${2:-}"; rm -rf "${BUILD_ROOT:?}/${APP:?}" ;;
    sdks)   list_sdks ;;
    use)    use_sdk "${2:-}" ;;
    device) device "${@:2}" ;;
    *)      sed -n '2,/^set /{/^#/p}' "$0"; exit 1 ;;
esac
