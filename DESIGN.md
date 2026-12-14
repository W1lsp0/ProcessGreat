---
name: ProcessGreat
description: 安卓 WebView 中的线程规则与动态限频设置
colors:
  primary: "#214fd3"
  action: "#2454d8"
  tint: "#e8eeff"
  fg: "#111a31"
  fg2: "#38445d"
  dim: "#57657c"
  bg: "#f3f5fa"
  sf: "#ffffff"
  sf2: "#eef1f7"
  sf3: "#dfe4ee"
  ok: "#087452"
  err: "#bb293a"
  warn: "#925109"
typography:
  heading: {fontSize: "23px", fontWeight: 750, lineHeight: 1.4, letterSpacing: "-0.6px"}
  title: {fontSize: "16px", fontWeight: 700}
  body: {fontFamily: 'system-ui, "Noto Sans CJK SC", sans-serif', fontSize: "15px", fontWeight: 400, lineHeight: 1.5}
  control: {fontSize: "13px", fontWeight: 550}
  package: {fontFamily: system-ui, fontSize: "12px", fontWeight: 400, lineHeight: 1.5}
rounded: {rs: "10px", search: "12px", r: "14px"}
spacing: {gap: "8px", row: "12px", pad: "18px"}
components:
  button-primary: {backgroundColor: "{colors.action}", textColor: "{colors.sf}", rounded: "{rounded.rs}"}
  button-secondary: {backgroundColor: "{colors.sf}", textColor: "{colors.fg2}", rounded: "{rounded.rs}"}
  button-danger: {backgroundColor: "{colors.sf}", textColor: "{colors.err}", rounded: "{rounded.rs}"}
  chip-active: {backgroundColor: "{colors.tint}", textColor: "{colors.primary}", rounded: "{rounded.rs}"}
  search: {height: "46px", padding: "0 12px 0 42px", rounded: "{rounded.search}"}
  nav-current: {height: "52px", textColor: "{colors.primary}"}
  profile: {padding: "0 16px 5px", rounded: "{rounded.r}", backgroundColor: "{colors.sf}"}
---
# Design System: ProcessGreat

## Overview

**Creative North Star: "设备设置清单"**

应用名、包名和配置状态从上到下排列，方便逐行核对同名应用。搜索和批量选择放在列表上方，筛选条件按需展开。

动态限频页先交代当前模式或已配置的频率上限，再列出可选档位。调度参数收在各自的模式下。

- 顶部切换任务，底部切换当前任务的页面。
- 状态有文字，数值带单位，长包名可换行。

## Colors

浅色模式以蓝灰底衬白色分组，深色模式跟随系统，使用深蓝底（#0c101b）和蓝灰分组（#171e2e）。两套颜色见 `module/webroot/processgreat.css`。

钴蓝标记当前页面、选项和焦点，深色模式改用浅蓝（#9cb9ff）。实心主按钮始终用白字。绿色标识已配置或当前值，红色提示错误与删除操作，琥珀色用于警告。

## Typography

使用本地系统字体和等宽数字。页面标题最醒目，分组标题次之。应用名沿用正文字号并加粗至 650，包名和底部导航标签用小号字。频率上限靠右对齐，方便纵向比较。

## Layout

内容居中，最大宽度 800px。左右默认留白 18px，宽度不超过 360px 时缩至 12px，达到 760px 时增至 28px，应用列表改为两列。底栏高 68px，另留系统安全区。高度不超过 530px 时，页头随内容滚动，底栏缩至 50px。

## Elevation & Depth

页头、列表和设置卡片用实色底和细分隔线划分层次。选中的调度模式使用 1.5px 蓝色内描边，配合单选圆圈和“当前”字样。

## Shapes

列表外框、卡片和弹窗共用大圆角。组内应用行保持直角，分隔线从文字左缘起。搜索框和筛选按钮等高，圆角介于卡片与档位按钮之间。

## Components

- **导航** 顶部当前任务下方有 3px 蓝线。底部图标配文字，线程优化有四项，动态限频有五项。
- **应用行** 最小高度 90px，左侧图标宽 42px。进入批量选择后，勾选框接替右侧操作，选中行铺浅色底。
- **筛选与按钮** 展开或正在使用的筛选条件以蓝框和浅色底标出。常规按钮和筛选选项至少高 44px，禁用时降低不透明度。支持悬停的设备用次级底色反馈，键盘焦点用 3px 蓝色轮廓。
- **编辑弹窗** 分类选项下方显示实际类型，自动判断时注明“自动识别”。普通 APP 模板与游戏模板采用相同的中性描边和“配置”按钮，旁边的说明提醒用户应用模板会同步更新类型。删除规则单列，操作用红色。
- **档位** 日常应用和白名单游戏分行，各有四个等宽选项。调度模式独立成卡，可展开查看升降频参数。

## Do's and Don'ts

### Do:

- **Do** 在页头标明连接状态，使用样本时显示“离线演示”。
- **Do** 将批量操作栏放在底部导航上方。

### Don't:

- **Don't** 把线程分类中的“游戏”当作限频白名单标记。
- **Don't** 把已配置的频率上限标成实时读数。
