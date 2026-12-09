import { common } from '@kit.AbilityKit';
import { Profile } from 'proxy_core';
import { ProfileRepository } from '../service/ProfileRepository';
import { MonthlyProfileTraffic } from '../service/TrafficSessionService';

interface MonthlyTrafficRow {
  id: string;
  name: string;
  bytes: number;
}

@Component
export struct ProfileMonthlyTrafficSection {
  @Prop @Watch('onActiveChanged') active: boolean = true;
  @State rows: MonthlyTrafficRow[] = [];
  @Prop month: string = '';
  @Prop @Watch('updateRows') monthly: MonthlyProfileTraffic[] = [];
  @State profilesLoaded: boolean = false;
  private mounted: boolean = false;
  private reloadId: number = 0;
  private profiles: Profile[] = [];
  aboutToAppear(): void {
    this.mounted = true;
    this.onActiveChanged();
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
      }
    }
  }

  private updateRows(): void {
    const bytesByProfile: Map<string, number> = new Map<string, number>();
    this.monthly.forEach((row: MonthlyProfileTraffic): void => {
      bytesByProfile.set(row.profileId, row.upload + row.download);
    });
    const next = this.profiles.map((profile: Profile): MonthlyTrafficRow => {
      return { id: profile.uid, name: profile.name, bytes: bytesByProfile.get(profile.uid) ?? 0 };
    });
    if (next.length !== this.rows.length || next.some((row: MonthlyTrafficRow, index: number): boolean =>
      row.id !== this.rows[index].id || row.name !== this.rows[index].name || row.bytes !== this.rows[index].bytes)) {
      this.rows = next;
    }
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

  private total(): number {
    return this.rows.reduce((sum: number, row: MonthlyTrafficRow): number => sum + row.bytes, 0);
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
        if (this.profilesLoaded && this.month.length > 0) {
          Text(this.formatBytes(this.total()))
            .fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.brand')).maxLines(1)
        }
      }.width('100%')
      if (!this.profilesLoaded || this.month.length === 0) {
        Text($r('app.string.profile_monthly_loading')).fontSize(13).fontColor($r('app.color.text_secondary'))
      } else if (this.rows.length === 0) {
        Text($r('app.string.profile_monthly_empty')).fontSize(13).fontColor($r('app.color.text_secondary'))
      } else {
        ForEach(this.rows, (row: MonthlyTrafficRow) => {
          Row({ space: 10 }) {
            Text(row.name).layoutWeight(1).fontSize(14).fontColor($r('app.color.text_primary'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.formatBytes(row.bytes)).fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary')).maxLines(1)
          }.width('100%').constraintSize({ minHeight: 40 }).accessibilityGroup(true)
        }, (row: MonthlyTrafficRow): string => row.id + ':' + row.name + ':' + row.bytes);
      }
      Text($r('app.string.profile_monthly_reset')).fontSize(12).fontColor($r('app.color.text_tertiary'))
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }
}
