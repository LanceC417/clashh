export interface ScrollInsets {
  top: number;
  bottom: number;
}

interface ViewportEdges {
  top: number;
  bottom: number;
}

/** Measures layout, not pixels/opacity. Both Area callbacks report coordinates in the same window (vp). */
export class EdgeToEdgeScroll {
  private safe?: ViewportEdges;
  private scroll?: ViewportEdges;
  private insets: ScrollInsets = { top: 0, bottom: 0 };
  private onChange: (insets: ScrollInsets) => void;

  constructor(onChange: (insets: ScrollInsets) => void) {
    this.onChange = onChange;
  }

  measureSafe(area: Area): void {
    this.safe = this.edges(area);
    this.publish();
  }

  measureScroll(area: Area): void {
    this.scroll = this.edges(area);
    this.publish();
  }

  private edges(area: Area): ViewportEdges | undefined {
    const top = Number.parseFloat('' + area.globalPosition.y);
    const height = Number.parseFloat('' + area.height);
    if (!Number.isFinite(top) || !Number.isFinite(height) || height <= 0) {
      return undefined;
    }
    return { top, bottom: top + height };
  }

  private publish(): void {
    const safe = this.safe;
    const scroll = this.scroll;
    if (safe === undefined || scroll === undefined) {
      return;
    }
    const top = Math.max(0, Math.ceil(safe.top - scroll.top));
    const bottom = Math.max(0, Math.ceil(scroll.bottom - safe.bottom));
    // During viewport resizing the two Area notifications may observe different layout frames.
    if (top > 128 || bottom > 128 || (this.insets.top === top && this.insets.bottom === bottom)) {
      return;
    }
    this.insets = { top, bottom };
    this.onChange(this.insets);
  }
}
