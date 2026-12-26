import { common, Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { ClashClient, ClashClientState, I18n, RpcMethod } from 'proxy_core';
import { loadRuntimeSettings } from './RuntimeSettings';
import { isProfileRestoreInProgress } from './BackupRestoreGate';
import { tryAcquireProfileLease, releaseProfileLease, ownsProfileLease } from './ProfileOperationLease';

/** QueryTunnelState 的响应结构，与 ClashVpnAbility 保持一致。 */
interface TunnelState {
  running: boolean;
  profileId?: string;
  optionsSig?: string;
}

/**
 * 确保 UI 能访问 mihomo 内核。
 * 这里只启动 VPN 扩展进程并加载配置，不调用 StartClash，因此不会创建 TUN。
 *
 * 内核已经应用过同一份配置时默认跳过 Load：运行中重载会独占内核锁，
 * 期间所有 RPC 都会排队，代理页切进来就会等到超时（"请求超时: Load"）。
 * 配置内容变了（切换/更新订阅）时由调用方传 forceReload。
 */
export async function ensureCoreProfile(context: common.UIAbilityContext, profileUid: string,
  forceReload: boolean = false, validatingRescue: boolean = false, leaseToken: number = 0): Promise<ClashClient> {
  // 恢复仅在持有恢复租约时验证预览内核；普通预览也与真实连接及更新互斥。
  if (isProfileRestoreInProgress() !== validatingRescue) {
    throw new Error(I18n.t('backup_requires_offline'));
  }
  const ownedHere = !validatingRescue && leaseToken === 0 ? tryAcquireProfileLease() : 0;
  const token = leaseToken !== 0 ? leaseToken : ownedHere;
  if (!validatingRescue && !ownsProfileLease(token)) {
    throw new Error(I18n.t('subscription_operation_busy'));
  }
  try {
    if (profileUid.length === 0) throw new Error(I18n.t('vpn_need_profile'));
    const client = ClashClient.getInstance();
    await ensurePreviewConnected(client, context);
    if (isProfileRestoreInProgress() !== validatingRescue ||
      (!validatingRescue && !ownsProfileLease(token))) {
      throw new Error(I18n.t('subscription_operation_busy'));
    }
    if (!forceReload && await isProfileLoaded(client, profileUid)) return client;
    await client.request(RpcMethod.Load, [profileUid], 30000);
    return client;
  } finally {
    if (ownedHere !== 0) releaseProfileLease(ownedHere);
  }
}

/** 查询内核当前已应用的配置。查询失败时按“未加载”处理，让调用方照常 Load。 */
export async function isProfileLoaded(client: ClashClient, profileUid: string): Promise<boolean> {
  try {
    const raw = await client.request(RpcMethod.QueryTunnelState, [], 5000);
    const state = JSON.parse(raw) as TunnelState;
    return state.profileId === profileUid;
  } catch (error) {
    console.warn('[CoreSession] 查询内核状态失败，按未加载处理: ' + (error as Error).message);
    return false;
  }
}

async function connectCore(client: ClashClient, context: common.UIAbilityContext, deadline: number): Promise<void> {
  let lastMessage = I18n.t('core_service_not_ready');
  for (let attempt = 0; attempt < 40 && Date.now() < deadline; attempt++) {
    try {
      await client.connect(context);
      return;
    } catch (error) {
      lastMessage = (error as Error).message;
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        break;
      }
      // 扩展进程冷启动通常 200~400ms：前几次间隔短一点，早连上就少等一截。
      const waitMs = Math.min(attempt < 8 ? 50 : 150, remaining);
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, waitMs));
    }
  }
  throw new Error(lastMessage);
}

// 首页预热与代理页刷新共用启动请求。系统许可可持续等待，但 UI 等待必须有上界。
const PREVIEW_START_TIMEOUT_MS = 10000;
let previewStart: Promise<void> | null = null;
let previewEpoch: number = 0;

async function startPreview(client: ClashClient, context: common.UIAbilityContext,
  deadline: number, epoch: number): Promise<void> {
  try {
    const want: Want = {
      bundleName: context.applicationInfo.name,
      abilityName: 'ClashVpnAbility',
      parameters: { requestId: Date.now(), previewOnly: true }
    };
    await vpnExtension.startVpnExtensionAbility(want);
    if (epoch !== previewEpoch || Date.now() >= deadline) {
      throw new Error(I18n.t('core_preview_timeout'));
    }
    await connectCore(client, context, deadline);
  } catch (error) {
    throw error as Error;
  } finally {
    if (epoch === previewEpoch) {
      previewStart = null;
    }
  }
}

async function ensurePreviewConnected(client: ClashClient, context: common.UIAbilityContext): Promise<void> {
  if (client.getState() === ClashClientState.Connected) {
    return;
  }
  let epoch = previewEpoch;
  let pending = previewStart;
  if (pending === null) {
    epoch = ++previewEpoch;
    pending = startPreview(client, context, Date.now() + PREVIEW_START_TIMEOUT_MS, epoch);
    previewStart = pending;
  }
  let timer = -1;
  try {
    await Promise.race([
      pending,
      new Promise<void>((_resolve, reject) => {
        timer = setTimeout(() => {
          if (epoch === previewEpoch) {
            ++previewEpoch;
            previewStart = null;
          }
          reject(new Error(I18n.t('core_preview_timeout')));
        }, PREVIEW_START_TIMEOUT_MS);
      })
    ]);
  } finally {
    if (timer !== -1) {
      clearTimeout(timer);
    }
  }
}

/**
 * 首页预热：在用户还没点「连接」之前，先把 VPN 扩展进程拉起来、连上 Socket、
 * 并把当前配置 + 运行参数应用好。之后点连接只剩 StartClash（建 TUN），
 * 实测总耗时从 ~1.7s 降到 ~0.3s。
 *
 * 只做 Load 不调 StartClash，因此不会创建 TUN、不会弹 VPN 授权框，
 * 与代理页进入时的预热是同一条路径。
 */
let warmUpPromise: Promise<void> | null = null;

/** 等待正在进行的预热结束（没有预热或已结束时立即返回）。 */
export function awaitWarmUp(): Promise<void> {
  return warmUpPromise ?? Promise.resolve();
}

/** 断开连接后重置预热状态，让回到前台时能重新预热一次（否则本次进程内只有首次预热生效）。 */
export function resetWarmUp(): void {
  warmUpPromise = null;
}

export function warmUpCore(context: common.UIAbilityContext, profileUid: string): void {
  if (isProfileRestoreInProgress() || warmUpPromise !== null || profileUid.length === 0) {
    return;
  }
  const token = tryAcquireProfileLease(true);
  if (token === 0) return;
  warmUpPromise = (async (): Promise<void> => {
    try {
      const client = ClashClient.getInstance();
      await ensurePreviewConnected(client, context);
      const settings = await loadRuntimeSettings(context);
      // 预热阶段就带上运行参数，连接时参数没变才能跳过 Load。
      await client.request(RpcMethod.SetOptionState, [JSON.stringify(settings), true], 5000);
      if (!(await isProfileLoaded(client, profileUid))) {
        await client.request(RpcMethod.Load, [profileUid], 30000);
      }
    } catch (error) {
      // 预热失败不影响后续连接：连接流程发现未连上会自己重来一次。
      console.warn('[CoreSession] 内核预热失败: ' + (error as Error).message);
    } finally {
      releaseProfileLease(token);
    }
  })();
}
