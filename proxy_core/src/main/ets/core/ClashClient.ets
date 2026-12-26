// ClashClient：UI 侧 RPC 客户端
// 通过 LocalSocket（Unix domain socket）连接 VpnAbility 中的 SocketProxyService，
// 服务端再把请求转发给 Go 内核（flclash），实现 UI 与内核的解耦。
//
// 分帧：见 RpcFraming.ets。每条消息 = UTF-8 JSON 文本 + 单个 LF（0x0A），
// 不再使用裸 "EOF" 文本分隔（payload 里出现 EOF 会截断/误解一帧）。
// 收包按字节累积，支持半包/粘包；多帧一次到达时逐帧分发。
//
// 说明：API 23 中 LocalSocket 由 socket.constructLocalSocketInstance() 创建

import { socket } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { I18n } from '../common/I18n';
import { RpcMethod, RpcRequest, RpcResult } from './RpcProtocol';
import {
  encodeFrame,
  RpcFrameBatch,
  RpcFrameDecoder,
  RpcFrameError,
  RpcFrameErrorCode,
  RPC_MAX_FRAME_BYTES,
  socketMessageBytes
} from './RpcFraming';

/** 单连接允许同时挂起的请求上限：超过说明服务端失联或调用方泄漏，直接拒绝新请求。 */
export const CLASH_CLIENT_MAX_PENDING_REQUESTS: number = 256;

interface PendingRequest {
  resolve: (value: string) => void;
  reject: (reason: Error) => void;
  timer: number;
}

/** 客户端与服务端连接状态 */
export enum ClashClientState {
  /** 未连接 */
  Disconnected = 'disconnected',
  /** 连接中 */
  Connecting = 'connecting',
  /** 已连接 */
  Connected = 'connected'
}

/**
 * UI 侧 RPC 客户端（单例）
 */
export class ClashClient {
  private static instance: ClashClient | null = null;

  private client: socket.LocalSocket | null = null;
  private socketPath: string = '';
  private requestSeq: number = 0;
  private pendingRequests: Map<number, PendingRequest> = new Map();
  /** 按字节分帧，避免多字节 UTF-8 字符跨消息块被截断。 */
  private frameDecoder: RpcFrameDecoder = new RpcFrameDecoder();
  private messageCallbacks: ((result: RpcResult) => void)[] = [];
  private stateCallbacks: ((state: ClashClientState) => void)[] = [];

  private state: ClashClientState = ClashClientState.Disconnected;
  private connectingPromise: Promise<void> | null = null;
  /** 连接代际：断开立即失效旧 connect/close/message，晚到回调不得覆盖新连接。 */
  private connectionEpoch: number = 0;

  private constructor() {
  }

  /** 获取单例 */
  static getInstance(): ClashClient {
    if (!ClashClient.instance) {
      ClashClient.instance = new ClashClient();
    }
    return ClashClient.instance;
  }

  /** 当前连接状态 */
  getState(): ClashClientState {
    return this.state;
  }

  /**
   * 连接服务端
   * @param context 上下文（用于获取沙箱路径）
   * @param socketName socket 文件名
   */
  async connect(context: common.Context, socketName: string = 'ClashH.sock'): Promise<void> {
    if (this.state === ClashClientState.Connected) return;
    if (this.connectingPromise) {
      return this.connectingPromise;
    }
    const pending = this.openConnection(context, socketName);
    this.connectingPromise = pending;
    try {
      await pending;
    } finally {
      if (this.connectingPromise === pending) this.connectingPromise = null;
    }
  }

