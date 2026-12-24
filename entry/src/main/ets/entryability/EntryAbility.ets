import { hasAcceptedPrivacy, PRIVACY_ACCEPTED_EVENT } from '../common/FirstLaunchPrivacy';
// EntryAbility：应用入口
// 负责初始化断点系统、全局状态并加载主界面；
// 同时是桌面卡片 call 事件的后台接收端（点击卡片开关 VPN 时不拉起界面）。

import {
  AbilityConstant,
  common,
  Configuration,
  ConfigurationConstant,
  UIAbility,
  Want
} from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { connection, vpnExtension } from '@kit.NetworkKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { rpc } from '@kit.IPCKit';
import { i18n } from '@kit.LocalizationKit';
import { breakpointSystem } from '../common/breakpoint/BreakPointSystem';
import { VpnSessionStore } from '../service/VpnSessionStore';
import { VpnControlService } from '../service/VpnControlService';
import { pushBusyToForms, refreshAllCards } from '../service/CardStateStore';
import { backgroundKeeper } from '../service/BackgroundKeeper';
import { recoverVpnIfNeeded } from '../service/VpnRecovery';
import { subscriptionAutoCheck } from '../service/SubscriptionAutoCheck';
import { AppState, I18n } from 'proxy_core';
import { desktopCore } from '../desktop/DesktopCoreService';
import { desktopTrafficLedger } from '../desktop/DesktopTrafficLedger';
import { desktopPlatformService } from '../desktop/DesktopPlatformService';
import { connectDesktopLocalCore } from '../desktop/DesktopLocalHost';
import { setCorePreviewConnector } from '../service/CoreSession';
import { setBackupExtraOfflineGuard } from '../service/BackupService';

const TAG = 'EntryAbility';
const CARD_TOGGLE_METHOD = 'toggleVpnFromCard';
/** 首页在系统启动页下方先加载，留出约 1 秒完整 Logo 的截图时间。 */
const START_WINDOW_HOLD_MS = 1000;

/** 平台拒绝可能没有 Error.message；窗口唤起的日志也不能因异常值为空而中断。 */
function desktopRevealErrorText(error: Error | BusinessError | null | undefined): string {
  if (error === null || error === undefined) return 'unknown';
  const candidate = error as Error;
  return typeof candidate.message === 'string' && candidate.message.length > 0 ? candidate.message : String(error);
}

/** call 事件回调必须同步返回一个实现 rpc.Parcelable 的对象。 */
class CardCallResult implements rpc.Parcelable {
  marshalling(dataOut: rpc.MessageSequence): boolean {
    try {
      dataOut.writeInt(0);
      return true;
    } catch (_) {
      return false;
    }
  }

  unmarshalling(dataIn: rpc.MessageSequence): boolean {
    try {
      dataIn.readInt();
      return true;
    } catch (_) {
      return false;
    }
  }
}

