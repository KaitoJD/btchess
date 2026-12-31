import 'dart:convert';

import 'package:ble_peripheral/ble_peripheral.dart';
import 'package:btchess/core/constants/ble_constants.dart';
import 'package:btchess/core/errors/ble_exception.dart';
import 'package:btchess/core/utils/user_error_formatter.dart';
import 'package:btchess/infrastructure/bluetooth/ble_host_transport.dart';
import 'package:btchess/infrastructure/bluetooth/ble_peripheral.dart';
import 'package:btchess/infrastructure/bluetooth/ble_setup.dart';
import 'package:btchess/infrastructure/bluetooth/connection_manager.dart' as cm;
import 'package:btchess/infrastructure/bluetooth/message_codec.dart';
import 'package:btchess/infrastructure/bluetooth/message_models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../mocks/fake_peripheral.dart';

void main() {
  late FakePeripheral peripheral;
  late BlePeripheralManager manager;

  setUp(() async {
    peripheral = FakePeripheral();
    BlePeripheral.setInstance(peripheral);
    manager = BlePeripheralManager();
    await manager.initialize();
    await manager.startAdvertising('pairing-test');
  });

  tearDown(() async {
    await manager.dispose();
  });

  void subscribe(String peer) => peripheral.emitSubscription(
    peer,
    BleConstants.stateNotifyCharacteristicUuid,
    isSubscribed: true,
  );

  test('does not expose a client until STATE_NOTIFY is subscribed', () async {
    final connected = <String>[];
    final phases = <BleSetupPhase>[];
    final connectedSub = manager.clientConnected.listen(connected.add);
    final phaseSub = manager.setupEvents.listen((event) {
      phases.add(event.phase);
    });

    peripheral.emitConnection('peer-1', isConnected: true);
    await _flushEvents();

    expect(manager.hasConnectedClient, isFalse);
    expect(connected, isEmpty);

    peripheral.emitSubscription(
      'peer-1',
      BleConstants.stateNotifyCharacteristicUuid,
      isSubscribed: true,
    );
    await _flushEvents();

    expect(manager.connectedClientId, 'peer-1');
    expect(connected, ['peer-1']);
    expect(phases, contains(BleSetupPhase.ready));

    await connectedSub.cancel();
    await phaseSub.cancel();
  });

  test('buffers one early handshake until the peer is ready', () async {
    const handshake = HandshakeMessage(
      messageId: 9,
      protocolVersion: BleConstants.protocolVersion,
      role: BleConstants.roleClient,
    );
    final received = manager.messages.first;

    final response = peripheral.emitWrite(
      'peer-1',
      BleConstants.controlCharacteristicUuid,
      const MessageCodec().encode(handshake),
    );

    expect(response?.status, 0);
    expect(manager.hasConnectedClient, isFalse);

    peripheral.emitSubscription(
      'peer-1',
      BleConstants.stateNotifyCharacteristicUuid,
      isSubscribed: true,
    );
    manager.deliverEarlyHandshake();

    expect(
      await received,
      isA<HandshakeMessage>()
          .having(
            (message) => message.messageId,
            'message id',
            handshake.messageId,
          )
          .having(
            (message) => message.protocolVersion,
            'protocol version',
            handshake.protocolVersion,
          )
          .having((message) => message.role, 'role', handshake.role)
          .having((message) => message.hostColor, 'host color', handshake.hostColor),
    );
  });

  group('host handshake through the real transport', () {
    late cm.ConnectionManager connection;
    late List<BleHostTransport> transports;
    late List<Object> errors;
    late List<HandshakeMessage> forwarded;

    WriteRequestResult? sendHello(String peer, int messageId) =>
        peripheral.emitWrite(
          peer,
          BleConstants.controlCharacteristicUuid,
          const MessageCodec().encode(
            HandshakeMessage(
              messageId: messageId,
              protocolVersion: BleConstants.protocolVersion,
              role: BleConstants.roleClient,
            ),
          ),
        );

    setUp(() {
      connection = cm.ConnectionManager();
      transports = [];
      errors = [];
      forwarded = [];
      manager.messages.listen((message) {
        if (message is HandshakeMessage) forwarded.add(message);
      });
      // Mirrors BluetoothController: the transport is only created once the
      // asynchronous client-connected event is delivered.
      manager.clientConnected.listen((_) async {
        final transport = BleHostTransport(manager);
        transports.add(transport);
        try {
          await connection.setupConnection(
            transport,
            handshakeTimeout: const Duration(milliseconds: 300),
          );
        } catch (error) {
          errors.add(error);
        }
      });
    });

    tearDown(() async {
      await connection.dispose();
      for (final transport in transports) {
        await transport.disconnect();
      }
    });

    test('completes when the handshake arrives before readiness', () async {
      expect(sendHello('peer-1', 1)?.status, 0);
      subscribe('peer-1');
      await _settle();

      expect(errors, isEmpty);
      expect(connection.isConnected, isTrue);
      expect(forwarded.map((m) => m.messageId), [1]);
    });

    // Issue 54: on some phones the host's pairing request does nothing, so
    // Android reports no bond at all or only that there is none.
    for (final bonds in [
      <BondState>[],
      [BondState.none],
    ]) {
      test('connects phones that never pair (bond events: $bonds)', () async {
        peripheral.emitConnection('peer-1', isConnected: true);
        for (final bond in bonds) {
          peripheral.emitBond('peer-1', bond);
        }
        await _settle();
        subscribe('peer-1');
        // Sent at once, before the host transport exists.
        expect(sendHello('peer-1', 1)?.status, 0);
        await _settle();

        expect(errors, isEmpty);
        expect(connection.isConnected, isTrue);
        expect(manager.connectedClientId, 'peer-1');
        expect(peripheral.advertising, isFalse);
      });
    }

    test('completes when the handshake arrives after readiness', () async {
      subscribe('peer-1');
      await _settle();
      expect(sendHello('peer-1', 1)?.status, 0);
      await _settle();

      expect(errors, isEmpty);
      expect(connection.isConnected, isTrue);
      expect(forwarded.map((m) => m.messageId), [1]);
    });

    test('completes while a previous transport is still subscribed', () async {
      sendHello('peer-1', 1);
      subscribe('peer-1');
      await _settle();
      expect(connection.isConnected, isTrue);

      peripheral.emitConnection('peer-1', isConnected: false);
      await _settle();
      expect(connection.isConnected, isFalse);

      await manager.startAdvertising('pairing-test');
      sendHello('peer-2', 2);
      subscribe('peer-2');
      await _settle();

      expect(errors, isEmpty);
      expect(connection.isConnected, isTrue);
      expect(forwarded.map((m) => m.messageId), [1, 2]);
    });

    test('discards the handshake when the link drops during setup', () async {
      sendHello('peer-1', 1);
      peripheral.emitConnection('peer-1', isConnected: false);
      peripheral.emitConnection('peer-1', isConnected: true);
      // The fresh handshake must be accepted in place of the stale one.
      expect(sendHello('peer-1', 2)?.status, 0);
      subscribe('peer-1');
      await _settle();

      expect(connection.isConnected, isTrue);
      expect(forwarded.map((m) => m.messageId), [2]);
    });

    test('discards the handshake when a ready peer disconnects', () async {
      sendHello('peer-1', 1);
      subscribe('peer-1');
      peripheral.emitConnection('peer-1', isConnected: false);
      await _settle();

      expect(forwarded, isEmpty);
      expect(connection.isConnected, isFalse);
    });

    test('discards the handshake when setup is cancelled', () async {
      sendHello('peer-1', 1);
      await manager.stopAdvertising();
      await manager.startAdvertising('pairing-test');
      subscribe('peer-1');
      await _settle();

      expect(forwarded, isEmpty);
      expect(connection.isConnected, isFalse);
    });
  });

  group('peer lifecycle without pairing', () {
    late List<BleSetupPhase> phases;
    late List<String> connected;
    late List<String> disconnected;

    void observe(BlePeripheralManager manager) {
      phases = [];
      connected = [];
      disconnected = [];
      manager.setupEvents.listen((event) => phases.add(event.phase));
      manager.clientConnected.listen(connected.add);
      manager.clientDisconnected.listen(disconnected.add);
    }

    setUp(() => observe(manager));

    test('bond changes never affect a ready peer', () async {
      peripheral.emitConnection('peer-1', isConnected: true);
      subscribe('peer-1');
      await _flushEvents();
      expect(phases.last, BleSetupPhase.ready);
      phases.clear();

      for (final bond in [
        BondState.bonding,
        BondState.none,
        BondState.bonding,
        BondState.bonded,
        BondState.none,
      ]) {
        peripheral.emitBond('peer-1', bond);
      }
      // Repeated setup callbacks are just as harmless during a game.
      peripheral.emitConnection('peer-1', isConnected: true);
      subscribe('peer-1');
      await _flushEvents();

      expect(phases, isEmpty);
      expect(disconnected, isEmpty);
      expect(connected, ['peer-1']);
      expect(manager.connectedClientId, 'peer-1');
    });

    test('shows a pairing the system started, whatever its result', () async {
      peripheral.emitConnection('peer-1', isConnected: true);
      peripheral.emitBond('peer-1', BondState.bonding);
      peripheral.emitBond('peer-1', BondState.none);
      subscribe('peer-1');
      await _flushEvents();

      expect(phases, [
        BleSetupPhase.connecting,
        BleSetupPhase.subscribing,
        BleSetupPhase.pairing,
        BleSetupPhase.subscribing,
        BleSetupPhase.ready,
      ]);
    });

    test('reports a real link loss of a ready peer once', () async {
      peripheral.emitConnection('peer-1', isConnected: true);
      subscribe('peer-1');
      await _flushEvents();
      phases.clear();

      // The order the Android plugin sends.
      peripheral.emitConnection('peer-1', isConnected: false);
      peripheral.emitSubscription(
        'peer-1',
        BleConstants.stateNotifyCharacteristicUuid,
        isSubscribed: false,
      );
      peripheral.emitBond('peer-1', BondState.none);
      await _flushEvents();

      expect(manager.hasConnectedClient, isFalse);
      expect(disconnected, ['peer-1']);
      expect(phases, isEmpty);
    });

    for (final next in ['peer-1', 'peer-2']) {
      test('a peer that drops before ready is replaced by $next', () async {
        final starts = peripheral.advertisingStarts;
        peripheral.emitConnection('peer-1', isConnected: true);
        peripheral.emitBond('peer-1', BondState.bonding);
        peripheral.emitConnection('peer-1', isConnected: false);
        await _flushEvents();

        // Cancelled is shown as waiting for an opponent, without an error.
        expect(phases.last, BleSetupPhase.cancelled);
        expect(disconnected, isEmpty);

        peripheral.emitConnection(next, isConnected: true);
        subscribe(next);
        await _flushEvents();

        expect(connected, [next]);
        expect(peripheral.advertisingStarts, starts);
      });
    }

    group('setup deadline', () {
      late BlePeripheralManager hurried;

      setUp(() async {
        hurried = BlePeripheralManager(
          setupTimeout: const Duration(milliseconds: 150),
        );
        await hurried.initialize();
        await hurried.startAdvertising('deadline-test');
        observe(hurried);
      });

      tearDown(() => hurried.dispose());

      Future<void> pause(int milliseconds) =>
          Future<void>.delayed(Duration(milliseconds: milliseconds));

      for (final (bond, reason) in [
        (BondState.none, 'Connection setup timed out'),
        (BondState.bonding, 'Pairing timed out'),
      ]) {
        test('frees the slot and reports "$reason"', () async {
          final failed = hurried.setupEvents.firstWhere(
            (event) => event.phase == BleSetupPhase.failed,
          );
          final starts = peripheral.advertisingStarts;
          peripheral.emitConnection('peer-1', isConnected: true);
          peripheral.emitBond('peer-1', bond);

          expect((await failed).reason, reason);
          await _settle();
          expect(peripheral.advertisingStarts, starts + 1);

          peripheral.emitConnection('peer-2', isConnected: true);
          subscribe('peer-2');
          expect(hurried.connectedClientId, 'peer-2');
        });
      }

      test('of a released peer does not end the next attempt', () async {
        peripheral.emitConnection('peer-1', isConnected: true);
        await pause(90);
        peripheral.emitConnection('peer-1', isConnected: false);
        peripheral.emitConnection('peer-2', isConnected: true);
        // Past the first deadline, before the second.
        await pause(90);
        expect(phases, isNot(contains(BleSetupPhase.failed)));

        subscribe('peer-2');
        await pause(150);
        expect(hurried.connectedClientId, 'peer-2');
        expect(phases.last, BleSetupPhase.ready);
      });
    });
  });

  test('an unsubscribe does not open a session or revive a link', () async {
    final phases = <BleSetupPhase>[];
    manager.setupEvents.listen((event) => phases.add(event.phase));
    void unsubscribe() => peripheral.emitSubscription(
      'peer-1',
      BleConstants.stateNotifyCharacteristicUuid,
      isSubscribed: false,
    );

    unsubscribe();
    await _flushEvents();
    expect(phases, isEmpty);

    peripheral.emitConnection('peer-1', isConnected: true);
    peripheral.emitConnection('peer-1', isConnected: false);
    unsubscribe();
    await _flushEvents();
    expect(phases.last, BleSetupPhase.cancelled);
  });

  test(
    'ignores a second peer and stale callbacks after cancellation',
    () async {
      final connected = <String>[];
      final connectedSub = manager.clientConnected.listen(connected.add);

      peripheral.emitConnection('peer-1', isConnected: true);
      peripheral.emitConnection('peer-2', isConnected: true);
      peripheral.emitSubscription(
        'peer-2',
        BleConstants.stateNotifyCharacteristicUuid,
        isSubscribed: true,
      );
      peripheral.emitSubscription(
        'peer-1',
        BleConstants.stateNotifyCharacteristicUuid,
        isSubscribed: true,
      );
      await _flushEvents();

      expect(connected, ['peer-1']);

      await manager.stopAdvertising();
      peripheral.emitConnection('peer-1', isConnected: true);
      peripheral.emitSubscription(
        'peer-1',
        BleConstants.stateNotifyCharacteristicUuid,
        isSubscribed: true,
      );
      await _flushEvents();

      expect(manager.hasConnectedClient, isFalse);
      expect(connected, ['peer-1']);

      await connectedSub.cancel();
    },
  );

  group('advertised name', () {
    for (final (gameName, advertised) in [
      ('BTChess_Game', 'BTChess-BTChess_Game'),
      ('12345678901234', 'BTChess-12345678901234'),
      ('123456789012345', 'BTChess-12345678901234'),
      // These letters take 2 or 3 bytes each.
      ('Ván cờ của Nam', 'BTChess-Ván cờ củ'),
      ('Game của tôi x', 'BTChess-Game của tô'),
      // The limit falls inside the "ỳ".
      ('Cờ của Quỳnh', 'BTChess-Cờ của Qu'),
      // No space is left at the end; clients would not see it either.
      ('1234567890123 x', 'BTChess-1234567890123'),
      ('123456789012♟♟', 'BTChess-123456789012'),
      ('123456789012😀', 'BTChess-123456789012'),
    ]) {
      test('of "$gameName" fits into the advertisement', () async {
        await manager.stopAdvertising();
        await manager.startAdvertising(gameName);

        expect(peripheral.advertisedName, advertised);
        expect(utf8.encode(advertised).length, lessThanOrEqualTo(22));
      });
    }
  });

  group('teardown', () {
    late List<String> connected;
    late List<String> disconnected;
    late List<String> failures;

    setUp(() {
      connected = [];
      disconnected = [];
      failures = [];
      manager.clientConnected.listen(connected.add);
      manager.clientDisconnected.listen(disconnected.add);
      manager.advertisingFailures.listen(failures.add);
      peripheral.calls.clear();
    });

    test('becoming ready stops the advertiser but keeps the peer', () async {
      peripheral.emitConnection('peer-1', isConnected: true);
      subscribe('peer-1');
      await _settle();

      expect(peripheral.calls, ['stopAdvertising']);
      expect(manager.connectedClientId, 'peer-1');
    });

    test('leaving stops an advertiser that did not stop earlier', () async {
      peripheral.stopError = Exception('busy');
      subscribe('peer-1');
      await _settle();
      expect(peripheral.advertising, isTrue);

      peripheral.stopError = null;
      await manager.stopAdvertising();
      expect(peripheral.advertising, isFalse);
    });

    test('a lobby closed by Bluetooth does not come back with it', () async {
      peripheral.emitBluetooth(false);
      await manager.stopAdvertising();
      peripheral.calls.clear();
      peripheral.emitBluetooth(true);
      await _settle();
      peripheral.emitBluetooth(true);
      await _settle();

      expect(peripheral.calls, ['stopAdvertising']);
    });

    test('stopping releases a ready peer, once', () async {
      subscribe('peer-1');
      await _settle();
      peripheral.calls.clear();

      await manager.stopAdvertising();
      await manager.stopAdvertising();

      expect(peripheral.calls, ['disconnectPeer']);
      expect(manager.hasConnectedClient, isFalse);
    });

    test('a released peer that keeps pinging does not take the slot', () async {
      subscribe('peer-1');
      await _settle();
      await manager.stopAdvertising();
      await manager.startAdvertising('next');

      peripheral.emitWrite(
        'peer-1',
        BleConstants.controlCharacteristicUuid,
        const MessageCodec().encode(
          const PingMessage(messageId: 5, timestamp: 1),
        ),
      );
      subscribe('peer-2');
      await _settle();

      expect(connected, ['peer-1', 'peer-2']);
    });

    test('a client that vanished unnoticed does not block a new lobby', () async {
      subscribe('peer-1');
      await _settle();

      await manager.startAdvertising('next');
      subscribe('peer-2');
      await _settle();

      expect(connected, ['peer-1', 'peer-2']);
      expect(manager.connectedClientId, 'peer-2');
    });

    test('Bluetooth off ends the session, and hosting works again', () async {
      subscribe('peer-1');
      await _settle();

      peripheral.emitBluetooth(false);
      await _settle();
      expect(disconnected, ['peer-1']);
      expect(manager.hasConnectedClient, isFalse);
      peripheral.calls.clear();

      peripheral.emitBluetooth(true);
      await manager.initialize();
      await manager.startAdvertising('next');
      expect(peripheral.calls, ['clearServices', 'addService']);
      expect(peripheral.advertising, isTrue);

      subscribe('peer-1');
      await _settle();
      expect(connected, ['peer-1', 'peer-1']);
    });

    test('Bluetooth off during initialization does not count as ready', () async {
      peripheral.emitBluetooth(false);
      peripheral.onAddService = () => peripheral.emitBluetooth(false);
      await expectLater(
        manager.initialize(),
        throwsA(
          isA<BleConnectionException>().having(
            UserErrorFormatter.formatError,
            'text',
            'Bluetooth is turned off',
          ),
        ),
      );

      peripheral.onAddService = () {};
      peripheral.emitBluetooth(true);
      peripheral.calls.clear();
      await manager.initialize();
      expect(peripheral.calls, ['clearServices', 'addService']);
    });

    test('a failed start is reported, and can be retried', () async {
      peripheral.emitAdvertisingFailure('Too many advertisers');
      await _settle();
      expect(failures, hasLength(1));

      final starts = peripheral.advertisingStarts;
      await manager.startAdvertising('next');
      expect(peripheral.advertisingStarts, starts + 1);
    });

    test('a normal stop is not a failure', () async {
      await manager.stopAdvertising();
      await _settle();

      expect(peripheral.calls, ['stopAdvertising']);
      expect(failures, isEmpty);
    });
  });
}

Future<void> _flushEvents() => Future<void>.delayed(Duration.zero);

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 50));
