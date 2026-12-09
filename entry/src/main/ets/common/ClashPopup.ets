import { deviceInfo } from '@kit.BasicServicesKit';
import { display, promptAction, UIContext, uiMaterial, window } from '@kit.ArkUI';

function immersivePopupMaterial(): SystemUiMaterial | undefined {
  if (deviceInfo.sdkApiVersion >= 26 && deviceInfo.apiAvailable('26.0.0')) {
    try {
      if (uiMaterial.isImmersiveMaterialSupported()) {
        return new uiMaterial.ImmersiveMaterial({
          // 轻提示和模态共用折射更明显的超薄样式。
          // 这里是材质样式而非算力档位，实际材质等级由设备决定。
          style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
          applyShadow: true,
        });
      }
    } catch (_) {
      // 系统能力降级不阻断实际业务操作。
    }
  }
  return undefined;
}

async function toastOffsetPx(context: UIContext): Promise<number> {
  try {
    const abilityContext = context.getHostContext();
    if (abilityContext) {
      const host = await window.getLastWindow(abilityContext);
      const bounds = host.getWindowProperties().windowRect;
      const system = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const cutout = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const nav = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const keyboard = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD);
      const top = Math.max(system.topRect.height, cutout.topRect.height);
      const bottom = Math.max(system.bottomRect.height, nav.bottomRect.height, keyboard.bottomRect.height);
      // TOP 以系统上安全区为起点；offset 只接受 px，无需再加 top。
      return Math.max(0, Math.round((bounds.height - top - bottom) / 3 - context.vp2px(18)));
    }
  } catch (_) {
    // 当前窗口尚未准备好时保留上方三分之一，不回到底部提示。
  }
  try {
    return Math.max(0, Math.round(display.getDefaultDisplaySync().height / 3 - context.vp2px(18)));
  } catch (_) {
    return 0;
  }
}

export function showClashToast(context: UIContext, message: ResourceStr): void {
  void (async (): Promise<void> => {
    const offset = await toastOffsetPx(context);
    const options: promptAction.ShowToastOptions = {
      message, duration: 2000, alignment: Alignment.Top, offset: { dx: 0, dy: offset },
    };
    const prompt = context.getPromptAction();
    const material = immersivePopupMaterial();
    if (material !== undefined) {
      options.systemMaterial = material;
      try {
        prompt.showToast(options);
        return;
      } catch (_) {
        options.systemMaterial = undefined;
      }
    }
    try { prompt.showToast(options); } catch (_) {}
  })().catch(() => {});
}

export function clashDialogMaterial(): SystemUiMaterial | undefined {
  return immersivePopupMaterial();
}

/** Modal confirmations and selections preserve their native button results and centered reading flow. */
export function showClashDialog(context: UIContext,
  options: promptAction.ShowDialogOptions): Promise<promptAction.ShowDialogSuccessResponse> {
  const prompt = context.getPromptAction();
  options.alignment = DialogAlignment.Center;
  const material = clashDialogMaterial();
  if (material !== undefined) {
    options.systemMaterial = material;
    try {
      return prompt.showDialog(options);
    } catch (_) {
      options.systemMaterial = undefined;
    }
  }
  return prompt.showDialog(options);
}
