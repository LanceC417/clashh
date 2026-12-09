import { LengthMetrics, TextModifier, uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';

/** 只调整 ArkUI 原生导航栏；返回按钮、手势和系统回退均由 Navigation 处理。 */
export function immersiveDestinationTitle(): NavigationTitleOptions {
  const titleText: TextModifier = new TextModifier();
  titleText.fontSize(20);
  titleText.fontWeight(FontWeight.Bold);
  titleText.fontColor($r('app.color.text_primary'));
  const options: NavigationTitleOptions = {
    backgroundColor: $r('app.color.background'),
    paddingStart: LengthMetrics.vp(12),
    mainTitleModifier: titleText
  };
  // SDK 23–25 保留系统原生外观；无系统材质能力时也不创建模拟材质。
  if (deviceInfo.sdkApiVersion >= 26 && deviceInfo.apiAvailable('26.0.0')) {
    try {
      if (uiMaterial.isImmersiveMaterialSupported()) {
        options.systemMaterial = new uiMaterial.ImmersiveMaterial({
          style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
          interactive: true,
          lightEffect: {}
        });
      }
    } catch (_error) {
      // 仅退回原生默认标题栏材质，不中断页面构建。
    }
  }
  return options;
}

/** 将实际目标栈状态映射为浮动胶囊可见性；包括系统返回、手势和代码出栈。 */
export function observeDestinationVisibility(
  stack: NavPathStack, onDestinationVisibilityChanged: (visible: boolean) => void
): void {
  stack.setInterception({
    willShow: (_from: NavDestinationContext | NavBar, to: NavDestinationContext | NavBar,
      _operation: NavigationOperation, _isAnimated: boolean): void => {
      onDestinationVisibilityChanged(to !== 'navBar');
    }
  });
}
