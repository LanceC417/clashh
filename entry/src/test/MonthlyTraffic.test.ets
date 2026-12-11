import { describe, it, expect } from '@ohos/hypium';
import { keepLatestMonthlySnapshot, localTrafficMonth, MonthlyTrafficAccumulator, TrafficCounters } from '../main/ets/service/MonthlyTrafficRecorder';

export default function monthlyTrafficTests(): void {
  const december = new Date(2026, 11, 31, 23, 59, 58).getTime();
  const january = new Date(2027, 0, 1, 0, 0, 0).getTime();
  describe('MonthlyTraffic', () => {
    it('usesLocalCalendarAndResetsAtJanuaryMidnight', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 50, down: 10 }, december);
      ledger.observe('a', { up: 100, down: 30 }, december + 1000);
      expect(localTrafficMonth(december)).assertEqual('2026-12');
      expect(ledger.snapshot(december).rows[0].upload).assertEqual(50);
      ledger.observe('a', { up: 130, down: 50 }, january);
      expect(ledger.snapshot(january).month).assertEqual('2027-01');
      expect(ledger.snapshot(january).rows.length).assertEqual(0);
      ledger.observe('a', { up: 200, down: 90 }, january + 1000);
      expect(ledger.snapshot(january + 1000).rows[0].upload).assertEqual(70);
    });

    it('neverCountsBeforeBaselineOrDoubleCountsDuplicatePoll', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', null, december);
      ledger.observe('a', { up: 1000, down: 2400 }, december);
      ledger.observe('a', { up: 1000, down: 2400 }, december);
      expect(ledger.snapshot(december).rows.length).assertEqual(0);
      ledger.observe('a', { up: 1014, down: 2441 }, december);
      ledger.observe('a', { up: 1014, down: 2441 }, december);
      expect(ledger.snapshot(december).rows[0].upload).assertEqual(14);
      expect(ledger.snapshot(december).rows[0].download).assertEqual(41);
    });

    it('keepsProfileTotalsAcrossSwitchStopAndReload', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 0, down: 0 }, december);
      ledger.observe('a', { up: 100, down: 20 }, december);
      ledger.begin('b', { up: 100, down: 20 }, december);
      ledger.observe('b', { up: 135, down: 40 }, december);
      const reloaded = new MonthlyTrafficAccumulator();
      reloaded.restore(ledger.snapshot(december));
      reloaded.begin('a', { up: 135, down: 40 }, december);
      reloaded.observe('a', { up: 170, down: 63 }, december);
      const rows = reloaded.snapshot(december).rows;
      expect(rows.length).assertEqual(2);
      expect(rows[0].profileId).assertEqual('a');
      expect(rows[0].upload).assertEqual(135);
      expect(rows[0].download).assertEqual(43);
      expect(rows[1].profileId).assertEqual('b');
      expect(rows[1].upload).assertEqual(35);
      expect(rows[1].download).assertEqual(20);
    });

    it('sameSampleIncludesTrafficArrivingAfterLastPeriodicCapture', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      const baseline: TrafficCounters = { up: 155, down: 500 };
      ledger.begin('a', baseline, december);
      ledger.observe('a', { up: 180, down: 570 }, december);
      const sameSample: TrafficCounters = { up: 220, down: 680 };
      ledger.observe('a', sameSample, december);
      const monthly = ledger.snapshot(december).rows[0];
      expect(monthly.upload).assertEqual(sameSample.up - baseline.up);
      expect(monthly.download).assertEqual(sameSample.down - baseline.down);
      ledger.observe('a', sameSample, december);
      expect(ledger.snapshot(december).rows[0].download).assertEqual(180);
    });

    it('keepsNewerLiveSampleWhileDiskFlushesButNeverCarriesItAcrossMonths', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 0, down: 0 }, december);
      ledger.observe('a', { up: 4, down: 64 }, december);
      const disk = ledger.snapshot(december);
      ledger.observe('a', { up: 8, down: 96 }, december);
      const live = ledger.snapshot(december);
      expect(keepLatestMonthlySnapshot(live, disk, december).rows[0].download).assertEqual(96);
      expect(keepLatestMonthlySnapshot(live, disk, january).month).assertEqual('');
    });

    it('ignoresUnexpectedCounterRegressionButResumesAfterExplicitReset', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 20, down: 40 }, december);
      ledger.observe('a', { up: 100, down: 100 }, december);
      ledger.observe('a', { up: 0, down: 0 }, december);
      ledger.observe('a', { up: 110, down: 103 }, december);
      ledger.begin('a', { up: 0, down: 0 }, december);
      ledger.observe('a', { up: 10, down: 70 }, december);
      const row = ledger.snapshot(december).rows[0];
      expect(row.upload).assertEqual(100);
      expect(row.download).assertEqual(133);
    });
  });
}
