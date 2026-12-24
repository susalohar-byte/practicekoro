import { isSupabaseConfigured } from '@/lib/supabase';

/**
 * Browser copy of an admin list, for the demo mode that runs without a Supabase project.
 *
 * With a real project the list comes from the database every time, and it holds student
 * and payment data that must not sit in localStorage on a shared or lost computer. There
 * the write is skipped and a copy left by an earlier version is removed.
 */
export function setDemoItem(key: string, json: string): void {
  try {
    if (isSupabaseConfigured) {
      localStorage.removeItem(key);
      return;
    }
    localStorage.setItem(key, json);
  } catch {
    /* storage unavailable (private mode, quota): the list still works in memory */
  }
}
