import { describe, it, expect } from '@ohos/hypium';
import { VpnPresence } from '../main/ets/service/VpnPresence';

export default function vpnPresenceTests(): void {
  describe('VpnPresence', () => {
    it('doesNotDropOnOneMissOrRpcDelay', 0, () => {
      const p = new VpnPresence();
      expect(p.update(true, true)).assertTrue();
      expect(p.update(true, null)).assertTrue();
      expect(p.update(false, true)).assertTrue();
      expect(p.update(true, true)).assertTrue();
      expect(p.isChecking()).assertFalse();
    });
    it('dropsImmediatelyWithBothSourcesOrAfterRepeatedAbsence', 0, () => {
      const p = new VpnPresence();
      expect(p.update(true, true)).assertTrue();
      expect(p.update(false, null)).assertTrue();
      expect(p.update(false, null)).assertFalse();
      expect(p.update(true, true)).assertTrue();
      expect(p.update(false, false)).assertFalse();
    });
    it('usesCheckingForRepeatedUnknownAndClearsItOnEvidence', 0, () => {
      const p = new VpnPresence();
      expect(p.update(true, true)).assertTrue();
      expect(p.update(null, null)).assertTrue();
      expect(p.isChecking()).assertFalse();
      expect(p.update(null, null)).assertTrue();
      expect(p.isChecking()).assertTrue();
      expect(p.update(false, false)).assertFalse();
      expect(p.isChecking()).assertFalse();
    });
  });
}
