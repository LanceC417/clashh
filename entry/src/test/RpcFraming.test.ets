import { describe, it, expect } from '@ohos/hypium';
import {
  encodeFrame,
  RpcFrameDecoder,
  RpcFrameError,
  RpcFrameErrorCode,
  RPC_FRAME_DELIMITER,
  RPC_MAX_BUFFER_BYTES,
  RPC_MAX_FRAME_BYTES
} from 'proxy_core';

// RPC 分帧纯逻辑单测（不建连接、不触网、不读配置）：
// 锁死 NDJSON 帧契约——UTF-8 JSON + 单个 LF（0x0A）。
// 覆盖：正常单帧、半包（含中文/emoji 多字节 UTF-8 字符被拆开）、粘包多帧、
// 超长帧拒绝、缓冲上限、空帧、超限后重置、断链 reset 丢弃半包。

interface TestRpc {
  key: number;
  method: number;
  params: string[];
}

function bytesOf(payload: Object): Uint8Array {
  return new Uint8Array(encodeFrame(payload));
}

function concatBytes(parts: Uint8Array[]): Uint8Array {
  let total: number = 0;
  for (let i = 0; i < parts.length; i++) {
    total += parts[i].length;
  }
  const out: Uint8Array = new Uint8Array(total);
  let offset: number = 0;
  for (let i = 0; i < parts.length; i++) {
    out.set(parts[i], offset);
    offset += parts[i].length;
  }
  return out;
}

function requestOf(key: number, method: number, params: string[] = []): TestRpc {
  return { key: key, method: method, params: params };
}

