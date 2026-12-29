#!/bin/bash
# Build pinned static dependencies locally. No executable downloads or host services.
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/build.sh"
cd "$(dirname "$script")/../.."
root=$PWD
platform=${1:-macosx}
if [[ $platform == macosx && $# -lt 2 ]]; then
 "$script" macosx arm64
 "$script" macosx x86_64
 exit
fi
arch=${2:-arm64}
case "$platform:$arch" in
 macosx:arm64|macosx:x86_64|iphoneos:arm64) ;;
 *) echo 'Expected macosx [arm64|x86_64] or iphoneos arm64' >&2; exit 1;;
esac
case "$platform" in
 macosx) target=darwin64-$arch-cc; minimum=-mmacosx-version-min=12.0; cmake_args=(-DCMAKE_OSX_DEPLOYMENT_TARGET=12.0);;
 iphoneos) target=ios64-xcrun; minimum=-miphoneos-version-min=13.0; cmake_args=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0);;
 *) echo 'Expected macosx or iphoneos' >&2; exit 1;;
esac
out="$root/build/rdp/$platform"
if [[ $arch == x86_64 ]]; then out="$out-intel"; fi
mkdir -p "$out"
cd "$out"
fetch(){
 if [[ ! -f $1 ]]; then
   curl -fLsS --retry 3 "$2" -o "$1.part"
   mv "$1.part" "$1"
 fi
 echo "$3  $1" | shasum -a 256 -c -
}
fetch rdp.tar.gz https://codeload.github.com/FreeRDP/FreeRDP/tar.gz/refs/tags/3.35.0 9434c15d96864f2e5693750bf87093c1fba29f89476d4bb61a5702d5955938f8
fetch ssl.tar.gz https://github.com/openssl/openssl/releases/download/openssl-3.6.5/openssl-3.6.5.tar.gz a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98
jobs=${JOBS:-5}
if [[ ! -e ssl/lib/libssl.a ]];then
 tar xzf ssl.tar.gz
 (cd openssl-3.6.5
 ./Configure "$target" no-shared no-tests no-apps no-module "$minimum" --prefix="$out/ssl" "-ffile-prefix-map=$out=."
 make -j"$jobs" build_libs
 make install_dev)
fi
if [[ ! -d FreeRDP-3.35.0 ]]; then tar xzf rdp.tar.gz; fi
cmake -S FreeRDP-3.35.0 -B obj "${cmake_args[@]}" -DCMAKE_OSX_ARCHITECTURES="$arch" \
 -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DWITH_CLIENT=OFF -DWITH_SERVER=OFF \
 -DWITH_SAMPLE=OFF -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_X11=OFF \
 -DWITH_MANPAGES=OFF -DWITH_CUPS=OFF -DWITH_PCSC=OFF -DWITH_FUSE=OFF \
 -DWITH_KRB5=OFF -DWITH_GSSAPI=OFF -DWITH_WINPR_TOOLS=OFF -DWITH_WINPR_JSON=OFF \
 -DWITH_AAD=OFF -DWITH_MACAUDIO=OFF -DWITH_SMARTCARD_EMULATE=OFF -DWITH_URBDRC=OFF \
 -DCHANNEL_URBDRC=OFF -DWITH_WEBVIEW=OFF -DOPENSSL_USE_STATIC_LIBS=TRUE -DWITH_ICU=OFF \
 -DWITH_PKCS11=OFF -DWITH_CAIRO=OFF -DWITH_DSP_FFMPEG=OFF -DWITH_SDL_AUDIO=OFF \
 -DWITH_OPUS=OFF -DWITH_SMARTCARD_PCSC=OFF -DWITH_CLIPRDR_FILE_APPLE=OFF -DWITH_APPLE_VIDEOTOOLBOX=ON \
 -DWITH_WINPR_UTILS=OFF -DWITH_GFX_H264=ON -DWITH_CCACHE=OFF -DWITH_LIBUSB=OFF \
 -DWITH_DSP_EXPERIMENTAL=OFF -DWITH_JSONC=OFF \
 -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF "-DCMAKE_C_FLAGS=-Wno-deprecated-declarations -ffile-prefix-map=$out=." \
 -DOPENSSL_SSL_LIBRARY="$out/ssl/lib/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$out/ssl/lib/libcrypto.a" \
 -DOPENSSL_INCLUDE_DIR="$out/ssl/include" -DCMAKE_INSTALL_PREFIX="$out/sdk"
cmake --build obj -j"$jobs" --target install
xcrun --sdk "$platform" clang -arch "$arch" "$minimum" -O3 -Wno-deprecated-declarations \
 -Isdk/include/freerdp3 -Isdk/include/winpr3 -Issl/include -c "$root/native/rdp/client.c" -o bridge.o
xcrun libtool -static -o libHermesRDP.a bridge.o sdk/lib/lib{freerdp-client3,freerdp3,winpr3}.a obj/channels/*/common/*.a ssl/lib/lib{ssl,crypto}.a
