import { palette, L } from './DesktopKit';

/** Native mouse-hover help. Click/keyboard activation also exposes the same text. */
@Component
export struct DesktopHelpTip {
  @Prop message: string = '';
  @Prop title: string = '';
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1;
  @State private opened: boolean = false;

  private markerSize(): number {
    return Math.max(22, Math.round(22 * this.fontScale));
  }

  build() {
    Button('?', { type: ButtonType.Circle })
      .width(this.markerSize()).height(this.markerSize()).padding(0)
      .fontSize(Math.round(12 * this.fontScale)).fontWeight(FontWeight.Medium)
      .fontColor(palette(this.dark).muted).backgroundColor(palette(this.dark).surfaceAlt)
      .border({ width: 1, color: palette(this.dark).borderStrong })
      .focusable(true).stateEffect(true)
      .accessibilityText(this.title || L(this.lang, '查看说明', 'View help'))
      .accessibilityDescription(this.message)
      .bindTips(this.opened ? '' : this.message, { appearingTime: 400, disappearingTime: 150 })
      .onClick((): void => { this.opened = !this.opened; })
      .bindPopup(this.opened, {
        message: this.message, placement: Placement.Bottom, width: 400, autoCancel: true,
        onStateChange: (event): void => { if (!event.isVisible) this.opened = false; }
      })
  }
}
