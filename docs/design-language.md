# Sluice Flow: macOS design language

Sluice presents the connection state first, then the route, then live activity.
Keep the interface quiet, readable, and consistent across light and dark mode.
Shared layout, colour, and type tokens live in `DS` in
`apps/macos/Sources/SluiceApp/DesignSystem.swift`.

Users' tasks, the window and page templates, how information is presented, and the user's
decisions live in `design-system.md`. This file describes how each page and part is built today;
where it disagrees with `design-system.md`, that file wins and this one is corrected when that part
is next touched. Rules are defined once: the checklist is `design-review.md`, the process
`engineering.md` 5.5; neither is repeated here.

Known disagreements (follow the `design-system.md` clause; delete a row once the part is corrected
here and in code):

| Here | Says today | Follow instead |
| --- | --- | --- |
| Layout: the activity page | a state card with its action, an IP card, four 196 pt cards | 5 (activity, template A): conclusion area, one signal band, the route, equal data blocks; 6.3 flat surfaces |
| Layout: toolbars, page headers, `AdaptiveToolbar` | labelled actions in a page header row | 3 and 6.1: one window toolbar, no page action row, icon-first with `.help` |
| Type and contrast: the token table | 14 pt body, 20 pt page titles and further sizes | 6.2 item 4: the six sizes only |
| Type and contrast / Controls: control heights | 28/24/30 pt in one place, 24/28/36 pt in another | 6.1 item 4 |
| Colour and surfaces: the log page | warning and error rows washed, zebra rows | 5 (logs) and 6.4: colour only on the dot and words, no row tint |
| Colour and surfaces / Controls: cards as the content layer | lists and tables on cards | 4 item 7 and 6.3: tables and lists fill the content area, one surface per block |
| Controls: Primary | `glassButton(prominent: true)` for each card's or sheet's main action | 6.1 item 2 and 7: only the takeover action is filled |

## Copy

Use short Chinese phrases for labels, status messages and guidance. Omit full stops
from titles, buttons and brief hints; separate necessary instructions with a comma
or line break. Keep permissions, consequences and recovery actions clear. Hide
internal identifiers unless people need them to complete an action. Name quota
periods using the actual service window, such as “五小时额度” and “周额度”.

The voice is a professional tool's: neutral, exact, no second person and no chatty phrasing.
One term per concept, everywhere (UI, help, notifications, docs):

| Concept | Use | Never |
| --- | --- | --- |
| Routing through something | 经代理, 使用默认出口 | 走代理, 走默认出口 |
| The `FINAL` rule | 最终规则 | 兜底, 其余所有请求 |
| Rule position | 规则开头 / 最终规则之前 | 最前面, 最后面 |
| `DOMAIN` / `DOMAIN-SUFFIX` / `URL-REGEX` | 完整域名 / 域名后缀 / URL 正则 | 精确域名, 域名及子域名, 网址正则 |
| Sluice's own login | 账户 (Sluice 账户, 账户密钥) | — |
| ChatGPT / Claude logins | 账号 | 账户 |
| Removing this Mac's licence | 取消授权 | 反激活 |
| Empty list | 暂无… | 还没有…, 没有… |
| Work in progress | 正在… (正在保存…) | …中… (保存中…) |
| Acknowledging a notice | 好 | 知道了 |
| A smart profile | 托管 (badge), 规则由 Sluice 托管 | 推荐新手, 开箱即用 |
| Suggesting another search | 尝试其他关键词 | 试试… |

`DesignTokenLintTests.testCopyFollowsTheGlossary` fails on a word from the "Never" column, on 你/您/我们 and on “…中…”.
No 你/你的/帮你/我们 in interface text: say what happens (“仅在 Sluice 中显示，用于区分账号”, not
“帮你分辨各个账号”). Titles, including dialog and alert titles, are statements of the action or
state, never questions: “删除订阅「香港」”, “取消这台 Mac 的授权”, “放弃未保存的修改”; the button
repeats the verb and the line under the title says the consequence. A single-sentence message
ends without “。”; full stops only separate sentences inside longer guidance.

### Notices

Every event, notice-strip message and problem dialog is written in one place,
`NoticeCatalog.swift`, and only from a code: the core's problem codes
(`resources/problem-codes.txt`) and the app's own (`NoticeCode`). No text is derived from log
lines or error wording.

- **Title**: the subject and its outcome — “订阅「测试」未返回可用节点”, “端口 6252 已被占用”,
  “切换配置未完成”. At most 20 characters besides names, no full stop, no 请.
- **Reason**: one sentence, at most 40 characters: what was done about it first, then why —
  “已沿用 11月26日 的缓存，订阅链接可能已失效”. No instruction to wait, no list of steps.
- **Action**: one button, a 2–4 character verb that goes where it is fixed (编辑订阅, 重试,
  改用系统代理). None when nothing can be done.
- **Detail**: fields (对象, HTTP 状态, 缓存, …) then 原始错误. English from the core or the
  system appears only there.
- A failed action is “<action>未完成”; when the core classified the failure, its words are
  the reason. A condition that ends is marked 已恢复 in the list, not posted again.
- Only a notice that leaves the Mac's network changed opens a dialog.

## Layout

- The sidebar opens 212 pt wide and can be dragged between 176 pt (`DS.sidebarMinWidth`)
  and 252 pt; at the narrow end labels stay on one line. Navigation rows are 32 pt tall,
  with 8 pt between rows (the bottom window rows too). A group's title sits
  on top of its first row, `DS.sidebarGroupGap` (8 pt) below the previous group, instead of
  in a system section header, whose larger gap cannot be narrowed. Use a plain 13 pt symbol in a 20 pt box
  and a 14 pt label; the selected row gets a subtle surface, not an icon tile.
- Page gutters are 20 pt. Cards use 14 pt padding, a 12 pt corner radius,
  and 10 pt between peers. Sections use 16 pt of separation. Typography, symbols, fields
  and sheet margins follow the same desktop scale; navigation rows remain 32 pt.
