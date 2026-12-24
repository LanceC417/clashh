// PC/2in1 is a distinct device class, not simply a wide tablet.
export const DESKTOP_RAIL_WIDTH: number = 204;
export const DESKTOP_RAIL_MIN_WINDOW: number = 840;
export const DESKTOP_SPLIT_MIN_WINDOW: number = 1040;
export const DESKTOP_OVERVIEW_WIDTH: number = 360;
export const DESKTOP_OVERVIEW_COMPACT_WIDTH: number = 300;

export function desktopOverviewWidth(width: number): number {
  return width >= 1200 ? DESKTOP_OVERVIEW_WIDTH : DESKTOP_OVERVIEW_COMPACT_WIDTH;
}

export function isDesktopDevice(deviceType: string): boolean {
  return deviceType === '2in1';
}

export function useDesktopRail(desktop: boolean, width: number): boolean {
  return desktop && Number.isFinite(width) && width >= DESKTOP_RAIL_MIN_WINDOW;
}

export function useDesktopSplit(desktop: boolean, width: number): boolean {
  return useDesktopRail(desktop, width) && width >= DESKTOP_SPLIT_MIN_WINDOW;
}

// Explicit remaining width avoids ArkUI List's match-parent width overflowing a Row.
export function desktopProxyWidth(width: number): number {
  return Math.max(0, Math.min(width - DESKTOP_RAIL_WIDTH, 1440) -
    desktopOverviewWidth(width) - 16 - 40);
}
