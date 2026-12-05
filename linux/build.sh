#!/bin/bash
# Builds the Linux app and packages it as AppImages (x86_64 and aarch64):
#   dist/WiFile-<version>-x86_64.AppImage, dist/WiFile-<version>-aarch64.AppImage
#
#   ./linux/build.sh               # test, build, package
#   ./linux/build.sh --skip-tests
#
# Runs on Linux or macOS. Needs the .NET SDK (10+) and squashfs-tools (mksquashfs).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
VERSION="$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' "$ROOT/src/WiFile/WiFile.csproj")"
OUT="$ROOT/out/linux"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1

command -v dotnet >/dev/null || { echo "The .NET SDK is required." >&2; exit 1; }
command -v mksquashfs >/dev/null || { echo "mksquashfs is required (squashfs-tools)." >&2; exit 1; }

if [[ "${1:-}" != "--skip-tests" ]]; then
    echo "== Running end-to-end tests (shared engine on .NET)"
    dotnet build "$ROOT/tests/WiFile.Tests.Net" -c Release -v q -nologo
    DOTNET_ROLL_FORWARD=Major dotnet "$ROOT/tests/WiFile.Tests.Net/bin/Release/net10.0/WiFile.Tests.Net.dll"
fi

# The AppImage runtime (the small loader at the front of every AppImage), from the AppImage project.
RUNTIME_URL="https://github.com/AppImage/type2-runtime/releases/download/continuous"
mkdir -p "$OUT" "$ROOT/dist"

for arch in x86_64 aarch64; do
    rid=$([[ $arch == x86_64 ]] && echo linux-x64 || echo linux-arm64)
    echo "== Building $arch ($rid)"
    APPDIR="$OUT/$arch/WiFile.AppDir"
    rm -rf "$OUT/$arch"
    mkdir -p "$APPDIR/usr/bin"
    dotnet publish "$ROOT/src/WiFile.Linux" -c Release -r "$rid" --self-contained true -p:Version="$VERSION" \
        -o "$APPDIR/usr/bin" -v q -nologo
    # Debugger, tracing, crash-dump and alternative-GC pieces of the runtime: never used by WiFile.
    (cd "$APPDIR/usr/bin" && rm -f createdump libmscordaccore.so libmscordbi.so libcoreclrtraceptprovider.so \
        libclrgc.so libclrgcexp.so *.pdb *.dbg)

    cat > "$APPDIR/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
exec "$HERE/usr/bin/WiFile" "$@"
EOF
    chmod +x "$APPDIR/AppRun" "$APPDIR/usr/bin/WiFile"
    cat > "$APPDIR/wifile.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=WiFile
Comment=Share files and chat with computers on the same Wi-Fi
Exec=WiFile
Icon=wifile
Terminal=false
Categories=Network;FileTransfer;
StartupWMClass=WiFile
X-AppImage-Version=$VERSION
EOF
    cp "$ROOT/assets/WiFile-256.png" "$APPDIR/wifile.png"
    ln -s wifile.png "$APPDIR/.DirIcon"
    mkdir -p "$APPDIR/usr/share/licenses/wifile"
    cp "$ROOT/LICENSE" "$APPDIR/usr/share/licenses/wifile/"

    runtime="$OUT/runtime-$arch"
    [[ -s "$runtime" ]] || curl -fsSL -o "$runtime" "$RUNTIME_URL/runtime-$arch"

    echo "== Packaging $arch AppImage"
    mksquashfs "$APPDIR" "$OUT/$arch/root.squashfs" -root-owned -noappend -comp zstd -Xcompression-level 22 -b 1M -no-xattrs -quiet
    IMG="$ROOT/dist/WiFile-$VERSION-$arch.AppImage"
    cat "$runtime" "$OUT/$arch/root.squashfs" > "$IMG"
    chmod +x "$IMG"
    ls -lh "$IMG" | awk '{print "   " $9 " (" $5 ")"}'
done
echo "== Done"