- The activity page opens with one state card: the state, the one action that state calls for
  (a system proxy left pointing at a stopped core offers 关闭系统代理 and 启动内核; reload is a
  round icon button while running), and, under a hairline, the three route facts (出站模式, 当前节点,
  接管方式). Directly under it, the IP 与归属地 card: IPv4 and IPv6 as two outlined tiles side by
  side (stacked below 680 pt), then 本机网络 by interface. Then the four equal 196 pt cards in a
  two-column grid (each column `minWidth: 0`, so a row's two cards are always the same width), then
  traffic statistics. At narrow widths the four cards stack.
  Rankings show three items so they stay within the shared card height. Chains are made on the
  nodes page, not here.
- Grouped lists, as in iOS and System Settings: rows on one card, parted by hairlines that start
  where the words start (after the icon); a value sits right-aligned in grey when it is a default.
  Never small cards inside a card (the guard's 保护选项, DNS settings, the profile's 配置内容).
- Toolbars keep the everyday actions labelled (at most three) and put the occasional ones in one
  round “…” menu (`roundMenu()`): requests keep 暂停更新, 清除请求, 详情; logs keep 跟随最新, 导出.
- Deleting acts at once and offers 撤销 at the bottom of the window for eight seconds (`UndoToast`,
  ⌘Z) instead of a confirmation dialog: rules, hosts, DNS rules, rewrites, policy groups, and
  nodes, subscriptions and chains. Each `UndoOffer` carries its own restore step and refuses if
  anything changed since (a library removal restores the library, then each profile it touched).
  A confirmation stays only where the deletion reaches further than the item: a library item
  other profiles or groups use shows what changes first (`LibraryRemovalSheet`), then offers undo
  too. A policy group can be deleted only when nothing in the profile uses it
  (`PolicyChanges.removalBlocker`: rules, other groups, egress guards, DNS rule outbounds). Facts that name another place open it: a request's rule opens the rules page at that rule,
  its policy groups the strategy page.
- Settings use full-width groups with one alignment system: icon and description
  on the left, controls on the right. Rows have a minimum height of 50 pt and
  12 pt vertical padding; longer descriptions grow naturally. Maintenance actions
  use the same rows, without an additional technical-details section.
- Every page fills the available content area as the window grows. Cards and
  lists share that width; keep the sidebar and small controls at their intended
  sizes. Page headers move controls to a second row when needed. Do not impose
  a shared maximum page width. Align page headers and external filters to the
  measured scroll viewport so permanent scrollbars do not shift card edges.
- Action rows use `AdaptiveToolbar` and `adaptiveAction` from `ActionControls.swift`.
  Measure the whole row, including filters, and show icon plus title whenever it
  fits. Collapse titles together only when space is insufficient; restore them
  automatically as the window grows. Keep text-only form and confirmation actions
  explicit, and keep conventional close/remove glyphs compact.
- Loading feedback belongs in the action's icon area. Keep the title upright and
  reserve the same icon space while busy; never rotate the entire label. The license
  sync action overlays a native progress indicator over its hidden idle icon.
- Use `appHelp` for informational text, fields, badges and rows, `actionHelp`
  for compact action glyphs, and `adaptiveAction` for toolbar buttons. All three
  show their complete localized text after 1.5 seconds of continuous hover, including
  on disabled controls and desktop cards. Native log cells use the same presenter. Use `DS.floating`,
  `DS.smallRadius`, `DS.small` / `DS.smallStrong`, and `DS.ink` / `DS.ink2` so help
  follows the app's light and dark appearance.
- Measure wrapped help at its proposed width before setting the floating window's
  height. Short help uses its natural single-line width; allow for glyph overhang
  and fractional-pixel rounding. Draw help in a manually sized native view so the
  panel cannot enter a hosting-controller intrinsic-size/constraint feedback loop.
  Share `DS.smallPointSize` with the SwiftUI small fonts. Keep it inside the visible
  screen, with 12 pt content padding and a maximum width of 380 pt. Very long help is limited to the available screen height.
  Hints never move controls, take focus, or intercept clicks. Leaving, clicking,
  scrolling, changing windows, or removing the control cancels them. Empty help
  creates no window. Cancel pending timers as well as visible help; movement within
  the same control and text refreshes do not restart the delay. Retain accessible
  names and explanations, and use the shared presenter throughout the app instead of installing an additional system tooltip.
  Hidden kept-alive pages cannot show help. Revalidate the pointer against the
  visible action bounds after page changes or view movement, including when a
  tracking-area exit event is lost.

The command palette (`CommandPalette`, ⌘K) is a 580 pt card 84 pt below the window top over
a light scrim: a 54 pt search row, grouped 44 pt result rows with the highlighted row lifted on Liquid Glass with an accent
edge (`rowHighlight`), and a 34 pt key-hint footer. It lists only what can run in the current state.

Editing sheets use `resizableSheet` with an initial size and minimum bounds.
Keep forms flexible and let scrollable lists expand vertically. Never reset the
window size when fields change; policy member/library panes share extra width.

ChatGPT and Claude account management share the same header, toolbar, two-column
grid, and account cards. Use the standard 20 pt padding for extension headers,
24 pt between sections, and 16 pt between peer cards. Keep settings collapsed by
default. Account cards use compact 14 pt padding and 10 pt internal spacing.
Place provider tabs on the left using the shared glass segmented control and short
ChatGPT / Claude labels. Place the plan beside the account name in an accent-filled,
outlined badge and show the active account in green. Claude cards use the signed-in
email as their title; organization and default-profile names stay out of the card.
Stack quota windows and align metadata and reset rows even while data is loading.
Use visible text for actions and place the More menu alongside refresh and switch.
Quota tracks use the accent blue from 40% remaining and red below 40%, darkening slightly as
the quota falls (no green). Account quotas and subscription traffic share
the one bar (`QuotaBar`); the unfilled part of every quota bar and ring is one light grey
(`DS.quotaTrack`), whatever the fill colour. Subscription traffic fills from what is used and
follows the same line: blue until 60% is used, red after. Adapt both colours to the theme.
Five-hour reset countdowns show hours and minutes; weekly countdowns show days, hours
and minutes. Update every minute using the actual render time (the timeline's minute
boundary can be nearly a minute earlier), round partial minutes up, and keep the exact reset
date in the tooltip. Once the reset time passes, show a waiting status until refreshed.

## Type and contrast

Use SF Pro for text, SF Mono for code and identifiers, and SF Pro Rounded semibold with
monospaced digits for figures. Every text style in the app is one of the tokens below;
a view never sets a point size of its own (icons are sized by their symbol, not by these).
The scale reads at the size of Claude's desktop app (14 pt body, 12–13 pt supporting text,
13 pt code): one step above the AppKit default, because most supporting text is Chinese in a
quiet ink, and PingFang at 11–12 pt regular in grey reads as faint and soft.

| Token | Size and weight | Use |
|-------|-----------------|-----|
| `title` | 20 semibold | Page titles |
| `sheetTitle` | 16 semibold | Sheet titles |
| `display` | 18 semibold | Main state |
| `heading` | 14 semibold | Card and section titles |
| `navigation` / `navigationSelected` | 14 medium / semibold | Sidebar |
| `label` | 14 regular | Body and table contents |
| `labelStrong` | 14 medium | Row names, controls and selected values |
| `small` | 13 regular | Descriptions |
| `smallStrong` | 13 medium | Compact controls and emphasis |
| `caption` | 12 regular | Metadata |
| `captionStrong` | 12 medium | Emphasised metadata |
| `tag` | 11 semibold, monospaced | Uppercase identifiers: protocols, rule types, node kinds |
| `micro` | 10.5 semibold | Counts on badges, the smallest status words on desktop cards |
| `code` / `codeStrong` | 12.5 regular / medium, monospaced | Addresses and configuration values |
| `codeSmall` | 11.5 medium, monospaced | Secondary code beside a value: rule numbers, options, examples |
| `codeField` | 13 regular, monospaced | Code typed into a field |
| `searchField` | 16 regular | The command palette's search line |
| `figureSmall` / `figureMedium` / `figureLarge` | 15 / 20 / 24 semibold rounded | Numbers read at a glance: compact cards, tiles and cards, a page's headline value |

Figures are always ink; their unit follows in `labelStrong` (or `figureUnit`) and `ink2`,
and a small mark beside them (an 8 pt dot of the series colour) says which series they are.
Amounts carry one unit per size range (token use: M, then B, then T) so a column of
figures stays short and aligned.

Choose a type token by the text's role; avoid per-page weight overrides.
Semibold is reserved for headings and active navigation. Selected list rows
use medium; descriptions and metadata stay regular. IPv4 and IPv6 address
values share the same medium monospaced style. Native configuration-editor
headings use semibold rather than bold; native menus keep macOS menu fonts.

Monospaced text is for what must line up character by character: addresses, ports, IPs, rule
values. Names (an app, a policy, a node) are words and use the text face. Monospaced text in a
quiet ink (ink2, ink3) is medium (`DS.codeSecondary`, `DS.codeSmall`): regular monospaced glyphs
in grey read as hairlines; the main value beside it stays regular in ink (`DS.code`).

Regular controls are 28 pt high, compact controls 24 pt, and primary controls
30 pt. Live dashboard values interpolate between samples with a fixed display
width; unit changes reset interpolation. Reduce Motion disables this animation.
The sidebar has no status footer: whether Sluice is running is a small dot and word under the
profile name (“运行中 · 智能”), and search is a toolbar button (⌘K), not a sidebar field.
Subscription usage occupies the full card width; secondary facts wrap into an
adaptive grid below it.

`DS.ink2` is for descriptions and labels. `DS.ink3` is for timestamps,
secondary metadata, and hints. Both are opaque dynamic colours selected for
the current appearance; avoid stacking transparent text over tinted cards.
Search and form placeholders use these inks directly. The configuration
editor applies the same contrast to comments and line numbers. Disabled
controls may fade, while enabled supporting text should remain legible.

