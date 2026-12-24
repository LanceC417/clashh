import { L, palette } from './DesktopKit';

interface PetPose {
  x: number; y: number; angle: number; scaleX: number; scaleY: number;
  ringX: number; ringY: number; ringAngle: number; ringScale: number;
  heart: number;
}
interface PetStep { ms: number; pose: PetPose; }

function pose(x: number = 0, y: number = 0, angle: number = 0, sx: number = 1, sy: number = 1,
  rx: number = 0, ry: number = 0, ra: number = 0, rs: number = 1, heart: number = 0): PetPose {
  return { x: x, y: y, angle: angle, scaleX: sx, scaleY: sy, ringX: rx, ringY: ry,
    ringAngle: ra, ringScale: rs, heart: heart };
}

/** A local, click-only mascot. No network requests, background loop, or core control. */
@Component
export struct DesktopCatPet {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1;
  @Prop narrow: boolean = false;
  @Prop connected: boolean = false;
  @State private action: number = -1;
  @State private f: PetPose = pose();
  @State private settled: boolean = false;
  private lastAction: number = -1;
  private timer: number = -1;
  private generation: number = 0;

  aboutToDisappear(): void {
    this.generation++;
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = -1;
  }

  private steps(kind: number): PetStep[] {
    if (kind === 0) {
      return [
        { ms: 145, pose: pose(0, -7, -4, 1.06, 0.96, 0, 0, 0, 1, 1) },
        { ms: 180, pose: pose(0, 2, 3, 0.97, 1.03, 0, 0, 0, 1, 1) },
        { ms: 500, pose: pose(0, 0, 0, 1, 1, 0, 0, 0, 1, 0) }
      ];
    }
    if (kind === 1) {
      return [
        { ms: 210, pose: pose(0, 3, 0, 1.07, .92, 0, 3) },
        { ms: 500, pose: pose(-17, -6, -7, 1, 1, -28, -96, -120, 1.05) },
        { ms: 570, pose: pose(-8, 0, 2, 1, 1, 5, -119, -200, .98) },
        { ms: 650, pose: pose(19, -6, 8, 1, 1, 30, -69, -300, 1.05) },
        { ms: 500, pose: pose(0, 4, 0, 1.05, .94, 0, 3, -360, 1) },
        { ms: 170, pose: pose() }
      ];
    }
    if (kind === 2) {
      return [
        { ms: 320, pose: pose(0, 0, 2, 1, 1, 35, -9, 0, 1.05) },
        { ms: 560, pose: pose(0, -2, 4, 1, 1, 60, -42, 80, .98) },
        { ms: 550, pose: pose(0, -3, 0, 1, 1, 0, -105, 180, .75) },
        { ms: 600, pose: pose(0, -2, -4, 1, 1, -60, -42, 280, .98) },
        { ms: 550, pose: pose(0, 1, 0, 1.03, .97, -32, -9, 330, 1.05) },
        { ms: 500, pose: pose() }
      ];
    }
    return [
      { ms: 350, pose: pose(-7, 49, -5, 1, 1, 74, -25, -36) },
      { ms: 500, pose: pose(-5, 30, -4, 1, 1, 61, 10, -80, .92) },
      { ms: 420, pose: pose(-4, 29, 4, 1, 1, 46, -40, -140) },
      { ms: 430, pose: pose(-5, 38, -5, 1.03, .97, 28, 10, -205, .92) },
      { ms: 400, pose: pose(-4, 29, -3, .98, 1.02, 17, -23, -260) },
      { ms: 620, pose: pose(-1, 13, 3, .98, 1.03, 9, 5, -305, .94) },
      { ms: 720, pose: pose(0, -2, -2, 1, 1, 4, -11, -345) },
      { ms: 360, pose: pose() }
    ];
  }

  private choose(): void {
    if (this.action >= 0) return;
    const available: number[] = [0, 1, 2, 3].filter((n: number): boolean => n !== this.lastAction);
    const kind = available[Math.floor(Math.random() * available.length)];
    this.lastAction = kind;
    this.action = kind;
    this.settled = false;
    this.f = kind === 3 ? pose(-8, 82, -7, 1, 1, 91, -40) : pose();
    this.advance(this.steps(kind), 0, ++this.generation);
  }

