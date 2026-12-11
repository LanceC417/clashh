// 首页 C「本月流量」卡片：按配置展示本设备账本的月累计。
//
// 与账本的关系：
// - 行数据来自扩展进程单写的月账本（经 TrafficSessionService 快照或只读投影）；
// - 行 union 当前配置：删掉配置后，账本里的历史行仍以占位名显示且计入总额，
//   总额由账本行直接求和，不依赖 ProfileRepository 仍能返回该配置；
// - 配置列表读取失败时仍显示总额（行名退化为占位名），不隐藏已记账数据；
// - 跨月采样缺口（gaps）单独提示，不摊进任何配置行。
import { common } from '@kit.AbilityKit';
import { Profile } from 'proxy_core';
import { ProfileRepository } from '../service/ProfileRepository';
import {
  MonthlyProfileTraffic,
  MonthlyTrafficDisplayRow,
  MonthlyTrafficGap,
  MonthlyTrafficProfileRef,
  monthlyGapTotals,
  monthlyTrafficDisplayRows,
  monthlyTrafficTotals
} from '../service/MonthlyTrafficRecorder';

/** 账本中存在、但当前配置仓库里已经没有该 uid 时的占位名。 */
const DELETED_PROFILE_LABEL: string = '已删除配置';
/** 配置列表尚未读到或读取失败时的占位名（无法区分“已删除”与“暂时不可用”）。 */
const UNAVAILABLE_PROFILE_LABEL: string = '配置信息不可用';

@Component
export struct ProfileMonthlyTrafficSection {
  @Prop @Watch('onActiveChanged') active: boolean = true;
  @State rows: MonthlyTrafficDisplayRow[] = [];
  @Prop month: string = '';
  @Prop @Watch('updateRows') monthly: MonthlyProfileTraffic[] = [];
  @Prop @Watch('updateRows') gaps: MonthlyTrafficGap[] = [];
  @State profilesLoaded: boolean = false;
  @State totalBytes: number = 0;
  @State gapBytes: number = 0;
  private mounted: boolean = false;
  private reloadId: number = 0;
  private profiles: Profile[] = [];

  aboutToAppear(): void {
    this.mounted = true;
    this.onActiveChanged();
    this.updateRows();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.onActiveChanged();
  }

  onActiveChanged(): void {
    if (!this.mounted || !this.active) {
      this.reloadId++;
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const id = ++this.reloadId;
    void this.loadProfiles(context, id);
  }

  private async loadProfiles(context: common.UIAbilityContext, id: number): Promise<void> {
    try {
      const store = await new ProfileRepository(context).list();
      if (!this.mounted || !this.active || id !== this.reloadId) return;
      this.profiles = store.profiles;
      this.profilesLoaded = true;
      this.updateRows();
    } catch (_) {
      if (this.mounted && this.active && id === this.reloadId) {
        this.profilesLoaded = false;
        this.updateRows();
      }
    }
  }

  /** 账本行 union 当前配置；已删除配置显示占位名但字节仍计入总额。 */
  private updateRows(): void {
    const refs: MonthlyTrafficProfileRef[] = this.profiles.map((profile: Profile): MonthlyTrafficProfileRef => {
      const ref: MonthlyTrafficProfileRef = { uid: profile.uid, name: profile.name };
      return ref;
    });
    const unknownLabel: string = (this.profilesLoaded && this.profiles.length > 0)
      ? DELETED_PROFILE_LABEL : UNAVAILABLE_PROFILE_LABEL;
    const next: MonthlyTrafficDisplayRow[] = monthlyTrafficDisplayRows(this.monthly, refs, unknownLabel);
    const totals = monthlyTrafficTotals(this.monthly);
    const gapTotals = monthlyGapTotals(this.gaps);
    this.totalBytes = Math.min(Number.MAX_SAFE_INTEGER, totals.up + totals.down);
    this.gapBytes = Math.min(Number.MAX_SAFE_INTEGER, gapTotals.up + gapTotals.down);
    if (!this.sameRows(next)) {
      this.rows = next;
    }
  }

  private sameRows(next: MonthlyTrafficDisplayRow[]): boolean {
    if (next.length !== this.rows.length) return false;
    for (let i = 0; i < next.length; i++) {
      const before: MonthlyTrafficDisplayRow = this.rows[i];
      const row: MonthlyTrafficDisplayRow = next[i];
      if (before.profileId !== row.profileId || before.name !== row.name ||
        before.known !== row.known || before.upload !== row.upload || before.download !== row.download) {
        return false;
      }
    }
    return true;
  }

  private formatBytes(bytes: number): string {
    const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
    let value = Math.max(0, Number.isFinite(bytes) ? bytes : 0);
    let unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return (unit === 0 ? value.toFixed(0) : value.toFixed(value < 10 ? 2 : 1)) + ' ' + units[unit];
  }

  build() {
    Column({ space: 10 }) {
      Row({ space: 12 }) {
        Column({ space: 4 }) {
          Text($r('app.string.profile_monthly_title'))
            .fontSize(17).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
          Text(this.month.length > 0 ? this.month : '—')
            .fontSize(12).fontColor($r('app.color.text_tertiary'))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (this.month.length > 0) {
          Text(this.formatBytes(this.totalBytes))
            .fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.brand')).maxLines(1)
        }
      }.width('100%')
      if (this.month.length === 0) {
        Text($r('app.string.profile_monthly_loading')).fontSize(13).fontColor($r('app.color.text_secondary'))
      } else if (this.rows.length === 0) {
        Text($r('app.string.profile_monthly_empty')).fontSize(13).fontColor($r('app.color.text_secondary'))
      } else {
        ForEach(this.rows, (row: MonthlyTrafficDisplayRow) => {
          Row({ space: 10 }) {
            Text(row.name).layoutWeight(1).fontSize(14).fontColor($r('app.color.text_primary'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.formatBytes(row.upload + row.download)).fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary')).maxLines(1)
          }.width('100%').constraintSize({ minHeight: 40 }).accessibilityGroup(true)
        }, (row: MonthlyTrafficDisplayRow): string =>
          row.profileId + ':' + row.name + ':' + row.known + ':' + row.upload + ':' + row.download)
      }
      if (this.gapBytes > 0) {
        Text('跨月边界有 ' + this.formatBytes(this.gapBytes) + ' 无法归属到单个月份，未计入本月')
          .fontSize(12).fontColor($r('app.color.text_tertiary'))
      }
      Text($r('app.string.profile_monthly_reset')).fontSize(12).fontColor($r('app.color.text_tertiary'))
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }
}
