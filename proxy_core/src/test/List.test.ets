import { describe, it, expect } from '@ohos/hypium';
import { isProxyGroup, ProxyType } from '../main/ets/models/Proxy';
import { RpcMethod } from '../main/ets/core/RpcProtocol';
import { RPC_FRAME_DELIMITER, RPC_MAX_FRAME_BYTES } from '../main/ets/core/RpcFraming';
import trafficStatsTest from './TrafficStats.test';

export default function proxyCoreContractTest() {
  describe('ProxyCoreContract', () => {
    it('recognizesSelectableGroups', 0, () => {
      expect(isProxyGroup(ProxyType.Selector)).assertTrue();
      expect(isProxyGroup(ProxyType.Direct)).assertFalse();
    });

    it('keepsRpcMethodValuesStable', 0, () => {
      expect(RpcMethod.StartClash).assertEqual(13);
      expect(RpcMethod.GetVersion).assertEqual(33);
    });

    it('usesSingleLfFrameDelimiter', 0, () => {
      expect(RPC_FRAME_DELIMITER).assertEqual(0x0A);
      expect(RPC_MAX_FRAME_BYTES).assertEqual(1024 * 1024);
    });
  });
  trafficStatsTest();
}
