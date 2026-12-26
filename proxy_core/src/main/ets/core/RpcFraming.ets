// RpcFraming：UI 侧与 VPN 服务侧共用的 RPC 分帧（NDJSON）
//
// 帧格式（与 Go 侧 ipc.go 的约定一致）：
//   帧 = UTF-8 编码的 JSON 文本 + 单个 LF（0x0A）
//   例：{"key":1,"method":5,"params":["香港 01"]}\n
//
// 为什么用 LF 而不是裸 "EOF" 文本分隔：JSON.stringify 会把字符串里的换行转义成
// 两个字符 \n，因此编码后的 JSON 文本里不会出现原始 0x0A；而 "EOF" 只是普通文本，
// params 里一旦出现 "EOF" 就会把一帧截断/误解。0x0A 也不可能出现在多字节 UTF-8
// 字符的续字节里，所以按字节切帧对中文/emoji 安全。
//
// 本模块是纯逻辑，UTF-8 编解码自带实现（不依赖设备侧 util），不触碰 socket，
// 因此同一份代码既跑在设备上也跑在宿主单测里，行为完全一致。
//
// 读写路径的约束（客户端与服务端必须一致）：
//   * 单帧上限 RPC_MAX_FRAME_BYTES = 8 MiB；
//   * 解码缓冲上限 RPC_MAX_BUFFER_BYTES = 16 MiB；
//   * 超限时抛 RpcFrameError 并重置内部缓冲；调用方必须断开该连接，
//     因为此时无法证明后续 0x0A 不是超长 payload 的一部分，不能安全重新同步。
//
// 8 MiB 的依据：大订阅的 getProxies 响应、连接数很高时的 getConnections、
// 以及 1000 条上限的 getRequestList 都可能超过早期 1 MiB 的限制；本机 LocalSocket
// 不跨进程暴露，放宽上限不会扩大攻击面。


import { I18n } from '../common/I18n';

/** 帧分隔符：单个 LF（0x0A）。 */
export const RPC_FRAME_DELIMITER: number = 0x0A;
/** 单帧字节上限（8 MiB）：超过即协议错误，连接必须断开。 */
export const RPC_MAX_FRAME_BYTES: number = 8 * 1024 * 1024;
/** 单连接未分帧字节上限（16 MiB）：迟迟收不到分隔符时防止无限缓冲。 */
export const RPC_MAX_BUFFER_BYTES: number = 16 * 1024 * 1024;

/** LocalSocket 的 ArrayBuffer 可能大于有效数据；只读取平台给出的 size 字节。 */
export function socketMessageBytes(message: ArrayBuffer, size: number): Uint8Array {
  const validLength: number = Math.max(0, Math.min(size, message.byteLength));
  return new Uint8Array(message, 0, validLength);
}

/** 分帧协议错误码。 */
export enum RpcFrameErrorCode {
  /** 单帧超过 RPC_MAX_FRAME_BYTES，或收满缓冲仍无分隔符。 */
  FrameTooLarge = 'frame_too_large',
  /** 未分帧数据超过 RPC_MAX_BUFFER_BYTES。 */
  BufferOverflow = 'buffer_overflow'
}

/** 分帧协议错误：调用方应断开连接，且不得继续使用本解码器（内部已重置）。 */
export class RpcFrameError extends Error {
  /** 机器可读错误码。 */
  readonly code: RpcFrameErrorCode;
  /** 出错时累计的未分帧字节数。 */
  readonly bufferedBytes: number;

  constructor(code: RpcFrameErrorCode, message: string, bufferedBytes: number) {
    super(message);
    this.name = 'RpcFrameError';
    this.code = code;
    this.bufferedBytes = bufferedBytes;
  }
}

/** 一次 push 的结果：本次解出的完整帧 + 仍在等待分隔符的剩余字节数。 */
export interface RpcFrameBatch {
  /** 已完整（含 LF）的帧，UTF-8 解码后的 JSON 文本（不含 LF）。 */
  frames: string[];
  /** 留在解码器内部、尚未组成完整帧的字节数。 */
  remainingBytes: number;
}

/**
 * 字节级分帧器。
 *
 * 跨 LocalSocket 消息块累积原始字节，只在遇到 0x0A 后整帧解码：
 *   * 半包：不足一帧的字节保留在内部，下一块拼接后继续；
 *   * 粘包：一块里含多条帧时一次全部返回；
 *   * 多字节 UTF-8：切帧只看字节，字符被拆到两个消息块也不会乱码。
 *
 * 单实例对应一条连接，不可多连接共享；连接关闭/重连时必须 reset()。
 */
