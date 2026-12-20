#!/usr/bin/env bash
# Packs build/linux/x64/release/bundle into AniView-x86_64.AppImage (run after `flutter build linux --release`; for a
# release, tool/appimage_container.sh does both on a system old enough for the AppImage to run elsewhere).
# With ANIVIEW_BETA set (for the build too), it's AniView-Beta-x86_64.AppImage, named AniView Beta.
set -euo pipefail
cd "$(dirname "$0")/.."
name=AniView out=AniView-x86_64.AppImage
if [ -n "${ANIVIEW_BETA:-}" ]; then name="AniView Beta" out=AniView-Beta-x86_64.AppImage; fi
out="$PWD/$out"
bundle=build/linux/x64/release/bundle
app="$PWD/build/AppDir"
rm -rf "$app" && mkdir -p "$app/usr/bin" "$app/usr/share/applications"
cp -r "$bundle"/. "$app/usr/bin/"
cat > "$app/usr/share/applications/aniview.desktop" <<D
[Desktop Entry]
Type=Application
Name=$name
Exec=aniview
Icon=aniview
Categories=AudioVideo;Video;
D
cp linux/packaging/aniview.png build/aniview.png
# A numbered release, not "continuous": that one is rebuilt in place, so its checksum stops matching.
tool=build/linuxdeploy-x86_64.AppImage
sum='c20cd71e3a4e3b80c3483cef793cda3f4e990aca14014d23c544ca3ce1270b4d'
echo "$sum  $tool" | sha256sum --check --status 2>/dev/null ||
  curl -fsSL -o "$tool" https://github.com/linuxdeploy/linuxdeploy/releases/download/1-alpha-20251107-1/linuxdeploy-x86_64.AppImage
echo "$sum  $tool" | sha256sum --check
chmod +x "$tool"
# The video stack talks to the GPU driver, which has to match the host's Mesa, so those libraries come from the host, not from here.
# media_kit dlopen()s libmpv, so linuxdeploy can't see it; name it so its dependencies get bundled too.
mpv=$(ldconfig -p | awk '/libmpv\.so\.2 .*x86-64/{print $NF}' | head -1)
test -n "$mpv"
# linuxdeploy's own strip is older than the libraries of a current system and stops on them; they come stripped.
export NO_STRIP=1
# linuxdeploy carries the patchelf used below.
deploy="$PWD/build/linuxdeploy"
rm -rf "$deploy" && mkdir "$deploy" && (cd "$deploy" && "../${tool#build/}" --appimage-extract >/dev/null)
patchelf="$deploy/squashfs-root/usr/bin/patchelf"
# A library with no soname (Arch's libmujs) is linked by its full path, which no other system has and linuxdeploy
# doesn't bundle: bundle a copy of libmpv that asks for it by name, and the library itself.
cp "$mpv" build/libmpv.so.2 && mpv="$PWD/build/libmpv.so.2"
extra=()
for needed in $("$patchelf" --print-needed "$mpv" | grep '^/' || true); do
  "$patchelf" --replace-needed "$needed" "$(basename "$needed")" "$mpv"
  extra+=(--library "$needed")
