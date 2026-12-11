// ClashVpnService：VPN 服务抽象
// 负责创建 VpnConnection、获取 TUN fd、保护隧道 socket
// 使用官方 @ohos.net.vpnExtension / @ohos.net.connection 类型
//
// RPC 服务端分帧由本基类统一处理（见 RpcFraming.ets）：
//   * 每条消息 = UTF-8 JSON 文本 + 单个 LF（0x0A），不再使用裸 "EOF" 文本分隔；
//   * 按字节缓冲，天然支持半包/粘包，多字节 UTF-8 字符跨消息块也不会乱码；
//   * 同一连接的多帧并发处理，响应按 key 匹配（允许乱序返回）；
//   * 单帧 1 MiB、单连接未分帧缓冲 2 MiB，超限记录并断开该连接。
// 子类只需实现 handleFrame(client, request) 处理单条完整请求，响应用 sendClient 发送。

import { socket, vpnExtension } from '@kit.NetworkKit';
import { connection } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import {
  encodeFrame,
  RpcFrameBatch,
  RpcFrameDecoder,
  RpcFrameError,
  RpcFrameErrorCode,
  RPC_MAX_FRAME_BYTES
} from './RpcFraming';
import { RpcMethod, RpcRequest, RpcResult } from './RpcProtocol';

/** 默认 VPN 参数（与 Go 内核 state 保持一致） */
export const DEFAULT_TUN_IP = '172.19.0.1';
export const DEFAULT_DNS = '172.19.0.2';
export const DEFAULT_MTU = 1400;
/** 单连接同时处理的帧数上限：超过按「服务端繁忙」回错误，不无界并发。 */
export const RPC_SERVER_MAX_INFLIGHT_FRAMES: number = 64;

/** 单个客户端连接的 framing 状态（每条连接独立缓冲，互不串帧）。 */
class ClientFramingState {
  decoder: RpcFrameDecoder = new RpcFrameDecoder();
  /** 已接收、尚未处理完成的帧数。 */
  inFlight: number = 0;
}

/**
 * VPN 服务抽象基类
 * 子类实现 init() 与 handleFrame()，并可用 sendClient() 回传响应。
 */
export abstract class ClashVpnService {
  /** 应用上下文（VpnExtensionAbility 的 context） */
  context: common.Context;
  /** VPN 连接实例 */
  vpnConnection: vpnExtension.VpnConnection | undefined;
  /** 每条客户端连接的 framing 状态（clientId -> 状态）。 */
  private clientStates: Map<number, ClientFramingState> = new Map();

  protected constructor(context: common.Context) {
    this.context = context;
  }

  /** 初始化（子类实现） */
  abstract init(): Promise<void>;

  /**
   * 处理一条完整 RPC 请求（子类实现）。
   * 多帧可能并发调用，响应可以乱序；实现方负责按 request.key 调用 sendClient。
   * 本方法抛出的异常会被基类捕获并记录，不影响同连接其它帧。
   */
  abstract handleFrame(client: socket.LocalSocketConnection, request: RpcRequest): Promise<void>;

  /**
   * 释放某个连接的 framing 状态。连接关闭/服务销毁时必须调用，可重复调用。
   * 不清空则半包缓冲会随 clientId 泄漏。
   */
  releaseClient(clientId: number): void {
    this.clientStates.delete(clientId);
  }

  /** 向客户端发送一帧响应（自动加 LF 分帧）。 */
  async sendClient(client: socket.LocalSocketConnection, result: RpcResult): Promise<void> {
    try {
      let frame: ArrayBuffer = encodeFrame(result);
      if (frame.byteLength > RPC_MAX_FRAME_BYTES) {
        // 响应也受单帧上限约束：超大响应用小错误帧替代，避免客户端按协议错误断开。
        console.warn('[ClashVpnService] RPC 响应超过单帧上限，已改为返回错误: key=' +
          String(result.key) + ', method=' + String(result.method) + ', bytes=' + String(frame.byteLength));
        const oversize: RpcResult = {
          key: result.key,
          method: result.method,
          error: 'RPC 响应超过 ' + String(RPC_MAX_FRAME_BYTES) + ' 字节上限'
        };
        frame = encodeFrame(oversize);
      }
      await client.send({ data: frame, encoding: 'utf-8' });
    } catch (error) {
      console.error('[ClashVpnService] 发送 RPC 响应失败: ' + (error as Error).message);
    }
  }

  /**
   * 处理 LocalSocket 消息：字节级分帧 + 并发分发。
   * 由 SocketProxyService 在每条连接的 message 事件里调用。
   */
  async onRemoteMessageRequest(client: socket.LocalSocketConnection,
    message: socket.LocalSocketMessageInfo): Promise<void> {
    const state: ClientFramingState = this.clientStateOf(client.clientId);
    let batch: RpcFrameBatch;
    try {
      batch = state.decoder.push(new Uint8Array(message.message));
    } catch (error) {
      this.abortClient(client, error as RpcFrameError);
      return;
    }
    for (let i = 0; i < batch.frames.length; i++) {
      const request: RpcRequest | null = this.parseRequest(batch.frames[i]);
      if (request === null) {
        // 帧边界完好，只是 JSON/字段非法：回错误帧但不拆连接，避免误杀同连接其它请求。
        await this.sendClient(client, this.invalidRequestResult());
        continue;
      }
      if (state.inFlight >= RPC_SERVER_MAX_INFLIGHT_FRAMES) {
        await this.sendClient(client, {
          key: request.key,
          method: request.method,
          error: '服务端繁忙，请稍后重试'
        });
        continue;
      }
      state.inFlight++;
      this.runFrame(client, state, request);
    }
  }

