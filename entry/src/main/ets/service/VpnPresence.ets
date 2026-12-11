// VpnPresence：连接状态归并的纯逻辑层（无 ArkUI / Kit 依赖，便于本地单测）。
//
// 1) VpnPresence：把「系统 VPN 网卡」与「内核 RPC 状态」两路证据归并成连接态。
//    只把可用证据用于连接状态判断；一次采样失败不等于断流。
// 2) resolveCardVpnFlags：桌面卡片的状态归并。系统查询失败（null）是「未知」，
//    必须落到 checking（界面显示「状态核对中」），不能冒充已连接或已断开。
// 3) VpnConnectGate：连接 / 释放互斥门。释放流程不得打断正在进行的连接；
//    重复释放、重复连接都直接忽略，保证超时清理是幂等的。
// 4) waitForNetworkEvidence：等待网络证据。用于授权截止后的宽限期（晚到的授权
//    仍可能把扩展拉起来）以及连接/断开后的系统网卡对齐。

export interface CardVpnFlags {
  connected: boolean;
  /** 用户意图连接，但系统 VPN 网卡已不在（可操作态）。 */
  dropped: boolean;
  /** 证据未知 / 正在核对：界面显示「状态核对中」，不得显示成已连接或已断开。 */
  checking: boolean;
}

/** 只把可用证据用于连接状态判断；一次采样失败不等于断流。 */
export class VpnPresence {
  private active: boolean = false;
  private lossSamples: number = 0;
  private unknownSamples: number = 0;

  /** 连续两次两路证据都未知时为 true：界面可显示「状态核对中」。 */
  isChecking(): boolean {
    return this.unknownSamples >= 2;
  }

  update(system: boolean | null, core: boolean | null): boolean {
    this.unknownSamples = system === null && core === null ? this.unknownSamples + 1 : 0;
    if ((system === true && core !== false) || (system === null && core === true)) {
      this.lossSamples = 0;
      this.active = true;
    } else if (system === false && core === false) {
      this.lossSamples = 0;
      this.active = false;
    } else if (system === false || core === false) {
      this.lossSamples++;
      if (this.lossSamples >= 2) {
        this.active = false;
      }
    } else {
      this.lossSamples = 0;
    }
    return this.active;
  }
}

/**
 * 桌面卡片状态归并（纯函数，卡片、恢复流程和单测共用同一套语义）。
 * systemActive 为 null 表示系统查询失败：只显示「核对中」，不翻成任一确定态。
 */
export function resolveCardVpnFlags(systemActive: boolean | null, desired: boolean): CardVpnFlags {
  if (systemActive === null) {
    return { connected: false, dropped: false, checking: true };
  }
  if (systemActive) {
    return { connected: true, dropped: false, checking: false };
  }
  return { connected: false, dropped: desired, checking: false };
}

/** 连接 / 释放互斥门：同一时刻只允许一个连接流程或一个释放流程。 */
export class VpnConnectGate {
  private connecting: boolean = false;
  private releasing: boolean = false;

  /** 占用连接门；正在连接或正在释放时返回 false。 */
  beginConnect(): boolean {
    if (this.connecting || this.releasing) {
      return false;
    }
    this.connecting = true;
    return true;
  }

  finishConnect(): void {
    this.connecting = false;
  }

  isConnecting(): boolean {
    return this.connecting;
  }

  /** 占用释放门；正在连接或已有释放流程时返回 false（重复释放是幂等的）。 */
  beginRelease(): boolean {
    if (this.connecting || this.releasing) {
      return false;
    }
    this.releasing = true;
    return true;
  }

  finishRelease(): void {
    this.releasing = false;
  }

  isReleasing(): boolean {
    return this.releasing;
  }
}

export type NetworkProbe = () => Promise<boolean | null>;

/** 系统网络查询偶尔悬挂，不能使整个授权／释放等待失去上界。 */
async function probeUntilDeadline(probe: NetworkProbe, remainingMs: number): Promise<boolean | null> {
  let timer: number = -1;
  try {
    return await Promise.race([
      probe(),
      new Promise<boolean | null>((resolve: (value: boolean | null) => void) => {
        timer = setTimeout(() => resolve(null), Math.max(0, remainingMs));
      })
    ]);
  } catch (_) {
    return null;
  } finally {
    if (timer >= 0) {
      clearTimeout(timer);
    }
  }
}

/**
 * 轮询 probe 直到返回 true；超时返回 false。
 * probe 返回 null（未知）或抛错都视为「暂不可用」，继续等到截止时间。
 */
export async function waitForNetworkEvidence(
  probe: NetworkProbe, timeoutMs: number, intervalMs: number
): Promise<boolean> {
  const deadline: number = Date.now() + Math.max(0, timeoutMs);
  const interval: number = Math.min(500, Math.max(20, intervalMs));
  while (true) {
    const evidence: boolean | null = await probeUntilDeadline(probe, deadline - Date.now());
    if (evidence === true) {
      return true;
    }
    if (Date.now() >= deadline) {
      return false;
    }
    const remaining = Math.max(0, deadline - Date.now());
    await new Promise<void>((resolve: () => void) => { setTimeout(resolve, Math.min(remaining, interval)); });
  }
}
