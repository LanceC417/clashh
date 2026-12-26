// SocketProxyService：VpnAbility 内的 RPC 服务端
// 职责：
//   1. 创建 LocalSocketServer 监听 UI 客户端的连接
//   2. 将 UI 的 RPC 请求转发给 Go 内核（flclash，通过 NAPI 或 Unix socket）
//   3. 把内核返回结果回传给 UI
//
// 分帧不在本类做：ClashVpnService 基类统一按 RpcFraming（UTF-8 JSON + 单个 LF）
// 解码半包/粘包并分发 handleFrame；本类只负责连接生命周期与 framing 状态清理。

import { socket } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { ClashVpnService } from './ClashVpnService';

/**
 * RPC 服务端（运行在 VpnAbility 进程中）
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
  /** 服务是否已销毁：防止 init() 异步返回后在已销毁实例上重新 listen。 */
  private destroyed: boolean = false;
  private listening: boolean = false;

  constructor(context: common.Context, vpnService: ClashVpnService) {
    this.context = context;
    this.vpnService = vpnService;
    this.server = socket.constructLocalSocketServerInstance();
    this.socketPath = `${context.filesDir}/ClashH.sock`;
  }

  /**
   * 启动服务
   * 1. 清理残留 socket 文件（上次异常退出可能遗留）
   * 2. 启动 LocalSocket 监听
   */
  async startService(): Promise<void> {
    try {
      await this.cleanup();
      if (this.destroyed) {
        return;
      }
      await this.vpnService.init();
      if (this.destroyed) {
        return;
      }
      await this.server.listen({ address: this.socketPath });
      this.listening = true;
      if (this.destroyed) {
        await this.closeServer();
        await this.cleanup();
        return;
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
      await this.closeServer();
      await this.cleanup();
      throw new Error('[SocketProxyService] 启动失败: ' + (e as Error).message);
    }
  }

  /** 停止服务并清理 */
  async destroy(): Promise<void> {
    this.destroyed = true;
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
    await this.closeServer();
    await this.vpnService.stopVpn();
    await this.cleanup();
  }

  private async closeServer(): Promise<void> {
    try {
      this.server.off('connect');
    } catch (_) {}
    if (!this.listening) {
      return;
    }
    this.listening = false;
    try {
      await this.server.close();
    } catch (error) {
      console.warn('[SocketProxyService] 关闭监听 socket 失败: ' + (error as Error).message);
    }
  }

  /** 清理 socket 文件与 VPN */
  private async cleanup(): Promise<void> {
    try {
      if (await fileIo.access(this.socketPath)) {
        await fileIo.unlink(this.socketPath);
      }
    } catch (e) {
      console.warn('[SocketProxyService] 清理失败:', (e as Error).message);
    }
  }
}