## Styles: Clear and Dark

Sluice has exactly two looks, chosen by the appearance alone (`Theme.swift`; `InterfaceTheme.current`
reads the app's effective appearance, and `themeRoot()` applies the 外观 setting app-wide):
**light is Clear** (`minimal`, 清澈) — everything this document describes below — and **dark is
Dark Cards** (`vivid`, 深色卡片), in the manner of iOS Wallet. There is no separate style setting.

Both follow Apple's Liquid Glass (Human Interface Guidelines → Materials, Buttons, Segmented
controls, Popovers): **glass for the control and navigation layer only** — the sidebar (a thin
wash of the page tone, `DS.sidebarWash`, over the system glass), toolbar items, buttons,
pull-downs, segmented controls, search fields and popovers. Content — cards, tables, text — is
solid in both, so information stays crisp. On macOS 26 these controls are **the system's own**
(`SystemGlass.swift`): Sluice picks a role and a size, never redraws the glass, so height,
font, capsule shape, hover, press and the inactive-window look are exactly Finder's. Dark mode
uses the same system glass; only content surfaces are matte.

Dark mode is **墨蓝石板 (ink-blue slate)**, chosen by the user from three palettes on 2026-11-24.
Dark is not black, and dark mode changes colours, never layout: every page, card and control is
laid out exactly as in light mode.

- **Layers by brightness, not shadow**: page `#171B24` < sidebar `#1B2029` (as a wash over the
  system glass) < cards `#212734` < raised `#2A3142` (hover, selection, popovers, secondary
  controls; `DS.controlRaisedOnPage`, `selectionOnPage`, `floating`); wells `#262D3B`, sheets
  `#1D222E`. A card's edge is a faint hairline lit along the top (`CardSurface`, matte path),
  never a shadow or a glow.
- **Ink**: `#E8ECF4` primary, `#B9C0CC` secondary, `#9AA2B3` tertiary — solid slate, not
  translucent white.
- **Colours retuned for dark** (less saturated, a little brighter): accent `#7DA2FF`, solid
  accent under white text `#4A72DE` (primary buttons are this one solid, no gradient), ok
  `#5BD4A0`, attention `#F1B866`, failure `#F08080`, violet `#B3A6FF`, teal `#6CCFD6`; chart series
  sapphire, amber, violet, green in the same softened values.
- **No colour blocks**: `heroCard(_ tone:)` in dark is an ordinary card whose top carries a faint
  wash of its tone (16 % fading out); colour stays on the figures and state dots inside. Wallet
  tiles, gradient type cards and per-service gradient desktop cards are gone; `onHero` is no
  longer set in dark.
- **Icons**: `ThemedGlyph` keeps its soft accent wash; state tints keep their colour.

## Pages and windows

One job per page or window. Distinct functions get their own sidebar page or their own window
(Settings as a System Settings–style window with a searchable sidebar of subjects, the panel
window, the reference flow window), never tabs crammed into one page. Settings that belong to a
profile (listen ports, LAN sharing, gateway mode) live on a main-window page (“代理服务”), not in
the Settings window, which holds app-wide preferences only. Nothing in the sidebar nests or folds.

The main sidebar holds only the places people go every day, in three named blocks: 概览 (活动,
请求, 日志), 代理 (策略, 节点, 规则, 出口守护), 扩展 (账号切换); names are small and quiet. Rows are 32 pt with space
between blocks; the settings and 高级配置 sidebars, which hold few items, use roomier 35–36 pt rows: never squeeze rows to make more pages fit; move pages out instead. What a profile
sets up once and rarely touches (规则集, 模块, 脚本, 重写与解密, DNS, 代理服务) lives in the
高级配置 window, built like the main window (same split view, sidebar rows, page titles, backdrop).
The profile page is reached from the profile switcher, which shows as selected while it is open;
the window rows (高级配置, 面板, 设置) sit below a hairline at the bottom, their icons aligned
with the list rows above. The top holds only the profile row; search is in the toolbar. The settings window uses
the main window's design language too: the same sidebar rows and selection on the system sidebar
material, the page title at the top left with its subtitle beside it, the same cards and rows, and
no status badge beside a switch unless it says something the switch does not. Lists of like items are tables with aligned columns, not stacks of wide
cards. Empty sections collapse to their title row with “暂无条目” rather than a tall empty card.

Copy: concise and professional. Join clauses with commas or end the sentence; no chains of
semicolons. Put a space between Latin words and Chinese (“ChatGPT 账号管理”). Counts follow the
title without brackets (“规则 27”).

Latency, in both looks: the dot carries the state colour; the figure stays in `ink2`, red only for a
failure.

Dark Cards tokens are the dark half of the third argument of `DS.dynamic` (`vivid: (light, dark)`);
the light half is unused, and a token without one keeps its Clear tones. Root views apply `themeRoot()`; views read `colorScheme` and follow by themselves (no `.id` rebuild,
which pushed the sidebar under the title bar).

## Colour and surfaces

- Every neutral is one family: a cool slate (OKLCH hue 258) at very low chroma, the same
  hue in the backgrounds and in the inks, stepped evenly in lightness. Light mode: the
  window page is a faint warm white `#F5F5F3`; the sidebar's glass carries a translucent wash
  of the same tone (`DS.sidebarWash`), so sidebar and page read as one window; cards, sheets
  and popovers are a softened white `#FAFAF9` just above it (a small step, no glare), and
  fields are `#FFFFFF`; a card stands out only by its outline (a 0.5 pt rim of `#101828` at
  7.5 %) and a long soft shadow. There are no grey wells and no light-blue
  washes anywhere: a group, code block or chip inside a card is outlined with a hairline
  (`quietPanel(in:)`); icon tiles and small badges sit on Liquid Glass (`glassTile(in:)`); the
  hovered or selected row of a list is lifted on Liquid Glass, and a selected one gets an
  accent edge (`rowHighlight(selected:hovering:in:)`). Every other glass control (segmented tracks, the settings bar, toolbar pills and
  the bell, round icon buttons, search fields, accent-worded buttons) uses one surface,
  `controlSurface`: on macOS 26 the system's regular Liquid Glass in a capsule, with no fill or
  edge of ours (as Finder's toolbar groups and search field); before macOS 26 its context's fill (the warm page tone `#F5F5F3` on the page, white on a
  card), the secondary button's 1 pt edge and clear Liquid Glass (the regular kind lays a white
  sheen over the fill), so every control on one background looks the same. A selection is in
  tune with its background but not the same (`DS.selectionFill`): soft warm white `#FAFAF8`
  with a faint shadow on the page, white in the card's own family on a card (never a warm tone
  on a card); never pure white and
  never a bordered box inside a button. Pop-up choices are glass menus, not the accent-filled
  system pop-up. Bar tracks take their bar's own hue at about 13 %, except quota bars and rings and the token usage share
  bars, whose track is always light grey (`DS.quotaTrack`). Colour fills remain only where they
  mean something: state badges, alerts, the exit in use. Secondary buttons follow where they sit
  (`EnvironmentValues.onCard`, set by cards, sheets and popovers): each context has its own
  glass fill (`DS.controlFill(onCard:)`): on a white card a white `#FFFFFF` that belongs to the
  card; on the page `DS.control`, the page tone itself, never a cool blue-grey. Selections
  (a segmented thumb, the settings bar, the selected sidebar row, selected or hovered rows)
  use `DS.selectionFill` as described above; under the pointer a button lifts gently
  (`DS.controlRaised`) with a slightly stronger edge; primary buttons keep their
  gradient under clear Liquid Glass. Dark: page `#0E1114`, sheets `#131519`, cards `#171A1E`, fields
  `#1B1E22`, wells `#202328` and `#282C31`. Inks: `#1D232C` / `#E9EBEF`, `#454A52` /
  `#B9C0CC`, `#5A5F66` / `#9AA2B3`. The dark page is never pure black; every text colour holds 4.5:1 on each surface it sits on. Values are defined in
  OKLCH and listed in `DesignSystem.swift`; change them there and keep the steps even.
