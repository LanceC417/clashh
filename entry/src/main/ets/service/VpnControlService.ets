// VpnControlService：首页按钮与桌面卡片共用的 VPN 连接控制
//
// 不持有任何 UI 状态，也不直接刷新界面；调用方负责 toast 与界面/卡片回刷。
// 卡片通过 call 事件在后台拉起 EntryAbility 后，走的也是这一套 start/stop。

import { common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ClashClient, ClashClientState, I18n, RpcMethod } from 'proxy_core';
import { ProfileRepository, ProfileStoreData } from './ProfileRepository';
import { loadRuntimeSettings, RuntimeCoreSettings } from './RuntimeSettings';
import { backgroundKeeper } from './BackgroundKeeper';
import { VpnSessionStore } from './VpnSessionStore';
import { runVpnStepBeforeDeadline } from './VpnStepDeadline';
import { isOwnVpnActive } from './VpnNetworkStatus';
import { resetWarmUp } from './CoreSession';
import { VpnConnectGate, waitForNetworkEvidence } from './VpnPresence';
import { isProfileRestoreInProgress } from './BackupRestoreGate';
import { acquireConnectionLease, tryAcquireProfileLease, releaseProfileLease, hasActiveDelayProbes } from './ProfileOperationLease';

const TAG = 'VpnControlService';
const VPN_CONSENT_DEADLINE_MS = 30000;
const VPN_FAILURE_CLEANUP_MS = 3000;
const CORE_CONNECT_RETRY = 8;
const CORE_CONNECT_DELAY_MS = 150;
// 系统/扩展的拒绝值可能为空。错误处理只读取真实非空 message；空值/读取异常用兜底，防止清理与连接意图回滚被二次异常中断。
function safeErrorMessage(error: Object | null | undefined, fallback: string): string {
  try {
    const message: string = (error as Error).message;
    return typeof message === 'string' && message.length > 0 ? message : fallback;
  } catch (_) {
    return fallback;
  }
}
/**
 * 断开后保留内核扩展进程的时长。
 * 断开后立刻销毁扩展的话，用户在同一个会话里再点连接又要冷启动 ~1.6s（Go 侧重新解析+应用配置）；
 * 保留已应答的控制通道。再次连接仍校验并加载当前配置，再建 TUN。
 * 到期后自动销毁扩展释放内存（连接态内核进程 RSS ≈150MB）。
 */
const KEEP_CORE_WARM_MS = 20000;
/** 授权截止后仍可观察到的晚到结果：足够覆盖用户在系统弹窗上多停留一会儿再点「允许」。 */
const VPN_LATE_CONSENT_GRACE_MS = 5000;
/** 连接/断开结束后等待系统网卡与界面、卡片对齐的窗口。 */
const NETWORK_SETTLE_TIMEOUT_MS = 3000;
/** 释放流程与连接流程的交接窗口；释放结束前不启动新的连接。 */
const RELEASE_HANDOVER_TIMEOUT_MS = 2000;
/** 断开流程单步超时；任一步超时都视为停止失败并进入强制销毁。 */
const STOP_STEP_TIMEOUT_MS = 5000;
const FORCE_STOP_TIMEOUT_MS = 5000;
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
  /** 是否走了“销毁扩展”的强制断开路径。 */
  forced: boolean;
}

export class VpnControlService {
/** 供 VpnRecovery 判断：用户手动连接/卡片切换正在进行时不要并发触发自动恢复。 */
  static isConnecting(): boolean {
    return connectGate.isConnecting();
  }

  static observationToken(): number {
    return connectGate.observationToken();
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
    if (isProfileRestoreInProgress()) {
      throw new Error(I18n.t('backup_requires_offline'));
    }
    await VpnControlService.start(context, false, true);
    return true;
  }

