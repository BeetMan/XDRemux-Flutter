# 原生 SwiftUI 版 0.1.0 截图汇总

内核 0.4.7，Bundle ID `io.github.beetman.xdremux.swiftui`。macOS 截图取自 apple-v0.1.0 DMG 里的包；iPhone 16e 与 iPad mini 为同一提交的开发签名 Release 构建（真机截图）；iPhone Duo 为模拟器 Release 构建。

## macOS（macOS 14 起，Apple Silicon）

左栏照片列表，右栏详情：HDR 预览（按住 "HDR" 对比原图）、转换结果、存储副本 / 在访达中显示 / 分享。工具栏：一帧影像动用两台手机、批量整理、局域网传输、设置，右侧 + 导入与 ▶ 全部转换。

![macOS 列表与详情](macos-detail.png)

## iPad（iPad mini A17 Pro 真机，iPadOS 26）

横竖屏都是两栏：左栏列表常驻，右栏详情。横屏下详情本身再分两栏（照片 | 转换选项 / 照片信息），竖屏时上下堆叠。

![iPad 横屏：转换前的选项](ipad-landscape.png)

![iPad 竖屏：转换结果](ipad-portrait.png)

## iPhone 16e（真机，iOS 26）

| 列表 | 详情（动态照片 → Live Photo） |
|---|---|
| ![iPhone 16e 列表](iphone16e-list.png) | ![iPhone 16e 详情](iphone16e-detail.png) |

| 局域网传输 | 设置 |
|---|---|
| ![iPhone 16e 局域网传输](iphone16e-transfer.png) | ![iPhone 16e 设置](iphone16e-settings.png) |

- 列表：识别类型（UHDR / LHDR）、像素数、动态照片标记、状态；底部"全部转换"。
- 详情：HDR 输出预览、转换结果（输出模式、文件、Live Photo 视频、来源、校验）、已保存到照片（含"已作为 Live Photo 保存到照片库"）/ 分享 / 重新转换。
- 局域网传输：接收开关、设备名（真机默认机型名 "iPhone 16e"）、网络接口、端口；发送到 IP:端口；收件箱。
- 设置：语言、输出（模式、并发、后缀、覆盖、分目录）、Apple 标准（摄影风格 2 / 3、人像）、照片自动存入等。

## iPhone Duo 模拟器（折叠态，对照）

| 列表 | 详情 | 局域网传输 | 设置 |
|---|---|---|---|
| ![Duo 列表](duo-sim-list.png) | ![Duo 详情](duo-sim-detail.png) | ![Duo 传输](duo-sim-transfer.png) | ![Duo 设置](duo-sim-settings.png) |

模拟器里设备名回退为 "iPhone"（机型表没有 iPhone19,4），HDR 预览无 EDR，其余与真机一致。
