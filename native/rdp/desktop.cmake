set(rdp_output "${CMAKE_BINARY_DIR}/rdp")
if(WIN32)
  set(rdp_library "${rdp_output}/obj/Release/screenrobin_rdp.dll")
else()
  set(rdp_library "${rdp_output}/obj/libscreenrobin_rdp.so")
endif()
add_custom_command(OUTPUT "${rdp_library}"
  COMMAND "${CMAKE_COMMAND}" "-DOUT=${rdp_output}" -P "${CMAKE_CURRENT_LIST_DIR}/portable.cmake"
  DEPENDS "${CMAKE_CURRENT_LIST_DIR}/client.c" "${CMAKE_CURRENT_LIST_DIR}/bridge.cmake"
          "${CMAKE_CURRENT_LIST_DIR}/portable.cmake"
  VERBATIM)
if(WIN32)
  file(TO_CMAKE_PATH "$ENV{VCPKG_ROOT}/installed/x64-windows" ffmpeg)
  foreach(lib avcodec avutil)
    file(GLOB dll "${ffmpeg}/bin/${lib}*.dll")
    if(NOT dll)
      message(FATAL_ERROR "Install ffmpeg[core,avcodec]:x64-windows for RDP graphics")
    endif()
    install(FILES ${dll} DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
  endforeach()
  install(FILES "${ffmpeg}/share/ffmpeg/copyright" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
          RENAME FFmpeg-LICENSE.txt COMPONENT Runtime)
endif()
add_custom_target(rdp_bridge DEPENDS "${rdp_library}")
add_dependencies(${BINARY_NAME} rdp_bridge)
install(FILES "${rdp_library}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
