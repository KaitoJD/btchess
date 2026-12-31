import 'dart:async';
import 'package:btchess/core/errors/ble_exception.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:btchess/core/constants/ble_constants.dart';
import 'package:btchess/core/constants/timing_constants.dart';
import 'package:btchess/infrastructure/bluetooth/ble_transport.dart';
import 'package:btchess/infrastructure/bluetooth/connection_manager.dart';
import 'package:btchess/infrastructure/bluetooth/message_models.dart';

class _FakeHostTransport implements BleTransport {
  final StreamController<BleMessage> _messages =
      StreamController<BleMessage>.broadcast();

  final List<MoveMessage> sentMoves = <MoveMessage>[];
  final List<BleMessage> sentControl = <BleMessage>[];
  final List<BleMessage> sentStateNotifications = <BleMessage>[];
  Future<void> Function() onStateNotification = () async {};

  @override
  Stream<BleMessage> get messages => _messages.stream;

  @override
  bool get isHost => true;

  @override
  String get deviceName => 'FakeHost';

  void emit(BleMessage message) {
    _messages.add(message);
  }

  @override
  Future<void> sendMove(MoveMessage message) async {
    sentMoves.add(message);
  }

  @override
  Future<void> sendControl(BleMessage message) async {
    sentControl.add(message);
  }

  @override
  Future<void> sendStateNotification(BleMessage message) async {
    sentStateNotifications.add(message);
    await onStateNotification();
  }

  @override
  Future<void> disconnect() async {
    if (!_messages.isClosed) {
      await _messages.close();
    }
  }
}

class _FakeClientTransport implements BleTransport {
  _FakeClientTransport({required this.respondImmediately});

  final bool respondImmediately;
  final List<BleMessage> sentControl = <BleMessage>[];
  int disconnects = 0;
  final StreamController<BleMessage> _messages =
      StreamController<BleMessage>.broadcast();

  @override
  Stream<BleMessage> get messages => _messages.stream;

  @override
  bool get isHost => false;

  @override
  String get deviceName => 'FakeClient';

  void fail() => _messages.addError(StateError('link lost'));

  void emit(BleMessage message) {
    _messages.add(message);
  }

  @override
  Future<void> sendMove(MoveMessage message) async {}

  @override
  Future<void> sendControl(BleMessage message) async {
    sentControl.add(message);
    if (respondImmediately && message is HandshakeMessage) {
      // Emulate a host that responds as soon as it receives the client handshake.
      emit(
        const HandshakeMessage(
          messageId: 2,
          protocolVersion: BleConstants.protocolVersion,
          role: BleConstants.roleHost,
          hostColor: 0x01,
        ),
      );
    }
  }

  @override
  Future<void> sendStateNotification(BleMessage message) async {}

  @override
  Future<void> disconnect() async {
    disconnects++;
    if (!_messages.isClosed) {
      await _messages.close();
    }
  }
}

class _EagerHostHandshakeTransport implements BleTransport {
  _EagerHostHandshakeTransport() {
    _messages = StreamController<BleMessage>.broadcast(
      onListen: () {
        scheduleMicrotask(() {
          _messages.add(
            const HandshakeMessage(
              messageId: 9,
              protocolVersion: BleConstants.protocolVersion,
              role: BleConstants.roleClient,
            ),
          );
        });
      },
    );
  }

  late final StreamController<BleMessage> _messages;
  final List<BleMessage> sentControl = <BleMessage>[];

  @override
  Stream<BleMessage> get messages => _messages.stream;

  @override
  bool get isHost => true;

  @override
  String get deviceName => 'EagerHostTransport';

  @override
  Future<void> sendMove(MoveMessage message) async {}

  @override
  Future<void> sendControl(BleMessage message) async {
    sentControl.add(message);
  }

  @override
  Future<void> sendStateNotification(BleMessage message) async {}

  @override
  Future<void> disconnect() async {
    if (!_messages.isClosed) {
      await _messages.close();
    }
  }
}

