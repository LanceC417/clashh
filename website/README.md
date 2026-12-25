# ClashH 官网

> 官网仍展示手机/平板主线，桌面预览仅在此开发分支的 [项目 README](../README.md) 与 [使用指南](../docs/guide/user-guide.md) 介绍。此分支不应替代 main 的正式站点部署。

主仓库 `website/` 下的 ClashH 产品官网，基于 Vue 3 + Vite 构建的单页落地页：

- 首屏实时演示（连接状态、模式切换、节点测速与流量统计，纯前端模拟；界面还原真机首页与悬浮光感 Dock）
- 亮点区：桌面卡片快速连接（2×1 宽条卡片示意，可点小火箭演示）、原生鸿蒙界面、后台保活、开源透明
- 界面实景：首页 / 配置 / 工具三组真机截图、键盘可切换的 Tab 与放大预览
- 「幕后」四层接力：界面层 → 进程通信 → 内核层 → 系统层
- 发布边界、普通用户向的四步安装引导与「有谱助手」侧载工具预告

所有产品表述以仓库文档、`LICENSE` 与 `NOTICE.md` 为准；官网只发布源码，不提供安装包、代理服务或订阅，内核与安装包均由使用者在本机构建。

## 本地开发

```bash
npm install
npm run dev
```

开发服务器默认地址为 `http://127.0.0.1:5173/`。

## 构建

```bash
npm run build
npm run preview
```

构建产物输出到 `dist/`。

## 目录

```text
website/
├── index.html
├── vite.config.js
├── public/
│   ├── brand/            # 品牌图标（取自应用资源）
│   ├── previews/         # 已脱敏的界面截图
│   └── favicon.png
└── src/
    ├── main.js           # 应用入口与 v-reveal 指令
    ├── data/content.js   # 导航与文档链接
    ├── pages/HomePage.vue
    ├── styles/site.css   # 全局设计令牌与工具类
    └── components/
        ├── SiteNav.vue
        ├── HeroSection.vue
        ├── LiveDemo.vue
        ├── HighlightsSection.vue
        ├── FeatureSection.vue
        ├── ArchitectureSection.vue
        ├── BoundariesSection.vue
        ├── QuickstartSection.vue
        ├── SiteFooter.vue
        └── AppIcon.vue
```

公开图片等静态资源放在 `public/` 下，通过 `/文件名` 引用；新增多页入口时在 `vite.config.js` 的 `rollupOptions.input` 和 `src/main.js` 的 `pages` 中登记。

## 部署

Cloudflare Pages 直接连接主仓库：

- Root directory：`website`
- Build command：`npm ci && npm run build`
- Build output directory：`dist`