  /** 并发执行单帧，结束后归还 in-flight 配额；异常只记录，不打断其它帧。 */
  private runFrame(client: socket.LocalSocketConnection, state: ClientFramingState,
    request: RpcRequest): void {
    const task: Promise<void> = this.handleFrame(client, request);
    task.then(() => {
      state.inFlight--;
    }).catch((error: Error) => {
      state.inFlight--;
      console.error('[ClashVpnService] RPC 处理异常: method=' + String(request.method) +
        ', ' + error.message);
    });
  }

  /** 取/建连接状态。 */
  private clientStateOf(clientId: number): ClientFramingState {
    const existing: ClientFramingState | undefined = this.clientStates.get(clientId);
    if (existing) {
      return existing;
    }
    const created: ClientFramingState = new ClientFramingState();
    this.clientStates.set(clientId, created);
    return created;
  }

  /** 解析并校验 RpcRequest；任何非法输入返回 null（不把原始载荷写进日志）。 */
  private parseRequest(text: string): RpcRequest | null {
    try {
      const request = JSON.parse(text) as RpcRequest;
      if (typeof request.key !== 'number' || !Number.isInteger(request.key)) {
        return null;
      }
      if (typeof request.method !== 'number' || !Number.isInteger(request.method)) {
        return null;
      }
      if (!Array.isArray(request.params)) {
        request.params = [];
      }
      return request;
    } catch (error) {
      return null;
    }
  }

  private invalidRequestResult(): RpcResult {
    return {
      key: 0,
      method: RpcMethod.QueryTunnelState,
      error: 'RPC 请求格式错误'
    };
  }

  /**
   * 分帧协议错误：无法可靠重新同步，断开该连接并记录（只记录错误码/字节数，不记录载荷）。
   * close 事件由 SocketProxyService 负责从连接池移除并 releaseClient。
   */
  private abortClient(client: socket.LocalSocketConnection, error: RpcFrameError): void {
    const errorCode: RpcFrameErrorCode = error.code;
    const buffered: number = error.bufferedBytes;
    console.error('[ClashVpnService] RPC 分帧错误，断开客户端 ' + String(client.clientId) +
      ': code=' + String(errorCode) + ', buffered=' + String(buffered));
    this.releaseClient(client.clientId);
    client.close().catch((closeError: Error) => {
      console.warn('[ClashVpnService] 分帧错误后关闭客户端失败: ' + closeError.message);
    });
  }

  /**
   * 创建 VPN 连接并获取 TUN fd
   * @returns TUN 文件描述符，失败返回 -1
   */
  async getTunFd(): Promise<number> {
    let tunFd = -1;
    try {
      this.vpnConnection = vpnExtension.createVpnConnection(this.context as common.VpnExtensionContext);
      const config: vpnExtension.VpnConfig = this.buildVpnConfig();
      tunFd = await this.vpnConnection.create(config);
      console.info('[ClashVpnService] 获取 TUN fd:', tunFd);
      return tunFd;
    } catch (e) {
      console.error('[ClashVpnService] 创建 VPN 失败:', (e as Error).message);
      try {
        await this.vpnConnection?.destroy();
      } catch (destroyError) {
        console.warn('[ClashVpnService] 清理失败的 VPN 连接异常: ' + (destroyError as Error).message);
      }
      this.vpnConnection = undefined;
      return -1;
    }
  }

  /** 保护隧道 socket（防止流量回环） */
  async protect(fd: number): Promise<void> {
    if (!this.vpnConnection) {
      throw new Error('[ClashVpnService] VpnConnection 未初始化，无法保护 fd=' + fd);
    }
    try {
      await this.vpnConnection.protect(fd);
    } catch (error) {
      throw new Error('[ClashVpnService] 保护 socket 失败: ' + (error as Error).message);
    }
  }

  /**
   * 将当前进程后续创建的出站连接绑定到物理网络，避免再次进入 TUN 形成回环。
   * protectProcessNet 从 API 22 起提供，本项目 minSdk 为 API 23。
   */
  async protectProcess(): Promise<void> {
    if (!this.vpnConnection) {
      throw new Error('[ClashVpnService] VpnConnection 未初始化，无法保护进程网络');
    }
    try {
      await this.vpnConnection.protectProcessNet();
    } catch (error) {
      throw new Error('[ClashVpnService] 保护进程网络失败: ' + (error as Error).message);
    }
  }

  /** 停止 VPN */
  async stopVpn(): Promise<void> {
    try {
      await this.vpnConnection?.destroy();
    } catch (error) {
      console.warn('[ClashVpnService] 销毁 VPN 连接失败: ' + (error as Error).message);
    }
    this.vpnConnection = undefined;
  }

  /**
   * 构建 VPN 配置（子类可覆盖）
   * 使用官方 VpnConfig：addresses 为 LinkAddress 数组
   */
  protected buildVpnConfig(): vpnExtension.VpnConfig {
    const netAddr: connection.NetAddress = { address: DEFAULT_TUN_IP };
    const linkAddr: connection.LinkAddress = { address: netAddr, prefixLength: 30 };
    const defaultAddress: connection.NetAddress = { address: '0.0.0.0' };
    const defaultRoute: connection.RouteInfo = {
      interface: '',
      destination: { address: defaultAddress, prefixLength: 0 },
      gateway: defaultAddress,
      hasGateway: false,
      isDefaultRoute: true
    };
    return {
      addresses: [linkAddr],
      dnsAddresses: [DEFAULT_DNS],
      routes: [defaultRoute],
      mtu: DEFAULT_MTU,
      isIPv4Accepted: true,
      isIPv6Accepted: false
    } as vpnExtension.VpnConfig;
  }
}
