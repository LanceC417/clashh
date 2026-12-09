# ClashH 按应用统计：权限判定与下一步

## 证据

隔离 HarmonyOS 真机测试，TCP 样本可以由公开连接归属接口获得 UID。前台及 VPN 扩展用原测试包解析其他应用包名时，即使有 GET_BUNDLE_INFO，也返回 201。已通过的总量、节点及规则统计不依赖 App 命名。

[华为 bundleManager](https://developer.huawei.com/consumer/cn/doc/harmonyOS-references/js-apis-bundlemanager/) 对 getBundleNameByUid 明确区分调用方：三方应用需要 ohos.permission.GET_BUNDLE_INFO_PRIVILEGED，而不是 GET_BUNDLE_INFO。该权限是 system_basic、system_grant；[华为企业应用权限表](https://developer.huawei.com/consumer/cn/doc/harmonyOS-guides/permissions-for-enterprise-apps/)列出 API 14 起开放给合资格企业普通应用，可走 AGC 审核（预计 3 工作日给结果，不保证批准）。用户打开 VPN 或在设置授权不能补齐。未见个人开发者/消费级 VPN 手机公开分发的申请途径，不应把企业许可当作公共市场版能力。

[华为 VPN 指南](https://developer.huawei.com/consumer/en/doc/HarmonyOS-Guides/net-vpnextension/) 的 trustedApplications / blockedApplications 接收预先已知的包名，只能控制路由，不是 UID → 包名、也不返回已装应用。GET_NETWORK_STATS 是设备系统累计流量，非 ClashH 隧道会话流量；[受限权限表](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/restricted-permissions/)中的 GET_ALL_BUNDLE_INFO 也不是手机大众 VPN 的授权。不要依赖调试 shell、第三方沙箱、系统私有接口，或从域名猜应用。

## 继续推进

1. 向华为开发者支持核对消费级 VPN 是否有独立授权渠道，或是否存在公开、用户任选 App 的身份映射接口。未经用户批准不外发工单，不提交权限。
2. 若官方确认可申请，先确认账号资质、签名/Profile 与发布路径；获批后做最小权限隔离包，验证两个合成 App 在 UI/VPN 扩展内的 UID ↔ 包名一致，再验证短连接、同目标并发、重连及未知归属；不把同 UID 误报成唯一 App。
3. 若没有公众路径，保留已验证的总量、节点、规则统计，未能明确识别的字节标为「未归属」；不把 UID 数字或估算界面当成按应用功能。发布范围另见下节。不展示 UID 数字或估算结果。

咨询草稿：我们开发一款公开分发的 HarmonyOS 手机 VPN 客户端，拟在用户主动开启时在本机展示经过该 VPN 的每应用字节数，不上传任何应用列表或流量内容。公开连接接口能返回 UID，但普通应用用 GET_BUNDLE_INFO 解析包名返回 201。针对第三方消费级 VPN，是否可申请 GET_BUNDLE_INFO_PRIVILEGED，还是只能由企业普通应用申请？若不可，是否有用户授权或系统选择器能仅返回用户选定应用的应用包名与 UID，且适用于正式市场签名？

## v0.2.0 展示范围（已决定）

- 底部原生胶囊仅保留首页、配置、工具。独立流量页隐藏，账本和既有维度没删。本次不显示按出口、规则、App 或残差明细，不新增权限、不联系华为。
- 首页顶部为 ClashH；实时速率和本次连接总量与月累计合并在同一卡片，分区显示，当前节点保留在连接卡片。三种模式用三个按钮，代理组和节点选择/测速放在一张卡，无搜索。
- 首页 C「流量统计」列出最近一次从配置页同步的所有当前配置（未发生流量的配置为 0），用稳定配置 ID 区分同名配置。C 是本机自本版开始记录的每配置上/下行相加；断开、切页和正常重启不清零，按设备本地时间每月 1 日 00:00 切换新月。有连接时跨月后的下一次采样开始新月；无连接时再次打开也直接显示当前月。不是订阅服务商的配额或跨设备账单。
- 账户未知时不展示估算。VPN 扩展单写者周期采样，有停止、显式重置和配置切换边界的采样，原子保存；不能准确归属的跨月/热切换采样间隔不硬分。系统挂起或强杀可能漏掉最后未采样的尾量，不能回填安装前用量。
- 联合无签名构建通过。合成数据的独立设备界面验证三标签、首页标题、三模式、无搜索和两条本月配置统计；合成账本测试覆盖跨月、重启、切换、计数回退与写入失败重试。未装真机或验证真实 VPN 月度统计。

### 本次连接与月累计

两区由同一次内核累计计数驱动。运行中先按该采样更新月账本，再把会话计数和月度快照一并返回界面；断开时才使用持久化数据。短时读取失败不能把当前月显示退回旧账本。首次连接的同配置、同月数值可以相等；跨月、切换配置后，当前连接总量与单个配置的本月用量本来就不是一个范围。不要用强制取较大值掩盖记账问题。
