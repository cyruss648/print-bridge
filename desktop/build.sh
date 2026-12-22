#!/bin/bash
set -euo pipefail

if [[ $# != 1 || ${1##*/} != ?*.app ]]; then
    echo "用法：$0 <目标.app>" >&2
    exit 2
fi

app=$1
[[ $app == /* ]] || app="$PWD/$app"
CDPATH='' cd -P -- "$(dirname -- "$0")/.."

# Reserve the destination in one operation, including against concurrent builds.
mkdir "$app"
identity=$(stat -f '%d:%i' "$app")
cleanup() {
    if [[ -d $app && ! -L $app && $(stat -f '%d:%i' "$app") == "$identity" ]]; then
        rm -r -- "$app"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

contents="$app/Contents"
binary="$contents/MacOS/PrintBridge"
iconset="$app/PrintBridge.iconset"
frameworks="$contents/Frameworks"
licenses="$contents/Resources/Licenses"
mkdir -p "$contents/MacOS" "$frameworks" "$licenses" "$iconset"
# shellcheck source=desktop/native-env.sh
source desktop/native-env.sh
cp -X desktop/Info.plist "$contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string "$minimum" "$contents/Info.plist"
plutil -lint "$contents/Info.plist"

swift desktop/Icon.swift "$iconset"
iconutil -c icns "$iconset" -o "$contents/Resources/PrintBridge.icns"
rm -r -- "$iconset"

swiftc "${swiftFlags[@]}" -O -whole-module-optimization -Xlinker -headerpad_max_install_names \
    desktop/Sources/*.swift -o "$binary"
# Bundle the two redistributable libraries and point only the copied files at each other.
sshCopy="$frameworks/${sshLib##*/}"
cryptoCopy="$frameworks/${cryptoLib##*/}"
cp -X "$sshLib" "$sshCopy"
cp -X "$cryptoLib" "$cryptoCopy"
cp -X "$sshPrefix/COPYING" "$licenses/libssh.txt"
cp -X "$(dirname "$(dirname "$cryptoLib")")/LICENSE.txt" "$licenses/OpenSSL.txt"
for lib in "$sshCopy" "$cryptoCopy"; do
    chmod 755 "$lib"
    codesign --remove-signature "$lib"
    install_name_tool -id "@loader_path/${lib##*/}" "$lib"
    lipo -verify_arch "$arch" "$lib"
done
install_name_tool -change "$cryptoLib" "@loader_path/${cryptoCopy##*/}" "$sshCopy"
codesign --remove-signature "$binary"
install_name_tool -change "$sshLib" "@executable_path/../Frameworks/${sshCopy##*/}" "$binary"
lipo -verify_arch "$arch" "$binary"
for lib in "$cryptoCopy" "$sshCopy"; do
    codesign --force --sign - --timestamp=none "$lib"
done
linked=$(otool -L "$binary" "$sshCopy" "$cryptoCopy")
if grep -Eq '^[[:space:]]+(/opt/|/usr/local/|/Users/)' <<< "$linked"; then
    echo "存在未打包的动态库依赖。" >&2
    exit 1
fi
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict "$app"
trap - EXIT HUP INT TERM
printf '已构建并验证 %s\n' "$app"