export default class EntryAbility extends UIAbility {
  // PC / 2in1 使用正式桌面壳：初始化真实服务，但不启用移动端卡片、网络观察者和自动恢复。
  private readonly desktopDesignPreview: boolean = deviceInfo.deviceType === '2in1';
  private privacyAccepted: boolean = false;
  private privacyBusinessStarted: boolean = false;
  private desktopWindowReady: boolean = false;
  private readonly onPrivacyAccepted = (): void => {
    this.privacyAccepted = hasAcceptedPrivacy(this.context);
    if (!this.privacyAccepted) return;
    this.startPrivacyBusiness();
    if (this.desktopDesignPreview && this.desktopWindowReady) this.startDesktopPlatform();
    if (AppStorage.get<boolean>('ClashH.appForeground') === true) subscriptionAutoCheck.resume(this.context);
  };
  private mainWindow?: window.Window;
  private windowStage?: window.WindowStage;
  private desktopRevealPending: boolean = false;
  private desktopRevealInFlight: boolean = false;
  private startWindowTimer: number = -1;
  private vpnNetConnection?: connection.NetConnection;
  private vpnObserver?: vpnExtension.VpnObserver;
  private vpnAuthCallback?: (granted: boolean) => void;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onCreate lastExitReason=%{public}d', launchParam.lastExitReason);
    // 初始化全局应用状态
    this.privacyAccepted = hasAcceptedPrivacy(this.context);
    try { this.context.eventHub.on(PRIVACY_ACCEPTED_EVENT, this.onPrivacyAccepted); } catch (_) {}
    I18n.init(this.context.resourceManager);
    AppStorage.setOrCreate<number>('ClashH.localeEpoch', 0);
    AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
    AppStorage.setOrCreate<number>('ClashH.networkLossEpoch', 0);
    AppStorage.setOrCreate<number>('ClashH.openHomeEpoch', 0);
    if (this.desktopDesignPreview) {
      AppStorage.setOrCreate<boolean>('ClashH.desktop.systemDark',
        this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      AppStorage.setOrCreate<string>('ClashH.desktop.systemLanguage', this.desktopSystemLanguage());
    }
    if (!this.desktopDesignPreview) this.registerCardCommands();
    if (this.privacyAccepted) this.startPrivacyBusiness();
  }

  private startPrivacyBusiness(): void {
    if (!this.privacyAccepted || this.privacyBusinessStarted) return;
    this.privacyBusinessStarted = true;
    AppState.init(this.context.filesDir);
    if (this.desktopDesignPreview) {
      // 仅电脑端注册自托管预览内核；移动端保持由 VPN 扩展承载控制口。
      setCorePreviewConnector(connectDesktopLocalCore);
      desktopCore.init(this.context);
      setBackupExtraOfflineGuard(async (): Promise<void> => { await desktopCore.assertOfflineForRestore(); });
      // 同意隐私后随桌面进程启动账本，而不是等用户首次进入“流量”页才采样。
      void desktopTrafficLedger.start(this.context);
      desktopCore.setFinalTrafficSample(async (): Promise<void> => { await desktopTrafficLedger.finalSampleBeforeDisconnect(); });
      return;
    }
    this.startVpnNetworkObserver();
    this.registerContinuousTaskObserver();
    this.registerVpnAuthorizationObserver();
  }

