#!/bin/bash
# Проверка конвейера на Mac с подставным движком (ИИ-движок Apple в CI недоступен).
set -e
cd "$(dirname "$0")/.."
B=$(mktemp -d)
swiftc -parse-as-library -emit-library -static -emit-module -module-name SmoothCore -emit-module-path "$B/SmoothCore.swiftmodule" -o "$B/libSmoothCore.a" Core/Sources/SmoothCore/*.swift
FF="$PWD/ffmpeg/macos"
clang -c -O2 -Wall -mmacosx-version-min=26.0 -I "$FF/include" -o "$B/mediaprep.o" App/mediaprep.c
swiftc -target "$(uname -m)-apple-macos26.0" -swift-version 5 -suppress-warnings -I "$B" -L "$B" -lSmoothCore \
  -import-objc-header App/Smooth-Bridging-Header.h "$B/mediaprep.o" -L "$FF/lib" -lavfilter -lavformat -lavcodec -lswresample -lswscale -lavutil -lz -lbz2 \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -o "$B/test" \
  App/Support.swift App/BoundedQueue.swift App/SourceVideo.swift App/ClipConverter.swift App/WorkControl.swift \
  App/FilmJob.swift App/FilmRunner.swift App/SegmentJoiner.swift App/FilmStream.swift App/MediaPreparer.swift PipelineTest/StubEngine.swift PipelineTest/main.swift
"$B/test" PipelineTest/Fixtures
