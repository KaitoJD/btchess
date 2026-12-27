import 'dart:typed_data';

import 'package:ble_peripheral/ble_peripheral.dart';
import 'package:btchess/core/constants/ble_constants.dart';
import 'package:btchess/infrastructure/bluetooth/ble_host_transport.dart';
import 'package:btchess/infrastructure/bluetooth/ble_peripheral.dart';
import 'package:btchess/infrastructure/bluetooth/ble_setup.dart';
import 'package:btchess/infrastructure/bluetooth/connection_manager.dart' as cm;
import 'package:btchess/infrastructure/bluetooth/message_codec.dart';
import 'package:btchess/infrastructure/bluetooth/message_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late _FakePeripheral peripheral;
  late BlePeripheralManager manager;

  setUp(() async {
    peripheral = _FakePeripheral();
    BlePeripheral.setInstance(peripheral);
    manager = BlePeripheralManager();
    await manager.initialize();
    await manager.startAdvertising('pairing-test');
  });

  tearDown(() async {
    await manager.dispose();
  });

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

    void subscribe(String peer) => peripheral.emitSubscription(
      peer,
      BleConstants.stateNotifyCharacteristicUuid,
      isSubscribed: true,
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

  group('bond lost while the link is live', () {
    // The order the Android plugin sends: link, subscription, then bond.
    void loseBond(String peer) {
      peripheral.emitConnection(peer, isConnected: false);
      peripheral.emitSubscription(
        peer,
        BleConstants.stateNotifyCharacteristicUuid,
        isSubscribed: false,
      );
      peripheral.emitBond(peer, BondState.none);
    }

    late List<BleSetupPhase> phases;
    late List<String> disconnected;

    setUp(() {
      phases = [];
      disconnected = [];
      manager.setupEvents.listen((event) => phases.add(event.phase));
      manager.clientDisconnected.listen(disconnected.add);
    });

    test('disconnects a ready peer once without a pairing phase', () async {
      peripheral.emitConnection('peer-1', isConnected: true);
      peripheral.emitBond('peer-1', BondState.bonded);
      peripheral.emitSubscription(
        'peer-1',
        BleConstants.stateNotifyCharacteristicUuid,
        isSubscribed: true,
      );
      await _flushEvents();
      expect(manager.hasConnectedClient, isTrue);
      phases.clear();

      loseBond('peer-1');
      await _flushEvents();

      expect(manager.hasConnectedClient, isFalse);
      expect(disconnected, ['peer-1']);
      expect(phases, isEmpty);
    });

    test('fails a peer that was pairing and accepts the next one', () async {
      peripheral.emitConnection('peer-1', isConnected: true);
      peripheral.emitBond('peer-1', BondState.bonding);
      loseBond('peer-1');
      await _flushEvents();

      expect(phases.last, BleSetupPhase.failed);
      expect(peripheral.advertising, isTrue);
      expect(disconnected, isEmpty);

      peripheral.emitConnection('peer-2', isConnected: true);
      peripheral.emitSubscription(
        'peer-2',
        BleConstants.stateNotifyCharacteristicUuid,
        isSubscribed: true,
      );
      expect(manager.connectedClientId, 'peer-2');
    });

    test('fails an already bonded peer that was not ready yet', () async {
      peripheral.emitConnection('peer-1', isConnected: true);
      peripheral.emitBond('peer-1', BondState.bonded);
      loseBond('peer-1');
      await _flushEvents();

      expect(phases.last, BleSetupPhase.failed);
      expect(peripheral.advertising, isTrue);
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
    expect(phases.last, BleSetupPhase.awaitingReconnect);
  });

  test('keeps a pairing attempt alive across a bonding disconnect', () async {
    final phases = <BleSetupPhase>[];
    final phaseSub = manager.setupEvents.listen((event) {
      phases.add(event.phase);
    });

    peripheral.emitConnection('peer-1', isConnected: true);
    peripheral.emitBond('peer-1', BondState.bonding);
    peripheral.emitConnection('peer-1', isConnected: false);
    peripheral.emitBond('peer-1', BondState.bonded);
    peripheral.emitConnection('peer-1', isConnected: true);
    peripheral.emitSubscription(
      'peer-1',
      BleConstants.stateNotifyCharacteristicUuid,
      isSubscribed: true,
    );
    await _flushEvents();

    expect(manager.hasConnectedClient, isTrue);
    expect(
      phases,
      containsAllInOrder(<BleSetupPhase>[
        BleSetupPhase.connecting,
        BleSetupPhase.pairing,
        BleSetupPhase.awaitingReconnect,
        BleSetupPhase.subscribing,
        BleSetupPhase.ready,
      ]),
    );

    await phaseSub.cancel();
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
}

Future<void> _flushEvents() => Future<void>.delayed(Duration.zero);

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 50));

class _FakePeripheral extends BlePeripheralInterface {
  bool advertising = false;
  WriteRequestCallback? _writeRequest;
  BondStateCallback? _bondStateChange;
  CharacteristicSubscriptionChangeCallback? _subscriptionChange;
  ConnectionStateChangeCallback? _connectionStateChange;

  @override
  Future<void> addService(BleService service, {Duration? timeout}) async {}

  @override
  Future<bool> askBlePermission() async => true;

  @override
  Future<void> clearServices() async {}

  @override
  Future<List<String>> getServices() async => const <String>[];

  @override
  Future<void> initialize() async {}

  @override
  Future<bool?> isAdvertising() async => advertising;

  @override
  Future<bool> isSupported() async => true;

  @override
  Future<void> removeService(String serviceId) async {}

  @override
  void setAdvertisingStatusUpdateCallback(
    AdvertisementStatusUpdateCallback callback,
  ) {}

  @override
  void setBleStateChangeCallback(BleStateCallback callback) {}

  @override
  void setBondStateChangeCallback(BondStateCallback callback) {
    _bondStateChange = callback;
  }

  @override
  void setCharacteristicSubscriptionChangeCallback(
    CharacteristicSubscriptionChangeCallback callback,
  ) {
    _subscriptionChange = callback;
  }

  @override
  void setConnectionStateChangeCallback(
    ConnectionStateChangeCallback callback,
  ) {
    _connectionStateChange = callback;
  }

  @override
  void setMtuChangeCallback(MtuChangeCallback callback) {}

  @override
  void setReadRequestCallback(ReadRequestCallback _) {}

  @override
  void setServiceAddedCallback(ServiceAddedCallback callback) {}

  @override
  void setWriteRequestCallback(WriteRequestCallback callback) {
    _writeRequest = callback;
  }

  @override
  Future<void> startAdvertising({
    required List<String> services,
    String? localName,
    int? timeout,
    ManufacturerData? manufacturerData,
    bool addManufacturerDataInScanResponse = false,
  }) async {
    advertising = true;
  }

  @override
  Future<void> stopAdvertising() async {
    advertising = false;
  }

  @override
  Future<void> updateCharacteristic({
    required String characteristicId,
    required Uint8List value,
    String? deviceId,
  }) async {}

  void emitConnection(String deviceId, {required bool isConnected}) {
    _connectionStateChange?.call(deviceId, isConnected);
  }

  void emitBond(String deviceId, BondState state) {
    _bondStateChange?.call(deviceId, state);
  }

  void emitSubscription(
    String deviceId,
    String characteristicId, {
    required bool isSubscribed,
  }) {
    _subscriptionChange?.call(deviceId, characteristicId, isSubscribed, null);
  }

  WriteRequestResult? emitWrite(
    String deviceId,
    String characteristicId,
    Uint8List value,
  ) {
    return _writeRequest?.call(deviceId, characteristicId, 0, value);
  }
}
