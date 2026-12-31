import 'dart:async';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:btchess/application/controllers/bluetooth_controller.dart';
import 'package:btchess/application/controllers/game_controller.dart';
import 'package:btchess/application/states/bluetooth_state.dart';
import 'package:btchess/core/constants/error_codes.dart';
import 'package:btchess/core/errors/ble_exception.dart';
import 'package:btchess/core/utils/user_error_formatter.dart';
import 'package:btchess/domain/models/game_mode.dart';
import 'package:btchess/domain/models/piece.dart';
import 'package:btchess/domain/models/square.dart';
import 'package:btchess/domain/services/chess_service.dart';
import 'package:btchess/infrastructure/bluetooth/bluetooth_service.dart';
import 'package:btchess/infrastructure/bluetooth/ble_connection.dart';
import 'package:btchess/infrastructure/bluetooth/ble_setup.dart';
import 'package:btchess/infrastructure/bluetooth/connection_manager.dart' as cm;
import 'package:btchess/infrastructure/bluetooth/message_models.dart';
import '../../mocks/mock_ble_peripheral_manager.dart';
import '../../mocks/mock_bluetooth_service.dart';
import '../../mocks/mock_connection_manager.dart';

class _MockBluetoothDevice extends Mock implements BluetoothDevice {}

class _MockBleConnectionAttempt extends Mock
    implements BleConnectionAttempt {}

