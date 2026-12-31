import 'package:btchess/core/constants/ble_constants.dart';
import 'package:btchess/core/constants/timing_constants.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BLE timing and scan constants', () {
    test('uses faster scan fallback delay for cross-platform discovery', () {
      expect(BleConstants.scanFallbackDelaySeconds, 3);
    });

    test('uses extended handshake timeout for cross-platform handshaking', () {
      expect(TimingConstants.handshakeTimeoutMs, 45000);
    });

    test('keeps pairing and reconnect inside the client setup deadline', () {
      expect(TimingConstants.connectionSetupTimeoutMs, 90000);
      expect(TimingConstants.pairingReconnectTimeoutMs, 30000);
      expect(
        TimingConstants.pairingWaitTimeoutMs +
            TimingConstants.pairingReconnectTimeoutMs,
        lessThan(TimingConstants.connectionSetupTimeoutMs),
      );
    });

    test('lets a client finish waiting for pairing before the host gives up',
        () {
      expect(
        TimingConstants.hostSetupTimeoutMs,
        greaterThan(TimingConstants.pairingWaitTimeoutMs),
      );
      expect(
        TimingConstants.hostSetupTimeoutMs,
        lessThan(TimingConstants.connectionSetupTimeoutMs),
      );
    });
  });
}
