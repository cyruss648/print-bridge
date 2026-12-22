# Sourced by the build and tests. Use the installed libraries' minimum macOS version.
sshPrefix=$(brew --prefix libssh)
sshLib=$(otool -D "$sshPrefix/lib/libssh.dylib" | sed -n '2p')
cryptoLib=$(otool -L "$sshLib" | awk '/\/libcrypto\..*dylib / {print $1; exit}')
if [[ ! -f $sshLib || ! -f $cryptoLib ]]; then
    echo "请先安装使用 OpenSSL 的 Homebrew libssh。" >&2
    exit 1
fi
arch=$(uname -m)
minimum=$( { echo 14.0; otool -l "$sshLib" "$cryptoLib" | awk '/^ *minos / {print $2}'; } | sort -n | tail -1)
swiftFlags=(-swift-version 5 -parse-as-library -warnings-as-errors -target "$arch-apple-macosx$minimum"
    -I desktop/CLibSSH -I "$sshPrefix/include" -L "$sshPrefix/lib")
