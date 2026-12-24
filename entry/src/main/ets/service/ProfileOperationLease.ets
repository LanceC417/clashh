// UI 进程共享配置操作租约。非等待获取避免 profileQueue -> lease 与 lease -> profileQueue 的死锁。
let holder: number = 0;
let nextToken: number = 0;
// 仅允许内核预热、列表预览和自动检查向一次连接请求交接。手动切换、恢复等仍立即互斥。
let passiveHolder: boolean = false;
let pendingConnection: (() => void) | null = null;

export function tryAcquireProfileLease(passive: boolean = false): number {
  if (holder !== 0) return 0;
  nextToken = nextToken >= Number.MAX_SAFE_INTEGER ? 1 : nextToken + 1;
  holder = nextToken;
  passiveHolder = passive;
  return holder;
}

export function ownsProfileLease(token: number): boolean {
  return token !== 0 && holder === token;
}

export function releaseProfileLease(token: number): void {
  // 只允许持有者释放，过期/重复释放不能打断新操作。
  if (!ownsProfileLease(token)) return;
  holder = 0;
  passiveHolder = false;
  const wake = pendingConnection;
  if (wake !== null) {
    // 同步把新令牌交给连接，避免下一次列表刷新或另一项自动检查插队。
    pendingConnection = null;
    wake();
  }
}

/** 仅在连接门内、仓库队列外等待。超时撤销等待者，不强制释放任何进行中的写入。 */
export function acquireConnectionLease(timeoutMs: number = 12000): Promise<number> {
  if (holder === 0) return Promise.resolve(tryAcquireProfileLease());
  if (!passiveHolder || pendingConnection !== null) return Promise.resolve(0);
  return new Promise<number>((resolve) => {
    const deadline = Date.now() + timeoutMs;
    const accept = (): void => {
      clearTimeout(timer);
      // 设备休眠可能延迟计时器，过期请求不应在唤醒后再启动。
      resolve(Date.now() < deadline ? tryAcquireProfileLease() : 0);
    };
    const timer = setTimeout(() => {
      if (pendingConnection === accept) {
        pendingConnection = null;
        resolve(0);
      }
    }, timeoutMs);
    pendingConnection = accept;
  });
}

// 仅供代理列表预览读取：不在仓库队列或持有租约的路径里调用。
// 冷启动预热、后台释放与配置更新是合法的短暂占用，不应立即展示加载失败。
export async function waitForPreviewReadLease(isCurrent: () => boolean,
  pause: (ms: number) => Promise<void> = (ms: number): Promise<void> =>
    new Promise<void>((resolve: () => void) => setTimeout(resolve, ms)),
  maxAttempts: number = 100): Promise<number> {
  for (let i = 0; i < maxAttempts && isCurrent(); i++) {
    const token = tryAcquireProfileLease(true);
    if (token !== 0) return token;
    if (i + 1 < maxAttempts) await pause(150);
  }
  return 0;
}

// A delay run may outlive the 20-second offline warm-core window. Unlike the
// exclusive profile mutation lease, a probe-use guard does not block connecting
// or switching profiles; it only prevents idle cleanup from destroying the core.
let delayProbeUsers: number = 0;

export function beginDelayProbeUse(): void { delayProbeUsers++; }
export function endDelayProbeUse(): void { delayProbeUsers = Math.max(0, delayProbeUsers - 1); }
export function hasActiveDelayProbes(): boolean { return delayProbeUsers > 0; }
