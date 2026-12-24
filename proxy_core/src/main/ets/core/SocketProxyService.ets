// SocketProxyService：VpnAbility / 桌面 UI 宿主内的本地 RPC 服务端
// 职责：
//   1. 以独占文件租约 + 真实 LocalSocket 探活，串行化跨进程宿主启动，绝不清理/重绑存活监听
//   2. 创建 LocalSocketServer 监听 UI 客户端的连接
//   3. 将 UI 的 RPC 请求转发给 Go 内核（flclash，通过 NAPI 或 Unix socket）
//
// 分帧不在本类做：ClashVpnService 基类统一按 RpcFraming（UTF-8 JSON + 单个 LF）
// 解码半包/粘包并分发 handleFrame；本类只负责连接生命周期与 framing 状态清理。

import { socket } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ClashVpnService } from './ClashVpnService';

const RPC_PROBE_TIMEOUT_MS: number = 800;
const RPC_CONNECTION_REFUSED: number = 2301111;
/** 本进程内也只允许一个宿主实例持有/申请租约，不依赖文件锁在 POSIX 同进程语义下是否互斥。 */
let rpcLeaseOwner: SocketProxyService | null = null;

/**
 * RPC 服务端（运行在 VpnAbility 或桌面 UI 进程）
 * UI 通过 LocalSocket 连接本服务，本服务再调用 Go 内核
 */
export class SocketProxyService {
  /** LocalSocket 服务端 */
  private server: socket.LocalSocketServer;
  /** 客户端连接池 */
  private clientPool: Map<number, socket.LocalSocketConnection> = new Map();
  /** VPN 服务（负责 TUN fd、内核启动与 RPC 分帧处理） */
  private vpnService: ClashVpnService;
  /** 上下文 */
  private context: common.Context;
  /** socket 文件路径 */
  private socketPath: string = '';
  /** 跨进程独占宿主租约的侧车文件；永不删除，释放以进程退出或 close(fd) 为准。 */
  private lockPath: string = '';
  private hostLease: fileIo.File | null = null;
  /** 本宿主成功 listen 后对应 socket 的 inode；清理只删仍指向这个 inode 的路径。 */
  private socketInode: bigint | null = null;
  /** listen 成功后才允许 close；启动失败时会走到 destroy，不能对未监听的 server 关闭。 */
  private listening: boolean = false;
  /** 只有取得租约并开始 init 的宿主才需要 stopVpn；被锁/存活 RPC 拒绝的失败候选不得触碰内核资源。 */
  private vpnTouched: boolean = false;

  constructor(context: common.Context, vpnService: ClashVpnService) {
    this.context = context;
    this.vpnService = vpnService;
    this.server = socket.constructLocalSocketServerInstance();
    this.socketPath = `${context.filesDir}/ClashH.sock`;
    this.lockPath = `${context.filesDir}/.ClashH.rpc.lock`;
  }

  /** 取得跨进程排他租约。拿不到锁就是另一个宿主可能仍在启动或监听，不做探活/删除/重绑。 */
  private acquireHostLease(): void {
    if (this.hostLease !== null || rpcLeaseOwner !== null) {
      throw new Error('[SocketProxyService] 本进程已有 RPC 宿主持有或正在申请独占租约');
    }
    let opened: fileIo.File | null = null;
    try {
      opened = fileIo.openSync(this.lockPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE);
      opened.tryLock(true);
      this.hostLease = opened;
      rpcLeaseOwner = this;
    } catch (error) {
      if (opened !== null) {
        try { fileIo.closeSync(opened.fd); } catch (_) { /* fd may already be invalid */ }
      }
      throw new Error('[SocketProxyService] 无法取得 RPC 宿主独占锁（可能已有存活/启动中的宿主）: ' + (error as Error).message);
    }
  }

  private releaseHostLease(): void {
    const lease: fileIo.File | null = this.hostLease;
    if (lease === null) return;
    this.hostLease = null;
    if (rpcLeaseOwner === this) rpcLeaseOwner = null;
    try { lease.unlock(); } catch (error) { console.warn('[SocketProxyService] 释放 RPC 宿主锁失败: ' + (error as Error).message); }
    try { fileIo.closeSync(lease.fd); } catch (error) { console.warn('[SocketProxyService] 关闭 RPC 宿主锁描述符失败: ' + (error as Error).message); }
  }

  /**
   * 持锁后确认真实监听状态：能连上（哪怕不打招呼）就是存活服务，必须拒绝；
   * 仅明确的 connection refused 且路径 inode 未变才视为陈旧残留；其它探测失败一律 fail-closed。
   */
  private async assertSafeToBind(): Promise<void> {
    let beforeInode: bigint;
    try {
      if (!(await fileIo.access(this.socketPath))) return;
      beforeInode = (await fileIo.stat(this.socketPath)).ino;
    } catch (_) {
      throw new Error('[SocketProxyService] 无法确认 RPC socket 路径状态，拒绝绑定');
    }
    const probe: socket.LocalSocket = socket.constructLocalSocketInstance();
    let live: boolean = false;
    try {
      await probe.connect({ address: { address: this.socketPath }, timeout: RPC_PROBE_TIMEOUT_MS });
      live = true;
    } catch (error) {
      if ((error as BusinessError).code !== RPC_CONNECTION_REFUSED) {
        throw new Error('[SocketProxyService] 无法确认已有 RPC socket 是否存活，拒绝清理: ' + (error as Error).message);
      }
    } finally {
      try { await probe.close(); } catch (error) { console.warn('[SocketProxyService] 关闭 RPC 探活连接失败: ' + (error as Error).message); }
    }
    if (live) throw new Error('[SocketProxyService] 检测到存活的 RPC 监听，拒绝清理或重复绑定: ' + this.socketPath);
    // 探活期间路径可能已被别的监听者替换；只清理前一刻确认为同一陈旧 inode 的目录项。
    try {
      if (!(await fileIo.access(this.socketPath))) return;
      const currentInode: bigint = (await fileIo.stat(this.socketPath)).ino;
      if (currentInode !== beforeInode) throw new Error('[SocketProxyService] RPC socket 在探活期间发生变化，拒绝清理');
      await fileIo.unlink(this.socketPath);
    } catch (error) {
      throw new Error('[SocketProxyService] 确认或清理陈旧 socket 失败: ' + (error as Error).message);
    }
    console.info('[SocketProxyService] 已清理确认陈旧的 RPC socket: ' + this.socketPath);
  }

