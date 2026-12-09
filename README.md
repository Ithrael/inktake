# InkTake

基于 ESP32‑S3 和 1.54 英寸墨水屏的 DIY 录音卡。录音保存在 microSD 卡上，录音时可以用实体按键打书签。iPhone 通过蓝牙找到录音卡，再用 Wi‑Fi 直连导入长录音，自动合并为一条 WAV。

开发板购买（非触控、不带锂电池） [微雪 ESP32-S3-ePaper-1.54-EN](https://www.waveshare.net/shop/ESP32-S3-ePaper-1.54-EN.htm)

| 目录 | 内容 |
| --- | --- |
| [ios](ios/) | iPhone App，支持回听、跳过空白、选段转写和飞书导出。用 Xcode 打开 `GT6Memo.xcodeproj`。 |
| [firmware](firmware/) | ESP32‑S3 固件，使用 ESP‑IDF 5.5.2。编译和刷写见[固件说明](firmware/README.md)。 |
| [apk](apk/TODO.md) | 安卓端开发待办。 |
