// DesktopLocalHost：在桌面 UI 进程内托管真实内核 RPC 服务，仅处理配置加载、预览、诊断与显式本机代理。
// 所有请求仍走 ClashClient → LocalSocket → ClashVpnServiceImpl → Go NAPI。不会申请 VPN 权限，也不会调用 TUN 启动接口。
import { common } from '@kit.AbilityKit';
import { ClashClient, ClashClientState, SocketProxyService } from 'proxy_core';
import { ClashVpnServiceImpl } from '../entryability/ClashVpnAbility';
import { isOwnVpnActive } from '../service/VpnNetworkStatus';

let localRpcHost: SocketProxyService | null = null;
let localHostReady: boolean = false;
// 所有宿主启停排在同一条已处理失败的尾队列上；负责关闭/释放的流程绝不与重建交叉。
let hostTail: Promise<void> = Promise.resolve();
let pendingConnect: Promise<void> | null = null;
// 一旦开始交接给 TUN，就禁止其它页面通过预览连接器在 UI 进程重新起宿主；只有确认扩展已清理后才能解除。
let localHostSuspended: boolean = false;

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => { setTimeout(resolve, ms); });
}

// 系统/套接字拒绝值不保证是 Error；清理或重试日志不能再次抛错并中断原始流程。
function localHostErrorMessage(error: Object | null | undefined, fallback: string): string {
  try {
    const message: string = (error as Error).message;
    return typeof message === 'string' && message.length > 0 ? message : fallback;
  } catch (_) {
    return fallback;
  }
}

function enqueueHostOperation(operation: () => Promise<void>): Promise<void> {
  const result: Promise<void> = hostTail.then(operation);
  // 失败只交给本次调用者，后续释放仍可重试；不能留下未处理的拒绝。
  hostTail = result.then((): void => {}, (): void => {});
  return result;
}

/** 仅当 UI 进程内 RPC 宿主尚未就绪时创建；失败清理不吞掉启动错误，清理失败时保留对象供释放重试。 */
async function ensureLocalRpcHost(context: common.UIAbilityContext): Promise<void> {
  if (localRpcHost !== null && localHostReady) return;
  if (localRpcHost !== null) {
    const stale: SocketProxyService = localRpcHost;
    await stale.destroy();
    if (localRpcHost === stale) { localRpcHost = null; localHostReady = false; }
  }
  const service = new ClashVpnServiceImpl(context);
  const host = new SocketProxyService(context, service);
  localRpcHost = host;
  try {
    await host.startService();
    localHostReady = true;
  } catch (error) {
    try {
      await host.destroy();
      if (localRpcHost === host) { localRpcHost = null; localHostReady = false; }
    } catch (cleanupError) {
      console.warn('[DesktopLocalHost] 启动失败后释放 RPC 宿主失败: ' + localHostErrorMessage(cleanupError, 'unknown'));
    }
    throw error as Error;
  }
}

/** 查询失败或超时不是「无 VPN」证据；不在未知状态下绑定第二个同名 RPC 宿主。 */
async function readOwnVpnState(): Promise<boolean | null> {
  let timer = -1;
  try {
    return await Promise.race([
      isOwnVpnActive().catch((): null => null),
      new Promise<null>((resolve: (value: null) => void): void => { timer = setTimeout((): void => { resolve(null); }, 2500); })
    ]);
  } finally { if (timer !== -1) clearTimeout(timer); }
}