  private async openConnection(context: common.Context, socketName: string): Promise<void> {
    const epoch = ++this.connectionEpoch;
    const openedClient = socket.constructLocalSocketInstance();
    this.client = openedClient;
    this.setState(ClashClientState.Connecting);
    this.socketPath = `${context.filesDir}/${socketName}`;
    this.frameDecoder.reset();
    try {
      await openedClient.connect({ address: { address: this.socketPath }, timeout: 3000 });
      // stop 可以在平台 connect 尚未返回时发生；旧连接成功也不允许复活。
      if (epoch !== this.connectionEpoch || this.client !== openedClient) {
        throw new Error(I18n.t('rpc_disconnected'));
      }
      openedClient.on('message', (info: socket.LocalSocketMessageInfo) => {
        if (epoch === this.connectionEpoch && this.client === openedClient) this.handleMessage(info);
      });
      openedClient.on('close', () => {
        if (epoch === this.connectionEpoch && this.client === openedClient) this.handleClose();
      });
      this.setState(ClashClientState.Connected);
      console.info('[ClashClient] 已连接');
    } catch (e) {
      openedClient.off('message');
      openedClient.off('close');
      try { await openedClient.close(); } catch (_) { /* 仅关闭本次连接，不干扰下一代。 */ }
      if (epoch === this.connectionEpoch && this.client === openedClient) {
        this.client = null;
        this.frameDecoder.reset();
        this.rejectPendingRequests(I18n.t('rpc_disconnected'));
        this.setState(ClashClientState.Disconnected);
      }
      throw new Error((e as Error).message);
    }
  }

  /** 断开先废弃当前代际，再异步 close；close 晚到不能把下一代状态清成断开。 */
  async disconnect(): Promise<void> {
    ++this.connectionEpoch;
    const closingClient = this.client;
    this.client = null;
    this.connectingPromise = null;
    this.frameDecoder.reset();
    this.rejectPendingRequests(I18n.t('rpc_disconnected'));
    this.setState(ClashClientState.Disconnected);
    if (closingClient) {
      closingClient.off('message');
      closingClient.off('close');
      try {
        await closingClient.close();
      } catch (error) {
        console.warn('[ClashClient] 关闭连接失败: ' + (error as Error).message);
      }
    }
  }

  /**
   * 发送 RPC 请求并等待响应
   * @param method 方法
   * @param params 参数
   * @returns 响应 JSON 字符串
   */
  request(method: RpcMethod, params: (string | number | boolean)[] = [], timeoutMs: number = 5000): Promise<string> {
    return new Promise((resolve, reject) => {
      const client: socket.LocalSocket | null = this.client;
      if (this.state !== ClashClientState.Connected || !client) {
        reject(new Error(I18n.t('rpc_not_connected')));
        return;
      }
      if (this.pendingRequests.size >= CLASH_CLIENT_MAX_PENDING_REQUESTS) {
        reject(new Error(I18n.t('rpc_too_many_pending', CLASH_CLIENT_MAX_PENDING_REQUESTS)));
        return;
      }
      const key = ++this.requestSeq;
      const req: RpcRequest = { key: key, method: method, params: params };
      let frame: ArrayBuffer;
      try {
        frame = encodeFrame(req);
      } catch (error) {
        reject(new Error(I18n.t('rpc_serialize_failed', (error as Error).message)));
        return;
      }
      // 超长帧服务端必然按协议错误断开，不如在本地拒绝，避免整条连接被拖垮。
      if (frame.byteLength > RPC_MAX_FRAME_BYTES) {
        reject(new Error(I18n.t('rpc_frame_too_large', RPC_MAX_FRAME_BYTES)));
        return;
      }
      const timer = setTimeout(() => {
        this.pendingRequests.delete(key);
        reject(new Error(I18n.t('rpc_request_timeout', RpcMethod[method])));
      }, timeoutMs);
      this.pendingRequests.set(key, { resolve: resolve, reject: reject, timer: timer });
      client.send({
        data: frame,
        encoding: 'utf-8'
      }).catch((e: Error) => {
        const pending = this.pendingRequests.get(key);
        if (pending) {
          clearTimeout(pending.timer);
          this.pendingRequests.delete(key);
        }
        reject(e);
      });
    });
  }

  /** 注册消息回调（服务端推送的消息） */
  onMessage(cb: (result: RpcResult) => void): void {
    if (!this.messageCallbacks.includes(cb)) {
      this.messageCallbacks.push(cb);
    }
  }

  /** 注销消息回调，避免页面反复进入后重复接收。 */
  offMessage(cb: (result: RpcResult) => void): void {
    this.messageCallbacks = this.messageCallbacks.filter((item) => item !== cb);
  }

  /** 注册状态变化回调 */
  onStateChange(cb: (state: ClashClientState) => void): void {
    if (!this.stateCallbacks.includes(cb)) {
      this.stateCallbacks.push(cb);
    }
  }

