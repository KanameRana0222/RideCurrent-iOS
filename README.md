# 闪骑调校 · RideCurrent iOS

面向 iOS 16 及以上 iPhone 的独立 SwiftUI + CoreBluetooth 工程，移植自 [RideCurrent Android](https://github.com/KanameRana0222/RideCurrent)。目标车型为九号 M5、M3、MZ330 闪骑。车型、固件与 iOS 蓝牙通信仍需实车验证。

> 仅供学习研究。只在本人拥有或已获明确授权的车辆上使用，遵守当地法规，禁止商业或违法用途。请在安装后 24 小时内卸载并删除安装包。错误的仪表、电池或电流配置可能造成车辆无法启动、过热、设备损坏或人身伤害。卸载应用不会恢复车辆设置。

## 安装

从 Actions 构建产物（见下文）或已有的 Release 获取 `RideCurrent-unsigned.ipa` 和同名 `.sha256` 文件。在文件所在目录执行 `shasum -a 256 -c RideCurrent-unsigned.ipa.sha256` 核验文件。未签名 IPA 无法直接安装，需使用自己信任的自签工具（如 AltStore Classic 或 Sideloadly）和自己的 Apple 账户签名安装，按 iOS 提示信任开发者、开启开发者模式。签名有效期取决于账户类型；续签请保持同一签名身份和应用标识，以免丢失本地备份。切勿向本项目提交 Apple 账户、证书或配对密钥。

## 操作

1. 将车辆停稳，开启蓝牙，在「车辆信息」点「扫描车辆」并允许蓝牙访问。扫描持续 12 秒，按 iOS 外设标识去重，仅显示 14 位可打印 ASCII 名称。核对序列号后连接。
2. 首次配对在提示后 60 秒内按车端配对键。已有密钥可在连接前填写 32 或 64 位十六进制字符，仅保留在内存中。请保持应用在前台，进入后台会断开连接。
3. 等待自动读取，先查看「只读诊断」。缺失字段显示为「—」，推算电压仅供参考。首次测试请先验证读取及断开。
4. 「功能调整」可分别确认仪表电压、计量档位和控制器最大电流。N 开头车辆的仪表与计量仅可读；仪表写入要求仪表、彩屏、中控、计量版本分别为 `0259 / 0155 / 05CA / 0429`（十六进制）。计量校验不通过时禁止写入两项。
5. 仪表和计量写前重新核对配置，将每辆车首次可识别的原值保存到本机，备份失败则取消。可恢复且与当前不同的项目会显示「恢复原值」。仪表可能断电保持，计量档位可能断电恢复。删除应用将删除备份。
6. 电流不在备份中，请自行记录原值。40–85 A 是界面范围，需遵循车辆、电池及控制器额定限制。等待独立回读完成；超时或断开时写入可能已经生效，先重新读取，避免重复写入。

## 开发与发布

无需 Android 工程、第三方 Swift 包、开发者团队或签名证书。使用完整 Xcode（建议 16.4 或更高版本，含 iOS SDK）打开 `RideCurrent.xcodeproj`。默认关闭签名，构建目标为通用 iOS 设备。

```bash
bash scripts/test.sh       # macOS + Swift 命令行工具即可运行
bash scripts/build-ipa.sh  # 需完整 Xcode
```

输出为 `build/RideCurrent-unsigned.ipa` 和 `build/RideCurrent-unsigned.ipa.sha256`。脚本直接指定 `iphoneos` 真机 SDK，使用独立 PNG 图标，无需安装模拟器运行时。若 Xcode 界面提示缺少 iOS 平台，请优先使用上述脚本。如 Xcode 位于非标准路径，设置 `DEVELOPER_DIR` 指向其 `Contents/Developer`。

推送任意标签到 GitHub 时，[Build unsigned IPA](https://github.com/KanameRana0222/RideCurrent-iOS/actions/workflows/ipa.yml) 会自动测试、打包并校验。也可以在 Actions 页面选择 **Run workflow** 手动构建。成功后在对应运行的 **Artifacts** 下载 `RideCurrent-unsigned`，解压后可获取 IPA 和校验文件。工作流不会自动创建 Release。应用版本取自工程的 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION`，请在打标签前更新并提交。

```bash
git tag v1.0.0-beta.1
git push origin v1.0.0-beta.1
```

如需另行创建 GitHub Release，在本机登录 GitHub CLI 后执行 `bash scripts/release.sh v1.0.0-beta.1`。脚本核对本地和远端版本，重新测试及构建，并把 IPA 和校验文件附加到 Release（含连字符的标签标记为预发布）。Release 可见性随仓库设置。

`Core/` 包含协议、会话、校验和备份；`App/` 包含界面与 CoreBluetooth 传输；`Tests/` 使用合成序列号、Android 测试向量和模拟对端。测试无法替代真机和实车验收。反馈时请遮挡车辆标识和密钥。

## 致谢

仪表与计量参考 [BFGCalibration](https://github.com/NYK555/BFGCalibration) 和 [Ninebot-BFG-Calibration](https://github.com/sunce66666666/Ninebot-BFG-Calibration)。图标沿用 Android 版配色及 Google Material Icons 的 `flash_on` 轮廓，已缩放并转换为 PNG，见 [Apache 2.0 许可](LICENSE-Material-Icons.txt)。
