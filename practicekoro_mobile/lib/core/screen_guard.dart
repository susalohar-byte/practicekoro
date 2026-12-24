import 'package:flutter/services.dart';

/// Blocks screenshots and screen recording (Android FLAG_SECURE) while a test is
/// on screen, so a live paper cannot be captured and passed around.
class ScreenGuard {
  const ScreenGuard._();

  static const _channel = MethodChannel('practicekoro/screen_guard');

  static Future<void> setSecure(bool on) async {
    try {
      await _channel.invokeMethod<void>('setSecure', {'on': on});
    } catch (_) {
      // No handler on this platform (tests, web, iOS): nothing to protect with.
    }
  }
}