  private advance(steps: PetStep[], index: number, token: number): void {
    if (token !== this.generation) return;
    if (index >= steps.length) {
      this.f = pose();
      this.action = -1;
      this.settled = true;
      this.timer = setTimeout((): void => {
        if (token === this.generation) this.settled = false;
      }, 1000);
      return;
    }
    const step = steps[index];
    // Each finite segment uses native ArkUI property animation. Cancels on disappearance.
    this.getUIContext().animateTo({ duration: step.ms, curve: Curve.EaseInOut }, (): void => {
      this.f = step.pose;
    });
    this.timer = setTimeout((): void => { this.advance(steps, index + 1, token); }, step.ms);
  }

  private message(): string {
    if (this.action === 0) return L(this.lang, '喵呜～ ♡', 'Meow~ ♡');
    if (this.action === 1) return L(this.lang, '看我的星环！', 'Watch my ring!');
    if (this.action === 2) return L(this.lang, '小星球，出发！', 'Go, little planet!');
    if (this.action === 3) return L(this.lang, '偷偷看一眼…', 'Just a peek…');
    if (this.settled) return L(this.lang, '接住啦！', 'Got it!');
    return this.connected ? L(this.lang, '喵，今天也顺利！', 'Meow, have a good day!') : L(this.lang, '休息一下…', 'Taking a break…');
  }

  @Builder private ring() {
    Stack({ alignContent: Alignment.TopStart }) {
      Image($r('app.media.clashh_logo')).width(130).height(130)
        .objectFit(ImageFit.Contain).position({ x: -54, y: -66 })
    }.width(22).height(22).borderRadius(11).clip(true)
      .shadow({ radius: 5, color: '#6687BCFF', offsetX: 0, offsetY: 0 })
  }

  build() {
    Column({ space: 2 }) {
      Stack({ alignContent: Alignment.TopStart }) {
        Stack({ alignContent: Alignment.TopStart }) {
          Image($r('app.media.clashh_logo')).width(96).height(96).objectFit(ImageFit.Contain)
          if (this.action >= 1) {
            Image($r('app.media.desktop_cat_cover')).width(96).height(96).objectFit(ImageFit.Contain)
          } else {
            Stack() { this.ring() }.width(22).height(22).position({ x: 37, y: 46 })
          }
        }.width(96).height(96).position({ x: 34, y: 50 })
          .translate({ x: this.f.x, y: this.f.y }).rotate({ angle: this.f.angle })
          .scale({ x: this.f.scaleX, y: this.f.scaleY })
        if (this.action >= 1) {
          Stack() {
            if (this.action === 2) {
              Image($r('app.media.desktop_cat_planet')).width(24).height(24).objectFit(ImageFit.Contain)
                .shadow({ radius: 5, color: '#6693C9FF', offsetX: 0, offsetY: 0 })
            } else {
              this.ring()
            }
          }.width(22).height(22).position({ x: 71, y: 96 })
            .translate({ x: this.f.ringX, y: this.f.ringY }).rotate({ angle: this.f.ringAngle })
            .scale({ x: this.f.ringScale, y: this.f.ringScale })
        }
        if (this.action === 0) {
          Text('♡').fontSize(27).fontWeight(FontWeight.Bold).fontColor('#F17C9F')
            .position({ x: 118, y: 46 }).opacity(this.f.heart)
            .translate({ x: 0, y: -15 * this.f.heart })
        }
      }.width(164).height(146).clip(true).scale({ x: this.narrow ? .62 : 1, y: this.narrow ? .62 : 1 })
      if (!this.narrow) {
        Text(this.message()).fontSize(Math.round(11 * this.fontScale)).fontColor(palette(this.dark).muted)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }.width('100%').padding({ bottom: 14 }).focusable(true).accessibilityText(L(this.lang, '点击猫猫随机互动', 'Play with ClashH cat'))
      .onClick((): void => { this.choose(); })
  }
}
