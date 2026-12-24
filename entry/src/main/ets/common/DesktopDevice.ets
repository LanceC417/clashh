import { KeyCode } from '@kit.InputKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { isDesktopDevice } from './DesktopLayout';

// Device class does not change on resize; actual window size is measured by Index.
export const DESKTOP_DEVICE: boolean = isDesktopDevice(deviceInfo.deviceType);


// Used only for focusable custom rows, never for native Buttons.
// Consume both phases, execute on key-up once (held keys must not repeatedly select).
export function desktopActivate(event: KeyEvent, action: () => void): boolean {
  if (!DESKTOP_DEVICE || (event.keyCode !== KeyCode.KEYCODE_ENTER &&
    event.keyCode !== KeyCode.KEYCODE_NUMPAD_ENTER && event.keyCode !== KeyCode.KEYCODE_SPACE)) return false;
  if (event.type === KeyType.Up) action();
  return true;
}