  /**
   * onSessionCommitted 仅用于需要精确回滚边界的宿主（桌面代码）：它在本流程真正写入连接意图后同步触发，
   * 早于扩展启动、配置修改及任何网卡操作。此前抛错不归调用方回滚；此后的失败由调用方决定是否再次确认 stop。
   */
  static async start(context: common.UIAbilityContext, automatic: boolean = false, fromCard: boolean = false,
    onSessionCommitted?: () => void): Promise<void> {
    // 释放预热内核与连接不能交叉：先等释放结束（有界），再占用连接门。
    await VpnControlService.awaitReleaseIdle();
    // 与备份恢复写入门互斥，检查和占用连接门之间不 await。
    if (isProfileRestoreInProgress()) {
      throw new Error(I18n.t('backup_requires_offline'));
    }
    const client = ClashClient.getInstance();
    if (!connectGate.beginConnect()) {
      throw new Error(I18n.t('vpn_busy'));
    }
    let operationToken: number = 0;
    // 连接耗时拆解：每一步都打一条 [timing]，真机 hilog 里能直接看出瓶颈。
    const t0 = Date.now();
    const lap = (label: string): void => {
      hilog.info(0x0000, TAG, '[timing] %{public}s +%{public}dms', label, Date.now() - t0);
    };
    try {
      // 回前台时，预览、预热或自动检查可能已开始。只在仓库队列外等交接，再读最新快照。
      operationToken = await acquireConnectionLease();
      if (operationToken === 0) {
        lap('profileBusy');
        throw new Error(I18n.t('subscription_operation_busy'));
      }
      lap('profileReady');
      const presentation = await new ProfileRepository(context).listForPresentation();
      const store: ProfileStoreData = presentation.store;
      // 不将未确认的订阅正文用于真实 VPN 连接（包括桌面卡片和自动恢复）。
      if (presentation.rescueUids.includes(store.current)) {
        throw new Error(I18n.t('subscription_rescue_required'));
      }
      if (store.current.length === 0) {
        throw new Error(I18n.t('vpn_need_profile'));
      }
      lap('list');
      const session = new VpnSessionStore(context);
      if (automatic) {
        // A foreground probe may race with a manual disconnect. The shared
        // gate is held here; never restore a user intent that was withdrawn.
        const intent = await session.read();
        // 等待配置交接期间，网卡可能已恢复。未知态同样不重建隧道。
        if (!intent.desired || intent.profileId !== store.current || await isOwnVpnActive() !== false) {
          return;
        }
      }
      if (fromCard) await backgroundKeeper.start(context, true);
      await session.write({ desired: true, profileId: store.current });
      if (onSessionCommitted !== undefined) onSessionCommitted();
      lap('session');
      cancelCoreRelease();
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
            safeErrorMessage(startError, 'unknown'));
        }
        if (!extensionTimely) {
          // 截止时间只约束「等待」本身：用户晚一点授权时，系统仍可能把扩展拉起来。
          // 再观察一个宽限期，网卡已建立就继续完成连接；不能在这里放弃并把合法
          // 启动的扩展当成失败清掉（那才是超时清理误杀正常连接）。
          const lateActive: boolean = await waitForNetworkEvidence(
            () => isOwnVpnActive(), VPN_LATE_CONSENT_GRACE_MS, 200);
          if (!lateActive) {
            throw new Error(I18n.t('vpn_consent_timeout'));
          }
          hilog.warn(0x0000, TAG, '授权结果晚于截止时间，但 VPN 网卡已建立，继续完成连接');
        }
        lap('extStart');
        await VpnControlService.connectCore(client, context);
        lap('coreConnect');
      }
      const runtimeSettings: RuntimeCoreSettings = await loadRuntimeSettings(context);
      // 第二个参数 true：让扩展不在设置变化时重复重载，随后在租约内明确 Load。
      await client.request(RpcMethod.SetOptionState, [JSON.stringify(runtimeSettings), true]);
      lap('setOption');
      // UID 不是正文版本。真实启动总是加载租约内的当前正文，不能复用仅按 UID 命中的预览。
      // 大订阅的后台 YAML 解析与规则加载可能超过 15s；与预热/救援路径使用同一上限。
      await client.request(RpcMethod.Load, [store.current], 30000);
      lap('load');
      await client.request(RpcMethod.StartClash, [], 15000);
      lap('startClash');
      // 官方长时任务仅接受 UIAbilityContext；VPN 扩展由系统单独管理。
      await backgroundKeeper.start(context);
      lap('keeper');
      // 系统网卡出现在 getAllNets 里可能比 StartClash 返回晚几十到几百毫秒。
      // 这里等一小段再返回，让首页与桌面卡片在同一时刻读到「已连接」。
      await VpnControlService.settleNetwork(true, '连接');
      lap('settled');
    } catch (error) {
      // 未取得配置租约时没有改运行时、连接意图或网络；不清理另一正在操作的内核。
      if (operationToken === 0) throw error as Error;
      lap('failed');
      // 系统 API 可能以空值拒绝。清理失败不能覆盖原始错误或跳过连接意图回滚。
      try {
        await runVpnStepBeforeDeadline(() => client.disconnect(), VPN_FAILURE_CLEANUP_MS);
      } catch (disconnectError) {
        hilog.warn(0x0000, TAG, '启动失败后断开内核连接异常: %{public}s',
          safeErrorMessage(disconnectError, 'unknown'));
      }
      try {
        await backgroundKeeper.stop(context);
      } catch (keeperError) {
        hilog.warn(0x0000, TAG, '启动失败后停止后台任务异常: %{public}s',
          safeErrorMessage(keeperError, 'unknown'));
      }
      try {
        await runVpnStepBeforeDeadline(
          () => vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false)),
          VPN_FAILURE_CLEANUP_MS);
      } catch (stopError) {
        hilog.warn(0x0000, TAG, '启动失败后的清理未完成: %{public}s', safeErrorMessage(stopError, 'unknown'));
      }
      resetWarmUp();
      // 失败的 StartClash 可能已短暂创建系统网卡；等销毁对齐再让首页结束 loading。
      await VpnControlService.settleNetwork(false, '连接失败清理');
      if (!automatic) {
        // 手动连接失败时撤销连接意图，避免回到前台后反复自动重连。
        try {
          await new VpnSessionStore(context).write({ desired: false, profileId: '' });
        } catch (sessionError) {
          hilog.warn(0x0000, TAG, '回滚连接意图失败: %{public}s', safeErrorMessage(sessionError, 'unknown'));
        }
      }
      // ArkTS 的 throw 只接受 Error 类型，catch 到的值需显式收窄。
      const failure: Error = error as Error;
      throw failure;
    } finally {
      if (operationToken !== 0) releaseProfileLease(operationToken);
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
  static async releaseWarmCore(context: common.UIAbilityContext, reason: string): Promise<boolean> {
    if (hasActiveDelayProbes()) {
      VpnControlService.scheduleCoreRelease(context);
      return false;
    }
    // 更新、预览和救援可能使用内核；释放也持有同一租约，避免交叉销毁。
    const operationToken = tryAcquireProfileLease();
    if (operationToken === 0) {
      VpnControlService.scheduleCoreRelease(context);
      return false;
    }
    cancelCoreRelease();
    if (!connectGate.beginRelease()) {
      releaseProfileLease(operationToken);
      // 正在连接，或已有释放流程在跑：连接完成前绝不清理扩展；重复释放直接忽略。
      return false;
    }
    let released: boolean = false;
    try {
      const active = await isOwnVpnActive();
      if (active !== false) {
        // true = 隧道还在；null = 系统查询失败，状态未知，一律不动手。
        return false;
      }
      if (connectGate.isConnecting()) {
        return false;
      }
      const intent = await new VpnSessionStore(context).read();
      if (intent.desired || connectGate.isConnecting()) {
        // 用户意图仍是连接（可能正在自动恢复），不能主动销毁扩展。
        return false;
      }
      // A run may have begun while the platform/intent reads above were pending.
      if (hasActiveDelayProbes()) {
        VpnControlService.scheduleCoreRelease(context);
        return false;
      }
      // 预热结束时才关闭控制通道，避免短时间内反复重建同一扩展的 LocalSocket。
      // disconnect 同步作废旧连接，平台 close 晚到不应一直挡住下一次连接。
      await runVpnStepBeforeDeadline(() => ClashClient.getInstance().disconnect(), RELEASE_HANDOVER_TIMEOUT_MS);
      try {
        await vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false));
        released = true;
        hilog.info(0x0000, TAG, '[timing] 释放预热内核（%{public}s）', reason);
      } catch (stopError) {
        // 启动失败清理或强制断开可能已经销毁扩展；仅把 SDK 的「指定 ability 不存在」视为已释放。
        if ((stopError as BusinessError).code === 16000001) {
          released = true;
          hilog.info(0x0000, TAG, '释放预热内核时扩展已不存在（%{public}s）', reason);
        } else {
          throw stopError as Error;
        }
      }
    } catch (error) {
      // 系统查询、断连或停止扩展中任何一步未确认，都不能让桌面据此重建本地宿主。
      hilog.warn(0x0000, TAG, '释放预热内核失败: %{public}s', safeErrorMessage(error, 'unknown'));
    } finally {
      // 只有真正销毁成功才作废预热状态；释放门在这里幂等收尾。
      connectGate.finishRelease();
      releaseProfileLease(operationToken);
      if (released) {
        resetWarmUp();
      }
    }
    return released;
  }

  /** 断开。返回非致命警告，由调用方决定如何提示。 */
  static async stop(context: common.UIAbilityContext): Promise<VpnStopResult> {
    // 首页、桌面卡片和自动恢复可能并发。不能在 StartClash 期间先写入
    // 断开意图或销毁同一个扩展，也不能在尚未断干净时开始下一次连接。
    if (!connectGate.beginRelease()) {
      throw new Error(I18n.t('vpn_busy'));
    }
    const t0 = Date.now();
    const stopLap = (label: string): void => {
      hilog.info(0x0000, TAG, '[timing] stop.%{public}s +%{public}dms', label, Date.now() - t0);
    };
    try {
      const warnings: string[] = [];
      // 断开意图写盘失败不能阻断真正的断开动作；持久化是 best-effort。
      await VpnControlService.stopStep(
        new VpnSessionStore(context).write({ desired: false, profileId: '' }),
        STOP_STEP_TIMEOUT_MS, I18n.t('vpn_step_save_state'), warnings);
      stopLap('intent');
      const client = ClashClient.getInstance();
      let stopOk = false;
      if (client.getState() === ClashClientState.Connected) {
        stopOk = await VpnControlService.stopStep(
          client.request(RpcMethod.StopClash, [], STOP_STEP_TIMEOUT_MS)
            .then(() => undefined),
          STOP_STEP_TIMEOUT_MS, I18n.t('vpn_step_stop_core'), warnings);
      }
      stopLap('core');
      const stopFailed = !stopOk;
      // StopClash 已释放 TUN、监听端口和系统 VPN。保留成功应答的 RPC 供短时重连。
      // 失败或系统未确认断开时，下面会连同扩展一起清理。
      await VpnControlService.stopStep(backgroundKeeper.stop(context),
        STOP_STEP_TIMEOUT_MS, I18n.t('vpn_step_stop_keeper'), warnings);
      stopLap('keeper');
      // 断开后系统网卡可能还要几十毫秒才消失；等它消失再回刷，避免卡片/首页
      // 在「已断开」之后又闪回一次「已连接」。
      let confirmed = await VpnControlService.settleNetwork(false, '断开');
      stopLap('settled');
      let forced = false;
      if (stopFailed || !confirmed) {
        // 内核停止失败、超时或系统未确认 teardown 时，直接销毁 VPN 扩展。
        await VpnControlService.stopStep(client.disconnect(),
          STOP_STEP_TIMEOUT_MS, I18n.t('vpn_step_disconnect_rpc'), warnings);
        stopLap('rpc');
        const stopped = await VpnControlService.stopStep(
          vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false)),
          FORCE_STOP_TIMEOUT_MS, I18n.t('vpn_step_force_stop'), warnings);
        if (stopped) {
          resetWarmUp();
          forced = true;
          confirmed = await VpnControlService.settleNetwork(false, '强制断开');
        }
      }
      if (forced) {
        warnings.push(I18n.t('vpn_forced_warning'));
        cancelCoreRelease();
      } else {
        // 正常断开后保留扩展和本地控制通道，期间重连不用重新打开 Socket。
        // 到期后自动销毁并作废预热状态（见 scheduleCoreRelease）。
        VpnControlService.scheduleCoreRelease(context);
      }
      stopLap('done');
      return { warnings, confirmed, forced };
    } catch (error) {
      throw error as Error;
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
  /** 恢复已占用互斥门时，只等待已在进行的释放；超时或连接中拒绝救援验证。 */
  static async waitForProfileRestoreIdle(): Promise<void> {
    await VpnControlService.awaitReleaseIdle();
    if (!isProfileRestoreInProgress() || connectGate.isReleasing() || connectGate.isConnecting()) {
      throw new Error(I18n.t('backup_requires_offline'));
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
  /**
   * 断开流程单步执行：失败或超时都只记 warning 并返回 false，不阻断后续步骤。
   * task 已挂 catch，超时后不会留下未处理的 rejection。
   */
  private static async stopStep(task: Promise<void>, timeoutMs: number, label: string,
    warnings: string[]): Promise<boolean> {
    let timer: number = -1;
    const timeout = new Promise<boolean>((resolve: (value: boolean) => void) => {
      timer = setTimeout(() => {
        warnings.push(I18n.t('vpn_step_timeout', label, timeoutMs));
        resolve(false);
      }, timeoutMs);
    });
    const work = task.then(() => true).catch((error: Error) => {
      warnings.push(I18n.t('vpn_step_failed', label, safeErrorMessage(error, 'unknown')));
      return false;
    });
    const done = await Promise.race([work, timeout]);
    if (timer >= 0) {
      clearTimeout(timer);
    }
    return done;
  }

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
    let lastMessage = I18n.t('vpn_service_not_ready');
    for (let attempt = 0; attempt < CORE_CONNECT_RETRY; attempt++) {
      try {
        await client.connect(context);
        return;
      } catch (error) {
        // 空拒绝值不能覆盖此前真实错误或初始化的本地化兜底。
        lastMessage = safeErrorMessage(error, lastMessage);
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, CORE_CONNECT_DELAY_MS));
      }
    }
    throw new Error(lastMessage);
  }
}