  /** 仅当宿主租约在手且路径仍指向本宿主 listen 得到的 inode 时才 unlink。错误只告警，不改写释放结果。 */
  private async cleanupOwnedSocket(): Promise<void> {
    try {
      if (!(await fileIo.access(this.socketPath))) return;
      const currentInode: bigint = (await fileIo.stat(this.socketPath)).ino;
      if (this.socketInode === null || currentInode !== this.socketInode) {
        console.warn('[SocketProxyService] RPC socket 路径已非本宿主所有，跳过清理: ' + this.socketPath);
        return;
      }
      await fileIo.unlink(this.socketPath);
      this.socketInode = null;
    } catch (error) {
      console.warn('[SocketProxyService] 清理失败:', (error as Error).message);
    }
  }

  /**
   * 启动服务
   * 1. 取得独占宿主租约，阻止扩展/UI/另一启动中的宿主同时探测并绑定
   * 2. 探活：存活服务拒绝启动，明确陈旧且在锁内 inode 未变才清理
   * 3. 初始化内核并启动 LocalSocket 监听；失败只释放自己的资源/租约，不盲删路径
   */
  async startService(): Promise<void> {
    try {
      this.acquireHostLease();
      await this.assertSafeToBind();
      this.vpnTouched = true;
      await this.vpnService.init();
      await this.server.listen({ address: this.socketPath });
      this.listening = true;
      try { this.socketInode = (await fileIo.stat(this.socketPath)).ino; } catch (error) {
        this.socketInode = null;
        console.warn('[SocketProxyService] 监听后读取 socket inode 失败，后续只关闭监听不清理路径: ' + (error as Error).message);
      }
      this.server.on('connect', (client: socket.LocalSocketConnection) => {
        console.info('[SocketProxyService] 客户端已连接: ' + client.clientId);
        this.clientPool.set(client.clientId, client);
        client.on('message', (value: socket.LocalSocketMessageInfo) => {
          this.vpnService.onRemoteMessageRequest(client, value).catch((error: Error) => {
            console.error('[SocketProxyService] 请求处理失败:', error.message);
          });
        });
        client.on('close', () => {
          console.info('[SocketProxyService] 客户端已关闭: ' + client.clientId);
          client.off('message');
          client.off('close');
          this.clientPool.delete(client.clientId);
          // 丢弃该连接的半包缓冲，避免 clientId 复用或重连时串帧。
          this.vpnService.releaseClient(client.clientId);
        });
      });
      console.info('[SocketProxyService] 监听启动: ' + this.socketPath);
    } catch (e) {
      console.error('[SocketProxyService] 启动失败:', (e as Error).message);
      let closedOwnListener: boolean = true;
      if (this.listening) {
        try {
          await this.server.close();
          this.listening = false;
        } catch (closeError) {
          // 监听可能仍在存活：保持 listening/租约/对象，等待 destroy 重试，不能释放锁或删路径。
          closedOwnListener = false;
          console.error('[SocketProxyService] 启动回滚关闭监听失败:', (closeError as Error).message);
        }
      }
      if (closedOwnListener) {
        try { await this.cleanupOwnedSocket(); } finally { this.releaseHostLease(); }
      }
      throw new Error('[SocketProxyService] 启动失败: ' + (e as Error).message);
    }
  }

  /** 停止服务并清理 */
  async destroy(): Promise<void> {
    // DesktopLocalHost 在 startService 失败后也会调用 destroy；未取得租约/未触碰内核的候选直接返回，
    // 避免失败竞争者在自己的新实例上 stopVpn/刷新账本。
    if (!this.vpnTouched) return;
    // 先停止接受新连接并释放绑定，再清理当前连接/内核；close 失败时保留租约供调用方重试，
    // 不能删除仍可能被监听的文件或把“未确认释放”报告成成功。
    if (this.listening) {
      try {
        await this.server.close();
        this.listening = false;
      } catch (error) {
        console.error('[SocketProxyService] 关闭监听失败:', (error as Error).message);
        throw new Error('[SocketProxyService] 关闭监听失败: ' + (error as Error).message);
      }
    }
    // 监听绑定已确认释放后，即使某个连接/内核清理抛错也必须在 finally 释放宿主租约，
    // 不能留下“服务器已关但仍占锁”的假存活；清理错误继续向调用方传播。
    try {
      this.server.off('connect');
      const closeTasks: Promise<void>[] = [];
      this.clientPool.forEach((client: socket.LocalSocketConnection) => {
        client.off('message');
        client.off('close');
        this.vpnService.releaseClient(client.clientId);
        closeTasks.push(client.close().catch((error: Error) => {
          console.warn('[SocketProxyService] 关闭客户端连接失败: ' + error.message);
        }));
      });
      await Promise.all(closeTasks);
      this.clientPool.clear();
      await this.vpnService.stopVpn();
    } finally {
      try { await this.cleanupOwnedSocket(); } finally { this.releaseHostLease(); }
    }
  }
}