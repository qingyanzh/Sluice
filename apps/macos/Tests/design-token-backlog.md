# 设计规范检查的例外登记

`DesignTokenLintTests` 与 `SpecChecklistLintTests` 逐文件核对本表处数，增加或减少都要复核：多出的是新违规，少了要把这一行调低或删掉，表只缩不涨。强调色按 6.4 的用途经 `AccentRole`（`SystemGlass.swift`）取，机器格式经 `MachineFormat`，人读格式与百分比经 `DisplayFormat`，判定颜色经 `Verdict`；这几项已无登记（12-14）。

### 提示里的“请”（存量）

`SpecChecklistLintTests.testTextDoesNotSayPlease` 拦新增；下表是 12-11 的存量，大多是错误与引导句。退出条件：各页逐页整改时按第 8 节改成中性说法（写发生了什么、怎么处理），处数随之调低。

| 检查 | 文件 | 处数 | 保留理由 |
| --- | --- | --- | --- |
