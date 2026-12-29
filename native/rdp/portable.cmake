# Run in script mode. Isolate FreeRDP's project-wide options from Flutter.
cmake_minimum_required(VERSION 3.20)
set(src "${OUT}/FreeRDP-3.35.0")
set(archive "${OUT}/rdp.tar.gz")
set(hash 9434c15d96864f2e5693750bf87093c1fba29f89476d4bb61a5702d5955938f8)
file(MAKE_DIRECTORY "${OUT}")
if(ABI)
  set(archive "${OUT}/../rdp.tar.gz")
endif()
if(NOT EXISTS "${archive}")
  file(DOWNLOAD https://codeload.github.com/FreeRDP/FreeRDP/tar.gz/refs/tags/3.35.0
       "${archive}.part" TLS_VERIFY ON EXPECTED_HASH SHA256=${hash})
  file(RENAME "${archive}.part" "${archive}")
endif()
file(SHA256 "${archive}" actual)
if(NOT actual STREQUAL hash)
  message(FATAL_ERROR "Unexpected FreeRDP archive hash")
endif()
if(NOT EXISTS "${src}/screenrobin.ready")
  file(ARCHIVE_EXTRACT INPUT "${archive}" DESTINATION "${OUT}")
  # Use upstream targets for transitive static dependencies and platform flags.
  file(APPEND "${src}/CMakeLists.txt" "\ninclude(\"\${SCREENROBIN_DIR}/bridge.cmake\")\n")
  file(TOUCH "${src}/screenrobin.ready")
endif()
set(opts -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DBUILD_SHARED_LIBS=OFF
  "-DSCREENROBIN_DIR=${CMAKE_CURRENT_LIST_DIR}")
foreach(feature CLIENT SERVER SAMPLE FFMPEG SWSCALE X11 WAYLAND MANPAGES CUPS PCSC FUSE
    KRB5 GSSAPI WINPR_TOOLS WINPR_JSON AAD SMARTCARD_EMULATE URBDRC WEBVIEW ICU
    PKCS11 CAIRO DSP_FFMPEG SDL_AUDIO OPUS SMARTCARD_PCSC WINPR_UTILS GFX_H264
    CCACHE LIBUSB DSP_EXPERIMENTAL JSONC PULSE ALSA MEDIACODEC MEDIA_FOUNDATION
    OPENH264 XKB_COMMON SYSTEMD LIBUDEV)
  list(APPEND opts -DWITH_${feature}=OFF)
endforeach()
list(APPEND opts -DCHANNEL_URBDRC=OFF)
if(ABI)
  # Dart loads this library with dlopen. WinPR's JNI converter requires
  # JNI_OnLoad, so use its native Unicode converter on worker isolates.
  list(APPEND opts -DWITH_MEDIACODEC=ON -DWITH_UNICODE_BUILTIN=ON "-DCMAKE_TOOLCHAIN_FILE=$ENV{ANDROID_NDK_ROOT}/build/cmake/android.toolchain.cmake"
    "-DANDROID_ABI=${ABI}" -DANDROID_PLATFORM=android-24 -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON
    "-DOPENSSL_SSL_LIBRARY=${OUT}/ssl/lib/libssl.a" "-DOPENSSL_CRYPTO_LIBRARY=${OUT}/ssl/lib/libcrypto.a"
    "-DOPENSSL_INCLUDE_DIR=${OUT}/ssl/include" -DOPENSSL_USE_STATIC_LIBS=ON)
else()
  # System FFmpeg on Linux, redistributable shared LGPL libraries on Windows.
  # FreeRDP selects VA-API / DXVA2 and falls back to software decoding.
  list(APPEND opts -DWITH_FFMPEG=ON -DWITH_VIDEO_FFMPEG=ON -DWITH_FFMPEG_HWACCEL=ON)
endif()
if(WIN32 AND NOT ABI)
  file(TO_CMAKE_PATH "$ENV{VCPKG_ROOT}/installed/x64-windows" ffmpeg)
  foreach(lib avcodec avutil)
    string(TOUPPER "${lib}" component)
    list(APPEND opts "-D${component}_INCLUDE_DIRS=${ffmpeg}/include"
      "-D${component}_LIBRARIES=${ffmpeg}/lib/${lib}.lib")
  endforeach()
  list(APPEND opts -A x64 -DOPENSSL_USE_STATIC_LIBS=ON -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL
    "-DCMAKE_TOOLCHAIN_FILE=$ENV{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake"
    -DVCPKG_TARGET_TRIPLET=x64-windows-static-md)
endif()
execute_process(COMMAND "${CMAKE_COMMAND}" -S "${src}" -B "${OUT}/obj" ${opts}
  COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_COMMAND}" --build "${OUT}/obj" --config Release
  --parallel 4 --target screenrobin_rdp COMMAND_ERROR_IS_FATAL ANY)
