#!/bin/sh
# Install as the Hermes desktop user, without sudo or a background service.
set -eu
umask 077
cd "$(dirname "$0")"
base="$HOME/.local/share"
app="$base/hermes-passkey-browser"
menu="$base/applications/hermes-passkeys.desktop"
case "$HOME" in
  *[!a-zA-Z0-9_./-]*) echo 'Unsupported home directory for the desktop entry.' >&2; exit 1;;
esac
test ! -L "$app" && test ! -L "$menu" || exit 1
if [ -e "$menu" ] && ! grep -Fxq 'X-Hermes-Passkeys=true' "$menu"; then
    echo 'Another launcher already uses this file.' >&2; exit 1
fi
mkdir -p "$base/applications" "$app"
for file in launch.py start.html; do
    tmp=$(mktemp "$app/.install.XXXXXXXX")
    cp "$file" "$tmp"
    mv "$tmp" "$app/$file"
done
entry=$(mktemp "$base/applications/.hermes-XXXXXXXX.desktop")
trap 'rm -f "$entry"' EXIT
cat > "$entry" <<EOF
[Desktop Entry]
Type=Application
Name=Hermes Passkey Browser
Comment=Open a separate Chromium profile for this Hermes screen
Exec=/usr/bin/python3 $app/launch.py
Icon=web-browser
Terminal=false
Categories=Network;WebBrowser;
OnlyShowIn=XFCE;
X-Hermes-Passkeys=true
EOF
if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$entry"; fi
mv "$entry" "$menu"
trap - EXIT
echo 'Installed Hermes Passkey Browser in the XFCE Internet menu.'
