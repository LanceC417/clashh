// DesktopTextLanguage：让共用资源文案（I18n.t）跟随桌面端自己的语言选择。
// 只为当前进程换用指定语言的资源管理器；不写手机端语言设置，也不改系统或应用的首选语言。
import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { resourceManager } from '@kit.LocalizationKit';
import { I18n } from 'proxy_core';
import { EffectiveLanguage, readSavedLanguageMirror } from './DesktopPlatformShared';

/** 失败时保留原有绑定：文案语言退回系统语言，不影响连接等功能。 */
export function bindTextLanguage(context: common.Context, language: EffectiveLanguage): void {
  try {
    const base: resourceManager.ResourceManager = context.resourceManager;
    const configuration: resourceManager.Configuration = base.getOverrideConfiguration();
    configuration.locale = language === 'en' ? 'en_US' : 'zh_CN';
    I18n.init(base.getOverrideResourceManager(configuration));
  } catch (error) {
    console.warn('[DesktopTextLanguage] bind failed: ' + (error as Error).message);
  }
}

/** VPN 扩展进程启动时调用：先按系统语言绑定；仅 2in1 且桌面端保存过语言时才换用该语言。 */
export function bindExtensionTextLanguage(context: common.Context): void {
  I18n.init(context.resourceManager);
  if (deviceInfo.deviceType !== '2in1') return;
  const saved: EffectiveLanguage | undefined = readSavedLanguageMirror(context);
  if (saved !== undefined) bindTextLanguage(context, saved);
}
