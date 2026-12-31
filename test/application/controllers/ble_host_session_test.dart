import 'dart:async';

import 'package:ble_peripheral/ble_peripheral.dart';
import 'package:btchess/application/controllers/bluetooth_controller.dart';
import 'package:btchess/application/controllers/game_controller.dart';
import 'package:btchess/application/controllers/lobby_controller.dart';
import 'package:btchess/application/states/bluetooth_state.dart';
import 'package:btchess/application/states/lobby_state.dart';
import 'package:btchess/core/constants/ble_constants.dart';
import 'package:btchess/core/utils/user_error_formatter.dart';
import 'package:btchess/domain/enums/game_end_reason.dart';
import 'package:btchess/domain/enums/winner.dart';
import 'package:btchess/domain/models/piece.dart';
import 'package:btchess/domain/services/chess_service.dart';
import 'package:btchess/infrastructure/bluetooth/ble_peripheral.dart';
import 'package:btchess/infrastructure/bluetooth/connection_manager.dart' as cm;
import 'package:btchess/infrastructure/bluetooth/message_codec.dart';
import 'package:btchess/infrastructure/bluetooth/message_models.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart'
    show BluetoothAdapterState;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../mocks/fake_peripheral.dart';
import '../../mocks/mock_bluetooth_service.dart';

