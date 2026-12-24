// DesktopSiteCatalog：网站测试的固定公开目录（五类 34 项），仅描述目标，不代表当前可达。
// 仅使用公开官网首页/公开落地页；不含账户、私域、查询参数、令牌或用户数据。
// 目录本身不发起任何请求；是否可达、状态码、耗时与错误只能由当次真实网络探测产生。

export type ProbeCategory = 'productivity' | 'social' | 'ai' | 'media' | 'common';

export interface ProbeTarget {
  id: string;
  category: ProbeCategory;
  nameZh: string;
  nameEn: string;
  host: string;
  url: string;
}

export interface ProbeCategoryInfo {
  id: ProbeCategory;
  nameZh: string;
  nameEn: string;
}

export const PROBE_CATEGORIES: ProbeCategoryInfo[] = [
  { id: 'productivity', nameZh: '工作效率', nameEn: 'Productivity' },
  { id: 'social', nameZh: '通信社交', nameEn: 'Communication & social' },
  { id: 'ai', nameZh: '人工智能', nameEn: 'AI' },
  { id: 'media', nameZh: '影音娱乐', nameEn: 'Media & entertainment' },
  { id: 'common', nameZh: '常用', nameEn: 'Everyday' }
];

// 34 项全部是独立官网的公开 HTTPS 地址，无需账户即可访问其落地页；仅读取 HTTP 状态与计时，不消费页面内容。
// 地区网络、站点策略或证书状态不同都可能表现为超时、拒绝或 HTTP 错误；这些是真实结果，不在目录里预设。
export const MONITOR_TARGETS: ProbeTarget[] = [
  // 工作效率（7）
  { id: 'feishu', category: 'productivity', nameZh: '飞书', nameEn: 'Feishu', host: 'www.feishu.cn', url: 'https://www.feishu.cn/' },
  { id: 'dingtalk', category: 'productivity', nameZh: '钉钉', nameEn: 'DingTalk', host: 'www.dingtalk.com', url: 'https://www.dingtalk.com/' },
  { id: 'wps', category: 'productivity', nameZh: 'WPS Office', nameEn: 'WPS Office', host: 'www.wps.cn', url: 'https://www.wps.cn/' },
  { id: 'microsoft365', category: 'productivity', nameZh: '微软 365', nameEn: 'Microsoft 365', host: 'www.microsoft.com', url: 'https://www.microsoft.com/microsoft-365' },
  { id: 'notion', category: 'productivity', nameZh: 'Notion', nameEn: 'Notion', host: 'www.notion.so', url: 'https://www.notion.so/' },
  { id: 'trello', category: 'productivity', nameZh: 'Trello', nameEn: 'Trello', host: 'trello.com', url: 'https://trello.com/' },
  { id: 'asana', category: 'productivity', nameZh: 'Asana', nameEn: 'Asana', host: 'asana.com', url: 'https://asana.com/' },
  // 通信社交（7）
  { id: 'wechat', category: 'social', nameZh: '微信', nameEn: 'WeChat', host: 'weixin.qq.com', url: 'https://weixin.qq.com/' },
  { id: 'qq', category: 'social', nameZh: '腾讯 QQ', nameEn: 'Tencent QQ', host: 'im.qq.com', url: 'https://im.qq.com/' },
  { id: 'zoom', category: 'social', nameZh: 'Zoom', nameEn: 'Zoom', host: 'zoom.us', url: 'https://zoom.us/' },
  { id: 'telegram', category: 'social', nameZh: 'Telegram', nameEn: 'Telegram', host: 'telegram.org', url: 'https://telegram.org/' },
  { id: 'whatsapp', category: 'social', nameZh: 'WhatsApp', nameEn: 'WhatsApp', host: 'www.whatsapp.com', url: 'https://www.whatsapp.com/' },
  { id: 'discord', category: 'social', nameZh: 'Discord', nameEn: 'Discord', host: 'discord.com', url: 'https://discord.com/' },
  { id: 'slack', category: 'social', nameZh: 'Slack', nameEn: 'Slack', host: 'slack.com', url: 'https://slack.com/' },
  // 人工智能（6）
  { id: 'chatgpt', category: 'ai', nameZh: 'ChatGPT', nameEn: 'ChatGPT', host: 'chatgpt.com', url: 'https://chatgpt.com/' },
  { id: 'claude', category: 'ai', nameZh: 'Claude', nameEn: 'Claude', host: 'claude.ai', url: 'https://claude.ai/' },
  { id: 'huggingface', category: 'ai', nameZh: 'Hugging Face', nameEn: 'Hugging Face', host: 'huggingface.co', url: 'https://huggingface.co/' },
  { id: 'deepseek', category: 'ai', nameZh: 'DeepSeek', nameEn: 'DeepSeek', host: 'www.deepseek.com', url: 'https://www.deepseek.com/' },
  { id: 'doubao', category: 'ai', nameZh: '豆包', nameEn: 'Doubao', host: 'www.doubao.com', url: 'https://www.doubao.com/' },
  { id: 'yiyan', category: 'ai', nameZh: '文心一言', nameEn: 'ERNIE Bot', host: 'yiyan.baidu.com', url: 'https://yiyan.baidu.com/' },
  // 影音娱乐（7）
  { id: 'bilibili', category: 'media', nameZh: '哔哩哔哩', nameEn: 'Bilibili', host: 'www.bilibili.com', url: 'https://www.bilibili.com/' },
  { id: 'tencentvideo', category: 'media', nameZh: '腾讯视频', nameEn: 'Tencent Video', host: 'v.qq.com', url: 'https://v.qq.com/' },
  { id: 'iqiyi', category: 'media', nameZh: '爱奇艺', nameEn: 'iQIYI', host: 'www.iqiyi.com', url: 'https://www.iqiyi.com/' },
  { id: 'neteasecloudmusic', category: 'media', nameZh: '网易云音乐', nameEn: 'NetEase Cloud Music', host: 'music.163.com', url: 'https://music.163.com/' },
  { id: 'youtube', category: 'media', nameZh: 'YouTube', nameEn: 'YouTube', host: 'www.youtube.com', url: 'https://www.youtube.com/' },
  { id: 'netflix', category: 'media', nameZh: 'Netflix', nameEn: 'Netflix', host: 'www.netflix.com', url: 'https://www.netflix.com/' },
  { id: 'spotify', category: 'media', nameZh: 'Spotify', nameEn: 'Spotify', host: 'www.spotify.com', url: 'https://www.spotify.com/' },
  // 常用（7）
  { id: 'baidu', category: 'common', nameZh: '百度', nameEn: 'Baidu', host: 'www.baidu.com', url: 'https://www.baidu.com/' },
  { id: 'taobao', category: 'common', nameZh: '淘宝', nameEn: 'Taobao', host: 'www.taobao.com', url: 'https://www.taobao.com/' },
  { id: 'jd', category: 'common', nameZh: '京东', nameEn: 'JD.com', host: 'www.jd.com', url: 'https://www.jd.com/' },
  { id: 'zhihu', category: 'common', nameZh: '知乎', nameEn: 'Zhihu', host: 'www.zhihu.com', url: 'https://www.zhihu.com/' },
  { id: 'weibo', category: 'common', nameZh: '微博', nameEn: 'Weibo', host: 'weibo.com', url: 'https://weibo.com/' },
  { id: 'amap', category: 'common', nameZh: '高德地图', nameEn: 'Amap', host: 'www.amap.com', url: 'https://www.amap.com/' },
  { id: 'ctrip', category: 'common', nameZh: '携程', nameEn: 'Ctrip', host: 'www.ctrip.com', url: 'https://www.ctrip.com/' }
];

/** 空参数=全量；指定分类或站点只选择目录中的目标，未知标识不触发任何请求。 */
export function selectProbeTargets(category: string = '', targetId: string = ''): ProbeTarget[] {
  return MONITOR_TARGETS.filter((target: ProbeTarget): boolean =>
    (category === '' || target.category === category) && (targetId === '' || target.id === targetId));
}
