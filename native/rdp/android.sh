#!/usr/bin/env bash
# Build the libraries for Flutter's target ABIs, independent of the host CPU.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
out=$root/build/rdp/android
export ANDROID_NDK_ROOT="${1:?Pass the Android NDK directory}"
shift
toolchains=("$ANDROID_NDK_ROOT"/toolchains/llvm/prebuilt/*/bin)
export PATH="${toolchains[0]}:$PATH"
mkdir -p "$out"
cd "$out"
if [[ ! -f ssl.tar.gz ]]; then
  curl -fsSL --retry 3 https://github.com/openssl/openssl/releases/download/openssl-3.6.5/openssl-3.6.5.tar.gz -o ssl.tar.gz.part
  mv ssl.tar.gz.part ssl.tar.gz
fi
echo 'a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98  ssl.tar.gz' | shasum -a 256 -c -
for abi in "$@"; do
  case $abi in
    arm64-v8a) target=android-arm64;;
    armeabi-v7a) target=android-arm;;
    x86_64) target=android-x86_64;;
    *) echo "Unsupported ABI $abi" >&2; exit 1;;
  esac
  mkdir -p "$out/$abi"
  cd "$out/$abi"
  if [[ ! -f ssl/complete ]]; then
    tar xzf ../ssl.tar.gz
    (cd openssl-3.6.5
     ./Configure "$target" -D__ANDROID_API__=24 no-shared no-tests no-apps no-module -fPIC \
       "--prefix=$out/$abi/ssl" --libdir=lib "-ffile-prefix-map=$out=."
     make -j"${JOBS:-5}" build_libs
     make install_dev)
    touch ssl/complete
  fi
  cmake -DOUT="$PWD" -DABI="$abi" -P "$root/native/rdp/portable.cmake"
  mkdir -p "$out/jni/$abi"
  cp obj/libscreenrobin_rdp.so "$out/jni/$abi/"
done