export class RpcFrameDecoder {
  private buffer: Uint8Array = new Uint8Array(0);
  /** buffer 中的有效字节数（capacity 可能更大）。 */
  private length: number = 0;

  /** 当前尚未组成完整帧的字节数。 */
  getBufferedBytes(): number {
    return this.length;
  }

  /** 丢弃全部未分帧数据并释放大缓冲；连接关闭、重连、超限报错后必须调用。 */
  reset(): void {
    this.length = 0;
    this.buffer = new Uint8Array(0);
  }

  /**
   * 追加一段原始字节，返回本次新解出的全部完整帧。
   * @param chunk 单个 LocalSocket message 的原始字节
   * @returns 完整帧数组与剩余未分帧字节数
   * @throws RpcFrameError 单帧或缓冲超限；抛错前内部缓冲已重置，调用方必须断开连接
   */
  push(chunk: Uint8Array): RpcFrameBatch {
    if (chunk.length > 0) {
      this.append(chunk);
    }


    const frames: string[] = [];
    let frameStart: number = 0;
    for (let i = 0; i < this.length; i++) {
      if (this.buffer[i] !== RPC_FRAME_DELIMITER) {
        continue;
      }
      const frameLength: number = i - frameStart;
      if (frameLength > RPC_MAX_FRAME_BYTES) {
        throw this.fail(RpcFrameErrorCode.FrameTooLarge, frameLength);
      }
      // 连续分隔符产生的空帧直接忽略：不把它当 JSON 解析，也不拆连接。
      if (frameLength > 0) {
        frames.push(decodeUtf8(this.buffer.subarray(frameStart, i)));
      }
      frameStart = i + 1;
    }

    // 末尾仍没有分隔符的半帧同样受单帧上限约束，不必等缓冲涨到 2 MiB。
    const pending: number = this.length - frameStart;
    if (pending > RPC_MAX_FRAME_BYTES) {
      throw this.fail(RpcFrameErrorCode.FrameTooLarge, pending);
    }
    if (frameStart > 0) {
      for (let i = 0; i < pending; i++) {
        this.buffer[i] = this.buffer[frameStart + i];
      }
      this.length = pending;
    }
    if (this.length === 0 && this.buffer.length > 65536) {
      this.buffer = new Uint8Array(0);
    }
    return { frames: frames, remainingBytes: pending };
  }

  /** 把 chunk 追加到内部缓冲，必要时扩容；超过缓冲上限直接报错。 */
  private append(chunk: Uint8Array): void {
    const total: number = this.length + chunk.length;
    if (total > RPC_MAX_BUFFER_BYTES) {
      throw this.fail(RpcFrameErrorCode.BufferOverflow, total);
    }
    if (total > this.buffer.length) {
      let capacity: number = this.buffer.length === 0 ? 4096 : this.buffer.length * 2;
      if (capacity < total) {
        capacity = total;
      }
      if (capacity > RPC_MAX_BUFFER_BYTES) {
        capacity = RPC_MAX_BUFFER_BYTES;
      }
      const grown: Uint8Array = new Uint8Array(capacity);
      grown.set(this.buffer.subarray(0, this.length));
      this.buffer = grown;
    }
    this.buffer.set(chunk, this.length);
    this.length = total;
  }

  /** 记录错误现场后重置并释放缓冲，随后抛出；调用方必须断开连接。 */
  private fail(code: RpcFrameErrorCode, bufferedBytes: number): RpcFrameError {
    this.length = 0;
    this.buffer = new Uint8Array(0);
    const limit: number = code === RpcFrameErrorCode.BufferOverflow ? RPC_MAX_BUFFER_BYTES : RPC_MAX_FRAME_BYTES;
    const label: string = I18n.t(code === RpcFrameErrorCode.BufferOverflow ? 'rpc_buffer_label' : 'rpc_frame_label');
    return new RpcFrameError(code, I18n.t('rpc_limit_exceeded', label, limit), bufferedBytes);
  }
}

/**
 * 把一个对象编码成一帧（JSON 文本 + LF）的 UTF-8 字节。
 * @param payload 任意可 JSON 序列化的对象（如 RpcRequest / RpcResult）
 * @returns 恰好为帧字节数的 ArrayBuffer，可直接作为 LocalSocket.send 的 data
 */
export function encodeFrame(payload: Object): ArrayBuffer {
  const text: string = JSON.stringify(payload) + '\n';
  const encoded: Uint8Array = encodeUtf8(text);
  return encoded.buffer;
}

