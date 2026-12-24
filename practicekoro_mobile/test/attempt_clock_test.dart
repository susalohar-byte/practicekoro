import 'package:flutter_test/flutter_test.dart';
import 'package:practicekoro_mobile/data/repositories/attempt_repository.dart';

void main() {
  final started = DateTime.utc(2026, 12, 24, 10, 0, 0);
  final serverNow = DateTime.utc(2026, 12, 24, 10, 20, 0);

  int secondsLeft(DateTime deviceNow, {DateTime? server}) => ServerAttempt(
    id: 'a',
    startedAt: AttemptRepository.onDeviceClock(
      started,
      serverNow: server,
      deviceNow: deviceNow,
    ),
    durationMinutes: 60,
  ).secondsLeft(deviceNow);

  test('time left follows the server when the phone clock is right', () {
    expect(secondsLeft(serverNow, server: serverNow), 40 * 60);
  });

  test('a phone clock 15 minutes fast does not end the test early', () {
    final fast = serverNow.add(const Duration(minutes: 15));
    expect(secondsLeft(fast, server: serverNow), 40 * 60);
  });

  test('a phone clock 15 minutes slow does not add time', () {
    final slow = serverNow.subtract(const Duration(minutes: 15));
    expect(secondsLeft(slow, server: serverNow), 40 * 60);
  });

  test('without server_time the start is used as it is', () {
    expect(secondsLeft(serverNow), 40 * 60);
  });
}
