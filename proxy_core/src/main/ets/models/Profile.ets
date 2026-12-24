// 订阅配置（Profile）数据模型

/** 配置类型 */
export enum ProfileType {
  /** 本地配置 */
  Local = 'local',
  /** 远端订阅 */
  Remote = 'remote',
  /** 合并配置 */
  Merge = 'merge',
  /** 脚本配置 */
  Script = 'script'
}

/** 订阅用户信息（流量套餐） */
export interface SubscriptionInfo {
  /** 已用上传字节 */
  upload: number;
  /** 已用下载字节 */
  download: number;
  /** 总流量字节 */
  total: number;
  /** 到期时间戳（秒） */
  expire: number;
}

/** 配置条目 */
export interface Profile {
  /** 唯一 id */
  uid: string;
  /** 类型 */
  type: ProfileType;
  /** 名称 */
  name: string;
  /** 描述 */
  desc?: string;
  /** 文件名 */
  file?: string;
  /** 订阅 URL */
  url?: string;
  /** 更新时间戳 */
  updated?: number;
  /** 置顶排序值（通常为毫秒时间）；缺失或 0 为未置顶，不改变当前配置。 */
  pinnedAt?: number;
  /** 用户信息 */
  extra?: SubscriptionInfo;
  /** HTTPS 自动检查的显式开关，缺失表示关闭。 */
  autoUpdate?: boolean;
  /** 最近一次实际发起的订阅检查（毫秒）。 */
  lastCheckAt?: number;
  /** 最近一次网络检查结果；updated 仍只表示最后成功应用。 */
  lastCheckResult?: string;
  /** 已核验并提交的订阅事务身份；仅用于区分救援与提交后清理。 */
  updateCommitId?: string;
  /** 每个可选代理组当前选中的节点，用于重载配置后恢复。 */
  proxySelected?: Record<string, string>;
  /** PC 独立规则覆写；缺失=继承原始 YAML，存在=按顺序完整替换规则列表。 */
  desktopRuleOverride?: string[];
  /** PC-only safe per-profile settings; absent keys inherit source. */
  desktopConfigOverride?: Record<string, Object | undefined>;
}
