#!/bin/bash
# Build a self-contained CVX Enhanced .app from the Ninja executable.
#
#   macos_bundle.sh <recvx-binary> <app-bundle> <version> [<icon.ico>]
#
# Homebrew GCC and SDL3 are not in the system's library search path: without this step the app
# opens from a terminal but Finder's launch fails to find libSDL3/libstdc++. Copy every non-system
# dylib into Contents/Frameworks and refer to it by @rpath, so a built app can be moved/copied.

set -eo pipefail   # bash 3.2 treats "${empty_array[@]}" as unbound under set -u
bin=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
app=$2
version=${3:-0.8.2}
ico=${4:-}

macos=$app/Contents/MacOS
frameworks=$app/Contents/Frameworks
resources=$app/Contents/Resources
exe=$macos/recvx

rm -rf "$app"
mkdir -p "$macos" "$frameworks" "$resources"
cp "$bin" "$exe"
chmod u+w "$exe"

cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>recvx</string>
    <key>CFBundleIdentifier</key><string>com.ojoues.recvx-enhanced</string>
    <key>CFBundleName</key><string>CVX Enhanced</string>
    <key>CFBundleDisplayName</key><string>Resident Evil Code: Veronica X Enhanced</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${version}</string>
    <key>CFBundleVersion</key><string>${version}</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

if [ -n "$ico" ] && [ -f "$ico" ] && command -v iconutil >/dev/null; then
    iconwork=$(mktemp -d "${TMPDIR:-/tmp}/recvx-icons.XXXXXX")
    iconset=$iconwork/recvx.iconset   # iconutil insists on the .iconset suffix
    mkdir -p "$iconset"
    trap 'rm -rf "$iconwork"' EXIT
    /usr/bin/sips -s format png "$ico" --out "$iconset/base.png" >/dev/null
    for spec in 16:icon_16x16.png 32:icon_16x16@2x.png 32:icon_32x32.png 64:icon_32x32@2x.png \
                128:icon_128x128.png 256:icon_128x128@2x.png 256:icon_256x256.png \
                512:icon_256x256@2x.png 512:icon_512x512.png; do
        size=${spec%%:*}
        name=${spec#*:}
        /usr/bin/sips -s format png -z "$size" "$size" "$iconset/base.png" --out "$iconset/$name" >/dev/null
    done
    # iconutil rejects an iconset with unrelated files in it
    rm -f "$iconset/base.png"
    iconutil -c icns "$iconset" -o "$resources/recvx.icns" 2>/dev/null || rm -f "$resources/recvx.icns"
fi
if [ -f "$resources/recvx.icns" ]; then
    /usr/bin/plutil -insert CFBundleIconFile -string recvx "$app/Contents/Info.plist" >/dev/null
fi

# Resolve an @rpath/... dependency using the loader's own LC_RPATHs, the executable's folder
# and the Homebrew libraries (where GCC's libgcc_s lives). Prints nothing if not found.
resolve_rpath()
{
    local leaf=$1 wanted_loader=$2 loader rp r prefix
    for loader in "$wanted_loader" "$exe"; do
        while IFS= read -r rp; do
            [ -n "$rp" ] || continue
            case $rp in
                @loader_path/*) r="$(dirname "$loader")/${rp#@loader_path/}/$leaf" ;;
                @executable_path/*) r="$macos/${rp#@executable_path/}/$leaf" ;;
                /*) r="$rp/$leaf" ;;
                *) continue ;;
            esac
            if [ -f "$r" ]; then printf '%s\n' "$r"; return; fi
        done < <(/usr/bin/otool -l "$loader" | awk '/cmd LC_RPATH/{getline; getline; print $2}')
    done
    prefix=$(brew --prefix 2>/dev/null || echo /opt/homebrew)
    for r in "$frameworks/$leaf" "$prefix/lib/$leaf" /opt/homebrew/lib/$leaf /usr/local/lib/$leaf \
             "$prefix"/opt/*/lib/$leaf; do
        if [ -f "$r" ]; then printf '%s\n' "$r"; return; fi
    done
}

# /bin/bash on macOS is 3.2: no associative arrays, so use small indexed lists.
in_list()
{
    local needle=$1 x
    shift
    for x in "$@"; do [ "$x" = "$needle" ] && return 0; done
    return 1
}
declare -a queue=("$exe") seen_files=() seen_names=()
i=0
while [ "$i" -lt "${#queue[@]}" ]; do
    file=${queue[$i]}
    i=$((i + 1))
    in_list "$file" "${seen_files[@]}" && continue
    seen_files+=("$file")
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        case $dep in
            /usr/lib/*|/System/Library/*|@executable_path/*|@loader_path/*) continue ;;
        esac
        resolved=
        case $dep in
            /*) [ -f "$dep" ] && resolved=$dep ;;
            @rpath/*) resolved=$(resolve_rpath "${dep#@rpath/}" "$file") ;;
            *) continue ;;
        esac
        [ -n "$resolved" ] || continue
        leaf=${resolved##*/}
        target=$frameworks/$leaf
        if ! in_list "$leaf" "${seen_names[@]}"; then
            seen_names+=("$leaf")
            cp "$resolved" "$target"
            chmod u+w "$target"
            /usr/bin/install_name_tool -id "@rpath/$leaf" "$target"
            queue+=("$target")
        fi
        if [ "$dep" != "@rpath/$leaf" ]; then
            /usr/bin/install_name_tool -change "$dep" "@rpath/$leaf" "$file"
        fi
    done < <(/usr/bin/otool -L "$file" | tail -n +2 | awk '{print $1}')
done

# dyld uses the main executable's rpaths for every @rpath load in the chain. Drop the build
# machine's Homebrew paths (they would win over the bundle's copy) and leave only the bundle's.
for file in "${seen_files[@]}"; do
    while IFS= read -r rp; do
        [ "$rp" = "@executable_path/../Frameworks" ] && continue
        /usr/bin/install_name_tool -delete_rpath "$rp" "$file" 2>/dev/null || true
    done < <(/usr/bin/otool -l "$file" | awk '/cmd LC_RPATH/{getline; getline; print $2}')
    if ! /usr/bin/otool -l "$file" | grep -q '@executable_path/../Frameworks'; then
        /usr/bin/install_name_tool -add_rpath "@executable_path/../Frameworks" "$file" 2>/dev/null || true
    fi
done

if command -v codesign >/dev/null; then
    for file in "$frameworks"/* "$exe"; do /usr/bin/codesign --force --sign - --timestamp=none "$file" >/dev/null 2>&1 || true; done
    /usr/bin/codesign --force --sign - --timestamp=none "$app" >/dev/null 2>&1 || true
fi

echo "macOS app bundle: $app"
