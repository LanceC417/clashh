import { describe, it, expect } from '@ohos/hypium';
import { isProxyGroup, ProxyType } from '../../../main/ets/models/Proxy';
import { RpcMethod } from '../../../main/ets/core/RpcProtocol';
import { RPC_FRAME_DELIMITER } from '../../../main/ets/core/RpcFraming';

export default function proxyContractAbilityTest() {
  describe('ProxyContractAbility', () => {
    it('recognizesSelector', 0, () => {
      expect(isProxyGroup(ProxyType.Selector)).assertTrue();
      expect(isProxyGroup(ProxyType.Direct)).assertFalse();
    });

    it('keepsFrameAndMethodStable', 0, () => {
      expect(RPC_FRAME_DELIMITER).assertEqual(0x0A);
      expect(RpcMethod.StartClash).assertEqual(13);
    });
  });
}
