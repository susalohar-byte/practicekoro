import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const configured = vi.hoisted(() => ({ value: false }));
vi.mock('@/lib/supabase', () => ({
  get isSupabaseConfigured() {
    return configured.value;
  },
}));

import { setDemoItem } from './demoStorage';

describe('setDemoItem', () => {
  beforeEach(() => localStorage.clear());
  afterEach(() => {
    configured.value = false;
  });

  it('keeps the list in the browser in demo mode', () => {
    setDemoItem('practicekoro_admin_coupons_v2', '[{"code":"A"}]');
    expect(localStorage.getItem('practicekoro_admin_coupons_v2')).toBe('[{"code":"A"}]');
  });

  it('writes nothing and removes an old copy when a real project is configured', () => {
    localStorage.setItem('practicekoro_admin_subscriptions_v2', '[{"email":"s@example.com"}]');
    configured.value = true;
    setDemoItem('practicekoro_admin_subscriptions_v2', '[{"email":"t@example.com"}]');
    expect(localStorage.getItem('practicekoro_admin_subscriptions_v2')).toBeNull();
  });
});
