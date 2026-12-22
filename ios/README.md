# Smooth (iOS)

Интерполяция кадров видео (например 25 → 120 fps) на iPhone через `VTFrameProcessor` + `VTFrameRateConversionConfiguration`.
Форк [WebberningMoney/frame-booster](https://github.com/WebberningMoney/frame-booster) (MIT): оттуда взят подход к сетке кадров, пулам и настройке движка.

- Фильмы целиком: сегменты с сохранением прогресса, склейка без перекодирования, детект смены сцен, защита от перегрева, встроенный плеер, который показывает фильм во время обработки.
- iOS 26+, без entitlements, неподписанный IPA собирает GitHub Actions (артефакт `Smooth-unsigned-ipa`).
- `Core` — расчёт сетки, тесты: `cd ios/Core && swift test`.
- `App` — приложение; проект создаёт XcodeGen из `project.yml`.
- `MediaPrep/build-ffmpeg.sh` — сборка урезанного FFmpeg (LGPL, без сети), `App/mediaprep.c` — перекладка MKV, AVI и прочих форматов в MP4.
