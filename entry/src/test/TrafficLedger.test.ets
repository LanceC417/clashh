import { describe, it, expect } from '@ohos/hypium';
import {
  keepLatestMonthlySnapshot,
  MonthlyTrafficAccumulator,
  MonthlyTrafficDisplayRow,
  MonthlyTrafficGap,
  MonthlyTrafficProfileRef,
  MonthlyProfileTraffic,
  MonthlyTrafficSnapshot,
  monthlyGapTotals,
  monthlyTrafficDisplayRows,
  monthlyTrafficTotals,
  projectMonthlySnapshot,
  resolveLedgerMonth
} from '../main/ets/service/MonthlyTrafficRecorder';

// 月流量账本规则测试：纯函数 + 纯内存累加器，用显式时间戳与合成字节数，不读写文件。
// 覆盖跨月缺口、时钟回退、磁盘快照合并、删除配置后的展示/总额与重启基线。
// 注册：由 entry/src/test/List.test.ets 导入并调用 trafficLedgerTests()。
export default function trafficLedgerTests(): void {
  const november = new Date(2026, 10, 20, 12, 0, 0).getTime();
  const decemberEarly = new Date(2026, 11, 1, 8, 0, 0).getTime();
  const december = new Date(2026, 11, 31, 23, 59, 58).getTime();
  const january = new Date(2027, 0, 1, 0, 0, 0).getTime();
  const januaryLater = new Date(2027, 0, 1, 0, 1, 0).getTime();

  describe('TrafficLedger', () => {
    it('recordsCrossMonthIntervalAsGapInsteadOfCountingIntoNewMonth', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 1000, down: 2000 }, december);
      ledger.observe('a', { up: 1100, down: 2100 }, december);
      // 跨年后的首个样本：这段增量可能落在 12 月也可能落在 1 月，不能猜给新月份。
      ledger.observe('a', { up: 1300, down: 2400 }, january);
      const jan = ledger.snapshot(january);
      expect(jan.month).assertEqual('2027-01');
      expect(jan.rows.length).assertEqual(0);
      expect(jan.gaps.length).assertEqual(1);
      expect(jan.gaps[0].fromMonth).assertEqual('2026-12');
      expect(jan.gaps[0].toMonth).assertEqual('2027-01');
      expect(jan.gaps[0].upload).assertEqual(200);
      expect(jan.gaps[0].download).assertEqual(300);
      // 缺口之后的同月增量恢复入账，且不会把缺口补进新月份。
      ledger.observe('a', { up: 1350, down: 2500 }, januaryLater);
      const later = ledger.snapshot(januaryLater);
      expect(later.rows.length).assertEqual(1);
      expect(later.rows[0].upload).assertEqual(50);
      expect(later.rows[0].download).assertEqual(100);
      expect(later.gaps.length).assertEqual(1);
    });

    it('keepsRecordedRowsWhenSystemClockRollsBack', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 0, down: 0 }, decemberEarly);
      ledger.observe('a', { up: 100, down: 200 }, decemberEarly);
      // 系统时间回退到 11 月：不清空已记录的 12 月，也不把回退后的采样算进 11 月。
      ledger.observe('a', { up: 150, down: 260 }, november);
      const rolled = ledger.snapshot(november);
      expect(rolled.month).assertEqual('2026-12');
      expect(rolled.rows.length).assertEqual(1);
      expect(rolled.rows[0].upload).assertEqual(150);
      expect(rolled.rows[0].download).assertEqual(260);
      const resolution = resolveLedgerMonth('2026-12', november);
      expect(resolution.month).assertEqual('2026-12');
      expect(resolution.rolledBack).assertTrue();
      expect(resolution.rolledForward).assertFalse();
    });

    it('doesNotWipeNewerMonthWhenClockRollsBackAcrossSnapshotMerge', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 0, down: 0 }, december);
      ledger.observe('a', { up: 40, down: 80 }, december);
      const live: MonthlyTrafficSnapshot = ledger.snapshot(december);
      const disk: MonthlyTrafficSnapshot = {
        month: '2026-12',
        rows: [{ profileId: 'a', upload: 20, download: 40 }],
        gaps: []
      };
      // 时钟回退：内存/磁盘中更新的 12 月账本必须保留，取更完整的行。
      const merged = keepLatestMonthlySnapshot(live, disk, november);
      expect(merged.month).assertEqual('2026-12');
      expect(merged.rows.length).assertEqual(1);
      expect(merged.rows[0].upload).assertEqual(40);
      expect(merged.rows[0].download).assertEqual(80);
      // 真正进入新月份时只认新月份，不把旧月数据带过去（沿用既有行为）。
      const expired = keepLatestMonthlySnapshot(live, disk, january);
      expect(expired.month).assertEqual('');
      expect(expired.rows.length).assertEqual(0);
    });

    it('projectsDiskLedgerWithoutZeroingOrDroppingNewerMonth', 0, () => {
      const stored: MonthlyTrafficSnapshot = {
        month: '2026-12',
        rows: [{ profileId: 'a', upload: 10, download: 20 }],
        gaps: []
      };
      const sameMonth = projectMonthlySnapshot(stored, december);
      expect(sameMonth.month).assertEqual('2026-12');
      expect(sameMonth.rows.length).assertEqual(1);
      // 设备已进入 1 月、扩展还没写新月份：显示 1 月空账本，不退回旧月假装当前月。
      const rolled = projectMonthlySnapshot(stored, january);
      expect(rolled.month).assertEqual('2027-01');
      expect(rolled.rows.length).assertEqual(0);
      // 时钟回退：磁盘月份更新，读取/展示必须保留账本而不是清零。
      const rollback = projectMonthlySnapshot(stored, november);
      expect(rollback.month).assertEqual('2026-12');
      expect(rollback.rows.length).assertEqual(1);
      expect(rollback.rows[0].upload).assertEqual(10);
    });

    it('keepsDeletedProfileRowsInDisplayAndTotal', 0, () => {
      const monthly: MonthlyProfileTraffic[] = [
        { profileId: 'a', upload: 100, download: 200 },
        { profileId: 'b', upload: 7, download: 9 }
      ];
      const profiles: MonthlyTrafficProfileRef[] = [{ uid: 'a', name: '配置 A' }];
      // 配置仓库只剩 a：b 已被删除，但历史行与字节仍在展示和总额里。
      const rows: MonthlyTrafficDisplayRow[] = monthlyTrafficDisplayRows(monthly, profiles, '已删除配置');
      expect(rows.length).assertEqual(2);
      expect(rows[0].profileId).assertEqual('a');
      expect(rows[0].known).assertTrue();
      expect(rows[1].profileId).assertEqual('b');
      expect(rows[1].known).assertFalse();
      expect(rows[1].name.indexOf('已删除配置')).assertEqual(0);
      expect(rows[1].upload + rows[1].download).assertEqual(16);
      const totals = monthlyTrafficTotals(monthly);
      expect(totals.up).assertEqual(107);
      expect(totals.down).assertEqual(209);
      // 配置仓库读取完全不可用（空列表）时也展示全部账本行，总额不依赖配置。
      const noProfiles: MonthlyTrafficDisplayRow[] = monthlyTrafficDisplayRows(monthly, [], '配置信息不可用');
      expect(noProfiles.length).assertEqual(2);
      expect(monthlyTrafficTotals(monthly).up).assertEqual(107);
      // 当前配置没有流量也要列 0 行。
      const zeroRows: MonthlyTrafficDisplayRow[] = monthlyTrafficDisplayRows([], [{ uid: 'c', name: '配置 C' }],
        '已删除配置');
      expect(zeroRows.length).assertEqual(1);
      expect(zeroRows[0].upload).assertEqual(0);
      expect(zeroRows[0].download).assertEqual(0);
    });

    it('doesNotCountGapWhenBoundaryDeltaIsZero', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 10, down: 20 }, december);
      ledger.observe('a', { up: 10, down: 20 }, december);
      // 跨月但两样本相同：没有字节可归属，不应凭空产生缺口。
      ledger.observe('a', { up: 10, down: 20 }, january);
      const jan = ledger.snapshot(january);
      expect(jan.rows.length).assertEqual(0);
      expect(jan.gaps.length).assertEqual(0);
    });

    it('doesNotAttributeGapAcrossProfileSwitch', 0, () => {
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 0, down: 0 }, december);
      ledger.observe('a', { up: 100, down: 100 }, december);
      // 跨月同时切换配置：两个配置的累计计数不可相减，显式 begin 重定基线，不记缺口。
      ledger.begin('b', { up: 100, down: 100 }, january);
      ledger.observe('b', { up: 150, down: 200 }, january);
      const jan = ledger.snapshot(january);
      expect(jan.rows.length).assertEqual(1);
      expect(jan.rows[0].profileId).assertEqual('b');
      expect(jan.rows[0].upload).assertEqual(50);
      expect(jan.rows[0].download).assertEqual(100);
      expect(jan.gaps.length).assertEqual(0);
    });

    it('doesNotCarryBaselineDeltaAcrossRestartMonthBoundary', 0, () => {
      // 12 月账本落盘后扩展重启；1 月 begin 用新进程累计计数重定基线，
      // 重启期间的未知区间不算账，重启后的增量只能计入 1 月。
      const ledger = new MonthlyTrafficAccumulator();
      ledger.begin('a', { up: 1000, down: 2000 }, december);
      ledger.observe('a', { up: 1050, down: 2080 }, december);
      const reloaded = new MonthlyTrafficAccumulator();
      reloaded.restore(ledger.snapshot(december));
      reloaded.begin('a', { up: 3000, down: 5000 }, january);
      reloaded.observe('a', { up: 3040, down: 5060 }, januaryLater);
      const jan = reloaded.snapshot(januaryLater);
      expect(jan.month).assertEqual('2027-01');
      expect(jan.gaps.length).assertEqual(0);
      expect(jan.rows.length).assertEqual(1);
      expect(jan.rows[0].upload).assertEqual(40);
      expect(jan.rows[0].download).assertEqual(60);
    });

    it('keepsGapAnnotationsWhenRpcSampleAndDiskMerge', 0, () => {
      const gap: MonthlyTrafficGap = {
        profileId: 'a',
        fromMonth: '2026-12',
        toMonth: '2027-01',
        upload: 5,
        download: 6,
        reason: 'month-boundary'
      };
      const memory: MonthlyTrafficSnapshot = {
        month: '2027-01',
        rows: [{ profileId: 'a', upload: 1, download: 2 }],
        gaps: [gap]
      };
      // 磁盘还没写进缺口：合并时缺口只追加、不丢失。
      const disk: MonthlyTrafficSnapshot = {
        month: '2027-01',
        rows: [{ profileId: 'a', upload: 1, download: 2 }],
        gaps: []
      };
      const merged = keepLatestMonthlySnapshot(memory, disk, january);
      expect(merged.month).assertEqual('2027-01');
      expect(merged.gaps.length).assertEqual(1);
      expect(merged.gaps[0].fromMonth).assertEqual('2026-12');
      const gapTotals = monthlyGapTotals(merged.gaps);
      expect(gapTotals.up).assertEqual(5);
      expect(gapTotals.down).assertEqual(6);
    });
  });
}
