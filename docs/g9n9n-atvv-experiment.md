# G9N9N `0x011B` 语音键协议对照实验（真机步骤）

目标：只用原生语音键，点一下开始、松手不断音、再点一下结束。这里验证的是固件行为，代码能编译、自动测试通过都不代表成立。

## 依据

[Google Voice over BLE spec 1.0](https://wangefan.github.io/linux_kernel_driver/resources/Google_Voice_over_BLE_spec_v1.0.pdf)：`GET_CAPS` 末字节声明主机支持的交互模型，遥控器在 `CAPS_RESP` 里回报实际采用的模型。

| 实际模型 | 按下 | 松手 |
| --- | --- | --- |
| `00` On-request | `08`（另发 HID 搜索键） | 无，音频只由主机开关 |
| `01` Press-to-Talk | `04 01`，开始推流 | 不停流 |
| `03` Hold-to-Talk | `04 03`，开始推流 | `00 02` 停流 |

目前这只遥控器在声明 `03` 时回报 `03`。固件不一定照规范做，一切以实收报文为准。

## 模式

设置 → 遥控器连接 → 热麦卡片下方「协议对照实验」。默认是对照；热麦开启时不能切换；每次只改一个变量。

| 模式 | `GET_CAPS` | `MIC_OPEN` |
| --- | --- | --- |
| 对照 | `0A 01 00 00 03 03` | `0C 00` |
| 仅 On-request | `… 03 00` | `0C 00` |
| Press-to-Talk 和 On-request | `… 03 01` | `0C 00` |
| 对照 + Capture 开麦 | `… 03 03` | `0C 01` |
| 只监听 | 不发送 | 不发送 |

## 每个模式怎么测

1. 关闭热麦，选模式。
2. 在 Mac 上关掉蓝牙 5 秒再打开。应用内重连不一定断开物理链路，上一次协商的结果可能残留。
3. 等遥控器连接就绪，开启热麦，再等 10 秒。
4. 按一下语音键立即松开，连续说话 8 秒，再按一下。重复 3 次。

顺序：对照 → 仅 On-request → Press-to-Talk → Capture → 只监听。

只监听模式不能开热麦，也不能语音输入：按一下语音键，再按住 2 秒，只看日志。

## 看日志

| 日志 | 含义 |
| --- | --- |
| `ATVV EXPERIMENT variant=… requested_model=… actual_model=…` | 请求与实际模型 |
| `REM MIC press source=…` | 按键来自 `start_search` 还是哪种 `audio_start`；`ignored=duplicate` 是同一次按键的另一种上报（`08` 与 `audio_start` 相隔不到 1 秒），或 150 ms 内的重复 |
| `REM MIC audio_start reason=…`、`audio_stop reason=…` | 原始原因码 |
| `REM MIC first_packet_ms`、`first_audio_ms`、`first_route_ms` | 首包、首解码、首路由 |
| `REM MIC reopen_gap_ms`、`decoded_gap_ms` | 停流重开或收包中断造成的空档 |
| `REM MIC input_summary …` | 每次输入一行 |
| `ATVV EXPERIMENT probe control=…`、`probe audio_packets=…` | 只监听模式收到的报文 |

## 通过标准

同一模式下 3 次都满足：

- `actual_model` 等于请求值。
- `input_summary` 里 `remote_stops=0`、`end=toggle`（第二次按键结束），`max_gap_ms` 小于 200（含开始到首个音频的延迟和结束前的静音）。
- `audio_ms` 不低于 `duration_ms` 的 90%（这只遥控器实际采样约 15.3 kHz，略低于标称值）。

首包快但松手后断音，不算通过。8 秒的测试不会碰到 55 秒轮换；超过一分钟的输入仍会有约 1 秒空档。

## 注意

- On-request 和 Press-to-Talk 模式下，热麦关闭时语音键不起作用；固件仍按 `04 03` 上报时除外。
- On-request 模式下遥控器可能同时发 HID 搜索键。`0x011B` 的 HID 报告通常被 macOS 丢弃；如果按键时弹出聚焦搜索或 Siri，请记下来。
- 测完切回对照。