- Cards stand out by their edge, not by brightness: a faint top rim, a hairline and three
  soft neutral shadows (contact, grounding, wide lift); no white sheen. A shadow is always
  cast by a shape in the view's `background`, never added to a view that holds text: on
  text it puts a faint offset copy under every glyph and the words look soft. Text never sits inside a glass effect either: glass goes
  behind it (`controlSurface`, `glassTile(in:)`, or `.background { Color.clear.glassEffect(.clear, in:) }`), since text rendered within glass
  takes on its vibrancy and reads soft. Table columns sized as a share of the width are
  rounded to whole points, so no column's text starts between pixels. A list scrolling inside
  a card or popover hides its scroll bar (`nestedScroll()`) so it never covers the row's
  trailing controls. Any other scroll view whose rows run to its trailing edge (a sidebar
  with counts, a palette with shortcuts, a sheet's list with buttons) takes
  `scrollBarRoom()`, a 12 pt lane the overlay bar runs in; pages keep their gutter inside the
  scroll view and need none. Scroll areas end on the
  system's hard scroll edge (`sharpScrollEdges()` → `scrollEdgeEffectStyle(.hard)` on each window
  and sheet root, the style HIG gives dense text and tables): no fade or mask of our own, and
  not the soft progressive blur, under which text reads as smeared. Keep the page-to-card
  colour step small.
  The window toolbar draws no band of its own; the page colour runs up behind the title. Text is a soft
  ink, never pure black or white. Glass belongs on interactive controls.
  System Proxy and Enhanced Mode each use a single `TogglePill` control surface directly on
  the toolbar, without a shared glass tray or extra padded background. Put the pill's glass
  behind its content so the words, symbol and state dot stay crisp. `TogglePill` uses
  `SecondaryCapsuleStyle(compact: true)`, the same button style as Save current account and
  Refresh status, and the desktop-card toggle uses it too. Fill, edge and hover treatment
  are shared; an enabled mode changes only its label, symbol and dot to the accent colour.
- Filled primary controls use `DS.accentGradient`, three close steps from a lighter sapphire
  into a deep indigo (hue 256 → 274), with a bright top edge and an accent glow that
  strengthens on hover; white text holds 4.5:1 across it. Buttons and Liquid Glass controls
  keep this look; calmer colour work never touches them. Highlighted cards get a 1 pt accent
  edge, not a gradient.
- What a page's settings mean is said once, under the content, in quiet grey (`PageFootnote`,
  with an optional link), as System Settings does; the page opens on the work. `GuideStrip`
  (grey text on the faintest ink well, no colour and no edge) is only for a state the user may
  need to act on, such as nodes outside a profile's scope. Alerts
  (`AlertSurface`) are a card with the faintest wash of the state colour and a matching
  hairline, no bar down the side; the state sits in `AlertBadge`, a symbol on a soft round
  wash of its colour.
  The selected sidebar row is a lifted pill with a short gradient marker on its leading edge.
  Everything drawn on the sidebar glass (the search field, the selected and hovered rows) is
  translucent (`Color.primary` at a few percent, `DS.sidebarSelection`), never a solid grey,
  so it takes the glass's own tone instead of sitting on it as a patch.
- Overlays such as the command palette sit on a light dim (8 % black) with a crisp card and
  hairline; Esc and a click anywhere outside the card close them.
  Figures (`DS.figure`) are semibold rounded digits.
- Category hues (`DS.Hue`: sapphire, teal, violet, magenta) say what kind of thing a card
  or tile is: live traffic is sapphire, connections teal, subscriptions violet, requests
  magenta; policy groups are sapphire when chosen by hand, teal when measured (`url-test`,
  `fallback`), magenta for `load-balance`, violet for `smart`. Use them only as a 13 % wash
  behind a symbol in the same hue (`CardTitle(tint:)`), or as a chart series; icon tiles
  stay neutral. They are never green, orange or red, so a category cannot be mistaken for a
  state, and a state colour always replaces the hue when both apply.
- Semantic colours (`Semantic` in `SemanticColors.swift`) give each kind of information one
  colour role, used the same way in logs, rules, requests and the dashboard. They are layered
  and restrained: the thing being named (host, value, message) stays in ink, a category shows
  only in charts and state dots, and lists that are read line by line carry no colour.
  `tagWash` (a light wash of a tag's own colour, no outline) is the one tag surface where a
  tag needs one.
  - Outbounds use one label everywhere (`OutboundTag`): a 6 pt dot in the route's colour
    (`Semantic.outbound`: DIRECT teal, REJECT red, proxies and groups sapphire) and the short
    name in regular 13 pt ink (`DS.small`), never bold, so it weighs the same as the value
    beside it. The name stays in ink; only the dot carries the colour.
    The log's routing line (`RoutingLog.attributed`) ends the same way: `● name` in regular weight.
  - Rule types (`RuleTypeTag`) are a small monospaced grey label, no box and no colour, in
    rules, requests and the dashboard alike. `Semantic.ruleType` remains for charts.
  - Protocols (`ProtocolBadge`) are neutral; the word tells them apart.
  - The log page keeps colour to the level: information and debug are faint ink; levels above
    information wear their colour on a light wash of it (warning amber, error red, Sluice's own
    messages sapphire), and warning and error rows get the faintest wash of it across the row.
    Message text stays ink; routing lines (`RoutingLog.attributed(plain:)`) read protocol,
    host, app, rule and value, then the policy and the outbound, in ink and greys only. Rows alternate with `DS.zebra`; the
    selection is the same blue as the requests table (`selectedContentBackgroundColor`) with all
    its text in white, and the rules page shows its matched rule the same way; column titles start where the column text starts
    (`LogHeaderCell`).
  - Long lists and tables (logs, rules, requests, DNS) shade every other row (`DS.zebra`);
    hover and selection use `rowHighlight`.
  - Request state (`RequestStatusDot`): open green, rejected red, finished a faint grey; the
    common case stays quiet so the exceptions stand out.
  - Destinations (`URLText`): the host in ink, scheme, port and path in faint ink, so a
    column of them reads by host. Figures (sizes, durations, times) are secondary ink.
  - Native tables that colour parts of a row (the log) select with a soft accent wash, not
    the emphasized blue, so the coloured words stay readable.
  - Detail views group fields under quiet titles (routing, HTTP, traffic, source) with
    labels in a fixed column; section symbols are grey, not hued. Tabs are a neutral
    segmented control with the selected tab lifted on the surface colour.
- Colour follows the information, the same everywhere:

  | Information | Colour |
  |---|---|
  | Action, selection, current page, proxied traffic | sapphire `DS.accent` |
  | Direct connections, UDP, IP rules | teal |
  | Account, plan, licence, process rules | violet |
  | Requests, HTTP | magenta |
  | Passed check, health, plenty of quota | green `DS.ok` |
  | Quota between a fifth and half left | accent blue |
  | Needs attention | amber `DS.warn` (text) / `DS.warnFill` (fills) |
  | Failure, blocked, rejected | red `DS.fail` |
  | Facts, counts, units | inks only |

  Download and upload are one thing in two directions: `DS.trafficDown` (sapphire) and
  `DS.trafficUp` (a lighter sapphire), never a grey for one of them.
- Charts take series colours from `DS.series` in its fixed order (sapphire, teal, violet,
  magenta), never cycled; a fifth series folds into "其他". The set was checked with the
  colour-blind validator (adjacent ΔE ≥ 8 under protanopia and deuteranopia, ≥ 15 for normal
  vision, 3:1 against the card) in both modes; series marks are lighter (light mode) or deeper
  (dark mode) than the text tints of the same hue. A single series (a bar list) uses
  `DS.series[0]` and needs no legend; values stay in ink beside the mark.
- `DS.accent` marks the selected page, active segment and main action. Green (`DS.ok`) means working, orange (`DS.warn`) means
  attention, red (`DS.fail`) means failure, and neutral (`DS.off`) means off.
- A system proxy enabled while the core is stopped is a warning in every
  pane, including its status chip in Settings. State colour must reflect the
  effect on connectivity, not just the switch position.
- Motion follows "Controls, colour hierarchy and motion → Motion": presses through
  `pressFeedback`, hover and selection through `DS.highlight`. Respect the system Reduce
  Motion preference.

## Controls, colour hierarchy and motion

Every new page, sheet and popover follows the same hierarchy. Before adding a control or
a colour, find the existing one that plays that role; do not draw a new one.

A button style that needs hover or `isEnabled` keeps that `@State` / `@Environment` in a
private view its `makeBody` returns (as `PrimaryCapsuleStyle` does), never on the style
itself: SwiftUI installs a style's own properties only when the style is passed straight to
`.buttonStyle`, so a wrapped one (`AnyButtonStyle`) would always look enabled, never show
hover, and log a runtime fault on every redraw.

Status colours, one meaning each:

| Colour | Means | Where |
|--------|-------|-------|
| Sapphire `DS.accent` | On, active, selected, information | switches, the System Proxy / Enhanced Mode / desktop-card chips (`TogglePill`), "on" badges, the current account, a request in progress, information events |
| Green `DS.ok` | A check that passed, health | the dot of a badge (exit matches, no leak, helper ready, core running); a page's one main state (the guard hero, the desktop guard card) |
| Violet `DS.violet` | Identity and entitlement | licence and plan |
| Teal `DS.teal` | The direct route | `DIRECT` in requests, logs and rules |
| Amber `DS.warn` / red `DS.fail` | Needs attention / failed | the only badges whose words and wash are tinted |
| Neutral (`.secondary`) | Plain facts | addresses, "disabled", counts |

`StatusBadge` carries every state's colour in three places: the dot, the words (medium
weight) and a light wash with a faint rim of the same hue (blue for on or proxy, green for
working, violet for the licence, amber and red for attention and failure). Neutral states
(off, disabled) stay in secondary ink on a neutral wash. Green never marks "turned on": that is
sapphire, and the switch beside it already says so.

