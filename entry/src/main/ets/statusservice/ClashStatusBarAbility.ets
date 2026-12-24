// Independent status-bar extension process: reads only the main process's language mirror, never ArkData.
import { UIExtensionContentSession, Want } from '@kit.AbilityKit';
import { StatusBarViewExtensionAbility } from '@kit.DeskTopExtensionKit';
import { readLanguageMirror, EffectiveLanguage } from '../desktop/DesktopPlatformShared';

const TAG: string = 'ClashStatusBarAbility';

interface StatusBarInitialState {
  language: EffectiveLanguage;
}

export default class ClashStatusBarAbility extends StatusBarViewExtensionAbility {
  onCreate(): void { console.info(TAG + ' onCreate'); }
  onSessionCreate(_want: Want, session: UIExtensionContentSession): void {
    console.info(TAG + ' onSessionCreate');
    try {
      const language: EffectiveLanguage = readLanguageMirror(this.context);
      const initial: StatusBarInitialState = { language: language };
      const storage: LocalStorage = new LocalStorage(initial);
      session.loadContent('pages/StatusBarPanel', storage);
    } catch (error) {
      console.error(TAG + ' loadContent failed: ' + (error ? JSON.stringify(error) : 'unknown'));
      throw error as Error;
    }
  }
  onForeground(): void { console.info(TAG + ' onForeground'); }
  onBackground(): void { console.info(TAG + ' onBackground'); }
  onSessionDestroy(_session: UIExtensionContentSession): void { console.info(TAG + ' onSessionDestroy'); }
  onDestroy(): void { console.info(TAG + ' onDestroy'); }
}
