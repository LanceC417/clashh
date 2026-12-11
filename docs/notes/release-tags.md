# 发布标签与源码版本对应

本文记录本仓库现有 Git 标签与 AppScope 版本号的事实、已知不一致，以及未来发布时应遵守的规则。**本仓库历史标签不做任何移动、重打或删除**；本轮只增加说明与自动检查。

相关文档：docs/notes/kernel-provenance.md（内核来源）、docs/guide/verification-status.md（验证状态）、docs/build.md（构建步骤）。

## 1. 历史快照（当时的 main）

只读核查结果（2026-12-10，本地仓库与远端一致）：

| 对象 | 值 |
| --- | --- |
| 默认分支 | main |
| main HEAD | 31a0e9473c10f4de90046763b867c826710cc4e7（2026-12-10 02:28:35 +0800） |
| 本地标签 | 仅 v0.2.0（annotated tag） |
| 标签对象 | cb29dd6f2ae750b686334a7ceee46df2b5dc4686，tagger 时间 2026-12-09 20:19:49 +0800，说明“ClashH v0.2.0 源码版” |
| 标签指向提交 | 4ca679d31f70e882aa4210d7d6a4ff8d8037ab7b（2026-12-09 20:19:49 +0800） |
| 该提交的 AppScope 版本 | versionName 0.2.0，versionCode **1000004** |
| main HEAD 的 AppScope 版本 | versionName 0.2.0，versionCode **1000009** |
| 远端 | origin = https://github.com/LanceC417/clashh.git |
| 远端标签 | v0.2.0 指向同一标签对象；远端 main 与本地 main 相同 |
| 指向 1000009 的标签 | 无 |

标签提交（4ca679d）内包含 docs/release-notes/v0.2.0.md、docs/build.md、README.md、NOTICE.md 等文档。

## 2. 已知不一致

| 现象 | 说明 |
| --- | --- |
| 标签 v0.2.0 对应 versionCode 1000004 | 该标签是“源码版”发布点，AppScope 在发布提交里写的是 1000004 |
| main 当前源码 versionCode 1000009 | 核查时标签之后 main 上还有 2 个提交；versionCode 人工递增了 5，说明构建号不是提交计数 |
| 文档中写“当前源码 v0.2.0（构建 1000009）” | 描述的是 main 工作树，而不是 v0.2.0 标签提交 |
| docs/release-notes/v0.2.0-build-1000009.md | 记录 1000009 源码快照的更新，但 1000009 没有对应的 Git 标签 |
| 用户可能预期“发布标签 build 1000004”与“main 1000009”一致 | 两者本来就不一致；历史标签保持原样，不重打、不移动 |

结论：标签名 v0.2.0 与提交内 versionName 0.2.0 一致；构建号不一致是历史快照问题。**不得声称已修复历史标签**，也不能把 main 的 1000009 说成 v0.2.0 发布构建。

## 3. 如何核查（只读）

```bash
# 本地标签对象与指向提交
git tag -l
git for-each-ref refs/tags/v0.2.0 --format='%(refname:short) %(objecttype) %(taggerdate:iso-strict) %(subject)'
git rev-parse 'v0.2.0^{commit}'

# 标签提交与工作树的版本号（只读文件内容，不涉及签名材料）
git show 'v0.2.0^{commit}:AppScope/app.json5' | grep -E 'versionCode|versionName'
git show 'HEAD:AppScope/app.json5' | grep -E 'versionCode|versionName'

# 远端标签（只读网络查询，不 fetch、不改 .git）
git ls-remote --tags origin
```

注意：不要用 fetch/push 校验；git ls-remote 只读，不会改动本地仓库。

## 4. 未来发布规则

以下规则从下一次发布开始执行，不追溯历史：

| 规则 | 要求 |
| --- | --- |
| 发布提交 | 发布标签必须指向一个独立的发布提交；该提交内 AppScope 的 versionName 与标签名一致（vX.Y.Z） |
| versionCode | 发布提交前的构建号递增规则在发布说明中写明；标签提交内的 versionCode 作为该发布的构建号 |
| 标签时机 | 先完成版本号、CHANGELOG、release notes，再在该提交上打 annotated tag；不要给 main 快照打发布标签 |
| 不可变 | 已推送标签不移动、不删除、不重打；发现错误时发新版本并在 release notes 说明 |
| 自动检查 | 打标签时由 .github/workflows/release-tag-check.yml 调用 scripts/check-release-consistency.sh 校验 |
| 文档同步 | 标签提交内应有 docs/release-notes/vX.Y.Z.md；README 的“当前源码版本”与标签版本分开表述 |
| 内核来源 | release notes 必须说明该发布使用“公开源码独立构建”还是“历史预编译内核”，不得混用 |

## 5. 自动检查

scripts/check-release-consistency.sh 做以下只读检查：

- 读取工作树 AppScope/app.json5 的 versionName 与 versionCode；只用于显示，不写回。
- 带 --tag 参数时，校验标签存在、解析其指向提交，并读取该提交内的 AppScope 版本；要求标签名形如 vX.Y.Z 且与提交内 versionName 一致。
- 输出标签指向、提交版本号与工作树版本号；不加 --tag 时只显示当前状态并以 0 退出（历史不一致是已知状态）。
- 可在本地安全运行，不需要网络；失败返回非 0，不打印任何凭据或签名材料。

```bash
# 查看当前 main 与最近标签的关系（信息性输出）
./scripts/check-release-consistency.sh

# 校验某个已有标签（未来 CI 在 tag push 时使用）
./scripts/check-release-consistency.sh --tag v0.2.0
```

## 6. 待办

| 事项 | 状态 | 备注 |
| --- | --- | --- |
| 历史标签 v0.2.0 与 main 构建号不一致 | 说明已补充，标签未改动 | 不修复历史，只约束未来 |
| 1000009 快照的标签 | 未打标签 | 是否需要补标签由维护者决定；本轮不新增标签 |
| release-tag-check.yml 是否启用 | 已添加 workflow | 仅在推送 v* 标签时运行，不触发构建/签名 |
| 发布说明中的构建号与 versionCode 对照 | 已写入现有 release notes 说明 | 后续发布沿用 |
