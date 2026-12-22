#!/bin/bash
# Проверка конвейера на Mac с подставным движком (ИИ-движок Apple в CI недоступен).
set -e
cd "$(dirname "$0")/.."
B=$(mktemp -d)
swiftc -parse-as-library -emit-library -static -emit-module -module-name SmoothCore -emit-module-path "$B/SmoothCore.swiftmodule" -o "$B/libSmoothCore.a" Core/Sources/SmoothCore/*.swift
swiftc -target "$(uname -m)-apple-macos26.0" -swift-version 5 -suppress-warnings -I "$B" -L "$B" -lSmoothCore -o "$B/test" \
  App/Support.swift App/BoundedQueue.swift App/SourceVideo.swift App/ClipConverter.swift App/WorkControl.swift \
  App/FilmJob.swift App/FilmRunner.swift App/SegmentJoiner.swift App/FilmStream.swift PipelineTest/StubEngine.swift PipelineTest/main.swift
"$B/test"
