# Android 虚拟屏：启动与画面边界

- 关闭虚拟屏模式时，自动模式照常使用主屏。开启后，指定虚拟屏或批次中的操作固定在同一个有效的目标屏上。启动失败、屏幕已关闭、系统拒绝或结果未知时，不重试到主屏、不继续执行可能落到另一窗口的批次步骤。显式的「主屏」和「切回主屏」仍可使用。
- 普通模式使用 Android 的第二屏 API，先做平台兼容检查。只有在用户已开启虚拟屏、也已授权并连通 Shizuku/本机无线调试时，才会在发起前选定现有调试通道。不会在普通启动失败后升到调试权限，不会因某个通道失败而改用另一通道，不自动配对或授予权限。设备或系统策略仍可拒绝特定应用。
- 提交启动不等于打开成功：只有已连接的无障碍服务从指定显示屏读取到了目标应用的实时顶层应用窗口才确认。若系统把应用放到主屏且实际可观察，会报告错屏；如果系统未提供可验证的窗口，则明确报告未确认。网页只确认承载应用窗口在目标屏上，不代表网站已加载。
- Android 系统快捷动作（闹钟、计时器、日程、分享、导航）不能保证在指定虚拟屏执行。`phone_intent` 在虚拟屏已选或尚未清理时提前拒绝；如原来在主屏等待确认，真正发出请求前也会重新检查。不以关闭虚拟屏或自动切主屏作为重试。独立的显式主屏入口不变。
- 悬浮窗每次重建都等自己的第一帧。旧窗口销毁不得拆掉新画面，抓帧只接受当前显示屏和当前 Surface；无帧时有限等待后返回暂未就绪，不递归请求另一层、不截主屏。系统限制或受保护的视频/画面仍可能不可捕获。
- 「虚拟屏有效」不代表画面已经可操作。触控、滚动、按键、文字操作和手动悬浮窗触控都要求当前 Surface 已实际呈帧；等待确认期间来源切换也不能复用先前坐标或默认切到主屏。更换预览来源、显示暂停或关闭会废弃旧帧。贴边返回后台时用新图像接收器，不复用上一个来源可能排队的缓存。真正纯黑或静止的有效画面不因颜色或时间被拒绝。已经提交给 Android 的操作无法撤销；完成不明时不会由 GrassBag 改通道重发。

## 验证

纯 Kotlin 路由测试，不需要 Android 或 DSH：

```sh
cd app
kotlinc \
  android/app/src/main/kotlin/dev/grassbag/grassbag/PhoneDisplayRouting.kt \
  tool/android_phone_display_routing_test.kt \
  -include-runtime -d /tmp/grassbag-display-routing.jar
java -jar /tmp/grassbag-display-routing.jar
kotlinc \
  android/app/src/main/kotlin/dev/grassbag/grassbag/VirtualDisplayFrameEpoch.kt \
  tool/android_virtual_display_frame_epoch_test.kt \
  -include-runtime -d /tmp/grassbag-display-frame.jar
java -jar /tmp/grassbag-display-frame.jar
```

Android 允许第二屏的设备或离线模拟器上，使用自建、非敏感测试 App：
1. 在没有调试授权的情况下，尝试打开一个系统不允许出现在虚拟屏上的测试 App。拒绝后验证主屏未被切换、后续批次步骤未执行。显式选主屏后再独立验证其可用。
2. 在已经有正规 Android 调试授权且虚拟屏开启的情况下，冷打开一个设备允许的测试 App。记录 Android 实际 Activity display ID，以及工具返回的 display ID。两者应相同且大于 0。已可见时再次打开不应重复启动。
3. 在渲染中多次贴边/展开，确认画面恢复；在无帧或屏幕退役时分别截图和点击，应得到明确失败，虚拟屏的测试 App 和主屏都不应收到这次点击。然后让当次来源呈现一张自建纯黑画面，确认仍能截图、同屏触控；已废弃来源的旧操作不会因此复活。不使用身份凭据、真实项目或联网模型。