Surfaces, from back to front:

| Layer | Use | Token |
|-------|-----|-------|
| Page | Window background | `Backdrop()` |
| Card | One topic (a service, a hero, a list) | `.card()` / `.glass()`, `DS.radius` |
| Tile | One option or choice inside a grid | `.glass()` with 12-14 pt padding |
| Rows | Grouped rows inside a card | on the card, parted by hairlines |
| Panel | A group, code block or chip inside a card | `quietPanel(in:)` (hairline, no fill) |
| Icon tile | The symbol beside a title or option | `glassTile(in:)` |
| Input | Dialog fields and choices | `DS.field`, `DS.fieldStroke`, `DS.smallRadius` |
| Selected / hovered row | The chosen or pointed-at option of a set | `rowHighlight(selected:hovering:in:)` |
| Popover | Lists, pickers and details that open from a control | `solidPopover(isPresented:)`: the system's glass popover on macOS 26 (the sheet surface before) |

Never put a card inside a card; inside a card, group rows in a hairline panel. Radii come from
`DS.radius`, `DS.smallRadius`, `DS.controlRadius` and `DS.tagRadius` (tags, chips, key caps),
never from literals; only bars and thumbnails under 5 pt keep their own. `DesignTokenLintTests`
fails on a literal radius, a system button style or a point size on text.

Sizes and type follow the system (measured from AppKit on macOS 26, the values Finder uses):
regular controls are 24 pt high, large 28 pt, window toolbar items 36 pt; every button, menu,
segmented and search-field title is the system font at 13 pt regular (`.font(.body)`), never
medium or semibold. `DS.controlHeight`, `largeControlHeight` and `toolbarControlHeight` carry
these sizes for the few custom controls (fields, the notice strip); the `legacy…` heights keep
the pre-macOS 26 hand-drawn buttons as they were. Shapes are capsules (circles when icon-only),
with no stroke or fill of Sluice's own. `DesignTokenLintTests.testGlassComesFromTheSystemStyles`
fails when a page picks a glass style itself, calls a `Legacy…` style or draws `glassEffect`
outside the shared surfaces.