  /**
   * launchType 为 singleton，且卡片的 call 事件常把 App 留在后台，
   * 之后再点卡片的 router 事件会走 onNewWant 而不是 onCreate。
   * 这里必须同时置位「回首页」标记，否则会出现首次能进、后续点击停在别的 Tab。
   */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onNewWant');
    if (this.desktopDesignPreview) {
      AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
      AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
      // 状态栏右键菜单等外部拉起复用单实例：必要时显式将已有主窗口带到前台。
      this.requestDesktopReveal();
      return;
    }
    // 不依赖 targetPage 参数：官方 FAQ 显示 router 参数在 onCreate / onNewWant 里
    // 的挂载位置可能不同（后者常包在 parameters.params 的 JSON 字符串里）。
    // 应用目前没有其它深链接入口，被再次拉起时回到首页就是期望行为。
    AppStorage.setOrCreate<number>('ClashH.openHomeEpoch', Date.now());
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
    AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
  }

  onDestroy(): void {
    hilog.info(0x0000, TAG, 'onDestroy');
    try { this.context.eventHub.off(PRIVACY_ACCEPTED_EVENT, this.onPrivacyAccepted); } catch (_) {}
    subscriptionAutoCheck.pause();
    this.desktopWindowReady = false;
    if (this.desktopDesignPreview) {
      this.clearStartWindowTimer();
      // 先释放热键/状态栏资源，再销毁内核；清理失败只记录，不阻塞正常退出。
      if (this.privacyBusinessStarted) {
        desktopPlatformService.setWindowRevealHandler(null);
        desktopPlatformService.dispose();
        setCorePreviewConnector(null);
        setBackupExtraOfflineGuard(null);
        desktopCore.setFinalTrafficSample(null);
        // 尽力保存最后样本；进程被强杀时由定时事务落盘和次次启动锚点保证不伪造累计。
        // 同步捕获会话代际：等待期间若已重新 init，延迟清理不得销毁新会话的核心。
        const closingGeneration: number = desktopCore.currentGeneration();
        void (async (): Promise<void> => {
          let timer: number = -1;
          try { await Promise.race([desktopTrafficLedger.stop(), new Promise<void>((resolve): void => { timer = setTimeout(resolve, 4000); })]); }
          catch (_) {}
          finally { if (timer !== -1) clearTimeout(timer); desktopCore.dispose(closingGeneration); }
        })();
      }
      return;
    }
    this.clearStartWindowTimer();
    this.vpnNetConnection?.unregister((error: BusinessError) => {
      if (error) {
        hilog.warn(0x0000, TAG, '注销 VPN 网络监听失败: %{public}s', error.message);
      }
    });
    this.vpnNetConnection = undefined;
    // 幂等释放：注册失败或低版本跳过时两个字段都是 undefined，这里直接跳过。
    if (this.vpnObserver !== undefined && this.vpnAuthCallback !== undefined) {
      try {
        this.vpnObserver.offAuthorizationResult(this.vpnAuthCallback);
      } catch (error) {
        hilog.warn(0x0000, TAG, '注销 VPN 授权监听失败: %{public}s', (error as Error).message);
      }
    }
    this.vpnObserver = undefined;
    this.vpnAuthCallback = undefined;
    try {
      this.callee.off(CARD_TOGGLE_METHOD);
    } catch (error) {
      hilog.warn(0x0000, TAG, '注销卡片命令失败: %{public}s', (error as Error).message);
    }
    if (this.privacyBusinessStarted) backgroundKeeper.dispose();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(0x0000, TAG, 'onWindowStageCreate');
    this.clearStartWindowTimer();
    this.windowStage = windowStage;
    try {
      this.mainWindow = windowStage.getMainWindowSync();
      if (this.desktopDesignPreview) {
        this.mainWindow.setWindowLimits({ minWidth: 960, minHeight: 620, pixelUnit: window.PixelUnit.VP })
          .then((limits: window.WindowLimits) => {
            hilog.info(0x0000, TAG, 'desktop preview limits: %{public}s', JSON.stringify(limits));
          }).catch((error: BusinessError) => {
            hilog.warn(0x0000, TAG, 'desktop preview limits unavailable: %{public}s', error.message);
          });
        // 电脑端默认展开工作区；用户仍可通过系统标题栏还原为自由窗口。
        this.mainWindow.maximize().catch((error: BusinessError) => {
          hilog.warn(0x0000, TAG, 'desktop maximize unavailable: %{public}s', error.message);
        });
      }
      this.updateSystemBarAppearance(this.context.config.colorMode);
    } catch (error) {
      hilog.warn(0x0000, TAG, '获取主窗口失败: %{public}s', JSON.stringify(error));
    }
    windowStage.loadContent(this.privacyAccepted ? (this.desktopDesignPreview ? 'pages/DesktopShell' : 'pages/Index') : 'pages/PrivacyConsent', (err) => {
      if (this.windowStage !== windowStage) return;
      if (err.code) {
        hilog.error(0x0000, TAG, '加载首页失败: %{public}s', JSON.stringify(err));
        this.removeStartWindow(windowStage);
        return;
      }
      // UIContext 就绪后使用实例级 MediaQuery（全局接口自 API 18 起已弃用）。
      if (!this.desktopDesignPreview) breakpointSystem.start(windowStage.getMainWindowSync().getUIContext());
      if (this.desktopDesignPreview) {
        this.desktopWindowReady = true;
        if (this.privacyAccepted) this.startDesktopPlatform();
      }
      hilog.info(0x0000, TAG, '首页加载成功');
      // 原生启动页继续覆盖首页；异步定时不阻塞 ArkUI 和首页的数据准备。
      // 仅随新 WindowStage 执行，热启动、普通回前台和无窗口卡片 call 不重播。
      this.startWindowTimer = setTimeout(() => {
        this.startWindowTimer = -1;
        if (this.windowStage === windowStage) this.removeStartWindow(windowStage);
      }, START_WINDOW_HOLD_MS);
    });
  }

  private startDesktopPlatform(): void {
    if (!this.privacyAccepted || !this.desktopWindowReady || !this.privacyBusinessStarted) return;
    // 热键唤起只操作已有主窗口；没有主窗口时不伪造新实例或冷启动承诺。
    desktopPlatformService.setWindowRevealHandler((): void => {
      this.requestDesktopReveal();
    });
    // 状态栏注册要求前台窗口；等桌面壳加载完成后再做 PC 专属探测与接入。
    desktopPlatformService.init(this.context).catch((error: Error) => {
      hilog.warn(0x0000, TAG, 'desktop platform init failed: %{public}s', error ? error.message : 'unknown');
    });
  }

  private clearStartWindowTimer(): void {
    if (this.startWindowTimer !== -1) {
      clearTimeout(this.startWindowTimer);
      this.startWindowTimer = -1;
    }
  }

  private removeStartWindow(windowStage: window.WindowStage): void {
    // API 14 起可用，低于本项目 API 23 下限；异常时由系统的启动页超时保护收尾。
    try {
      windowStage.removeStartingWindow().catch((error: BusinessError) => {
        hilog.warn(0x0000, TAG, '关闭系统启动页失败: %{public}s', String(error.code));
      });
    } catch (error) {
      hilog.warn(0x0000, TAG, '关闭系统启动页异常: %{public}s', String((error as BusinessError).code));
    }
  }

  onWindowStageDestroy(): void {
    hilog.info(0x0000, TAG, 'onWindowStageDestroy');
    this.desktopWindowReady = false;
    this.clearStartWindowTimer();
    if (this.desktopDesignPreview && this.privacyBusinessStarted) {
      // 窗口销毁前注销状态栏/热键；保留用户偏好，下一 WindowStage 成功后按偏好恢复。
      desktopPlatformService.onMainWindowDestroyed().catch((error: Error) => {
        hilog.warn(0x0000, TAG, 'desktop platform window cleanup failed: %{public}s', error ? error.message : 'unknown');
      });
    }
    if (this.desktopDesignPreview) {
      this.desktopRevealPending = false;
    }
    this.windowStage = undefined;
    if (!this.desktopDesignPreview) breakpointSystem.stop();
    this.mainWindow = undefined;
  }

  onConfigurationUpdate(config: Configuration): void {
    this.updateSystemBarAppearance(config.colorMode);
    if (this.desktopDesignPreview) {
      AppStorage.setOrCreate<boolean>('ClashH.desktop.systemDark',
        config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      AppStorage.setOrCreate<string>('ClashH.desktop.systemLanguage', this.desktopSystemLanguage());
      return;
    }
    // 系统配置更新后，服务文案重新绑定当前资源；原生页面的资源引用由框架直接更新。
    I18n.init(this.context.resourceManager);
    const localeEpoch: number = AppStorage.get<number>('ClashH.localeEpoch') ?? 0;
    AppStorage.setOrCreate<number>('ClashH.localeEpoch', localeEpoch + 1);
  }

  onForeground(): void {
    hilog.info(0x0000, TAG, 'onForeground');
    if (this.desktopDesignPreview) {
      AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
      AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
      // restore() 只允许在前台恢复最小化主窗口；若唤起请求早于回调，补做一次。
      if (this.desktopRevealPending) void this.flushDesktopReveal();
      if (this.privacyAccepted) subscriptionAutoCheck.resume(this.context);
      return;
    }
    // setLanguage 是当前进程的全局覆盖；回到前台时重新读取系统实际语言，
    // 避免恢复跟随系统后，系统语言变化仍使用本次进程里的旧覆盖。
    const runtimeFollowLocale = AppStorage.get<string>('ClashH.runtimeFollowLocale') ?? '';
    if (runtimeFollowLocale !== '') {
      try {
        const effective = i18n.System.getSystemLanguage();
        if (effective !== runtimeFollowLocale) {
          this.context.getApplicationContext().setLanguage(effective);
          AppStorage.setOrCreate<string>('ClashH.runtimeFollowLocale', effective);
        }
      } catch (error) {
        hilog.warn(0x0000, TAG, '同步系统语言失败: %{public}s', (error as Error).message);
      }
    }
    if (this.privacyAccepted) subscriptionAutoCheck.resume(this.context);
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
    AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
  }

  onBackground(): void {
    hilog.info(0x0000, TAG, 'onBackground');
    subscriptionAutoCheck.pause();
    if (this.desktopDesignPreview) {
      // 本地回环代理或系统 VPN 活跃时，退到后台不释放内核；由桌面核心服务继续采样并保持状态。
      AppStorage.setOrCreate<boolean>('ClashH.appForeground', false);
      AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
      return;
    }
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', false);
    if (!this.privacyAccepted) return;
    // 用户返回桌面时主动对账，覆盖配置改名、删除、节点选择、恢复等其他入口。
    void refreshAllCards(this.context, false);
    // 官方建议：前台不希望出现长时任务通知时，把申请推迟到 onBackground。
    // 前台进程本来不会被挂起，不需要保活；只有真正退到后台才申请。
    void (async (): Promise<void> => {
      if (await VpnControlService.isConnected()) {
        await backgroundKeeper.start(this.context, true);
      }
    })().catch((error: Error) => {
      hilog.warn(0x0000, TAG, '退后台申请长时任务失败: %{public}s', error.message);
    });
    // 预热/保活的内核进程不该跟着 App 常驻后台：退到后台就释放，回前台由 HomePage 重新预热。
    void VpnControlService.releaseWarmCore(this.context, 'app-background').catch((error: Error) => {
      hilog.warn(0x0000, TAG, '释放预热内核失败: %{public}s', error.message);
    });
  }

  /** 主窗口已显示时置顶；最小化时由平台支持的 restore() 还原，不把 showWindow 当作还原。 */
  private requestDesktopReveal(): void {
    this.desktopRevealPending = true;
    void this.flushDesktopReveal();
  }

  private async flushDesktopReveal(): Promise<void> {
    if (!this.desktopRevealPending || this.desktopRevealInFlight) return;
    const mainWin = this.mainWindow;
    if (mainWin === undefined) return;
    this.desktopRevealInFlight = true;
    try {
      let status: window.WindowStatusType = window.WindowStatusType.UNDEFINED;
      try {
        status = mainWin.getWindowStatus();
      } catch (error) {
        hilog.warn(0x0000, TAG, 'desktop window status unavailable: %{public}s', desktopRevealErrorText(error));
      }
      // 状态未知（查询失败或接口不支持）时不能确认窗口是否已最小化：同样先试 restore，
      // 它对已在前台的窗口只会置顶；失败再回落 showWindow，且不把待恢复标记当作已完成。
      if (status === window.WindowStatusType.MINIMIZE || status === window.WindowStatusType.UNDEFINED) {
        try {
          await mainWin.restore();
          if (this.mainWindow === mainWin) this.desktopRevealPending = false;
          return;
        } catch (error) {
          hilog.warn(0x0000, TAG, 'desktop restore unavailable: %{public}s', desktopRevealErrorText(error));
          // 部分设备或窗口管理器不支持 restore：保留待恢复标记，先尽力置顶；回到前台时可再次尝试。
          try { await mainWin.showWindow(); } catch (fallbackError) {
            hilog.warn(0x0000, TAG, 'desktop reveal fallback unavailable: %{public}s', desktopRevealErrorText(fallbackError));
          }
          return;
        }
      }
      await mainWin.showWindow();
      if (this.mainWindow === mainWin) this.desktopRevealPending = false;
    } catch (error) {
      hilog.warn(0x0000, TAG, 'desktop reveal unavailable: %{public}s', desktopRevealErrorText(error));
    } finally {
      this.desktopRevealInFlight = false;
    }
  }

  private desktopSystemLanguage(): string {
    try {
      return i18n.System.getSystemLanguage().toLowerCase().startsWith('zh') ? 'zh' : 'en';
    } catch (_) {
      return 'zh';
    }
  }

  /** 卡片开关通过 call 事件落到后台，不拉起界面。 */
  private registerCardCommands(): void {
    try {
      this.callee.on(CARD_TOGGLE_METHOD, (data: rpc.MessageSequence): rpc.Parcelable => {
        const formId = this.readCardFormId(data);
        this.onCardToggle(formId);
        return new CardCallResult();
      });
      hilog.info(0x0000, TAG, '卡片 call 命令已注册');
    } catch (error) {
      hilog.warn(0x0000, TAG, '注册卡片命令失败: %{public}s', (error as Error).message);
    }
  }

  private readCardFormId(data: rpc.MessageSequence): string {
    try {
      const params = JSON.parse(data.readString()) as Record<string, string>;
      return params['formId'] ?? '';
    } catch (error) {
      return '';
    }
  }

  private onCardToggle(formId: string): void {
    if (!this.privacyAccepted || !hasAcceptedPrivacy(this.context)) return;
    hilog.info(0x0000, TAG, '卡片触发 VPN 切换 formId=%{public}s', formId);
    // 后台保活由 VpnControlService.toggle 在「连接」方向自行申请，避免与断开流程竞争。
    void this.runCardToggle(this.context);
  }

  private async runCardToggle(context: common.UIAbilityContext): Promise<void> {
    try {
      // 先推一个纯 busy 标记（不读文件、不发 RPC），让卡片在几十毫秒内就有反馈；
      // 之后再走完整回刷，把节点/状态补齐。
      await pushBusyToForms(context);
      await VpnControlService.toggle(context);
    } catch (error) {
      hilog.error(0x0000, TAG, '卡片切换 VPN 失败: %{public}s', (error as Error).message);
    } finally {
      await refreshAllCards(context, false);
    }
  }

  /**
   * API 26 新增：监听首次 VPN 授权弹窗结果。
   * 从桌面卡片发起连接时用户可能在系统弹窗点「拒绝」，此时必须撤销连接意图，
   * 否则回到 App 会被自动恢复逻辑反复拉起，卡片也会一直停在错误状态。
   */
  /** compileSdk 26 / compatibleSdk 23：新观察者只在 API 26+ 且能力可用时注册，失败即降级。 */
  private supportsApi26(): boolean {
    try {
      return deviceInfo.sdkApiVersion >= 26 && deviceInfo.apiAvailable('26.0.0');
    } catch (error) {
      return false;
    }
  }

  private registerVpnAuthorizationObserver(): void {
    if (this.vpnObserver !== undefined) {
      return;
    }
    // createVpnObserver 为 API 26 新增；最低兼容 API 23 的设备不注册，按无授权回调降级。
    if (!this.supportsApi26()) {
      hilog.info(0x0000, TAG, '当前系统低于 API 26，不注册 VPN 授权观察者（降级为无授权回调）');
      return;
    }
    try {
      const observer = vpnExtension.createVpnObserver();
      this.vpnAuthCallback = (granted: boolean): void => {
        hilog.info(0x0000, TAG, 'VPN 授权结果: %{public}s', String(granted));
        if (!granted) {
          void this.onVpnAuthorizationRejected();
        }
      };
      observer.onAuthorizationResult(this.vpnAuthCallback);
      this.vpnObserver = observer;
    } catch (error) {
      hilog.warn(0x0000, TAG, '注册 VPN 授权监听失败: %{public}s', (error as Error).message);
    }
  }

  private async onVpnAuthorizationRejected(): Promise<void> {
    try {
      await new VpnSessionStore(this.context).write({ desired: false, profileId: '' });
    } catch (error) {
      hilog.warn(0x0000, TAG, '撤销连接意图失败: %{public}s', (error as Error).message);
    }
    await refreshAllCards(this.context, false);
  }

  private startVpnNetworkObserver(): void {
    try {
      const observer = connection.createNetConnection({
        netCapabilities: { bearerTypes: [connection.NetBearType.BEARER_VPN] }
      });
      observer.on('netLost', () => {
        hilog.info(0x0000, TAG, 'VPN 网卡消失，触发统一恢复');
        AppStorage.setOrCreate<number>('ClashH.networkLossEpoch', Date.now());
        // 恢复入口内部会判 intent.desired，用户主动断开时不会乱重连；
        // finally 里无条件把卡片对齐到真实状态。
        void recoverVpnIfNeeded(this.context);
      });
      observer.register((error: BusinessError) => {
        if (error) {
          hilog.warn(0x0000, TAG, '注册 VPN 网络监听失败: %{public}s', error.message);
        }
      });
      this.vpnNetConnection = observer;
    } catch (error) {
      hilog.warn(0x0000, TAG, '启动 VPN 网络监听失败: %{public}s', (error as Error).message);
    }
  }

  /** 系统日志轮转后仍可核对最近一次取消。仅覆盖应用缓存中的三个数字，不阻塞恢复。 */
  private async rememberTaskCancellation(reason: number, detailedReason: number): Promise<void> {
    try {
      const data = JSON.stringify({ at: Date.now(), reason, detailedReason });
      const file = await fileIo.open(this.context.cacheDir + '/last_task_cancel.json',
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try { await fileIo.write(file.fd, data); }
      finally { await fileIo.close(file); }
    } catch (_) {
      // 诊断缓存不可用时仍可通过上面的系统日志查询。
    }
  }

  /**
   * DATA_TRANSFER 长时任务被系统/用户取消时，App 进程随时可能被挂起，
   * VPN 扩展会随之被系统停掉。这是「放着放着就断了」最典型的一条路径，
   * 必须在这里触发恢复，而不是等用户回来点卡片。
   */
  private registerContinuousTaskObserver(): void {
    backgroundKeeper.setCancelObserver((id: number, reason: number, detailedReason: number): void => {
      // reason=1 是用户侧取消（真机验证：划掉通知 = detailedReason 3）。
      // 此时 VPN 往往还连着，recoverVpnIfNeeded 不会重连，但后台保护已经没了，
      // 必须留一条清楚的日志，便于排查之后 30~44 分钟的「莫名断线」。
      hilog.warn(0x0000, TAG,
        '长时任务被取消 id=%{public}d reason=%{public}d detailedReason=%{public}d', id, reason, detailedReason);
      void this.rememberTaskCancellation(reason, detailedReason);
      AppStorage.setOrCreate<number>('ClashH.networkLossEpoch', Date.now());
      void recoverVpnIfNeeded(this.context);
    });
  }

  /**
   * 让 ArkUI 页面背景和滚动内容延伸到透明系统栏下方。
   * 保留默认安全区布局，标题、按钮和浮动 Dock 不进入挖孔/手势区。
   */
  private updateSystemBarAppearance(colorMode?: ConfigurationConstant.ColorMode): void {
    if (!this.mainWindow || deviceInfo.deviceType === '2in1') {
      return;
    }
    const isDark = colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    const contentColor = isDark ? '#FFFFFFFF' : '#FF1A1A1A';
    // 2in1 已在上方排除；剩余目标手机/平板支持此 API。
    // @SuppressWarnings syscap
    this.mainWindow.setWindowSystemBarProperties({
      statusBarColor: '#00000000',
      statusBarContentColor: contentColor,
      isStatusBarLightIcon: isDark,
      navigationBarColor: '#00000000',
      navigationBarContentColor: contentColor,
      isNavigationBarLightIcon: isDark,
      enableStatusBarAnimation: false,
      enableNavigationBarAnimation: false
    }).catch((error: object) => {
      hilog.warn(0x0000, TAG, '更新系统栏样式失败: %{public}s', JSON.stringify(error));
    });
  }
}