void main() {
  late MockBluetoothService mockBluetoothService;
  late MockBlePeripheralManager mockPeripheralManager;
  late MockConnectionManager mockConnectionManager;
  late GameController gameController;
  late BluetoothController controller;
  late StreamController<cm.ConnectionState> connStateController;
  late StreamController<BleMessage> messageController;
  late StreamController<PeerSetupEvent> hostSetupEventController;
  late StreamController<List<BleDeviceInfo>> devicesController;
  late StreamController<void> scanEndedController;
  late bool hasPermission;
  late bool requestGranted;
  late bool permanentlyDenied;

  setUpAll(() {
    registerFallbackValue(const MoveMessage(messageId: 0, from: 0, to: 0));
  });

  setUp(() {
    UserErrorFormatter.setDebugMode(enabled: false);

    mockBluetoothService = MockBluetoothService();
    mockPeripheralManager = MockBlePeripheralManager();
    mockConnectionManager = MockConnectionManager();
    gameController = GameController(chessService: const ChessService());

    connStateController = StreamController<cm.ConnectionState>.broadcast();
    messageController = StreamController<BleMessage>.broadcast();
    hostSetupEventController = StreamController<PeerSetupEvent>.broadcast();
    devicesController = StreamController<List<BleDeviceInfo>>.broadcast();
    scanEndedController = StreamController<void>.broadcast();

    // Stub streams so _init() doesn't crash
    when(
      () => mockConnectionManager.stateStream,
    ).thenAnswer((_) => connStateController.stream);
    when(
      () => mockConnectionManager.messages,
    ).thenAnswer((_) => messageController.stream);
    when(
      () => mockBluetoothService.discoveredDevices,
    ).thenAnswer((_) => devicesController.stream);
    when(
      () => mockBluetoothService.scanEnded,
    ).thenAnswer((_) => scanEndedController.stream);
    when(
      () => mockBluetoothService.isBluetoothOn,
    ).thenAnswer((_) async => true);
    when(
      () => mockBluetoothService.adapterState,
    ).thenAnswer((_) => const Stream<BluetoothAdapterState>.empty());
    when(() => mockConnectionManager.dispose()).thenAnswer((_) async {});
    when(
      () => mockBluetoothService.peripheralManager,
    ).thenReturn(mockPeripheralManager);
    when(
      () => mockPeripheralManager.clientConnected,
    ).thenAnswer((_) => const Stream<String>.empty());
    when(
      () => mockPeripheralManager.setupEvents,
    ).thenAnswer((_) => hostSetupEventController.stream);
    when(
      () => mockPeripheralManager.advertisingFailures,
    ).thenAnswer((_) => const Stream<String>.empty());

    hasPermission = true;
    requestGranted = true;
    permanentlyDenied = false;

    controller = BluetoothController(
      bluetoothService: mockBluetoothService,
      connectionManager: mockConnectionManager,
      gameController: gameController,
      checkPermissions: () async => hasPermission,
      requestPermissions: () async {
        if (requestGranted) {
          hasPermission = true;
        }
        return requestGranted;
      },
      isPermissionPermanentlyDenied: () async => permanentlyDenied,
    );
  });

  tearDown(() {
    controller.dispose();
    gameController.dispose();
    connStateController.close();
    messageController.close();
    hostSetupEventController.close();
    devicesController.close();
    scanEndedController.close();
  });

  group('BluetoothController', () {
    group('initial state', () {
      test('starts with disconnected state', () {
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(controller.state.isHost, isFalse);
        expect(controller.state.isScanning, isFalse);
        expect(controller.state.scannedDevices, isEmpty);
      });

      test('checks bluetooth adapter on init', () async {
        // Allow microtask from _checkBluetoothAdapter to complete
        await Future.delayed(Duration.zero);
        verify(() => mockBluetoothService.isBluetoothOn).called(1);
      });
    });

    group('scanning', () {
      test('lists lobbies only while scanning', () async {
        when(
          () => mockBluetoothService.startScanning(),
        ).thenAnswer((_) async {});
        final lobbies = [
          BleDeviceInfo(
            id: 'host',
            name: 'BTChess-host',
            rssi: -50,
            device: BluetoothDevice.fromId('host'),
          ),
        ];
        await controller.startScanning();
        devicesController.add(lobbies);
        await Future<void>.delayed(Duration.zero);
        expect(controller.state.scannedDevices, hasLength(1));

        scanEndedController.add(null);
        await Future<void>.delayed(Duration.zero);
        expect(controller.state.isScanning, isFalse);
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(controller.state.scannedDevices, isEmpty);

        devicesController.add(lobbies);
        await Future<void>.delayed(Duration.zero);
        expect(controller.state.scannedDevices, isEmpty);
      });

      test('initial scanning state is false', () {
        expect(controller.state.isScanning, isFalse);
      });

      test(
        'startScanning enters scanning state when permission is granted',
        () async {
          when(
            () => mockBluetoothService.startScanning(),
          ).thenAnswer((_) async {});

          await controller.startScanning();

          expect(
            controller.state.connectionStatus,
            BleConnectionStatus.scanning,
          );
          expect(controller.state.isScanning, isTrue);
          verify(() => mockBluetoothService.startScanning()).called(1);
        },
      );

      test(
        'startScanning shows settings guidance when permission permanently denied',
        () async {
          hasPermission = false;
          requestGranted = false;
          permanentlyDenied = true;

          await controller.startScanning();

          expect(controller.state.connectionStatus, BleConnectionStatus.error);
          expect(
            controller.state.lastError,
            'Bluetooth permission is permanently denied. Please enable it in Settings.',
          );
        },
      );

      test(
        'startScanning reports bluetooth off when permission request fails and adapter is off',
        () async {
          hasPermission = false;
          requestGranted = false;
          permanentlyDenied = false;
          when(
            () => mockBluetoothService.isBluetoothOn,
          ).thenAnswer((_) async => false);

          await controller.startScanning();

          expect(controller.state.connectionStatus, BleConnectionStatus.error);
          expect(controller.state.lastError, 'Bluetooth is turned off');
        },
      );

      test(
        'startScanning reports bluetooth off when permission is granted but adapter is off',
        () async {
          hasPermission = true;
          when(
            () => mockBluetoothService.isBluetoothOn,
          ).thenAnswer((_) async => false);

          await controller.startScanning();

          expect(controller.state.connectionStatus, BleConnectionStatus.error);
          expect(controller.state.lastError, 'Bluetooth is turned off');
          verifyNever(() => mockBluetoothService.startScanning());
        },
      );
    });

    group('connection state changes', () {
      test('connected state updates controller', () async {
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.connected,
        );
      });

      test('disconnected state resets pending move and device', () async {
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        connStateController.add(cm.ConnectionState.disconnected);
        await Future.delayed(Duration.zero);

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(controller.state.hasPendingMove, isFalse);
      });

      test('error state is propagated', () async {
        connStateController.add(cm.ConnectionState.error);
        await Future.delayed(Duration.zero);
        expect(controller.state.connectionStatus, BleConnectionStatus.error);
      });

      test('reconnecting state transitions', () async {
        connStateController.add(cm.ConnectionState.reconnecting);
        await Future.delayed(Duration.zero);
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.reconnecting,
        );
      });
    });

    group('connection setup phases', () {
      test('maps client pairing and reconnect phases and ignores late events after cancel',
          () async {
        final device = _MockBluetoothDevice();
        final attempt = _MockBleConnectionAttempt();
        final phaseController = StreamController<PeerSetupEvent>.broadcast();
        final connectionCompleter = Completer<BleConnection>();
        final deviceInfo = BleDeviceInfo(
          id: 'host-1',
          name: 'BTChess-Test',
          rssi: -50,
          device: device,
        );

        when(() => mockBluetoothService.stopScanning()).thenAnswer((_) async {});
        when(() => mockBluetoothService.stopAdvertising())
            .thenAnswer((_) async {});
        when(() => mockConnectionManager.disconnect()).thenAnswer((_) async {});
        when(() => mockBluetoothService.startConnectionAttempt(deviceInfo))
            .thenReturn(attempt);
        when(() => attempt.id).thenReturn(42);
        when(() => attempt.phaseStream).thenAnswer((_) => phaseController.stream);
        when(() => attempt.connection).thenAnswer((_) => connectionCompleter.future);
        when(() => attempt.phase).thenReturn(null);
        when(() => attempt.isCancelled).thenReturn(false);
        when(() => attempt.cancel()).thenAnswer((_) async {
          if (!connectionCompleter.isCompleted) {
            connectionCompleter.completeError(
              const BleDisconnectedException('Bluetooth setup attempt cancelled'),
            );
          }
        });

        final joinFuture = controller.joinGame(deviceInfo);
        await Future<void>.delayed(Duration.zero);

        phaseController.add(
          PeerSetupEvent(
            attemptId: 42,
            phase: BleSetupPhase.pairing,
            isHost: false,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(controller.state.connectionStatus, BleConnectionStatus.pairing);
        expect(controller.state.isConnecting, isTrue);

        phaseController.add(
          PeerSetupEvent(
            attemptId: 42,
            phase: BleSetupPhase.awaitingReconnect,
            isHost: false,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.reconnecting,
        );

        await controller.disconnect();
        await joinFuture;

        phaseController.add(
          PeerSetupEvent(
            attemptId: 42,
            phase: BleSetupPhase.ready,
            isHost: false,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        await phaseController.close();
      });
    });

    group('disconnect', () {
      test('disconnect resets state', () async {
        when(() => mockConnectionManager.disconnect()).thenAnswer((_) async {});
        when(
          () => mockBluetoothService.stopAdvertising(),
        ).thenAnswer((_) async {});

        await controller.disconnect();

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(controller.state.isHost, isFalse);
      });

      test('disconnect tolerates errors', () async {
        when(
          () => mockConnectionManager.disconnect(),
        ).thenThrow(Exception('error'));
        when(
          () => mockBluetoothService.stopAdvertising(),
        ).thenAnswer((_) async {});

        await controller.disconnect();

        // Should not throw, state is reset regardless
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
      });
    });

    group('createLobby', () {
      test('initial isHost is false', () {
        expect(controller.state.isHost, isFalse);
      });

      test('createLobby rethrows when advertising setup fails', () async {
        when(
          () => mockBluetoothService.startAdvertising(any()),
        ).thenThrow(const BleConnectionException('boom'));

        await expectLater(
          controller.createLobby('test-game'),
          throwsA(isA<BleConnectionException>()),
        );

        expect(controller.state.connectionStatus, BleConnectionStatus.error);
        expect(
          controller.state.lastError,
          UserErrorFormatter.genericErrorMessage,
        );
      });

      test('createLobby keeps host state when advertising succeeds', () async {
        when(
          () => mockBluetoothService.startAdvertising(any()),
        ).thenAnswer((_) async {});

        await controller.createLobby('test-game');

        expect(controller.state.isHost, isTrue);
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        verify(
          () => mockBluetoothService.startAdvertising('test-game'),
        ).called(1);
      });

      test('host reports pairing and reconnect progress without closing lobby',
          () async {
        when(
          () => mockBluetoothService.startAdvertising(any()),
        ).thenAnswer((_) async {});

        await controller.createLobby('test-game');

        hostSetupEventController.add(
          PeerSetupEvent(
            attemptId: 1,
            phase: BleSetupPhase.connecting,
            isHost: true,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        hostSetupEventController.add(
          PeerSetupEvent(
            attemptId: 1,
            phase: BleSetupPhase.pairing,
            isHost: true,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(controller.state.connectionStatus, BleConnectionStatus.pairing);
        expect(controller.state.isConnecting, isTrue);

        hostSetupEventController.add(
          PeerSetupEvent(
            attemptId: 1,
            phase: BleSetupPhase.awaitingReconnect,
            isHost: true,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.reconnecting,
        );

        hostSetupEventController.add(
          PeerSetupEvent(
            attemptId: 1,
            phase: BleSetupPhase.ready,
            isHost: true,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.handshaking,
        );
      });

      test('host returns to waiting state after a rejected pairing', () async {
        when(
          () => mockBluetoothService.startAdvertising(any()),
        ).thenAnswer((_) async {});

        await controller.createLobby('test-game');

        hostSetupEventController.add(
          PeerSetupEvent(
            attemptId: 1,
            phase: BleSetupPhase.connecting,
            isHost: true,
            platform: 'android',
            occurredAt: DateTime.now(),
          ),
        );
        hostSetupEventController.add(
          PeerSetupEvent(
            attemptId: 1,
            phase: BleSetupPhase.failed,
            isHost: true,
            platform: 'android',
            occurredAt: DateTime.now(),
            reason: 'Pairing was cancelled or rejected',
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(
          controller.state.lastError,
          'Bluetooth pairing was cancelled or rejected. Please retry.',
        );
      });

      test(
        'createLobby shows settings guidance when permission permanently denied',
        () async {
          hasPermission = false;
          requestGranted = false;
          permanentlyDenied = true;

          await controller.createLobby('test-game');

          expect(controller.state.connectionStatus, BleConnectionStatus.error);
          expect(
            controller.state.lastError,
            'Bluetooth permission is permanently denied. Please enable it in Settings.',
          );
        },
      );
    });

    group('stopScanning state', () {
      test('stopScanning is safe when not scanning', () async {
        when(
          () => mockBluetoothService.stopScanning(),
        ).thenAnswer((_) async {});
        // Should not throw even when not currently scanning
        await controller.stopScanning();
        expect(controller.state.isScanning, isFalse);
      });
    });

    group('game start', () {
      test('sendGameStart does nothing if not connected', () async {
        expect(controller.state.isConnected, isFalse);
        await controller.sendGameStart();
        verifyNever(() => mockConnectionManager.sendGameStart());
      });

      test('incoming GAME_START on client sets gameStartReceived', () async {
        // Simulate client side (isHost is false by default)
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        // Stub sendAck to succeed
        when(
          () => mockConnectionManager.sendAck(any()),
        ).thenAnswer((_) async {});

        // Simulate receiving a GAME_START message
        messageController.add(const GameStartMessage(messageId: 42));
        await Future.delayed(Duration.zero);

        expect(controller.state.gameStartReceived, isTrue);
      });

      test('gameStartReceived defaults to false', () {
        expect(controller.state.gameStartReceived, isFalse);
      });

      test('clearGameStartReceived resets one-shot start signal', () async {
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        when(
          () => mockConnectionManager.sendAck(any()),
        ).thenAnswer((_) async {});

        messageController.add(const GameStartMessage(messageId: 100));
        await Future.delayed(Duration.zero);
        expect(controller.state.gameStartReceived, isTrue);

        controller.clearGameStartReceived();
        expect(controller.state.gameStartReceived, isFalse);
      });
    });

    group('rematch flow', () {
      test('sendRematchRequest marks local request pending', () async {
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        when(
          () => mockConnectionManager.sendRematchRequest(),
        ).thenAnswer((_) async {});

        await controller.sendRematchRequest();

        expect(controller.state.rematchRequestedByLocal, isTrue);
        verify(() => mockConnectionManager.sendRematchRequest()).called(1);
      });

      test('incoming rematch request sets incoming flag', () async {
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        messageController.add(const RematchRequestMessage(messageId: 20));
        await Future.delayed(Duration.zero);

        expect(controller.state.incomingRematchRequest, isTrue);
      });

      test('simultaneous rematch requests auto-start rematch', () async {
        gameController.newGame(
          mode: GameMode.bleClient,
          localPlayerColor: PieceColor.white,
        );

        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        when(
          () => mockConnectionManager.sendRematchRequest(),
        ).thenAnswer((_) async {});
        when(
          () => mockConnectionManager.sendRematchResponse(accepted: true),
        ).thenAnswer((_) async {});

        await controller.sendRematchRequest();
        messageController.add(const RematchRequestMessage(messageId: 21));
        await Future.delayed(const Duration(milliseconds: 10));

        verify(
          () => mockConnectionManager.sendRematchResponse(accepted: true),
        ).called(1);
        expect(controller.state.rematchStartSignal, 1);
      });

      test('accepting rematch starts rematch signal for responder', () async {
        gameController.newGame(
          mode: GameMode.bleHost,
          localPlayerColor: PieceColor.white,
        );

        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        when(
          () => mockConnectionManager.sendRematchResponse(accepted: true),
        ).thenAnswer((_) async {});

        await controller.sendRematchResponse(accepted: true);

        verify(
          () => mockConnectionManager.sendRematchResponse(accepted: true),
        ).called(1);
        expect(controller.state.rematchStartSignal, 1);
      });

      test(
        'accepting rematch still starts rematch when response send fails',
        () async {
          gameController.newGame(
            mode: GameMode.bleHost,
            localPlayerColor: PieceColor.white,
          );

          connStateController.add(cm.ConnectionState.connected);
          await Future.delayed(Duration.zero);

          when(
            () => mockConnectionManager.sendRematchResponse(accepted: true),
          ).thenThrow(Exception('send failed'));

          await controller.sendRematchResponse(accepted: true);

          expect(controller.state.rematchStartSignal, 1);
        },
      );

      test('declined rematch disconnects and keeps declined marker', () async {
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        when(
          () => mockConnectionManager.sendRematchRequest(),
        ).thenAnswer((_) async {});
        when(() => mockConnectionManager.disconnect()).thenAnswer((_) async {});
        when(
          () => mockBluetoothService.stopAdvertising(),
        ).thenAnswer((_) async {});

        await controller.sendRematchRequest();
        final beforeSignal = controller.state.rematchStartSignal;
        messageController.add(
          const RematchResponseMessage(messageId: 22, accepted: false),
        );
        await Future.delayed(Duration.zero);

        expect(controller.state.rematchDeclined, isTrue);
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(controller.state.rematchStartSignal, beforeSignal);
      });

      test('declining incoming rematch does not emit start signal', () async {
        connStateController.add(cm.ConnectionState.connected);
        await Future.delayed(Duration.zero);

        when(
          () => mockConnectionManager.sendRematchResponse(accepted: false),
        ).thenAnswer((_) async {});
        when(() => mockConnectionManager.disconnect()).thenAnswer((_) async {});
        when(
          () => mockBluetoothService.stopAdvertising(),
        ).thenAnswer((_) async {});

        final beforeSignal = controller.state.rematchStartSignal;
        await controller.sendRematchResponse(accepted: false);

        expect(controller.state.rematchDeclined, isTrue);
        expect(controller.state.rematchStartSignal, beforeSignal);
      });
    });

    group('incoming move validation', () {
      test(
        'host rejects incoming malformed promotion code with malformed ack',
        () async {
          when(
            () => mockBluetoothService.startAdvertising(any()),
          ).thenAnswer((_) async {});
          when(
            () => mockConnectionManager.sendAck(any()),
          ).thenAnswer((_) async {});
          when(
            () => mockConnectionManager.sendAck(
              any(),
              error: BleErrorCode.malformedMessage,
            ),
          ).thenAnswer((_) async {});

          await controller.createLobby('promo-host');
          gameController.newGame(
            mode: GameMode.bleHost,
            localPlayerColor: PieceColor.white,
          );

          gameController.makeMove(
            from: Square.fromAlgebraic('e2'),
            to: Square.fromAlgebraic('e4'),
          );

          connStateController.add(cm.ConnectionState.connected);
          await Future.delayed(Duration.zero);

          messageController.add(
            const MoveMessage(messageId: 77, from: 52, to: 60, promotion: 5),
          );
          await Future.delayed(Duration.zero);

          verify(
            () => mockConnectionManager.sendAck(
              77,
              error: BleErrorCode.malformedMessage,
            ),
          ).called(1);
        },
      );

      test(
        'client requests sync on malformed incoming promotion code',
        () async {
          when(
            () => mockConnectionManager.sendSyncRequest(),
          ).thenAnswer((_) async {});

          connStateController.add(cm.ConnectionState.connected);
          await Future.delayed(Duration.zero);

          messageController.add(
            const MoveMessage(messageId: 88, from: 52, to: 60, promotion: 9),
          );
          await Future.delayed(Duration.zero);

          verify(() => mockConnectionManager.sendSyncRequest()).called(1);
          expect(
            controller.state.lastError,
            UserErrorFormatter.genericErrorMessage,
          );
        },
      );
    });
  });
}