What is unified and what is not: the **control layer** (anything that acts, opens a menu or
switches a view — buttons, pull-downs, segmented controls, search fields, toolbar items, the
notice strip and bell, "…" menus, popovers) is the system's; the **content layer** keeps Sluice's
own design and takes no glass (cards, whole-row and tile buttons, the rule editor's choice tiles,
status badges, the quota quick-pick chips, inline links, dialog fields and field-style pickers).
`StateOrb` stays the drawn `GlassLens`: the system's glass tint is greyed in an inactive window,
and a state mark must keep its colour. Chips and fields that stand in a control row take the
system height (24 pt) and 13 pt title so the row lines up (the node page's region chips).
Every window sets `.tint(DS.accent)` at its root (switches, segmented selection); the system
tints `.glass` with an inherited tint, so clear glass buttons reset it (`.tint(nil)`) and glass
menus set their title colour by role. Snapshot fixtures carry the same root tint
(`SnapshotEnvironmentTests.testFixtureRootsCarryTheAppTint`). Anything drawn on a control's edge
(a focus or filter ring, a hit shape) uses `ControlShape`, the capsule on macOS 26. An icon-only
inline action (remove a row, clear a field, dismiss a hint) is `InlineIconStyle`: at least the
20 × 20 pt hit area macOS asks of a control (`testIconButtonsHaveAHitArea`). Every SwiftUI
`Menu` declares its style (`testMenusDeclareTheirStyle`): left bare it is the system's grey
filled pop-up.

Controls, from strongest to quietest:

1. **Primary** — `glassButton(prominent: true)`: the one action that moves the page or
   sheet forward (Add, Save, Turn on enhanced mode). At most one per card, sheet or header.
   The system's `.glassProminent`, tinted `DS.accentSolid` (large size for a page's or a
   dialog's main action). Before macOS 26: one sapphire lit from above (`DS.accentGradient`).
2. **Secondary** — `glassButton()`: every other push button (Check, Edit, Copy, Cancel), the
   system's clear `.glass`.
   An icon-only button (remove a row, copy) is the round glass icon button
   (`RoundIconStyle`) and carries `actionHelp` or `appHelp`; a row's "…" menu is the same round button
   (`roundMenu()`). Never `.bordered`, `.borderless` or `.borderlessButton`.
3. **Tinted** — `tintedButton()` / `tintedMenu()`: accent words on the system's clear glass, for an
   accent-coloured action that is not the single main one, where several sit side by side
   (each account's "Switch" on the account card).
4. **Pull-down** — `glassMenu()` (or `glassMenu(prominent: true)` when the menu is the
   primary action, such as "添加守护"): the system's glass pull-down with its own indicator,
   so a menu beside buttons looks like those buttons.
   Never leave a bare `.menuStyle(.button)` next to glass buttons. A choice list that redraws with live data or nests
   groups (such as “添加守护” with “更多服务”) is a `solidPopover` list instead of a system menu:
   a system menu is rebuilt on every redraw (its submenus close) and is always frosted.
5. **Inline link** — `inlineLink()` (`InlineLinkStyle`; under the pointer the accent deepens,
   the faint one comes up to ink, and the pointer becomes a hand): plain text in `DS.caption` and `DS.accent` (Expand,
   Fill from these nodes); `inlineLink(faint: true)` in `DS.ink3` for destructive or
   dismissive inline actions (Clear all, Skip this version). Never `.buttonStyle(.link)`,
   whose system link blue is not the accent. The small `xmark` that removes a chip or
   dismisses a hint is plain `DS.ink3` too.
6. **Row affordance** — a button covering the whole row, with a faint chevron when it
   opens details (popover or sheet): `RowButtonStyle` (the row highlight under the pointer,
   a slight sink when pressed). A whole card or tile that opens something (a guard preset)
   is `TileButtonStyle`: under the pointer it lifts 1 pt, its shadow deepens and it takes a
   faint accent rim. Static and tappable cards look the same until the pointer arrives.
Segmented choices (`GlassSegmented`) are the system's segmented control on macOS 26 (its glass
track and grey selection, as Finder's view switcher). Before macOS 26 they answer the pointer on unchosen segments with a faint well;
when disabled the words fade and the chosen one loses its accent, and the reason is given in its
help (“启动内核后可切换出站模式”). A control that cannot be used never looks like one that ignores
the click.
7. **Switch** — `Toggle` with `.switch`, `.controlSize(.small)`, `.tint(DS.accent)`; it
   shows the new position at once and saves in the background (optimistic), reverting only
   on failure.

Icons, by role:

- `IconTile` is the only icon container for options, presets and sidebar rows: a neutral
  well at rest, a soft wash of its tone with the symbol in that tone when on. It never takes
  a category hue and is never a solid fill.
- `StateOrb` (and `StatusOrb` for the core) is the tier-1 state mark of a hero card, drawn as
  a Liquid Glass button on `GlassLens`: a glass disc with a rim of light along its top-leading
  and bottom-trailing edges and light gathered at its bottom edge.
  - Lit (a state colour): tinted glass. Light appearance: the colour as a solid lens under a
    white symbol (amber takes `DS.warnFill`, the text amber is too muddy as a fill). Dark: a
    deep translucent lens of the colour with the symbol in the colour, no glow (dark cards are
    matte).
  - Off (`DS.off` / `DS.ink3`): clear glass, the symbol in `DS.ink3`. Off is unlit, not grey.
  - The core: the same power symbol lit green when running and clear when stopped, as a power
    button; an ellipsis on amber while starting; an exclamation mark on red when it failed and
    on amber when the system proxy still points at a stopped core (`attention`).
  - Working (`pulsing`): a still ring of the colour 5 pt outside the lens. When it starts
    working, one sweep of light crosses the lens (0.9 s, skipped under Reduce Motion) and stops.
  Nothing loops forever: a view that animates every frame makes its window lay itself out
  every frame (in Sluice it cost a whole CPU core while idle), so live states are still marks,
  not pulses; motion marks a change, once.
- `EmptyState` sets its symbol on a 56 pt clear `GlassLens`, the same glass as the state marks.
  Its words say why the list is empty: nothing yet (and, when it matters, that the core is not
  running) reads differently from a filter that hides everything, and only the latter offers
  “清除筛选”.
- App icons (from the bundle) stand for apps; `app.dashed` in `DS.ink3` when unknown.

Colour by role, never by taste:

- Text: `DS.ink` for the thing named, `DS.ink2` for descriptions, `DS.ink3` for metadata,
  hints and timestamps. Section titles inside a card are `DS.smallStrong` in `DS.ink3`.
- State: `DS.ok`, `DS.warn`, `DS.fail` and a grey for off, shown with `StatusBadge`, a
  6 pt dot, or a state-coloured detail line. A state colour is never decoration, and an
  accent is never a state.
- Accent: selection, the primary action, switches and inline links only.
- Category: `DS.Hue` washes behind symbols (see above), never on text.

Hover, by control: system glass controls answer the pointer and press themselves. For the
hand-drawn controls (and every button before macOS 26): secondary,
round and menu buttons lift (a stronger edge and a soft shadow in light; the stronger well and
a faint light edge on dark matte cards, where a shadow does not show); the primary brightens and
its glow grows. Check hover in the `interaction-states` snapshot (`previewHover` draws every style
as if the pointer were over it), never by eye on a 1x image.

Groups inside a hero card (the getting-started row) are hairline panels, never cards.

Notices (`Notice`): a label-weight title (`DS.labelStrong`), one line of why, actions on the
page's control fill, so a secondary button keeps its edge on the tinted surface in both
appearances. A notice about a measured quantity shows the quantity, not a sentence about it:
the quota alert (`ClaudeQuotaNotice`) is the window and whose it is, a bar with what is left and
when it resets, then the suggestion; its button says the act ("切换账号"), the line above names
the target. Event times are to the minute.

The getting-started guide is a window of its own (`GuideWindow`): each step says why and how,
and "带我去" opens the page and rings the control to use (`guideAnchor`): an accent ring that
settles in once and holds still until the control is used or the step is done.

Motion:

- One motion per kind of feedback, so every list and button answers the same way:
  - **Press**: `pressFeedback(isPressed, scale:, fade:)` — a spring that covers only the sink
    and fade. Never `.animation(value: isPressed)` on a whole button: it also animated the
    selection the click made, so one list faded while the next snapped.
  - **Hover and selection**: `DS.highlight` (a 0.15 s ease-out, no overshoot). `rowHighlight`
    fades its own layers, so a list needs no animation of its own; a hover or selection tint
    elsewhere uses `.animation(DS.highlight, value:)`, never a spring or a duration of its own.
  - **Where you are** (the sidebar's selection, a segmented thumb): slides (`matchedGeometryEffect`,
    `DS.slide`), the only selections that move.
  - In lists whose rows are regular at rest, the chosen row's title takes the strong weight
    (`labelStrong`, `navigationSelected`); option cards and the command palette, whose titles
    are strong at rest, and table rows keep their weight.
  `DesignTokenLintTests.testFeedbackUsesTheSharedMotion` fails on a press or hover animation
  of its own.
  - **A figure changing in place** (a rate, a count, a latency, a share): `liveFigure(value)` —
    its digits roll to the new value, up or down as it moved, once per change
    (`DS.figureChange`). No count-up drawn frame by frame, no fade.
  - **Loading**: a list or a page of cards shows `LoadingRows` / `LoadingCards` — quiet bars in
    the shape (and columns) of what is coming, under one line with a small spinner — and the
    content fades in where they were. No shimmer: the spinner is the only motion. A
    background refresh of content already shown keeps it and shows progress in place.
  - Reordering is `reorderRow` (Browsing and editing). `testListsAndFiguresMoveTheSharedWay`
    fails on `onMove`, a drop onto a row, or a figure animated another way.
- `DS.spring` for expand and collapse, and for values that change in place (titles with
  `.contentTransition(.opacity)`, symbols with `.symbolEffect(.replace)`).
- Appearing and leaving, three ways: in-flow content (a notice, a banner, the settings a choice
  opens) uses `.reveal` — it fades in and settles 6 pt into place while the layout opens around
  it; a mark or a floating bar (a count badge, the undo bar, a ring) uses `.float` — it fades in
  from 92 %; content swapped in place uses `.opacity`. Nothing slides a block its own height or
  pops from nothing; only page changes slide. `testAppearingUsesTheSharedTransitions` checks it.
- A control that triggers background work keeps its place and size; show progress in
  place (`ProgressView().controlSize(.mini)` inside the button) instead of moving the layout.
- Respect Reduce Motion: value interpolation stops.

## Dialogs

Every sheet is built from the parts in `Sheets.swift`, so a small form (添加订阅, 修改账号备注)
and a large editor (策略组, 规则, 代理链) read as one family:

- **Shell**: every sheet goes through `resizableSheet` or `fittedSheet` (or, for a fixed
  editor, `DS.sheet` with `onCard`), and every popover through `solidPopover`. The shell sets
  the surface and `onCard`; without it a selected row or button inside takes the page's warm
  tone. `DesignTokenLintTests` follows each `.sheet {}` to the view it presents and fails on
  one without a shell, and on a bare `.popover`.
- **Two-level choices**: a long set of kinds (the rule types) is chosen in two levels: the
  categories at the leading side, each with a symbol and one line, and the chosen category's
  kinds as hairline tiles above the form. The form below groups what is matched, what a hit
  does and the line it writes, parted by hairlines.

- **Header**: `SheetHeader`: an accent `IconTile` (36 pt), the title in `DS.sheetTitle`, one
  line in `DS.small`/ink2 on what the dialog does; a count or state may sit at the trailing
  edge (`trailing:`). An editor whose subject has its own icon (an egress guard's service)
  puts that icon in the tile's place, with the same sizes. No bare titles, no inline notes.
- **Labels**: `SheetLabel` (12 pt, ink2) above every control. Not 13 pt semibold, not mixed
  within one dialog.
- **Text**: `SheetField`, or any `TextField` with `.textFieldStyle(.sheet)` (`.sheetCode` for
  values that are code: rule values, options, addresses). All sit on `sheetWell()` and use
  `sheetControlHeight` (38 pt) as the single-line minimum, with 12 pt horizontal padding.
  Multiline controls grow with their content. Never `.roundedBorder`. A `QuietTextField` in a
  styled field draws its resting prompt at the style's inset and font (`FieldPromptLayout`).
- **Choices**: `SheetPicker` with `SheetChoice`s (optional icon and menu section): the same well
  and height as the fields, the value in ink, a quiet chevron. Never a native pop-up or
  `.menu` picker in a dialog, so no blue capsules or grey pop-ups beside the wells. Short
  either/or choices stay `GlassSegmented`.
- **Input surface**: `DS.field` is white in light mode and #1B1E22 in dark mode;
  `DS.fieldStroke` is #D3D8DE / #34383E. The light field is set off from the white sheet
  by its edge alone; the dark fill lifts gently off it. Use a quiet 0.75 pt edge with a faint top highlight.
  Hover strengthens only the edge (`DS.fieldHoverStroke`, #C4CBD6 / #52565F).
  The focused field or menu uses a 1.25 pt sapphire edge; focus follows the real control,
  including the diagnostics text editor. Increased Contrast strengthens the resting edge.
  Transitions take 0.16 s and stop with Reduce Motion; dimensions remain stable.
- **Disabled and invalid inputs**: `sheetWell()` dims disabled content and its surface;
  callers use `.disabled` without adding a second opacity. Use `.sheetInvalid(...)` only
  where validation identifies an affected field, alongside a visible explanation. The
  field edge uses `DS.fail`; general save or download errors stay in the footer. Empty
  untouched required fields keep their resting appearance. Disabled controls never show
  hover, focus or error emphasis.
- **Optional changes**: a row with the label and a switch, the control under it dimmed while
  off (批量编辑), on a `groupedCard()`. No checkboxes.
- **On/off settings**: `SheetSwitchRow` (name, one grey line on what it does, the switch at the
  trailing edge) inside `SheetRowGroup`, one grouped card with inset hairlines (DNS 设置,
  HTTPS 解密). Fields that only matter while a switch is on dim and disable with it.
- **History and other list-with-detail dialogs**: the list on grouped cards (grouped by day for
  versions) with `rowHighlight` selection, never the system list's blue fill; the detail on its
  own card. A difference reads in one direction only — what the action will do — so the
  summary and every line's +/− agree (历史版本: `ProfileHistory.restoring`).
- **Failure notices** (`ProblemNoticeView`): the header tile in the warning tone, what to do on one
  card, the raw error on a second card with a copy link, `fittedSheet` so no empty band.
- **Footer**: `SheetFooter`: an error line if any, then 取消 and the prominent action, both
  `glassButton`. Return confirms and Esc cancels (multi-line editors keep Return). Other buttons in
  a dialog are `glassButton` too.
- **Size**: forms use `fittedSheet(width:)` and are as tall as their content; editors with
  lists use `resizableSheet`. Both provide `DS.sheet` as the shared background so the
  input hierarchy stays consistent across small forms and larger editors.
- **Margin**: every dialog has the same `DS.sheetInset` (20 pt) edge, and the sheet modifier
  supplies it: `fittedSheet` and `resizableSheet` pad their content, so a dialog's root view
  never pads itself. Only a dialog that pins its header and footer around a scrolling area
  passes `resizableSheet(…, inset: false)` and applies `DS.sheetInset` to those edges itself
  (挑选节点, 规则编辑器). Inside a dialog, lists and tables sit on one `groupedCard()`; never a
  page container (`glassPanel()`, which adds the 28 pt page gutter and a glass frame) and never
  full-width dividers that cut the dialog into bands. The dialog's title owns the subject and
  its count (`SheetHeader(trailing:)`), so an embedded editor does not repeat a title row.

## Desktop cards

The activity page's four dashboard cards (`DashboardCard`, one fixed height) each pick the
form that fits their content rather than all using bars: 实时流量 is a live area chart with each direction's total this session under its speed and,
below the chart, the app downloading fastest and the proxy / direct share of current traffic;
its two rate columns share the available width, and the footer becomes two rows in a narrow card;
card content is centred vertically under the title;
活动连接 is the live total with one bar split into proxy (blue), direct (green) and reject
(red), then the four apps holding the most connections with their icons, live download speed
and count; 订阅流量 shows each plan's
used traffic as a ring coloured by what is left (green, blue from half left, red under a fifth)
with used / total and the last seven days, and gives a single subscription the whole card; it lists only the subscriptions the running
profile's groups draw nodes from (all of them until the groups load);
请求排行 is a quiet ranked list: a small grey rank number, the app's icon for a
domain, and the count with its share after it (`110 · 22%`), no bars.

Desktop cards (`DesktopCards.swift`) are pages in miniature and follow the same rules: one
solid `.glass()` card (frosted glass over a wallpaper reads poorly; no tinted wash of the
state colour), `DS.cardPadding`, the hero's `StateOrb` and title for the guard,
hairline panels for grouped rows, `tintedMenu()` for switching, `StatusBadge` for each service. They sit on the
macOS desktop widget grid: 180 pt cells, a card inset 8 pt in its cells like a widget, so
medium is 344×164 (two cells) and large 344×344 (four), and neighbours are 16 pt apart; a
dropped card snaps to the system's widgets, the other card and the screen edge. There is no
small card. Each size has its own layout, not a scaled one: the medium guard card is a
header (state orb, state, block count), two columns of service chips and one refusal line;
the medium account card is one column per service with quota rings. With just one service,
use its full account row and two quota gauges side by side in medium; in large, stack the
two full-width gauges directly below the account and keep token totals at the bottom.
Do not spread a single service's quota block into the centre of an otherwise empty card. Content must
fit the fixed height (`DesktopCardsTests` checks every size). The
card's switch also sits in its page's header as a `TogglePill`. They never show anything the page does not: the guard card reads its words and colours
from `EgressGuardPresentation`. Every row that opens something carries a chevron, and the
card's background moves the card.

Choosing from many things (apps, nodes) is never a submenu: a submenu closes as soon as the
pointer strays. Use a popover that stays until the choice is made, on the page background
(`Backdrop`), with a search field and sections built like settings groups: `PickerSection`
(a titled card) holding one `PickerRow` per item (icon, name, a grey detail line, a tick or
"已加入" at the end). One item per row, never a grid of tiles. Sheets and editors follow the
same layers: page background, sections on cards; wells are only for rows inside a card.

In a selected table row (the accent-filled system selection) every colour turns white:
cells read `backgroundProminence` (`OnSelection`, `cellForeground`), and tags switch to a
white outline. Scroll bars are overlay bars app-wide (`AppleShowScrollBars = WhenScrolling`
in the app's own defaults), thin and shown only while scrolling, so no view hides them on its
own. A page's first row (`PageHeaderRow`, from `PaneHeader`'s `leading` and `trailing`) puts
what the page shows (segmented filters, search) on the left and what it does (buttons) on the
right; notices never take a page row, they sit in the window toolbar beside the modes. Sheets
and popovers sit on `DS.sheet` (white in light mode, one small step under the card colour in
dark mode), with
`DS.sheetInset` margins for header, content and footer alike. A layer floating over the page itself (the command palette) uses `DS.floating` over a light dim (white in light mode, a step brighter than a card in dark mode); its subtitles use `ink2`, not `ink3`, so small text keeps its contrast on scaled external displays. The fixed header and footer
stay one line each and are never cut off by a divider; the scroll area simply ends at them,
with no fade or blur. Content goes on `groupedCard()` (card colour, a hairline and a soft
shadow): cards stand out by edge and light, not by a large change of colour. A choice that
opens settings of its own (the guard's 出口 list and its custom node group) shows the list on
one card and the settings on a second card below it, as settings rows (label and grey hint on
the left, the control on the right), never nested inside the list.

Copy is short and plain: a label or a phrase, no full stops; separate clauses with "，" or
" · ", and say one thing per line.

## Browsing and editing

- Lists of entries open the editor from the row (a chevron says so) and keep the rest on
  right-click; no column of buttons on every row (`ProfileConfigSection`'s `EntryRow`). The
  rules list selects like Finder: click or ↑/↓ selects, ⌘-click adds, ⇧-click extends, ⌘A all,
  Esc none, Return edits, ⌫ deletes the selection (the rows fold away at once); a run of
  selected rows is one block rounded at its outer corners. The rule a test hits, a request
  opens at, or a change touches (added, edited, moved) becomes the selection and is scrolled to.
- Rows are reordered by dragging through `reorderRow` (`ListReorder.swift`), never by dropping
  "onto" a row: the upper half of a row puts the rows above it, the lower half below it, so up
  and down behave alike. The rows part to open a slot (`ReorderSlot`) with an `InsertionMarker`
  in it, a slot that is not a place to go shows nothing, the dragged rows fade, the drag image
  (`ReorderPreview`) names the first row and how many go, a drag that starts on a selected row
  carries the selection, and on drop the rows slide to where they landed before the save.
- The menu bar's 代理 menu holds the everyday actions with shortcuts: 系统代理 ⌥⌘S, 出站模式
  ⌥⌘1–3, 测试延迟 ⌘T, 重新载入配置 ⌘R.
- In table cells a rule shows its value whole and its type short (`SUFFIX`, `KEYWORD`;
  `RuleTypeTag.short`), the full type in the tooltip.
- Icon-only buttons are named with `actionHelp` (or `accessibilityLabel`); `appHelp` only adds
  a hint. `DesignTokenLintTests.testIconOnlyButtonsHaveAName` checks it. Every text tone meets
  4.5:1 on pages, cards and zebra rows in both appearances (`ContrastTests`).
- The toolbar's notices are a bell with an unread dot; words appear there only for a warning, a
  failure or a standing condition (`NoticeStrip.speaks`). Routine status stays in the list.
- One main action per page header; occasional actions go in the round “…” menu (requests: 清除请求;
  配置: Finder, 历史版本, 配置包, 刷新配置列表; logs: 导出). The request details panel is an icon toggle.
- Placeholders are always the faintest grey: fields with a prompt use `QuietTextField` (macOS
  ignores a prompt's colour on an unfocused field); `DesignTokenLintTests` enforces it.
- Search fields use ⌘F to focus and Esc to clear. Empty filtered lists offer
  a clear action. Request updates can be paused without pausing traffic.
- Active connections use aligned destination, upload, and download columns when
  the list is at least 620 pt wide. Each traffic column shows rate above cumulative
  bytes. Narrow lists put both directions together below the destination. Keep
  row separators, selection, and hover feedback visible; clip scrolling content
  to the list card.
- Nodes show names, protocol, and endpoint metadata. Details do not reveal
  passwords or subscription URL tokens.
- Configuration drafts survive pane navigation. External edits are detected
  before saving, and saved and applied are separate outcomes.
- Policy groups use profile and source disclosures, remembering expansion per
  profile. Inactive profiles are read-only until explicitly switched. Show the
  default egress chain and references separately from presentation order. Imported
  groups can be copied into owned groups; creation offers default or rule usage.
  Adding a node source and importing a complete profile are separate actions.
- Empty states explain why content is unavailable and offer one useful action.
  Running and stopped states should be visually coherent in every pane.

## Menu bar

- The macOS status item uses a monochrome version of Sluice's -< mark (a trunk and two branches),
  with three persistent display modes: icon and live speed, icon only, or
  live speed only. Live speed uses two centred 9 pt rows: upload above
  download, without arrows, decimal KB/s and higher units. Zero traffic shows
  `0 KB/s`. The current outbound mode is a small D/G/R badge on the icon.
- The icon can dim when neither the system proxy nor enhanced mode is enabled.
  These preferences are available in Settings and the status menu.
- The native menu begins with engine state, profile name, and live traffic.
  Proxy mode controls own engine start/stop transitions. Outbound mode and
  selectable policy groups use submenus with checkmarks; system proxy and
  enhanced mode share the same takeover controls.
- Reload is available when supported by the engine. Main window, requests,
  and current configuration have direct shortcuts below the controls.
- MenuColumnView draws the full row while AppKit owns tracking, keyboard
  navigation and submenu relationships. Detail columns share a right edge;
  the text-to-arrow gap is 9 pt and leaf rows use a 12 pt trailing inset.
  Reserve width for latency, testing and traffic states, and update existing
  rows during tracking so refreshes do not change menu geometry.

## Icon

The app icon is drawn from scratch by `apps/macos/Icon/make-icon.swift`: the -<
mark (a trunk, a small gap, then two even branches) in white on a midnight sapphire
squircle. The status item draws the same mark as a vector (`SluiceMark` in
`MenuBar.swift`), tinted for each appearance and connection state; no third-party
artwork is bundled.

## Independent dashboard

The dashboard opens as a separate, resizable window from the sidebar, status menu,
or Window menu (Command-D). It shares the existing core and data stream. Closing
one window must not suspend updates in the other window or change proxy state.

Arrangement: the main app’s segmented navigation, application/host
filters on the left, a sortable request table in the middle, and request details on
the right. Let people drag pane dividers and table column headers. The dashboard's
traffic tab contains cumulative tables, without traffic charts. Requests in the
main window use collapsible application sections with the same application identity
as the dashboard and application filter, including nested helper processes.

Status-menu rows use AppKit's menu and selection materials; do not paint a flat
opaque selection rectangle over the menu. D/G/R badges use semibold white initials.
Latency values use compact bright-green/orange/red badges with white
text, including policy submenus. Untested badges are gray. Green is #5DD600
(e.g. 287 ms) and orange #FFA100 (e.g. 303 ms); keep these
badge fills stable in light and dark menus. Policy selections, including “only direct”, share light gray;
process speeds stay plain text. The outbound-mode badge retains blue.
Policy-group rows and their node options are 26 pt high; other menu rows retain
24 pt. Updating latency results must preserve the row height and existing views.
The latency-test control shares the node icon/text columns and native selection
material on hover. Keep menus open while testing, replace stale visible values
with a testing state, and refresh on completion even when the measured values match.
Manual group tests run up to 16 probes concurrently and publish each option as it
finishes, including failures. Only unfinished rows keep the testing state; never
reorder options by completion time or change fallback/configured priority.
The main menu starts at 360 pt and policy-option menus at 280 pt. Treat these as
minimums so common values do not resize the menu; wider content may still expand it.
Config rule/group tables expose row checkboxes, select-all, Command/Shift selection,
batch deletion and ordered block movement. Batch editing changes only checked
fields in one draft update; referenced groups cannot be deleted. Group member
libraries also support selecting multiple nodes to add/remove in their current order.
Log warnings use system yellow; errors and critical levels use system red. Keep
long messages neutral so severity does not reduce readability.

The dashboard is a dense inspection window: a compact navigation bar and filter
bar sit above a table that fills the remaining space. No separate large title,
bottom action card, or card wrapper around every column. Sidebar and inspector
widths are remembered separately; the inspector starts at 280 pt. Put destination
first so it remains visible when the inspector is open. Share the main app's
palette, fonts and controls without applying its dashboard-card density.

The subscription-traffic card exposes a reset action for local history. Rebase live
counters before clearing, retain source aliases, and reject in-flight pre-reset
samples so the next refresh cannot restore cleared bytes. Provider quota metadata
is independent. Helper uninstallation is a visible settings-row action and is
unavailable while proxy processes are active. Warm latency badges use white text.
