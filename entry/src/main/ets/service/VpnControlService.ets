// VpnControlService：首页按钮与桌面卡片共用的 VPN 连接控制
//
// 不持有任何 UI 状态，也不直接刷新界面；调用方负责 toast 与界面/卡片回刷。
// 卡片通过 call 事件在后台拉起 EntryAbility 后，走的也是这一套 start/stop。

import { common, Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ClashClient, ClashClientState, RpcMethod } from 'proxy_core';
import { ProfileRepository, ProfileStoreData } from './ProfileRepository';
import { loadRuntimeSettings, RuntimeCoreSettings } from './RuntimeSettings';
import { backgroundKeeper } from './BackgroundKeeper';
import { VpnSessionStore } from './VpnSessionStore';
import { runVpnStepBeforeDeadline } from './VpnStepDeadline';
import { isOwnVpnActive } from './VpnNetworkStatus';
import { awaitWarmUp, isProfileLoaded, resetWarmUp } from './CoreSession';
import { VpnConnectGate, waitForNetworkEvidence } from './VpnPresence';

/** QueryTunnelState 的响应结构，与 ClashVpnAbility 保持一致。 */
interface TunnelStateResponse {
  running: boolean;
  profileId?: string;
  optionsSig?: string;
}

/** 与 ClashVpnAbility 中 optionsSignature 保持一致：只有这几个字段会影响配置内容。 */
function optionsSignature(settings: RuntimeCoreSettings): string {
  return JSON.stringify([settings.mode ?? '', settings.mixedPort ?? 0, settings.domesticDirect !== false]);
}

const TAG = 'VpnControlService';
const VPN_CONSENT_DEADLINE_MS = 30000;
const VPN_FAILURE_CLEANUP_MS = 3000;
const CORE_CONNECT_RETRY = 8;
const CORE_CONNECT_DELAY_MS = 150;
/**
 * 断开后保留内核扩展进程的时长。
 * 断开后立刻销毁扩展的话，用户在同一个会话里再点连接又要冷启动 ~1.6s（Go 侧重新解析+应用配置）；
 * 保留一小段时间后，再次连接只需重连 Socket + 建 TUN（实测 ~0.2-0.4s）。
 * 到期后自动销毁扩展释放内存（连接态内核进程 RSS ≈150MB）。
 */
const KEEP_CORE_WARM_MS = 20000;
/** 授权截止后仍可观察到的晚到结果：足够覆盖用户在系统弹窗上多停留一会儿再点「允许」。 */
const VPN_LATE_CONSENT_GRACE_MS = 5000;
/** 连接/断开结束后等待系统网卡与界面、卡片对齐的窗口。 */
const NETWORK_SETTLE_TIMEOUT_MS = 3000;
/** 释放流程与连接流程的交接窗口；释放结束前不启动新的连接。 */
const RELEASE_HANDOVER_TIMEOUT_MS = 2000;
let releaseTimer: number = -1;
/**
 * 连接 / 释放互斥门：
 * - 连接进行中时释放流程直接放弃（超时清理不得误杀正常连接）；
 * - 释放进行中时新的连接先等待，避免把正在销毁的扩展当成启动失败；
 * - 重复释放、重复连接都被幂等忽略。
 */
const connectGate: VpnConnectGate = new VpnConnectGate();

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => { setTimeout(resolve, ms); });
}

function cancelCoreRelease(): void {
  if (releaseTimer >= 0) {
    clearTimeout(releaseTimer);
    releaseTimer = -1;
  }
}

export interface VpnStopResult {
  warnings: string[];
  confirmed: boolean;
}

export class VpnControlService {
/** 供 VpnRecovery 判断：用户手动连接/卡片切换正在进行时不要并发触发自动恢复。 */
  static isConnecting(): boolean {
    return connectGate.isConnecting();
  }

  /** 以系统 VPN 网卡为准，避免内核残留 running 标志造成误判。 */
  static async isConnected(): Promise<boolean> {
    return (await isOwnVpnActive()) === true;
  }