  /** 注销状态回调。 */
  offStateChange(cb: (state: ClashClientState) => void): void {
    this.stateCallbacks = this.stateCallbacks.filter((item) => item !== cb);
  }

  private setState(state: ClashClientState): void {
    this.state = state;
    this.stateCallbacks.forEach(cb => cb(state));
  }

  /** 处理收到的字节块：按 LF 分帧，逐帧解析；协议错误时断开连接。 */
  private handleMessage(info: socket.LocalSocketMessageInfo): void {
    let batch: RpcFrameBatch;
    try {
      batch = this.frameDecoder.push(socketMessageBytes(info.message, info.size));
    } catch (error) {
      this.handleFramingError(error as RpcFrameError);
      return;
    }
    for (let i = 0; i < batch.frames.length; i++) {
      this.handleFrame(batch.frames[i]);
    }
  }

  /** 解析并分发单条完整帧；坏帧只丢弃该帧，不打印载荷内容。 */
  private handleFrame(frame: string): void {
    let result: RpcResult | null;
    try {
      result = JSON.parse(frame) as RpcResult | null;
    } catch (error) {
      console.warn('[ClashClient] 丢弃非法 RPC 帧: ' + String(frame.length) + ' 字符');
      return;
    }
    if (result === null || typeof result !== 'object' || typeof result.key !== 'number') {
      console.warn('[ClashClient] 丢弃缺少 key 的 RPC 帧');
      return;
    }
    this.dispatch(result);
  }

  /** 分发消息：key=0 推送给消息回调，否则按 key 匹配请求（允许乱序返回）。 */
  private dispatch(result: RpcResult): void {
    if (result.key === 0) {
      this.messageCallbacks.forEach(cb => cb(result));
      return;
    }
    const pending = this.pendingRequests.get(result.key);
    if (pending) {
      clearTimeout(pending.timer);
      this.pendingRequests.delete(result.key);
      if (result.error !== undefined) {
        pending.reject(new Error(result.error));
      } else if (result.result === undefined) {
        // 既没有 result 也没有 error 的帧属于协议错误；不能当成成功空串，
        // 否则原生侧的失败（例如字符串 reject）会被静默吞掉。
        pending.reject(new Error(I18n.t('rpc_missing_result')));
      } else {
        pending.resolve(result.result);
      }
    }
  }

  /**
   * 分帧协议错误（单帧/缓冲超限）：无法可靠重新同步，断开连接并让所有挂起请求失败。
   * 日志只打印错误码与字节数，不打印帧内容（可能含订阅地址等敏感数据）。
   */
  private handleFramingError(error: RpcFrameError): void {
    const errorCode: RpcFrameErrorCode = error.code;
    const buffered: number = error.bufferedBytes;
    console.error('[ClashClient] RPC 分帧错误，断开连接: code=' + String(errorCode) +
      ', buffered=' + String(buffered));
    ++this.connectionEpoch;
    this.frameDecoder.reset();
    const closingClient = this.client;
    this.client = null;
    this.rejectPendingRequests(I18n.t('rpc_framing_disconnected'));
    this.setState(ClashClientState.Disconnected);
    if (closingClient) {
      closingClient.off('message');
      closingClient.off('close');
      closingClient.close().catch((closeError: Error) => {
        console.warn('[ClashClient] 分帧错误后关闭连接失败: ' + closeError.message);
      });
    }
  }

  /** 连接关闭：所有未完成请求失败，释放底层 socket 与事件监听，并丢弃半包。 */
  private handleClose(): void {
    ++this.connectionEpoch;
    const closingClient = this.client;
    this.client = null;
    this.frameDecoder.reset();
    this.rejectPendingRequests(I18n.t('rpc_connection_closed'));
    this.setState(ClashClientState.Disconnected);
    if (closingClient) {
      closingClient.off('message');
      closingClient.off('close');
      closingClient.close().catch((closeError: Error) => {
        console.warn('[ClashClient] 对端关闭后清理连接失败: ' + closeError.message);
      });
    }
  }

  private rejectPendingRequests(message: string): void {
    this.pendingRequests.forEach((pending: PendingRequest) => {
      clearTimeout(pending.timer);
      pending.reject(new Error(message));
    });
    this.pendingRequests.clear();
  }
}