/** CoreSession 的桌面预览连接器：拉起/复用自托管 RPC，并等待真实 LocalSocket 可连接。 */
export function connectDesktopLocalCore(client: ClashClient, context: common.UIAbilityContext): Promise<void> {
  if (localHostSuspended) return Promise.reject(new Error('DESKTOP_LOCAL_HOST_SUSPENDED'));
  if (client.getState() === ClashClientState.Connected) return Promise.resolve();
  if (pendingConnect !== null) return pendingConnect;
  const task: Promise<void> = enqueueHostOperation(async (): Promise<void> => {
    if (localHostSuspended) throw new Error('DESKTOP_LOCAL_HOST_SUSPENDED');
    if (client.getState() === ClashClientState.Connected) return;
    const ownVpnActive = await readOwnVpnState();
    if (localHostSuspended) throw new Error('DESKTOP_LOCAL_HOST_SUSPENDED');
    if (ownVpnActive === null) throw new Error('DESKTOP_VPN_STATE_UNKNOWN');
    if (ownVpnActive) {
      // UI 进程重建后内存标记已丢失，但系统 VPN/扩展可能仍在。只重连已有扩展，绝不启动第二个宿主。
      if (localRpcHost !== null) throw new Error('DESKTOP_VPN_HOST_CONFLICT');
      localHostSuspended = true;
      try { await client.connect(context); } catch (_) { throw new Error('DESKTOP_TUN_REATTACH_FAILED'); }
      return;
    }
    await ensureLocalRpcHost(context);
    if (localHostSuspended) throw new Error('DESKTOP_LOCAL_HOST_SUSPENDED');
    let lastMessage = 'local_rpc_not_ready';
    for (let attempt = 0; attempt < 60; attempt++) {
      if (localHostSuspended) throw new Error('DESKTOP_LOCAL_HOST_SUSPENDED');
      try {
        await client.connect(context);
        // 排队期间可能已开始 TUN 交接；即使底层 RPC 刚好连上，也不能把预览当作就绪。
        if (localHostSuspended) throw new Error('DESKTOP_LOCAL_HOST_SUSPENDED');
        return;
      } catch (error) {
        // 交接开始后不能用普通重试掩盖封闭错误，更不能在 TUN 启动后重新连接。
        if (localHostSuspended) throw new Error('DESKTOP_LOCAL_HOST_SUSPENDED');
        lastMessage = localHostErrorMessage(error, lastMessage);
        await sleep(50);
      }
    }
    throw new Error(lastMessage);
  });
  pendingConnect = task;
  task.then((): void => {
    if (pendingConnect === task) pendingConnect = null;
  }, (): void => {
    if (pendingConnect === task) pendingConnect = null;
  });
  return task;
}

/**
 * UI 进程重启后接回仍在运行的 VPN 扩展。仅在系统确认本应用 VPN 在运行时连接已有扩展，绝不启动 UI 宿主；
 * 未接上时不改变封闭状态，调用方可稍后重试。stillWanted 在排队与查询之后复核，避免与用户新发起的连接交叉。
 */
export async function reattachRunningTun(client: ClashClient, context: common.UIAbilityContext,
  stillWanted: () => boolean): Promise<boolean> {
  let attached: boolean = false;
  await enqueueHostOperation(async (): Promise<void> => {
    if (localRpcHost !== null || !stillWanted()) return;
    if (await readOwnVpnState() !== true || !stillWanted()) return;
    try {
      await client.connect(context);
    } catch (error) {
      console.warn('[DesktopLocalHost] 接回运行中的 VPN 失败，稍后重试: ' + localHostErrorMessage(error, 'unknown'));
      return;
    }
    localHostSuspended = true;
    attached = true;
  });
  return attached;
}

/** 释放 UI 侧 RPC 连接。宿主保留，后续预览、校验和再次连接可复用同一个真实内核。 */
export function detachDesktopLocalCoreClient(): void {
  void ClashClient.getInstance().disconnect();
}

/**
 * 切换 TUN 前调用：先同步封闭本进程的预览入口，再排队等旧连接/宿主全部释放。
 * destroy 只有在本进程 RPC server 确认关闭并释放绑定后才成功；失败时保留宿主并拒绝，调用方不得继续启动扩展。
 */
export function releaseDesktopLocalHostForTun(): Promise<void> {
  localHostSuspended = true;
  return enqueueHostOperation(async (): Promise<void> => {
    await ClashClient.getInstance().disconnect();
    const host: SocketProxyService | null = localRpcHost;
    if (host === null) {
      localHostReady = false;
      return;
    }
    await host.destroy();
    if (localRpcHost === host) {
      localRpcHost = null;
      localHostReady = false;
    }
  });
}

/** 只有旧 UI 宿主确实释放后才解除封闭；返回 false 表示释放尚未确认，不能重建本地宿主。 */
export function resumeDesktopLocalHostAfterTun(): boolean {
  if (localRpcHost !== null) return false;
  localHostSuspended = false;
  return true;
}

export function isDesktopLocalHostSuspended(): boolean {
  return localHostSuspended;
}

export function isDesktopLocalHostStarted(): boolean {
  return localRpcHost !== null && localHostReady;
}
