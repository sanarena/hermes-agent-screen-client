#!/bin/sh
# Install as the Hermes desktop user, without sudo or a background service.
set -eu
umask 077
cd "$(dirname "$0")"
base="$HOME/.local/share"
app="$base/hermes-passkey-browser"
case "$HOME" in
  *[!a-zA-Z0-9_./-]*) echo 'Unsupported home directory for the desktop entry.' >&2; exit 1;;
esac
test ! -L "$app" || exit 1
mkdir -p "$app"
chmod 700 "$app"
for file in launch.py start.html; do
    tmp=$(mktemp "$app/.install.XXXXXXXX")
    cp "$file" "$tmp"
    mv "$tmp" "$app/$file"
done
entry=$(mktemp "$app/.hermes-XXXXXXXX.desktop")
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

# Hermes launches XFCE with per-screen XDG_DATA_HOME, outside the user's menu.
count=0
for profile in "$HOME/.hermes" "$HOME"/.hermes/profiles/*; do
    desktop="$profile/bot-desktop"
    test -d "$desktop" || continue
    test ! -L "$profile" && test ! -L "$desktop" || continue
    data="$desktop/xdg/.local-share"
    if test -f "$desktop/env"; then
        path=$(sed -n 's/^XDG_DATA_HOME=//p' "$desktop/env")
        case "$path" in
            "$desktop"/*) data="$path";;
        esac
    fi
    dir="$data/applications"
    # Check every component before creating directories inside a profile.
    test "$(realpath -m "$dir")" = "$dir" || continue
    mkdir -p "$dir"
    menu="$dir/hermes-passkeys.desktop"
    test ! -L "$menu" || continue
    if [ -e "$menu" ] && ! grep -Fxq 'X-Hermes-Passkeys=true' "$menu"; then
        echo 'Another launcher already uses this file.' >&2; exit 1
    fi
    tmp=$(mktemp "$dir/.install.XXXXXXXX")
    cp "$entry" "$tmp"
    mv "$tmp" "$menu"
    count=$((count + 1))
done
if [ "$count" = 0 ]; then
    echo 'Start a Hermes agent screen before running the installer.' >&2; exit 1
fi
# Retire only the unmodified global shortcut from the previous installer.
old="$base/applications/hermes-passkeys.desktop"
if [ -f "$old" ] && [ ! -L "$old" ] && cmp -s "$old" "$entry"; then
    rm "$old"
fi
echo "Installed Hermes Passkey Browser in $count Hermes XFCE menus."