done
# WebKit runs pages in programs of its own and looks for them where the system keeps them, which only a machine with
# WPE WebKit installed has: bundle them, and (below) point the bundled library at the bundled copies. Keep them under
# opt/wpe-webkit-2.0 and expose them via an absolute symlink under /tmp: WebKit's bubblewrap sandbox mounts the host's
# /usr/lib read-only first (so binding under usr/lib fails with EROFS and aborts dbus-proxy with SIGTRAP), and bwrap
# execs WPEWebProcess with a non-AppDir CWD (so a relative path fails with ENOENT). /tmp is a writable tmpfs inside
# bwrap, so --ro-bind-try /tmp/.../aniview-wpe-2.0 succeeds and execs cleanly with the full sandbox intact. Hardlinking
# usr/lib/*.so* into opt/wpe-webkit-2.0/lib lets the sandboxed helpers load the bundled libraries too (squashfs
# deduplicates the hardlinks).
wpe=$(ldconfig -p | awk '/libWPEWebKit-2\.0\.so\.1 .*x86-64/{print $NF}' | head -1)
test -n "$wpe"
helpers=$(strings -a "$wpe" | awk '/^\/usr\/lib.*\/wpe-webkit-2\.0$/ && !seen++')
test -d "$helpers"
mkdir -p "$app/opt/wpe-webkit-2.0/lib"
cp -r "$helpers"/WPE*Process "$helpers/injected-bundle" "$app/opt/wpe-webkit-2.0/"
wpe_link=aniview-wpe-2.0
if [ -n "${ANIVIEW_BETA:-}" ]; then wpe_link=aniview-beta-wpe; fi
cat > build/AppRun <<R
#!/bin/sh
here=\$(dirname "\$(readlink -f "\$0")")
ln -sfn "\$here/opt/wpe-webkit-2.0" "/tmp/$wpe_link"
cd "\$here" && exec "\$here/usr/bin/aniview" "\$@"
R
chmod +x build/AppRun
"$deploy/squashfs-root/AppRun" --appdir "$app" --custom-apprun build/AppRun \
  --desktop-file "$app/usr/share/applications/aniview.desktop" --icon-file build/aniview.png \
  --executable "$app/usr/bin/aniview" --library "$mpv" "${extra[@]}" --library "$wpe" \
  --deploy-deps-only "$app/opt/wpe-webkit-2.0" \
  --exclude-library "libva*" --exclude-library "libvdpau*" --exclude-library "libvulkan*" --exclude-library "libdrm*" \
  --exclude-library "libwayland-*" --exclude-library "libpulse*"
for helper in "$app"/opt/wpe-webkit-2.0/WPE*Process; do "$patchelf" --set-rpath '$ORIGIN/lib' "$helper"; done
for bundle in "$app"/opt/wpe-webkit-2.0/injected-bundle/*.so; do
  "$patchelf" --set-rpath '$ORIGIN/../lib' "$bundle"
done
# "/tmp////aniview-wpe-2.0": as long as the system path, with slashes making up the difference.
patched="/tmp$(printf '/%.0s' $(seq $((${#helpers} - 4 - ${#wpe_link}))))$wpe_link"
test "${#patched}" -eq "${#helpers}"
FROM="$helpers" TO="$patched" perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/g' "$app/usr/lib/$(basename "$wpe")"
cp -al "$app/usr/lib"/*.so* "$app/opt/wpe-webkit-2.0/lib/"
# Flutter's plugins keep the build's own directory as their runpath, so they find their libraries on the system
# before the AppImage's: the video plugin would load the host's libmpv beside the bundled one, and two libmpvs in one
# process seek wrong or crash. Point them at the bundle and the bundled libraries instead.
for plugin in "$app"/usr/bin/lib/*.so; do
  if [ -n "$("$patchelf" --print-rpath "$plugin")" ]; then "$patchelf" --set-rpath '$ORIGIN:$ORIGIN/../../lib' "$plugin"; fi
done
# linuxdeploy gives the static rqbit an rpath, which makes it crash: put back the untouched copy, and pack with the
# appimage plugin alone, since another linuxdeploy pass would patch it again.
cp build/linux/x64/release/bundle/rqbit "$app/usr/bin/rqbit"
OUTPUT=$out "$deploy/squashfs-root/usr/bin/linuxdeploy-plugin-appimage" --appdir "$app"
"$app/usr/bin/rqbit" --version >/dev/null
if grep -q "$helpers" "$app/usr/lib/$(basename "$wpe")"; then
  echo 'the bundled WebKit still looks for its programs on the system' >&2
  exit 1
fi
# Nothing may look for its libraries in a directory that only the machine that built it has.
for elf in "$app"/usr/bin/aniview "$app"/usr/bin/lib/*.so; do
  if "$patchelf" --print-rpath "$elf" | tr ':' '\n' | grep -v '^$ORIGIN' | grep .; then
    echo "$elf still looks for libraries outside the AppImage" >&2
    exit 1
  fi
done
# Every bundled library must be findable inside the AppImage.
if grep -rl --include='*.so*' -e '' "$app/usr/lib" | xargs -r "$patchelf" --print-needed | grep '^/'; then
  echo 'a bundled library still links another by full path' >&2
  exit 1
fi
