#!/bin/zsh
# Downloads the two things this project needs but does not store in git: Steinberg's VST3 SDK and CMake.
set -e
cd "${0:A:h}"
mkdir -p third_party/cmake-dist
if [[ ! -d third_party/vst3sdk ]]; then
  git clone --depth 1 --branch v3.8.1_build_84 https://github.com/steinbergmedia/vst3sdk.git third_party/vst3sdk
  git -C third_party/vst3sdk submodule update --init --depth 1 base cmake pluginterfaces public.sdk
fi
V=4.5.2
if [[ ! -d third_party/cmake-dist/cmake-$V-macos-universal ]]; then
  curl -fL "https://github.com/Kitware/CMake/releases/download/v$V/cmake-$V-macos-universal.tar.gz" | tar xz -C third_party/cmake-dist
fi