/** 把 JS 字符串编码成精确长度的 UTF-8 字节（两遍扫描，零装箱 number[] 堆开销）。 */
function encodeUtf8(text: string): Uint8Array {
  let byteLength: number = 0;
  for (let i = 0; i < text.length; i++) {
    let code: number = text.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF) {
      const next: number = i + 1 < text.length ? text.charCodeAt(i + 1) : 0;
      if (next >= 0xDC00 && next <= 0xDFFF) {
        byteLength += 4;
        i++;
      } else {
        byteLength += 3;
      }
    } else if (code >= 0xDC00 && code <= 0xDFFF) {
      byteLength += 3;
    } else if (code < 0x80) {
      byteLength += 1;
    } else if (code < 0x800) {
      byteLength += 2;
    } else {
      byteLength += 3;
    }
  }
  const out: Uint8Array = new Uint8Array(byteLength);
  let pos: number = 0;
  for (let i = 0; i < text.length; i++) {
    let code: number = text.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF) {
      const next: number = i + 1 < text.length ? text.charCodeAt(i + 1) : 0;
      if (next >= 0xDC00 && next <= 0xDFFF) {
        code = 0x10000 + ((code - 0xD800) << 10) + (next - 0xDC00);
        i++;
      } else {
        code = 0xFFFD;
      }
    } else if (code >= 0xDC00 && code <= 0xDFFF) {
      code = 0xFFFD;
    }
    if (code < 0x80) {
      out[pos++] = code;
    } else if (code < 0x800) {
      out[pos++] = 0xC0 | (code >> 6);
      out[pos++] = 0x80 | (code & 0x3F);
    } else if (code < 0x10000) {
      out[pos++] = 0xE0 | (code >> 12);
      out[pos++] = 0x80 | ((code >> 6) & 0x3F);
      out[pos++] = 0x80 | (code & 0x3F);
    } else {
      out[pos++] = 0xF0 | (code >> 18);
      out[pos++] = 0x80 | ((code >> 12) & 0x3F);
      out[pos++] = 0x80 | ((code >> 6) & 0x3F);
      out[pos++] = 0x80 | (code & 0x3F);
    }
  }
  return out;
}

/** 把 UTF-8 字节解码成字符串；非法序列与超长编码统一写成 U+FFFD。 */
function decodeUtf8(bytes: Uint8Array): string {
  const chunks: string[] = [];
  let units: number[] = [];
  const flush = (): void => {
    if (units.length > 0) {
      chunks.push(String.fromCharCode(...units));
      units = [];
    }
  };
  let i: number = 0;
  while (i < bytes.length) {
    const b0: number = bytes[i];
    let code: number = 0xFFFD;
    let width: number = 1;
    if (b0 < 0x80) {
      code = b0;
    } else if (b0 >= 0xC2 && b0 <= 0xDF && i + 1 < bytes.length && isContinuation(bytes[i + 1])) {
      code = ((b0 & 0x1F) << 6) | (bytes[i + 1] & 0x3F);
      width = 2;
    } else if (b0 >= 0xE0 && b0 <= 0xEF && i + 2 < bytes.length &&
      isContinuation(bytes[i + 1]) && isContinuation(bytes[i + 2])) {
      const candidate: number = ((b0 & 0x0F) << 12) | ((bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F);
      if (candidate >= 0x800 && (candidate < 0xD800 || candidate > 0xDFFF)) {
        code = candidate;
        width = 3;
      }
    } else if (b0 >= 0xF0 && b0 <= 0xF4 && i + 3 < bytes.length && isContinuation(bytes[i + 1]) &&
      isContinuation(bytes[i + 2]) && isContinuation(bytes[i + 3])) {
      const candidate: number = ((b0 & 0x07) << 18) | ((bytes[i + 1] & 0x3F) << 12) |
        ((bytes[i + 2] & 0x3F) << 6) | (bytes[i + 3] & 0x3F);
      if (candidate >= 0x10000 && candidate <= 0x10FFFF) {
        code = candidate;
        width = 4;
      }
    }
    if (code >= 0x10000) {
      const value: number = code - 0x10000;
      units.push(0xD800 + (value >> 10), 0xDC00 + (value & 0x3FF));
    } else {
      units.push(code);
    }
    if (units.length >= 1024) {
      flush();
    }
    i += width;
  }
  flush();
  return chunks.join('');
}

function isContinuation(byte: number): boolean {
  return (byte & 0xC0) === 0x80;
}
