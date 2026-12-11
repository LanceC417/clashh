import { describe, it, expect } from '@ohos/hypium';
import {
  VpnPresence,
  VpnConnectGate,
  resolveCardVpnFlags,
  waitForNetworkEvidence,
  CardVpnFlags
} from '../main/ets/service/VpnPresence';

/**
 * 状态归并 / checking / 超时幂等的纯逻辑测试。
 * 目标：未知证据不得显示成已连接或已断开；连接与释放互斥且重复调用幂等；
 * 授权晚到（网络证据稍后才可用）仍能被宽限期接住。
 */
export default function vpnStateTests(): void {
  describe('VpnState', () => {
    it('cardFlagsNeverFakeConnectedWhenEvidenceUnknown', 0, () => {
      const unknownWanted: CardVpnFlags = resolveCardVpnFlags(null, true);
      expect(unknownWanted.checking).assertTrue();
      expect(unknownWanted.connected).assertFalse();
      expect(unknownWanted.dropped).assertFalse();

      const unknownIdle: CardVpnFlags = resolveCardVpnFlags(null, false);
      expect(unknownIdle.checking).assertTrue();
      expect(unknownIdle.connected).assertFalse();
      expect(unknownIdle.dropped).assertFalse();

      const active: CardVpnFlags = resolveCardVpnFlags(true, true);
      expect(active.connected).assertTrue();
      expect(active.checking).assertFalse();
      expect(active.dropped).assertFalse();

      // 用户想要连接、系统网卡却不在：可操作态，不能算「已连接」。
      const dropped: CardVpnFlags = resolveCardVpnFlags(false, true);
      expect(dropped.connected).assertFalse();
      expect(dropped.dropped).assertTrue();
      expect(dropped.checking).assertFalse();

      // 用户不想要连接且网卡不在：普通断开，不给「点此恢复」。
      const idle: CardVpnFlags = resolveCardVpnFlags(false, false);
      expect(idle.connected).assertFalse();
      expect(idle.dropped).assertFalse();
      expect(idle.checking).assertFalse();
    });

    it('checkingClearsOnlyWithRealEvidence', 0, () => {
      const p = new VpnPresence();
      expect(p.update(true, true)).assertTrue();
      expect(p.isChecking()).assertFalse();
      // 单次未知不进入核对中：一次采样失败不等于断流。
      expect(p.update(null, null)).assertTrue();
      expect(p.isChecking()).assertFalse();
      expect(p.update(null, null)).assertTrue();
      expect(p.isChecking()).assertTrue();
      // 拿到任一确定证据就退出核对中。
      expect(p.update(false, false)).assertFalse();
      expect(p.isChecking()).assertFalse();
      expect(p.update(true, true)).assertTrue();
      expect(p.isChecking()).assertFalse();
    });

    it('connectAndReleaseGatesAreMutuallyExclusiveAndIdempotent', 0, () => {
      const gate = new VpnConnectGate();
      expect(gate.beginConnect()).assertTrue();
      // 连接进行中：重复连接、释放都必须被拒绝。
      expect(gate.beginConnect()).assertFalse();
      expect(gate.beginRelease()).assertFalse();
      expect(gate.isConnecting()).assertTrue();
      expect(gate.isReleasing()).assertFalse();
      gate.finishConnect();
      expect(gate.isConnecting()).assertFalse();

      // 释放占用后：重复释放与连接都被拒绝，保证超时清理是幂等的。
      expect(gate.beginRelease()).assertTrue();
      expect(gate.isReleasing()).assertTrue();
      expect(gate.beginRelease()).assertFalse();
      expect(gate.beginConnect()).assertFalse();
      gate.finishRelease();
      expect(gate.isReleasing()).assertFalse();

      // 释放完成后连接可以重新开始。
      expect(gate.beginConnect()).assertTrue();
      gate.finishConnect();
      // 重复 finish 不应留下脏状态。
      gate.finishConnect();
      gate.finishRelease();
      expect(gate.beginConnect()).assertTrue();
      gate.finishConnect();
    });

    it('waitReturnsTrueAsSoonAsProbeSeesNetwork', 0, async (done: Function) => {
      let samples: number = 0;
      const ok: boolean = await waitForNetworkEvidence(async (): Promise<boolean | null> => {
        samples++;
        return samples >= 2 ? true : null;
      }, 1000, 20);
      expect(ok).assertTrue();
      expect(samples >= 2).assertTrue();
      done();
    });

    it('waitIgnoresProbeErrorsAndKeepsPolling', 0, async (done: Function) => {
      let samples: number = 0;
      const ok: boolean = await waitForNetworkEvidence(async (): Promise<boolean | null> => {
        samples++;
        if (samples === 1) {
          throw new Error('probe unavailable');
        }
        return true;
      }, 1000, 20);
      expect(ok).assertTrue();
      done();
    });

    it('waitTimesOutToFalseWithoutThrowing', 0, async (done: Function) => {
      let samples: number = 0;
      const ok: boolean = await waitForNetworkEvidence(async (): Promise<boolean | null> => {
        samples++;
        return null;
      }, 60, 20);
      expect(ok).assertFalse();
      expect(samples >= 1).assertTrue();
      done();
    });
  });
}
