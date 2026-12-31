import 'package:btchess/core/errors/app_exception.dart';
import 'package:btchess/core/errors/ble_exception.dart';
import 'package:btchess/core/utils/user_error_formatter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    UserErrorFormatter.setDebugMode(enabled: false);
  });

  group('UserErrorFormatter.formatError', () {
    test('returns generic text for internal exceptions when debug is off', () {
      final message = UserErrorFormatter.formatError(
        const AppException('Database write failed'),
        context: 'Save failed',
      );

      expect(message, UserErrorFormatter.genericErrorMessage);
    });

    test('returns actionable text for user-fixable exceptions when debug is off', () {
      final message = UserErrorFormatter.formatError(
        const BlePermissionException('Bluetooth permissions not granted'),
      );

      expect(message, 'Bluetooth permissions not granted');
    });

    test('includes technical detail when debug is on', () {
      UserErrorFormatter.setDebugMode(enabled: true);

      final message = UserErrorFormatter.formatError(
        const BleProtocolException('Protocol mismatch', errorCode: 0x10),
        context: 'Handshake failed',
      );

      expect(message, 'Handshake failed: BleProtocolException: Protocol mismatch (error: 0x10)');
    });
  });

  group('UserErrorFormatter.formatMessage', () {
    test('keeps user-fixable plain messages when debug is off', () {
      final message = UserErrorFormatter.formatMessage('Not your turn');

      expect(message, 'Not your turn');
    });

    test('simplifies non-actionable plain messages when debug is off', () {
      final message = UserErrorFormatter.formatMessage('An error occurred (0xff)');

      expect(message, UserErrorFormatter.genericErrorMessage);
    });

    test('maps iOS bluetooth not enabled wording to bluetooth-off message', () {
      final message = UserErrorFormatter.formatMessage('Bluetooth is not enabled');

      expect(message, 'Bluetooth is turned off');
    });

    test('maps device not found wording to a retry message', () {
      final message = UserErrorFormatter.formatMessage(
        'PlatformException(Exception, java.lang.Exception: Device not found, null)',
      );

      expect(message, 'Device temporarily unavailable. Retrying...');
    });

    test('maps bond/pair wording to pairing in-progress message', () {
      final message = UserErrorFormatter.formatMessage(
        'Bluetooth bond operation in progress',
      );

      expect(message, 'Bluetooth pairing in progress. Please complete pairing and wait.');
    });

    test('maps a rejected pairing to a retryable error', () {
      final message = UserErrorFormatter.formatMessage(
        'Pairing was cancelled or rejected',
      );

      expect(
        message,
        'Bluetooth pairing was cancelled or rejected. Please retry.',
      );
    });

    test('maps a pairing timeout to a retryable error', () {
      final message = UserErrorFormatter.formatMessage(
        'Pairing and reconnect timed out',
      );

      expect(message, 'Bluetooth pairing timed out. Please retry.');
    });

    test('does not blame pairing for a setup timeout', () {
      const expected =
          'Connection setup timed out. Keep both devices nearby and retry.';

      expect(
        UserErrorFormatter.formatMessage('Connection setup timed out'),
        expected,
      );
      expect(UserErrorFormatter.formatMessage(expected), expected);
    });

    test('keeps the unreachable device message', () {
      const message =
          'Could not reach the other device. Keep both devices nearby and retry.';

      expect(UserErrorFormatter.formatMessage(message), message);
    });

    test('maps a stale pairing to forget-device guidance', () {
      final message = UserErrorFormatter.formatMessage(
        'Stale pairing information. Forget this device on both phones, then scan again.',
      );

      expect(message, contains('Forget this device on both phones'));
    });
  });

  group('UserErrorFormatter.fixHintForMessage', () {
    test('returns guidance hint for bluetooth-off message', () {
      final hint = UserErrorFormatter.fixHintForMessage('Bluetooth is turned off');

      expect(hint, isNotNull);
      expect(hint, contains('Turn on Bluetooth'));
    });

    test('returns null for generic non-actionable message', () {
      final hint = UserErrorFormatter.fixHintForMessage('Something went wrong :(');

      expect(hint, isNull);
    });

    test('returns guidance for device-not-found message', () {
      final hint = UserErrorFormatter.fixHintForMessage('Device not found');

      expect(hint, isNotNull);
      expect(hint, contains('nearby'));
    });
  });
}