export default function rpcFramingTests(): void {
  describe('RpcFraming', () => {
    it('encodesJsonWithSingleTrailingLf', 0, () => {
      const request: TestRpc = requestOf(1, 5, ['香港 01']);
      const frame: Uint8Array = bytesOf(request);
      expect(frame.length > 2).assertTrue();
      expect(frame[frame.length - 1]).assertEqual(RPC_FRAME_DELIMITER);
      // 帧内只有末尾这一个 0x0A：JSON 里的换行已被 JSON.stringify 转义。
      let lfCount: number = 0;
      for (let i = 0; i < frame.length; i++) {
        if (frame[i] === RPC_FRAME_DELIMITER) {
          lfCount++;
        }
      }
      expect(lfCount).assertEqual(1);
      const decoder = new RpcFrameDecoder();
      const batch = decoder.push(frame);
      expect(batch.frames.length).assertEqual(1);
      expect(batch.remainingBytes).assertEqual(0);
      const parsed = JSON.parse(batch.frames[0]) as TestRpc;
      expect(parsed.key).assertEqual(1);
      expect(parsed.method).assertEqual(5);
      expect(parsed.params[0]).assertEqual('香港 01');
    });

    it('keepsHalfFrameAcrossEverySplitPoint', 0, () => {
      // 任意切分点（包括中文/emoji 的 UTF-8 字节内部）都必须能还原同一帧。
      const request: TestRpc = requestOf(7, 9, ['节点 A', '表情😀', 'line1\nline2']);
      const frame: Uint8Array = bytesOf(request);
      let allOk: boolean = true;
      for (let cut = 1; cut < frame.length; cut++) {
        const decoder = new RpcFrameDecoder();
        const first = decoder.push(frame.slice(0, cut));
        if (first.frames.length !== 0 || first.remainingBytes !== cut) {
          allOk = false;
          break;
        }
        const second = decoder.push(frame.slice(cut));
        if (second.frames.length !== 1 || second.remainingBytes !== 0) {
          allOk = false;
          break;
        }
        const parsed = JSON.parse(second.frames[0]) as TestRpc;
        if (parsed.key !== 7 || parsed.params[0] !== '节点 A' || parsed.params[1] !== '表情😀') {
          allOk = false;
          break;
        }
      }
      expect(allOk).assertTrue();
    });

    it('keepsMultibyteCharSplitBeforeItsContinuationBytes', 0, () => {
      // 显式定位一个 3 字节 UTF-8 汉字的首字节，只推首字节，再推余下字节。
      const request: TestRpc = requestOf(3, 0, ['中文']);
      const frame: Uint8Array = bytesOf(request);
      let lead: number = -1;
      for (let i = 0; i < frame.length; i++) {
        if (frame[i] >= 0xE0 && frame[i] <= 0xEF) {
          lead = i;
          break;
        }
      }
      expect(lead >= 0).assertTrue();
      const decoder = new RpcFrameDecoder();
      const first = decoder.push(frame.slice(0, lead + 1));
      expect(first.frames.length).assertEqual(0);
      expect(first.remainingBytes).assertEqual(lead + 1);
      const second = decoder.push(frame.slice(lead + 1));
      expect(second.frames.length).assertEqual(1);
      const parsed = JSON.parse(second.frames[0]) as TestRpc;
      expect(parsed.params[0]).assertEqual('中文');
    });

    it('decodesStickyPacketsAndKeepsTrailingPartial', 0, () => {
      const f1: Uint8Array = bytesOf(requestOf(1, 0));
      const f2: Uint8Array = bytesOf(requestOf(2, 3, ['组']));
      const f3: Uint8Array = bytesOf(requestOf(3, 33));
      const decoder = new RpcFrameDecoder();
      const batch = decoder.push(concatBytes([f1, f2, f3.slice(0, 4)]));
      expect(batch.frames.length).assertEqual(2);
      expect(batch.remainingBytes).assertEqual(4);
      expect((JSON.parse(batch.frames[0]) as TestRpc).key).assertEqual(1);
      expect((JSON.parse(batch.frames[1]) as TestRpc).key).assertEqual(2);
      const tail = decoder.push(f3.slice(4));
      expect(tail.frames.length).assertEqual(1);
      expect(tail.remainingBytes).assertEqual(0);
      expect((JSON.parse(tail.frames[0]) as TestRpc).key).assertEqual(3);
    });

    it('ignoresEmptyFrames', 0, () => {
      const decoder = new RpcFrameDecoder();
      const twoLf: Uint8Array = new Uint8Array(2);
      twoLf[0] = RPC_FRAME_DELIMITER;
      twoLf[1] = RPC_FRAME_DELIMITER;
      const empty = decoder.push(twoLf);
      expect(empty.frames.length).assertEqual(0);
      expect(empty.remainingBytes).assertEqual(0);
      const batch = decoder.push(bytesOf(requestOf(9, 1)));
      expect(batch.frames.length).assertEqual(1);
      expect((JSON.parse(batch.frames[0]) as TestRpc).key).assertEqual(9);
    });

    it('rejectsOversizeFrameAndResets', 0, () => {
      const decoder = new RpcFrameDecoder();
      let caught: RpcFrameError | null = null;
      try {
        // 1 MiB + 1 字节仍无分隔符：单帧超限。
        decoder.push(new Uint8Array(RPC_MAX_FRAME_BYTES + 1));
      } catch (error) {
        caught = error as RpcFrameError;
      }
      expect(caught !== null).assertTrue();
      if (caught !== null) {
        expect(caught.code === RpcFrameErrorCode.FrameTooLarge).assertTrue();
      }
      expect(decoder.getBufferedBytes()).assertEqual(0);
      // 超限后解码器已重置，重新建立连接（同一实例）可继续解正常帧。
      const batch = decoder.push(bytesOf(requestOf(4, 34)));
      expect(batch.frames.length).assertEqual(1);
      expect((JSON.parse(batch.frames[0]) as TestRpc).key).assertEqual(4);
    });

    it('rejectsFrameThatGrowsPastLimitAcrossChunks', 0, () => {
      const decoder = new RpcFrameDecoder();
      const first = decoder.push(new Uint8Array(1024));
      expect(first.remainingBytes).assertEqual(1024);
      let caught: RpcFrameError | null = null;
      try {
        decoder.push(new Uint8Array(RPC_MAX_FRAME_BYTES));
      } catch (error) {
        caught = error as RpcFrameError;
      }
      expect(caught !== null).assertTrue();
      if (caught !== null) {
        expect(caught.code === RpcFrameErrorCode.FrameTooLarge).assertTrue();
      }
    });

    it('rejectsDelimiterBeyondFrameLimit', 0, () => {
      // 分隔符出现在单帧上限之后：仍按超长帧拒绝，不能切出一个超大 JSON。
      const bytes: Uint8Array = new Uint8Array(RPC_MAX_FRAME_BYTES + 6);
      bytes[RPC_MAX_FRAME_BYTES + 5] = RPC_FRAME_DELIMITER;
      const decoder = new RpcFrameDecoder();
      let caught: RpcFrameError | null = null;
      try {
        decoder.push(bytes);
      } catch (error) {
        caught = error as RpcFrameError;
      }
      expect(caught !== null).assertTrue();
      if (caught !== null) {
        expect(caught.code === RpcFrameErrorCode.FrameTooLarge).assertTrue();
      }
    });

    it('rejectsBufferOverflow', 0, () => {
      const decoder = new RpcFrameDecoder();
      let caught: RpcFrameError | null = null;
      try {
        // 一次推入超过 2 MiB 且无分隔符：缓冲上限先于单帧上限触发。
        decoder.push(new Uint8Array(RPC_MAX_BUFFER_BYTES + 1));
      } catch (error) {
        caught = error as RpcFrameError;
      }
      expect(caught !== null).assertTrue();
      if (caught !== null) {
        expect(caught.code === RpcFrameErrorCode.BufferOverflow).assertTrue();
      }
      expect(decoder.getBufferedBytes()).assertEqual(0);
    });

    it('dropsHalfFrameOnReset', 0, () => {
      // 断链/重连：reset 丢弃半包，新连接首帧不能与旧半包拼接。
      const decoder = new RpcFrameDecoder();
      const frame: Uint8Array = bytesOf(requestOf(1, 0));
      const partial = decoder.push(frame.slice(0, 5));
      expect(partial.remainingBytes).assertEqual(5);
      decoder.reset();
      expect(decoder.getBufferedBytes()).assertEqual(0);
      const batch = decoder.push(bytesOf(requestOf(2, 0, ['新连接'])));
      expect(batch.frames.length).assertEqual(1);
      const parsed = JSON.parse(batch.frames[0]) as TestRpc;
      expect(parsed.key).assertEqual(2);
      expect(parsed.params[0]).assertEqual('新连接');
    });
  });
}
