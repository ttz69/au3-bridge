cmake_minimum_required(VERSION 3.25)
project(AU3Bridge VERSION 1.0.0 LANGUAGES CXX OBJCXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 20)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()
set(V "${CMAKE_SOURCE_DIR}/third_party/vst3sdk")
add_compile_definitions($<IF:$<CONFIG:Debug>,DEVELOPMENT=1,RELEASE=1>)
include_directories(SYSTEM ${V})
include_directories(src)
add_compile_options(-fvisibility=hidden)

file(GLOB SDK_SRC ${V}/base/source/*.cpp ${V}/base/thread/source/*.cpp ${V}/pluginterfaces/base/*.cpp)
add_library(sdk STATIC ${SDK_SRC}
  ${V}/public.sdk/source/common/commoniids.cpp ${V}/public.sdk/source/common/memorystream.cpp
  ${V}/public.sdk/source/common/pluginview.cpp
  ${V}/public.sdk/source/vst/vstinitiids.cpp ${V}/public.sdk/source/vst/vstbus.cpp
  ${V}/public.sdk/source/vst/vstparameters.cpp
  ${V}/public.sdk/source/vst/vstcomponentbase.cpp
  ${V}/public.sdk/source/vst/vstsinglecomponenteffect.cpp)
target_compile_options(sdk PRIVATE -w)
target_link_libraries(sdk PUBLIC "-framework CoreFoundation")

set(ARC -fobjc-arc -Wall -Wno-unguarded-availability-new)
add_library(AU3Bridge MODULE src/Catalog.mm src/Engine.mm src/RenderThread.mm src/Plugin.mm src/Editor.mm src/Factory.mm
  ${V}/public.sdk/source/main/macmain.cpp ${V}/public.sdk/source/main/moduleinit.cpp)
target_compile_options(AU3Bridge PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:${ARC}>)
target_link_libraries(AU3Bridge PRIVATE sdk "-framework Cocoa" "-framework AudioToolbox" "-framework CoreAudio" "-framework AVFoundation" "-framework CoreAudioKit")
target_link_options(AU3Bridge PRIVATE -Wl,-exported_symbol,_GetPluginFactory -Wl,-exported_symbol,_bundleEntry -Wl,-exported_symbol,_bundleExit)
set_target_properties(AU3Bridge PROPERTIES BUNDLE TRUE BUNDLE_EXTENSION vst3 OUTPUT_NAME "AU3 Bridge"
  MACOSX_BUNDLE_INFO_PLIST ${CMAKE_SOURCE_DIR}/resources/Info.plist)
add_custom_command(TARGET AU3Bridge POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E echo_append "BNDL????" > "$<TARGET_BUNDLE_CONTENT_DIR:AU3Bridge>/PkgInfo"
  COMMAND codesign --force --sign - "$<TARGET_BUNDLE_DIR:AU3Bridge>" VERBATIM)

# Loads every installed AU3 once so the DAW sees its real outputs and parameters immediately.
add_executable(au3prime tests/prime.mm src/Catalog.mm src/Engine.mm)
target_compile_options(au3prime PRIVATE ${ARC})
target_link_libraries(au3prime PRIVATE "-framework Cocoa" "-framework AudioToolbox" "-framework AVFoundation" "-framework CoreAudioKit")

set(H ${V}/public.sdk/source/vst/hosting)
add_library(hosting STATIC ${H}/connectionproxy.cpp ${H}/eventlist.cpp ${H}/hostclasses.cpp ${H}/module.cpp
  ${H}/module_mac.mm ${H}/parameterchanges.cpp ${H}/pluginterfacesupport.cpp ${H}/processdata.cpp ${H}/plugprovider.cpp ${V}/public.sdk/source/common/threadchecker_mac.mm
  ${V}/public.sdk/source/vst/utility/stringconvert.cpp ${V}/public.sdk/source/common/commonstringconvert.cpp
  ${V}/public.sdk/source/common/readfile.cpp)
target_compile_options(hosting PRIVATE -w $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
target_link_libraries(hosting PUBLIC sdk "-framework Cocoa")

add_executable(hosttest tests/hosttest.mm)
target_compile_options(hosttest PRIVATE ${ARC})
target_link_libraries(hosttest PRIVATE hosting "-framework AudioToolbox" "-framework QuartzCore")

file(GLOB_RECURSE VAL ${V}/public.sdk/source/vst/testsuite/*.cpp ${H}/test/*.cpp)
add_executable(validator EXCLUDE_FROM_ALL ${VAL} ${V}/public.sdk/source/main/moduleinit.cpp
  ${V}/public.sdk/source/vst/moduleinfo/moduleinfoparser.cpp ${V}/public.sdk/source/vst/utility/testing.cpp ${V}/public.sdk/source/vst/vstpresetfile.cpp
  ${V}/public.sdk/samples/vst-hosting/validator/source/main.cpp
  ${V}/public.sdk/samples/vst-hosting/validator/source/usediids.cpp
  ${V}/public.sdk/samples/vst-hosting/validator/source/validator.cpp)
target_compile_options(validator PRIVATE -w)
target_link_libraries(validator PRIVATE hosting)