void main() {
  late ConnectionManager manager;
  late _FakeHostTransport transport;

  setUp(() {
    manager = ConnectionManager();
    transport = _FakeHostTransport();
  });

  tearDown(() async {
    await manager.disconnect();
  });

  Future<void> connectHost() async {
    final setupFuture = manager.setupConnection(transport);

    // Host waits for client handshake first.
    transport.emit(
      const HandshakeMessage(
        messageId: 1,
        protocolVersion: BleConstants.protocolVersion,
        role: BleConstants.roleClient,
      ),
    );

    await setupFuture;
    expect(manager.isConnected, isTrue);
  }

  test('drops in-flight duplicate move before ACK is sent', () async {
    await connectHost();

    var forwardedMoveCount = 0;
    final sub = manager.messages.listen((message) {
      if (message is MoveMessage) {
        forwardedMoveCount++;
      }
    });

    const move = MoveMessage(messageId: 77, from: 12, to: 28);

    // Duplicate arrives before host sends ACK.
    transport.emit(move);
    transport.emit(move);
    await Future<void>.delayed(Duration.zero);

    expect(forwardedMoveCount, 1);

    final ackCountBefore = transport.sentStateNotifications
        .whereType<AckMessage>()
        .length;
    expect(ackCountBefore, 0);

    // Host finishes processing and ACKs the move.
    await manager.sendAck(move.messageId);

    final ackCountAfterFirstAck = transport.sentStateNotifications
        .whereType<AckMessage>()
        .length;
    expect(ackCountAfterFirstAck, 1);

    // Any later duplicate replays the cached ACK and does not forward again.
    transport.emit(move);
    await Future<void>.delayed(Duration.zero);

    expect(forwardedMoveCount, 1);
    final ackCountAfterReplay = transport.sentStateNotifications
        .whereType<AckMessage>()
        .length;
    expect(ackCountAfterReplay, 2);

    await sub.cancel();
  });

  test('client handshake succeeds when host responds immediately', () async {
    final clientManager = ConnectionManager();
    final clientTransport = _FakeClientTransport(respondImmediately: true);

    await clientManager.setupConnection(clientTransport);

    expect(clientManager.isConnected, isTrue);
    expect(clientManager.receivedHostColor, 0x01);

    await clientManager.disconnect();
  });

  test(
    'host handshake succeeds when client handshake arrives immediately on listen',
    () async {
      final hostManager = ConnectionManager();
      final transport = _EagerHostHandshakeTransport();

      await hostManager.setupConnection(transport);

      expect(hostManager.isConnected, isTrue);
      expect(transport.sentControl.whereType<HandshakeMessage>().length, 1);

      await hostManager.disconnect();
    },
  );

  test(
    'host handshake fails fast when transport disconnects before handshake',
    () async {
      final hostManager = ConnectionManager();
      final disconnectingTransport = _FakeHostTransport();

      final stopwatch = Stopwatch()..start();
      final setupFuture = hostManager.setupConnection(disconnectingTransport);

      await disconnectingTransport.disconnect();

      await expectLater(setupFuture, throwsA(isA<BleDisconnectedException>()));
      stopwatch.stop();

      expect(stopwatch.elapsedMilliseconds, lessThan(1000));

      await hostManager.disconnect();
    },
  );

  test('rejects setup when the shared attempt has no handshake time left', () async {
    final hostManager = ConnectionManager();
    final transport = _FakeHostTransport();

    await expectLater(
      hostManager.setupConnection(
        transport,
        handshakeTimeout: Duration.zero,
      ),
      throwsA(isA<BleTimeoutException>()),
    );

    await hostManager.disconnect();
  });

  test(
    'pending ACK completes with disconnect error when transport closes',
    () async {
      await connectHost();

      final stopwatch = Stopwatch()..start();
      final sendFuture = manager.sendMove(
        const MoveMessage(messageId: 90, from: 12, to: 28),
      );

      await Future<void>.delayed(Duration.zero);
      await transport.disconnect();

      await expectLater(sendFuture, throwsA(isA<BleDisconnectedException>()));
      stopwatch.stop();

      expect(stopwatch.elapsedMilliseconds, lessThan(1000));
    },
  );

  test(
    'superseded setup attempt cannot overwrite newer connection state',
    () async {
      final sharedManager = ConnectionManager();
      final slowTransport = _FakeHostTransport();
      final fastTransport = _EagerHostHandshakeTransport();

      final firstAttempt = sharedManager.setupConnection(slowTransport);
      final firstAttemptExpectation = expectLater(
        firstAttempt,
        throwsA(isA<BleDisconnectedException>()),
      );

      await Future<void>.delayed(Duration.zero);

      final secondAttempt = sharedManager.setupConnection(fastTransport);
      await secondAttempt;

      expect(sharedManager.state, ConnectionState.connected);
      await firstAttemptExpectation;
      expect(sharedManager.state, ConnectionState.connected);

      await sharedManager.disconnect();
    },
  );

  group('leaving', () {
    test('a host announces it as a state notification', () async {
      await connectHost();

      await manager.sendLeave(0x02);

      final sent = transport.sentStateNotifications.whereType<GameEndMessage>();
      expect(sent.single.reason, 0x09);
      expect(sent.single.winner, 0x02);
    });

    test('a client announces it on the control characteristic', () async {
      final client = ConnectionManager();
      final clientTransport = _FakeClientTransport(respondImmediately: true);
      await client.setupConnection(clientTransport);

      await client.sendLeave(0x01);

      final sent = clientTransport.sentControl.whereType<GameEndMessage>();
      expect(sent.single.reason, 0x09);
      expect(sent.single.winner, 0x01);
      await client.disconnect();
    });

    test('gives up quickly when the link is stuck or failing', () async {
      await connectHost();
      for (final send in <Future<void> Function()>[
        () => Completer<void>().future,
        () async => throw StateError('gone'),
      ]) {
        transport.onStateNotification = send;
        final elapsed = Stopwatch()..start();
        await manager.sendLeave(0x01);
        expect(elapsed.elapsedMilliseconds, lessThan(700));
      }
    });

    test('sends nothing without a connection', () async {
      await manager.sendLeave(0x01);
      expect(transport.sentStateNotifications, isEmpty);
    });
  });

  group('ping timer', () {
    late DateTime now;
    late ConnectionManager client;
    late List<_ManualTimer> timers;

    setUp(() {
      now = DateTime(2026);
      client = ConnectionManager(now: () => now);
      timers = [];
    });

    // Periodic timers created by [connect] only fire when a test says so.
    Future<void> connect(_FakeClientTransport transport) => runZoned(
      () => client.setupConnection(transport),
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (_, _, _, _, callback) {
          final timer = _ManualTimer(callback);
          timers.add(timer);
          return timer;
        },
      ),
    );

    Iterable<_ManualTimer> active() => timers.where((timer) => timer.isActive);

    test('only one runs after a second setup', () async {
      await connect(_FakeClientTransport(respondImmediately: true));
      final second = _FakeClientTransport(respondImmediately: true);
      await connect(second);

      expect(timers, hasLength(2));
      active().single.fire();
      expect(second.sentControl.whereType<PingMessage>(), hasLength(1));

      await client.disconnect();
      expect(active(), isEmpty);
    });

    test('stops when the transport fails', () async {
      final transport = _FakeClientTransport(respondImmediately: true);
      await connect(transport);
      expect(active(), hasLength(1));

      transport.fail();
      await Future<void>.delayed(Duration.zero);

      expect(client.state, ConnectionState.error);
      expect(active(), isEmpty);
    });

    test('a silent opponent makes this side drop the link', () async {
      final transport = _FakeClientTransport(respondImmediately: true);
      await connect(transport);

      now = now.add(
        const Duration(milliseconds: TimingConstants.disconnectTimeoutMs + 1),
      );
      active().single.fire();
      await Future<void>.delayed(Duration.zero);

      expect(client.state, ConnectionState.disconnected);
      expect(transport.disconnects, 1);
      expect(active(), isEmpty);
    });
  });
}

class _ManualTimer implements Timer {
  _ManualTimer(this._callback);

  final void Function(Timer) _callback;

  @override
  bool isActive = true;

  @override
  int tick = 0;

  void fire() {
    tick++;
    _callback(this);
  }

  @override
  void cancel() => isActive = false;
}