// Everything on the host above the native plugin is real.
void main() {
  late FakePeripheral peripheral;
  late cm.ConnectionManager connection;
  late GameController game;
  late BluetoothController bluetooth;
  late LobbyController lobby;
  late StreamController<BluetoothAdapterState> adapter;
  late bool isBluetoothOn;

  setUp(() {
    UserErrorFormatter.setDebugMode(enabled: false);
    peripheral = FakePeripheral();
    BlePeripheral.setInstance(peripheral);
    final manager = BlePeripheralManager();
    adapter = StreamController<BluetoothAdapterState>.broadcast();
    isBluetoothOn = true;

    final service = MockBluetoothService();
    when(() => service.peripheralManager).thenReturn(manager);
    when(() => service.discoveredDevices).thenAnswer((_) => const Stream.empty());
    when(() => service.scanEnded).thenAnswer((_) => const Stream.empty());
    when(() => service.adapterState).thenAnswer((_) => adapter.stream);
    when(() => service.isBluetoothOn).thenAnswer((_) async => isBluetoothOn);
    when(() => service.startAdvertising(any())).thenAnswer((call) async {
      await manager.initialize();
      await manager.startAdvertising(call.positionalArguments.first as String);
    });
    when(service.stopAdvertising).thenAnswer((_) => manager.stopAdvertising());
    when(service.dispose).thenAnswer((_) => unawaited(manager.dispose()));

    connection = cm.ConnectionManager();
    game = GameController(chessService: const ChessService());
    bluetooth = BluetoothController(
      bluetoothService: service,
      connectionManager: connection,
      gameController: game,
      checkPermissions: () async => true,
    );
    lobby = LobbyController(
      bluetoothController: bluetooth,
      gameController: game,
      bluetoothStateNotifier: bluetooth,
    );
  });

  tearDown(() async {
    lobby.dispose();
    bluetooth.dispose();
    game.dispose();
    await adapter.close();
  });

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  void receive(BleMessage message) => peripheral.emitWrite(
    'guest',
    BleConstants.controlCharacteristicUuid,
    const MessageCodec().encode(message),
  );

  Future<void> host() => lobby.createLobby(gameName: 'g', playerName: 'Host');

  void guestJoins() {
    receive(
      const HandshakeMessage(
        messageId: 1,
        protocolVersion: BleConstants.protocolVersion,
        role: BleConstants.roleClient,
      ),
    );
    peripheral.emitSubscription(
      'guest',
      BleConstants.stateNotifyCharacteristicUuid,
      isSubscribed: true,
    );
  }

  Future<void> openLobby() async {
    await host();
    guestJoins();
    await settle();
    expect(lobby.state.status, LobbyStatus.ready);
  }

  Future<void> startGame() async {
    await openLobby();
    final starting = lobby.startGame();
    await settle();
    final start = peripheral.notifications.whereType<GameStartMessage>().last;
    receive(AckMessage(messageId: start.messageId, status: 0));
    await starting;
    expect(lobby.state.status, LobbyStatus.inGame);
  }

  const opponentLeaves = GameEndMessage(
    messageId: 50,
    reason: 0x09,
    winner: 0x01,
  );

  List<GameEndMessage> goodbyes() => peripheral.notifications
      .whereType<GameEndMessage>()
      .where((message) => message.endReason?.value == 0x09)
      .toList();

  void expectReleased() {
    expect(connection.state, cm.ConnectionState.disconnected);
    expect(peripheral.calls.last, 'disconnectPeer');
    expect(peripheral.advertising, isFalse);
  }

  group('leaving', () {
    test('a lobby tells the opponent before releasing the link', () async {
      await openLobby();

      final leaving = lobby.leaveLobby();
      // Navigation does not have to wait.
      expect(lobby.state, LobbyState.initial());
      expect(
        bluetooth.state.connectionStatus,
        BleConnectionStatus.disconnected,
      );
      await leaving;

      expect(goodbyes().single.winner, Winner.draw.code);
      final calls = peripheral.calls;
      expect(
        calls.indexOf('notify gameEnd'),
        lessThan(calls.indexOf('disconnectPeer')),
      );
      expectReleased();
    });

    test('a running game names the opponent as the winner', () async {
      await startGame();

      await lobby.leaveLobby();

      expect(goodbyes().single.winner, Winner.black.code);
      expect(game.state!.isInProgress, isTrue);
      expectReleased();
    });

    test('a finished game repeats its winner', () async {
      await startGame();
      game.resign(PieceColor.black);

      await lobby.leaveLobby();

      expect(goodbyes().single.winner, Winner.white.code);
      expectReleased();
    });

    test('twice sends one goodbye, and hosting again works', () async {
      await startGame();

      final first = lobby.leaveLobby();
      final second = lobby.leaveLobby();
      // Pressed before the old link is gone.
      final again = host();
      await Future.wait([first, second, again]);
      expect(lobby.state.status, LobbyStatus.waitingForOpponent);

      expect(goodbyes(), hasLength(1));
      expect(peripheral.advertising, isTrue);
      guestJoins();
      await settle();
      expect(lobby.state.status, LobbyStatus.ready);
    });

    test('while advertising is starting stops it again', () async {
      final release = Completer<void>();
      peripheral.onStart = () => release.future;
      final hosting = host();
      await settle();

      final leaving = lobby.leaveLobby();
      release.complete();
      await Future.wait([hosting, leaving]);
      await settle();

      expect(peripheral.advertising, isFalse);
      expect(lobby.state.status, LobbyStatus.idle);
      expect(
        bluetooth.state.connectionStatus,
        BleConnectionStatus.disconnected,
      );
    });
  });

  group('the opponent leaves', () {
    test('a lobby', () async {
      await openLobby();

      receive(opponentLeaves);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(lobby.state.status, LobbyStatus.error);
      expect(lobby.state.lastError, 'Your opponent left the game.');
      expect(bluetooth.state.connectionStatus, BleConnectionStatus.error);
      expect(goodbyes(), isEmpty);
      expectReleased();
    });

    test('a running game', () async {
      await startGame();

      receive(opponentLeaves);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final result = game.state!.result!;
      expect(result.reason, GameEndReason.disconnect);
      expect(result.winner, Winner.white);
      expect(
        bluetooth.state.connectionStatus,
        BleConnectionStatus.disconnected,
      );
      expect(bluetooth.state.lastError, 'Your opponent left the game.');
      expectReleased();
    });

    test('a finished game, whose result stays', () async {
      await startGame();
      game.resign(PieceColor.white);
      final result = game.state!.result;
      receive(const RematchRequestMessage(messageId: 40));
      await settle();

      receive(opponentLeaves);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(game.state!.result, result);
      expect(bluetooth.state.rematchDeclined, isTrue);
      expectReleased();

      // The rematch dialog may still be open.
      await bluetooth.sendRematchResponse(accepted: true);
      expect(bluetooth.state.rematchStartSignal, 0);
      expect(game.state!.isEnded, isTrue);
    });

    test('a new lobby, not the unfinished game before it', () async {
      await startGame();
      await lobby.leaveLobby();
      await openLobby();

      receive(opponentLeaves);
      await settle();

      expect(game.state!.isInProgress, isTrue);
      expect(lobby.state.status, LobbyStatus.error);
    });
  });

  test('a rematch keeps the link', () async {
    await startGame();
    game.resign(PieceColor.white);
    receive(const RematchRequestMessage(messageId: 40));
    await settle();

    await bluetooth.sendRematchResponse(accepted: true);
    await settle();

    expect(bluetooth.state.rematchStartSignal, 1);
    expect(connection.isConnected, isTrue);
    expect(peripheral.calls, isNot(contains('disconnectPeer')));
    expect(goodbyes(), isEmpty);
  });

  group('Bluetooth is switched off', () {
    void switchOff() {
      isBluetoothOn = false;
      adapter
        ..add(BluetoothAdapterState.turningOff)
        ..add(BluetoothAdapterState.off);
      peripheral.emitBluetooth(false);
    }

    for (final (name, prepare) in <(String, Future<void> Function())>[
      ('a waiting lobby', () => host()),
      ('a ready lobby', () => openLobby()),
      ('a game', () => startGame()),
    ]) {
      test('$name fails, and hosting works again later', () async {
        await prepare();

        switchOff();
        await settle();
        expect(bluetooth.state.connectionStatus, BleConnectionStatus.error);
        expect(bluetooth.state.lastError, 'Bluetooth is turned off');
        expect(bluetooth.state.isBluetoothOn, isFalse);
        expect(lobby.state.status, LobbyStatus.error);
        expect(connection.isConnected, isFalse);

        // Too early.
        await lobby.leaveLobby();
        await host();
        expect(lobby.state.status, LobbyStatus.error);
        expect(lobby.state.lastError, 'Bluetooth is turned off');

        isBluetoothOn = true;
        adapter.add(BluetoothAdapterState.on);
        peripheral.emitBluetooth(true);
        await lobby.leaveLobby();
        await openLobby();
        expect(lobby.state.status, LobbyStatus.ready);
      });
    }

    test('nothing to report while idle', () async {
      switchOff();
      await settle();
      expect(bluetooth.state.lastError, isNull);
      expect(bluetooth.state.isBluetoothOn, isFalse);
    });
  });

  test('a failed advertisement ends the waiting lobby', () async {
    await host();
    expect(lobby.state.status, LobbyStatus.waitingForOpponent);

    peripheral.emitAdvertisingFailure('Too many advertisers');
    await settle();

    expect(lobby.state.status, LobbyStatus.error);
    expect(
      lobby.state.lastError,
      'Could not make this game visible to nearby devices. Please retry.',
    );

    await lobby.leaveLobby();
    await host();
    expect(lobby.state.status, LobbyStatus.waitingForOpponent);
    expect(peripheral.advertising, isTrue);
  });
}
