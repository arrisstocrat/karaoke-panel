# Локальная сборка панели

Нужны macOS 15+, инструменты Xcode и намеренно подготовленный Apple Silicon-бандл помощника с адаптером из `bridge`. Разрешения пользователя и учётные данные не входят в пакет.

```sh
swiftc -j 1 -target arm64-apple-macosx15.0 -parse-as-library Sources/Karaoke.swift -o KaraokePanel
./KaraokePanel --test-spotify
./KaraokePanel --test-originals
```

Для пакета создайте `Караоке.app`, положите `Sources/Info.plist` в Contents, бинарный файл — в Contents/MacOS, иконку и MIT notice — в Contents/Resources. Подготовленный помощник положите в Contents/Helpers. Подпишите сначала вложенный .app, потом внешний; `--test-packaged-helper` проверяет, что внешний бинарный файл находит вложенный из любого каталога.
