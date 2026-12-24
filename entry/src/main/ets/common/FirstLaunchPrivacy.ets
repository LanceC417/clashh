import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';

export const PRIVACY_ACCEPTED_EVENT: string = 'appPrivacyAccepted';
const STORE: string = 'app_first_launch_privacy';
const KEY: string = 'acceptedPolicyVersion';
const POLICY_VERSION: number = 1;

// Only explicit consent to this policy version can unlock business initialization.
export function hasAcceptedPrivacy(context: common.Context): boolean {
  try {
    try { preferences.removePreferencesFromCacheSync(context, STORE); } catch (_) {}
    const store = preferences.getPreferencesSync(context, { name: STORE });
    return store.getSync(KEY, 0) === POLICY_VERSION;
  } catch (err) {
    return false;
  }
}

export async function acceptPrivacy(context: common.Context): Promise<void> {
  try {
    const store = await preferences.getPreferences(context, STORE);
    await store.put(KEY, POLICY_VERSION);
    try {
      await store.flush();
    } catch (err) {
      try { await store.put(KEY, 0); } catch (_) {}
      throw err as Error;
    }
  } catch (err) {
    throw err as Error;
  }
}