  /** 卡片一键切换：返回操作后的期望连接状态。 */
  static async toggle(context: common.UIAbilityContext): Promise<boolean> {
    if (await VpnControlService.isConnected()) {
      await VpnControlService.stop(context);
      return false;
    }
    // 卡片 call 事件是在后台拉起 UIAbility，连接流程要跨越数个异步步骤。
    // force=true：这条路径本来就在后台，必须申请长时任务避免流程中途被系统回收；
    // 断开方向不申请，避免与 stop 冲突。
    await backgroundKeeper.start(context, true);
    await VpnControlService.start(context);
    return true;
  }

  static async start(context: common.UIAbilityContext, automatic: boolean = false): Promise<void> {
    // 释放预热内核与连接不能交叉：先等释放结束（有界），再占用连接门。
    await VpnControlService.awaitReleaseIdle();
    if (!connectGate.beginConnect()) {
      throw new Error('VPN 正在切换，请稍候');
    }
    const client = ClashClient.getInstance();
    // 连接耗时拆解：每一步都打一条 [timing]，真机 hilog 里能直接看出瓶颈。
    const t0 = Date.now();
    const lap = (label: string): void => {
      hilog.info(0x0000, TAG, '[timing] %{public}s +%{public}dms', label, Date.now() - t0);
    };
    try {
      const store: ProfileStoreData = await new ProfileRepository(context).list();
      if (store.current.length === 0) {
        throw new Error('请先导入并选择一个配置');
      }
      lap('list');
      const session = new VpnSessionStore(context);
      if (automatic) {
        // A foreground probe may race with a manual disconnect. The shared
        // gate is held here; never restore a user intent that was withdrawn.
        const intent = await session.read();
        if (!intent.desired || intent.profileId !== store.current) {
          return;
        }
      }
      await session.write({ desired: true, profileId: store.current });
      lap('session');
      cancelCoreRelease();
      // 首页预热可能正在跑：等它结束再判断，避免两路同时拉扩展/加载配置。
      await awaitWarmUp();
      lap('warmup');
      if (client.getState() !== ClashClientState.Connected) {
        let extensionTimely: boolean = true;
        try {
          extensionTimely = await runVpnStepBeforeDeadline(
            () => vpnExtension.startVpnExtensionAbility(VpnControlService.vpnWant(context, true)),
            VPN_CONSENT_DEADLINE_MS);
        } catch (startError) {
          // 扩展可能还在「断开后保留窗口」里活着，重复拉起会报错；连 Socket 会告诉我们真实状态。
          hilog.warn(0x0000, TAG, '拉起 VPN 扩展返回异常（可能是保留窗口内重复拉起）: %{public}s',
            (startError as Error).message);
        }
        if (!extensionTimely) {
          // 截止时间只约束「等待」本身：用户晚一点授权时，系统仍可能把扩展拉起来。
          // 再观察一个宽限期，网卡已建立就继续完成连接；不能在这里放弃并把合法
          // 启动的扩展当成失败清掉（那才是超时清理误杀正常连接）。
          const lateActive: boolean = await waitForNetworkEvidence(
            () => isOwnVpnActive(), VPN_LATE_CONSENT_GRACE_MS, 200);
          if (!lateActive) {
            throw new Error('系统 VPN 授权未响应，请重试');
          }
          hilog.warn(0x0000, TAG, '授权结果晚于截止时间，但 VPN 网卡已建立，继续完成连接');
        }
        lap('extStart');
        await VpnControlService.connectCore(client, context);
        lap('coreConnect');
      }
      const runtimeSettings: RuntimeCoreSettings = await loadRuntimeSettings(context);
      // 第二个参数 true：告诉扩展「不要再自己重载，我下面按需 Load」，
      // 否则预热过的内核会在这里白重载一次配置。
      await client.request(RpcMethod.SetOptionState, [JSON.stringify(runtimeSettings), true]);
      lap('setOption');
      const canSkipLoad = await isProfileLoaded(client, store.current) &&
        await VpnControlService.isOptionsApplied(client, runtimeSettings);
      if (canSkipLoad) {
        lap('loadSkipped');
      } else {
        await client.request(RpcMethod.Load, [store.current], 15000);
        lap('load');
      }
      await client.request(RpcMethod.StartClash, [], 15000);
      lap('startClash');
      // 官方长时任务仅接受 UIAbilityContext；VPN 扩展由系统单独管理。
      await backgroundKeeper.start(context);
      lap('keeper');
      // 系统网卡出现在 getAllNets 里可能比 StartClash 返回晚几十到几百毫秒。
      // 这里等一小段再返回，让首页与桌面卡片在同一时刻读到「已连接」。
      await VpnControlService.settleNetwork(true, '连接');
    } catch (error) {
      await client.disconnect();
      await backgroundKeeper.stop(context);
      try {
        await runVpnStepBeforeDeadline(
          () => vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false)),
          VPN_FAILURE_CLEANUP_MS);
      } catch (stopError) {
        hilog.warn(0x0000, TAG, '启动失败后的清理未完成: %{public}s', (stopError as Error).message);
      }
      if (!automatic) {
        // 手动连接失败时撤销连接意图，避免回到前台后反复自动重连。
        try {
          await new VpnSessionStore(context).write({ desired: false, profileId: '' });
        } catch (sessionError) {
          hilog.warn(0x0000, TAG, '回滚连接意图失败: %{public}s', (sessionError as Error).message);
        }
      }
      // ArkTS 的 throw 只接受 Error 类型，catch 到的值需显式收窄。
      const failure: Error = error as Error;
      throw failure;
    } finally {
      connectGate.finishConnect();
    }
  }

  /**
   * 释放保活/预热的 VPN 扩展进程（App 退到后台、或保活窗口到期时调用）。
   * 已连接、连接流程正在进行、或用户仍想保持连接时都不动它。
   *
   * 注意 isConnected() 把「查询失败(null)」折叠成了 false，这里不能直接用：
   * 一次瞬时的 getAllNets 失败就会把活着的隧道 stopVpnExtensionAbility 掉，
   * 表现为「放着放着 VPN 自己断了」。必须显式判 === false。
   */
  static async releaseWarmCore(context: common.UIAbilityContext, reason: string): Promise<void> {
    cancelCoreRelease();
    if (!connectGate.beginRelease()) {
      // 正在连接，或已有释放流程在跑：连接完成前绝不清理扩展；重复释放直接忽略。
      return;
    }
    let released: boolean = false;
    try {
      const active = await isOwnVpnActive();
      if (active !== false) {
        // true = 隧道还在；null = 系统查询失败，状态未知，一律不动手。
        return;
      }
      if (connectGate.isConnecting()) {
        return;
      }
      const intent = await new VpnSessionStore(context).read();
      if (intent.desired || connectGate.isConnecting()) {
        // 用户意图仍是连接（可能正在自动恢复），不能主动销毁扩展。
        return;
      }
      await vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false));
      released = true;
      hilog.info(0x0000, TAG, '[timing] 释放预热内核（%{public}s）', reason);
    } catch (error) {
      hilog.warn(0x0000, TAG, '释放预热内核失败: %{public}s', (error as Error).message);
    } finally {
      // 只有真正销毁成功才作废预热状态；释放门在这里幂等收尾。
      connectGate.finishRelease();
      if (released) {
        resetWarmUp();
      }
    }
  }

  /** 断开。返回非致命警告，由调用方决定如何提示。 */
  static async stop(context: common.UIAbilityContext): Promise<VpnStopResult> {
    // 首页、桌面卡片和自动恢复可能并发。不能在 StartClash 期间先写入
    // 断开意图或销毁同一个扩展，也不能在尚未断干净时开始下一次连接。
    if (!connectGate.beginRelease()) {
      throw new Error('VPN 正在切换，请稍候');
    }
    try {
      const warnings: string[] = [];
      try {
        await new VpnSessionStore(context).write({ desired: false, profileId: '' });
      } catch (error) {
        throw new Error('保存断开状态失败: ' + (error as Error).message);
      }
      const client = ClashClient.getInstance();
      try {
        if (client.getState() === ClashClientState.Connected) {
          await client.request(RpcMethod.StopClash, [], 10000);
        }
      } catch (error) {
        warnings.push('停止内核失败: ' + (error as Error).message);
      }
      await client.disconnect();
      await backgroundKeeper.stop(context);
      // 断开后系统网卡可能还要几十毫秒才消失；等它消失再回刷，避免卡片/首页
      // 在「已断开」之后又闪回一次「已连接」。
      const confirmed = await VpnControlService.settleNetwork(false, '断开');
      // 断开后不立刻销毁扩展：保留 KEEP_CORE_WARM_MS，期间再连接只剩「连 Socket + 建 TUN」。
      // 到期后自动销毁并作废预热状态（见 scheduleCoreRelease）。
      VpnControlService.scheduleCoreRelease(context);
      return { warnings, confirmed };
    } finally {
      connectGate.finishRelease();
    }
  }

  private static vpnWant(context: common.UIAbilityContext, includeRequestId: boolean): Want {
    if (includeRequestId) {
      return {
        bundleName: context.applicationInfo.name,
        abilityName: 'ClashVpnAbility',
        parameters: { requestId: Date.now() }
      };
    }
    return {
      bundleName: context.applicationInfo.name,
      abilityName: 'ClashVpnAbility'
    };
  }

  /**
   * 内核里应用的运行参数是否已经和本次要用的参数一致。
   * mode / mixed-port / 国内直连只在 Load 时合并进配置，参数变了就必须重载。
   */
  private static async isOptionsApplied(client: ClashClient,
    settings: RuntimeCoreSettings): Promise<boolean> {
    try {
      const raw = await client.request(RpcMethod.QueryTunnelState, [], 5000);
      const state = JSON.parse(raw) as TunnelStateResponse;
      return state.optionsSig === optionsSignature(settings);
    } catch (error) {
      return false;
    }
  }

  /** 释放流程进行中时先等待，避免与销毁中的扩展交叉。 */
  private static async awaitReleaseIdle(): Promise<void> {
    const deadline: number = Date.now() + RELEASE_HANDOVER_TIMEOUT_MS;
    while (connectGate.isReleasing() && Date.now() < deadline) {
      await sleep(50);
    }
  }

  /**
   * 操作结束后短暂等待系统 VPN 网卡与期望状态一致。
   * 只用于让首页和卡片读到同一状态；超时不判失败，交由下一次刷新校正。
   */
  private static async settleNetwork(expectActive: boolean, phase: string): Promise<boolean> {
    const matched: boolean = await waitForNetworkEvidence(async (): Promise<boolean | null> => {
      const active: boolean | null = await isOwnVpnActive();
      return active === null ? null : active === expectActive;
    }, NETWORK_SETTLE_TIMEOUT_MS, 150);
    if (!matched) {
      hilog.warn(0x0000, TAG, '%{public}s后 %{public}dms 内系统网卡未对齐，交由下一次刷新校正',
        phase, NETWORK_SETTLE_TIMEOUT_MS);
    }
    return matched;
  }

  /** 到期后销毁保活的内核扩展进程，释放内存并作废预热状态。 */
  private static scheduleCoreRelease(context: common.UIAbilityContext): void {
    cancelCoreRelease();
    releaseTimer = setTimeout(() => {
      releaseTimer = -1;
      void VpnControlService.releaseWarmCore(context, '保留窗口到期');
    }, KEEP_CORE_WARM_MS);
  }

  /** VPN 扩展进程刚拉起时 LocalSocket 服务端可能尚未就绪，短轮询重试。 */
  private static async connectCore(client: ClashClient, context: common.UIAbilityContext): Promise<void> {
    let lastMessage = 'VPN 服务尚未就绪';
    for (let attempt = 0; attempt < CORE_CONNECT_RETRY; attempt++) {
      try {
        await client.connect(context);
        return;
      } catch (error) {
        lastMessage = (error as Error).message;
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, CORE_CONNECT_DELAY_MS));
      }
    }
    throw new Error(lastMessage);
  }
}
