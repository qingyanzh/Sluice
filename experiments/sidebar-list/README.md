# 侧栏底层改用系统 List 的实验（进行中，未出结论）

独立程序，不接入 Sluice、不碰网络。`swift build` 后运行 `.build/debug/SidebarList -variant appkit -scheme light -bottom stack -selftest YES -shots $PWD/screenshots`；`make-app.sh` 打包成 .app 供辅助功能工具检查；`compose.swift` 拼对比图（未用）。参数见 `Sources/SidebarList/main.swift` 开头。

## 结论

见 `docs/design-notes.md`“侧栏底层改用系统 List 的实验”。对比图在 `compare/`：`variants-light.png`、`variants-dark.png`（现有快照与四种做法）、`inactive.png`（窗口失焦）、`width.png`（最窄、最宽）、`fixed-bottom.png`（三种固定区写法）。`screenshots/`（自测截的原图、日志与 Accessibility Inspector 截图，约 11 MB）只留在分支 `claude/sidebar-experiment-f919da` 的提交 `f3f4b12` 里，没有进主线；重跑上面的命令会重新生成。

自测脚本 `-selftest YES` 依次：截初始图、方向键、⌘5、⌥⌘D 跳进折叠组、Tab、折叠、另开一个窗口让主窗口失焦、拖到最窄和最宽、矮窗口滚到底；每步写日志（选中值、底层表格的选中行与高亮样式、第一响应者）。
