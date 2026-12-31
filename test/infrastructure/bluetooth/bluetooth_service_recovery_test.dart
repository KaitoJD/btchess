import 'dart:async';
import 'dart:typed_data';

import 'package:btchess/application/controllers/bluetooth_controller.dart';
import 'package:btchess/application/controllers/game_controller.dart';
import 'package:btchess/application/controllers/lobby_controller.dart';
import 'package:btchess/application/states/bluetooth_state.dart';
import 'package:btchess/application/states/lobby_state.dart';
import 'package:btchess/core/constants/ble_constants.dart';
import 'package:btchess/core/errors/ble_exception.dart';
import 'package:btchess/core/utils/user_error_formatter.dart';
import 'package:btchess/domain/enums/game_end_reason.dart';
import 'package:btchess/domain/enums/winner.dart';
import 'package:btchess/domain/models/piece.dart';
import 'package:btchess/domain/services/chess_service.dart';
import 'package:btchess/infrastructure/bluetooth/ble_setup.dart';
import 'package:btchess/infrastructure/bluetooth/bluetooth_service.dart';
import 'package:btchess/infrastructure/bluetooth/connection_manager.dart' as cm;
import 'package:btchess/infrastructure/bluetooth/message_codec.dart';
import 'package:btchess/infrastructure/bluetooth/message_models.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' as fbp;
// The fake replaces the plugin's platform layer, which it does not re-export.
// ignore: depend_on_referenced_packages
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

const _lobby = '${BleConstants.deviceNamePrefix}-lobby';
const _oldId = '00:00:00:00:00:01';
const _newId = '00:00:00:00:00:02';
const _otherId = '00:00:00:00:00:03';

void main() {
  late _FakePlatform platform;

  setUpAll(() {
    platform = _FakePlatform();
    FlutterBluePlusPlatform.instance = platform;
    registerFallbackValue(fbp.License.nonprofit);
    registerFallbackValue(Duration.zero);
  });

  group('stale address rescan', () {
    const timings = BleSetupTimings(
      rescanTimeout: Duration(milliseconds: 1500),
      rescanSettle: Duration(milliseconds: 60),
    );
    late BluetoothService service;
    late BleConnectionAttempt attempt;
    late Stopwatch elapsed;

    Future<BleDeviceInfo?> rescan({
      Duration remaining = const Duration(seconds: 5),
    }) {
      elapsed = Stopwatch()..start();
      return service.rescanExactLobby(
        expectedName: _lobby,
        staleId: _oldId,
        attempt: attempt,
        deadline: DateTime.now().add(remaining),
      );
    }

    setUp(() async {
      service = BluetoothService(timings: timings);
      attempt = BleConnectionAttempt(
        id: 1,
        isHost: false,
        platform: 'android',
        deadline: DateTime.now().add(const Duration(seconds: 10)),
      );
      // The lobby scan that found the now stale address. Its results stay
      // cached in the plugin.
      platform.onScan = () => platform.advertise(_oldId, _lobby);
      await fbp.FlutterBluePlus.startScan();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await fbp.FlutterBluePlus.stopScan();
      expect(fbp.FlutterBluePlus.lastScanResults, hasLength(1));
    });

    tearDown(() async => attempt.cancel());

    test('finds the new address and stops soon after the match', () async {
      platform.onScan = () => platform.advertise(_newId, _lobby);

      expect((await rescan())?.id, _newId);
      expect(elapsed.elapsedMilliseconds, lessThan(1000));
      expect(fbp.FlutterBluePlus.isScanningNow, isFalse);
    });

    test('ignores results replayed from the earlier scan', () async {
      platform.onScan = () {};

      expect(await rescan(), isNull);
      // Seeing the replayed address would have ended the scan at once.
      expect(elapsed.elapsedMilliseconds, greaterThanOrEqualTo(1400));
    });

    test('keeps the original device while it still advertises', () async {
      platform.onScan = () {
        platform.advertise(_newId, _lobby);
        platform.advertise(_oldId, _lobby);
      };

      expect(await rescan(), isNull);
      expect(elapsed.elapsedMilliseconds, lessThan(1000));
    });

    test('refuses to choose between lobbies with the same name', () async {
      platform.onScan = () {
        platform.advertise(_newId, _lobby);
        Timer(
          const Duration(milliseconds: 20),
          () => platform.advertise(_otherId, _lobby),
        );
      };

      expect(await rescan(), isNull);
    });

    test('never switches to a differently named lobby', () async {
      platform.onScan = () => platform.advertise(_newId, '$_lobby-2');

      expect(await rescan(), isNull);
    });

    test('leaves half of the remaining time to connect', () async {
      platform.onScan = () {};

      expect(
        await rescan(remaining: const Duration(seconds: 1)),
        isNull,
      );
      expect(elapsed.elapsedMilliseconds, lessThan(900));
    });
  });

  group('lobby scan', () {
    const goneAfter = Duration(milliseconds: 300);
    late BluetoothService service;
    late List<List<String>> lists;
    late int ended;

    Future<void> pause(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    BluetoothService create({bool isIOS = false}) {
      final created = BluetoothService(
        isIOS: isIOS,
        timings: const BleSetupTimings(
          scanFallbackDelay: Duration(milliseconds: 60),
          lobbyGoneAfter: goneAfter,
        ),
      );
      created.discoveredDevices.listen(
        (devices) => lists.add([for (final d in devices) '${d.id} ${d.name}']),
      );
      created.scanEnded.listen((_) => ended++);
      return created;
    }

    setUp(() {
      lists = [];
      ended = 0;
      platform
        ..onScan = (() {})
        ..scans.clear();
      service = create();
    });

    tearDown(() async {
      await service.stopScanning();
      await fbp.FlutterBluePlus.stopScan();
      platform
        ..onScan = (() {})
        ..startError = null
        ..beforeStart = null;
    });

    test('a new scan does not list the lobby of the last game', () async {
      platform.onScan = () => platform.advertise(_oldId, _lobby);
      await service.startScanning();
      await pause(20);
      expect(lists.last, ['$_oldId $_lobby']);
      await service.stopScanning();
      lists.clear();
      platform
        ..onScan = (() {})
        ..scans.clear();

      await service.startScanning();
      await pause(120);

      expect(lists.expand((list) => list), isEmpty);
      // An old lobby also kept the unfiltered scan from starting.
      expect(platform.scans, hasLength(2));
      expect(platform.scans.first.withServices, isNotEmpty);
      expect(platform.scans.last.withServices, isEmpty);
      expect(ended, 0);
    });

    test('a lobby disappears when it closes, others stay', () async {
      platform.onScan = () => platform.advertise(_oldId, _lobby);
      await service.startScanning();
      final open = Timer.periodic(
        const Duration(milliseconds: 50),
        (_) => platform.advertise(_newId, '$_lobby-2'),
      );
      await pause(100);
      expect(lists.last, hasLength(2));

      await pause(500);
      open.cancel();
      expect(lists.last, ['$_newId $_lobby-2']);
    });

    // An iPhone can keep sending the name of its lobby after it stopped hosting.
    test('a former host that still sends its name is not a lobby', () async {
      platform.onScan = () =>
          platform.advertise(_oldId, _lobby, withService: false);
      await service.startScanning();
      await pause(120);

      expect(platform.scans.last.withServices, isEmpty);
      expect(lists.expand((list) => list), isEmpty);
    });

    test('a remembered name alone is not a lobby', () async {
      service = create(isIOS: true);
      platform.onScan = () => platform.advertise(
        _oldId,
        _lobby,
        advertisedName: null,
        withService: false,
      );
      await service.startScanning();
      await pause(30);

      expect(platform.scans.single.withServices, isEmpty);
      expect(lists, isEmpty);
    });

    test('other packets of a former host do not keep its lobby', () async {
      service = create(isIOS: true);
      platform.onScan = () => platform.advertise(_oldId, _lobby);
      await service.startScanning();
      final other = Timer.periodic(
        const Duration(milliseconds: 40),
        (_) => platform.advertise(_oldId, _lobby, withService: false),
      );
      await pause(100);
      expect(lists.last, hasLength(1));
      await pause(500);
      other.cancel();
      expect(lists.last, isEmpty);
    });

    test('keeps the name when a packet has only the service', () async {
      platform.onScan = () {
        platform.advertise(_oldId, _lobby);
        platform.advertise(
          _oldId,
          'Phone',
          advertisedName: null,
        );
      };
      await service.startScanning();
      await pause(20);

      expect(lists.last, ['$_oldId $_lobby']);
    });

    test('scans again after a scan that could not start', () async {
      platform.startError = StateError('Location services are required');
      await expectLater(service.startScanning(), throwsStateError);
      expect(service.isScanning, isFalse);

      platform
        ..startError = null
        ..onScan = (() => platform.advertise(_newId, _lobby));
      await service.startScanning();
      await pause(20);
      expect(lists.last, ['$_newId $_lobby']);
    });

    test('reports a scan that ends by itself', () async {
      await service.startScanning();
      await fbp.FlutterBluePlus.stopScan();
      await pause(10);

      expect(ended, 1);
      expect(service.isScanning, isFalse);
    });

    test('reports a scan that fails', () async {
      platform.onScan = platform.failScan;
      await service.startScanning();
      await pause(20);

      expect(ended, 1);
      expect(service.isScanning, isFalse);
      expect(fbp.FlutterBluePlus.isScanningNow, isFalse);
    });

    test('stopping while a scan starts leaves nothing running', () async {
      final starting = service.startScanning();
      await service.stopScanning();
      await starting;
      await pause(100);
      expect(fbp.FlutterBluePlus.isScanningNow, isFalse);

      // The same while the unfiltered scan replaces the filtered one.
      await service.startScanning();
      final release = Completer<void>();
      platform.beforeStart = () => release.future;
      await pause(80);
      final stopping = service.stopScanning();
      release.complete();
      await stopping;
      await pause(20);
      expect(fbp.FlutterBluePlus.isScanningNow, isFalse);
      expect(ended, 0);
    });
  });

  group('setup recovery', () {
    late _FakeDevice link;
    late BleDeviceInfo info;

    setUp(() {
      link = _FakeDevice();
      info = BleDeviceInfo(
        id: _oldId,
        name: _lobby,
        rssi: -50,
        device: link.device,
      );
    });

    tearDown(() => link.dispose());

    BluetoothService createService({
      Duration setup = const Duration(seconds: 8),
      Duration window = const Duration(milliseconds: 600),
      Duration firstLink = const Duration(seconds: 5),
      Duration pairingWait = const Duration(seconds: 5),
      Duration observation = const Duration(milliseconds: 10),
      bool isIOS = false,
    }) => BluetoothService(
      isAndroid: !isIOS,
      isIOS: isIOS,
      timings: BleSetupTimings(
        setup: setup,
        firstLink: firstLink,
        pairingWait: pairingWait,
        pairingReconnect: window,
        pairingObservation: observation,
        retryDelay: const Duration(milliseconds: 20),
      ),
    );

    // Runs an attempt that must fail and returns the error and final event.
    Future<(Object, PeerSetupEvent)> runToFailure(
      BluetoothService service,
    ) async {
      final attempt = service.startConnectionAttempt(info);
      final last = attempt.phaseStream.last;
      try {
        await attempt.connection;
      } catch (error) {
        return (error, await last);
      }
      throw StateError('setup unexpectedly succeeded');
    }

    // Joins through the real controller and returns the message users see.
    Future<String?> joinError(BluetoothService service) async {
      final gameController = GameController(chessService: const ChessService());
      final controller = BluetoothController(
        bluetoothService: service,
        connectionManager: cm.ConnectionManager(),
        gameController: gameController,
        checkPermissions: () async => true,
      );
      await controller.joinGame(info);
      final message = controller.state.lastError;
      controller.dispose();
      gameController.dispose();
      return message;
    }

    // The phone pairs, the link drops, and the peer never comes back.
    void pairThenDrop(Future<void> Function() reconnect) {
      link.onConnect = () async {
        if (link.connectCalls > 1) return reconnect();
        link.setConnected(true);
        link.bond.add(fbp.BluetoothBondState.bonding);
        Timer(const Duration(milliseconds: 30), () {
          link.setConnected(false);
          link.bond.add(fbp.BluetoothBondState.bonded);
        });
      };
    }

    // Starts a pairing that ends without a bond, like a refused dialog.
    void refusePairing({bool dropLink = false}) {
      link.bond.add(fbp.BluetoothBondState.bonding);
      Timer(const Duration(milliseconds: 40), () {
        link.bond.add(fbp.BluetoothBondState.none);
        if (dropLink) link.setConnected(false);
      });
    }

    test('sets up without any bond event, checking once per link', () async {
      final elapsed = Stopwatch()..start();
      final attempt = createService(
        observation: const Duration(milliseconds: 500),
      ).startConnectionAttempt(info);
      final phases = <BleSetupPhase>[];
      attempt.phaseStream.listen((event) => phases.add(event.phase));
      await attempt.connection;

      expect(phases, isNot(contains(BleSetupPhase.pairing)));
      expect(link.connectCalls, 1);
      expect(elapsed.elapsedMilliseconds, inInclusiveRange(490, 990));
      await attempt.cancel();
    });

    test('continues on a live link after pairing ends without a bond', () async {
      link.onDiscover = () {
        refusePairing();
        return link.chessServices();
      };

      final attempt = createService().startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 1);
      await attempt.cancel();
    });

    test('reconnects if the link went down with the pairing', () async {
      link.onConnect = () async {
        link.setConnected(true);
        if (link.connectCalls == 1) refusePairing(dropLink: true);
      };

      final attempt = createService().startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 2);
      await attempt.cancel();
    });

    test('reports the refusal if the host is gone afterwards', () async {
      link.onConnect = () async {
        if (link.connectCalls > 1) throw _fbpError('Timed out');
        link.setConnected(true);
        refusePairing(dropLink: true);
      };

      final (_, event) = await runToFailure(createService());

      expect(
        UserErrorFormatter.formatMessage(event.reason!),
        'Bluetooth pairing was cancelled or rejected. Please retry.',
      );
    });

    test('stops when pairing is refused a second time', () async {
      link.onConnect = () async {
        link.setConnected(true);
        refusePairing(dropLink: true);
      };

      final (error, _) = await runToFailure(createService());

      expect(
        (error as BleConnectionException).message,
        contains('Pairing was cancelled'),
      );
      expect(link.connectCalls, 2);
    });

    test('continues when a pairing never ends', () async {
      link.onConnect = () async {
        link.setConnected(true);
        link.bond.add(fbp.BluetoothBondState.bonding);
      };
      final elapsed = Stopwatch()..start();

      final attempt = createService(
        pairingWait: const Duration(milliseconds: 500),
      ).startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 1);
      // Waited for once, not again before every later step.
      expect(elapsed.elapsedMilliseconds, inInclusiveRange(490, 990));
      expect(attempt.timeoutReason, 'Pairing timed out');
      await attempt.cancel();
    });

    test('advises to forget a bond whose links keep dropping', () async {
      link.onConnect = () async {
        link.setConnected(true);
        link.bond.add(fbp.BluetoothBondState.bonded);
      };
      link.onDiscover = () {
        link.setConnected(false);
        throw const BleDisconnectedException('link lost');
      };

      final (_, event) = await runToFailure(
        createService(setup: const Duration(milliseconds: 1800)),
      );

      expect(link.connectCalls, greaterThan(2));
      expect(event.reason, contains('Forget this device'));
    });

    test('a missing chess service fails without a reconnect', () async {
      link.onDiscover = () => [];

      final (error, _) = await runToFailure(createService());

      expect(
        (error as BleConnectionException).message,
        'Chess service not found on device',
      );
      expect(link.connectCalls, 1);
    });

    test('iOS gives up on a lasting error and names it', () async {
      link.onDiscover = () => [];

      final (_, event) = await runToFailure(createService(isIOS: true));

      expect(link.connectCalls, 3);
      expect(
        UserErrorFormatter.formatMessage(event.reason!),
        'Could not finish connecting (discovering, no game service)',
      );
    });

    test('iOS shows the error code of a failed operation', () async {
      link.onDiscover = () => throw fbp.FlutterBluePlusException(
        fbp.ErrorPlatform.apple,
        'discoverServices',
        14,
        'some ATT error',
      );

      final (_, event) = await runToFailure(createService(isIOS: true));

      expect(link.connectCalls, 3);
      expect(event.reason, contains('discoverServices apple 14'));
    });

    test('iOS recovers from an error that goes away', () async {
      link.onDiscover = () {
        if (link.connectCalls > 1) return link.chessServices();
        throw StateError('temporary');
      };

      final attempt = createService(isIOS: true).startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 2);
      await attempt.cancel();
    });

    test('iOS stops at once when the host lost the pairing', () async {
      link.onDiscover = () {
        link.lossReason = fbp.DisconnectReason(
          fbp.ErrorPlatform.apple,
          14,
          'Peer removed pairing information',
        );
        link.setConnected(false);
        throw const BleDisconnectedException('link lost');
      };

      final (_, event) = await runToFailure(createService(isIOS: true));

      expect(link.connectCalls, 1);
      expect(event.reason, contains('Forget this device'));
    });

    test('iOS stops at once when connecting reports a lost pairing', () async {
      link.onConnect = () async => throw fbp.FlutterBluePlusException(
        fbp.ErrorPlatform.apple,
        'connect',
        14,
        'Peer removed pairing information',
      );

      final (_, event) = await runToFailure(createService(isIOS: true));

      expect(link.connectCalls, 1);
      expect(event.reason, contains('Forget this device'));
    });

    test('a link lost during initialize is recovered', () async {
      link.onDiscover = () {
        if (link.connectCalls > 1) return link.chessServices();
        link.setConnected(false);
        throw const BleDisconnectedException('link lost');
      };

      final attempt = createService().startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 2);
      await attempt.cancel();
    });

    test('a flutter_blue_plus connect timeout is retried', () async {
      link.onConnect = () async {
        if (link.connectCalls == 1) throw _fbpError('Timed out after 10s');
        link.setConnected(true);
      };

      final attempt = createService().startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 2);
      await attempt.cancel();
    });

    for (final (name, reconnect) in <(String, Future<void> Function())>[
      ('a connect call hangs', () => Completer<void>().future),
      ('connects keep failing', () async => throw _fbpError('Timed out')),
      (
        'connects fail with 133',
        () async => throw fbp.FlutterBluePlusException(
          fbp.ErrorPlatform.android,
          'connect',
          133,
          'ANDROID_SPECIFIC_ERROR',
        ),
      ),
    ]) {
      test('shows the forget advice when $name after pairing', () async {
        pairThenDrop(reconnect);
        final elapsed = Stopwatch()..start();

        expect(
          await joinError(createService()),
          contains('Forget this device'),
        );
        // One reconnect window, not a second one started by recovery.
        expect(elapsed.elapsedMilliseconds, lessThan(1200));
      });
    }

    for (final (name, connect) in <(String, Future<void> Function())>[
      ('hangs', () => Completer<void>().future),
      ('times out', () async => throw _fbpError('Timed out after 10s')),
      // Also starts a rescan, which must fit into the budget.
      ('has a stale address', () async => throw _fbpError('Device not found')),
    ]) {
      for (final debug in [false, true]) {
        test('reports an unreachable host when the first connect $name '
            '(debug=$debug)', () async {
          UserErrorFormatter.setDebugMode(enabled: debug);
          addTearDown(() => UserErrorFormatter.setDebugMode(enabled: false));
          platform.onScan = () {};
          link.onConnect = connect;
          final elapsed = Stopwatch()..start();

          expect(
            await joinError(
              createService(firstLink: const Duration(milliseconds: 300)),
            ),
            'Could not reach the other device. '
            'Keep both devices nearby and retry.',
          );
          expect(elapsed.elapsedMilliseconds, lessThan(2000));
        });
      }
    }

    for (final (error, message) in [
      ('Bluetooth adapter is off', 'Bluetooth is turned off'),
      ('Bluetooth must be turned on', 'Bluetooth is turned off'),
      (
        'requires android.permission.BLUETOOTH_CONNECT',
        'Bluetooth permissions not granted',
      ),
    ]) {
      test('fails at once with its own message: $error', () async {
        link.onConnect = () async => throw _fbpError(error);

        expect(await joinError(createService()), message);
        expect(link.connectCalls, 1);
      });
    }

    test('slow pairing is not cut off by the first-link budget', () async {
      link.onConnect = () async {
        link.setConnected(true);
        link.bond.add(fbp.BluetoothBondState.bonding);
        Timer(
          const Duration(milliseconds: 500),
          () => link.bond.add(fbp.BluetoothBondState.bonded),
        );
      };

      final attempt = createService(
        firstLink: const Duration(milliseconds: 150),
      ).startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 1);
      await attempt.cancel();
    });

    test('the budget stops applying once a link has been up', () async {
      // The link opens and drops before connect returns, then stays away for
      // longer than the budget.
      link.onConnect = () async {
        if (link.connectCalls == 1) {
          link.setConnected(true);
          await Future<void>.delayed(const Duration(milliseconds: 20));
          link.setConnected(false);
          throw _fbpError('Timed out after 10s');
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
        link.setConnected(true);
      };

      final attempt = createService(
        firstLink: const Duration(milliseconds: 150),
      ).startConnectionAttempt(info);
      await attempt.connection;

      expect(link.connectCalls, 2);
      await attempt.cancel();
    });

    test('no forget advice when pairing was never observed', () async {
      link.onConnect = () async {
        if (link.connectCalls > 1) return Completer<void>().future;
        link.setConnected(true);
        Timer(
          const Duration(milliseconds: 5),
          () => link.setConnected(false),
        );
      };

      final (_, event) = await runToFailure(createService());

      expect(event.reason, 'Connection setup timed out');
    });

    test('no forget advice when the overall deadline ends first', () async {
      pairThenDrop(() => Completer<void>().future);

      final (_, event) = await runToFailure(
        createService(
          setup: const Duration(milliseconds: 300),
          window: const Duration(seconds: 5),
        ),
      );

      expect(event.reason, isNot(contains('Forget')));
      expect(event.reason, 'Connection setup timed out');
    });

    group('join outcome', () {
      late cm.ConnectionManager manager;
      late GameController gameController;
      late BluetoothController controller;
      late LobbyController lobby;

      void create(BluetoothService service) {
        manager = cm.ConnectionManager();
        gameController = GameController(chessService: const ChessService());
        controller = BluetoothController(
          bluetoothService: service,
          connectionManager: manager,
          gameController: gameController,
          checkPermissions: () async => true,
        );
        lobby = LobbyController(
          bluetoothController: controller,
          gameController: gameController,
          bluetoothStateNotifier: controller,
        );
      }

      Future<void> join() => lobby.joinGame(device: info, playerName: 'Guest');

      // Lets every queued stream event arrive.
      Future<void> settle() =>
          Future<void>.delayed(const Duration(milliseconds: 20));

      Future<void> until(bool Function() condition) async {
        while (!condition()) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      void expectFailed(Object message) {
        expect(controller.state.connectionStatus, BleConnectionStatus.error);
        expect(controller.state.lastError, message);
        expect(controller.state.connectedDevice, isNull);
        expect(lobby.state.status, LobbyStatus.error);
        expect(manager.state, cm.ConnectionState.disconnected);
      }

      setUp(() => create(createService()));

      tearDown(() {
        lobby.dispose();
        controller.dispose();
        gameController.dispose();
      });

      test('pairing refused twice ends as an error', () async {
        link.onConnect = () async {
          link.setConnected(true);
          refusePairing(dropLink: true);
        };

        await join();
        await settle();

        expectFailed(
          'Bluetooth pairing was cancelled or rejected. Please retry.',
        );
      });

      test('an unanswered handshake after a refusal blames the refusal',
          () async {
        create(createService(setup: const Duration(milliseconds: 700)));
        link.onConnect = () async {
          link.setConnected(true);
          refusePairing();
        };
        link.onHandshake = () {};

        await join();
        await settle();

        expect(link.handshakes, 1);
        expectFailed(
          'Bluetooth pairing was cancelled or rejected. Please retry.',
        );
      });

      test('a rejected handshake ends as an error', () async {
        link.onHandshake = () =>
            link.replyToHandshake(version: BleConstants.protocolVersion + 1);

        await join();
        await settle();

        expectFailed(UserErrorFormatter.genericErrorMessage);
      });

      test('the setup deadline during a handshake is cleaned up', () async {
        create(createService(setup: const Duration(milliseconds: 700)));
        link.onHandshake = () {};

        await join();
        await settle();

        expect(link.handshakes, 1);
        expectFailed(
          'Connection setup timed out. Keep both devices nearby and retry.',
        );
      });

      test('leaving during a handshake is not an error', () async {
        link.onHandshake = () {};
        final joining = join();
        await until(() => link.handshakes == 1);

        await lobby.leaveLobby();
        await joining;
        await settle();

        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(controller.state.lastError, isNull);
        expect(lobby.state.status, LobbyStatus.idle);
        expect(manager.state, cm.ConnectionState.disconnected);
      });

      // Fails the handshake while the cleanup's device.disconnect() hangs.
      Future<(Future<void>, Completer<void>)> failWithSlowCleanup() async {
        final release = Completer<void>();
        link.onHandshake = () =>
            link.replyToHandshake(version: BleConstants.protocolVersion + 1);
        link.onDisconnect = () async {
          await release.future;
          link.setConnected(false);
        };
        final joining = join();
        await until(() => lobby.state.status == LobbyStatus.error);
        return (joining, release);
      }

      test('a scan started during cleanup is not interrupted', () async {
        final (joining, release) = await failWithSlowCleanup();
        platform.onScan = () {};
        lobby.reset();
        await controller.startScanning();

        release.complete();
        await joining;
        await settle();

        expect(controller.state.connectionStatus, BleConnectionStatus.scanning);
        expect(controller.state.lastError, isNull);
        await controller.stopScanning();
      });

      test('a retry during cleanup connects and later disconnects', () async {
        final (joining, release) = await failWithSlowCleanup();
        lobby.reset();
        link.onHandshake = link.replyToHandshake;
        final retry = join();
        await settle();
        expect(link.connectCalls, 1);

        release.complete();
        await joining;
        await retry;
        await settle();

        expect(controller.state.connectionStatus, BleConnectionStatus.connected);
        expect(controller.state.connectedDevice, info);
        expect(lobby.state.status, LobbyStatus.ready);
        expect(manager.isConnected, isTrue);

        link.setConnected(false);
        await settle();
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
      });

      void receive(BleMessage message) =>
          link.receive(const MessageCodec().encode(message));

      const hostLeaves = GameEndMessage(
        messageId: 50,
        reason: 0x09,
        winner: 0x01,
      );

      Future<void> startGame() async {
        await join();
        receive(const GameStartMessage(messageId: 7));
        await settle();
        expect(lobby.state.status, LobbyStatus.inGame);
        // The guest plays white, because the fake host chose black.
        expect(gameController.state!.whitePlayer.isLocal, isTrue);
      }

      Iterable<GameEndMessage> goodbyes() =>
          link.written.map(const MessageCodec().decode).whereType();

      test('leaving a lobby says goodbye, then drops the link', () async {
        await join();
        await settle();
        expect(lobby.state.status, LobbyStatus.ready);

        await Future.wait([lobby.leaveLobby(), lobby.leaveLobby()]);

        expect(goodbyes().single.reason, 0x09);
        expect(goodbyes().single.winner, 0x00);
        verify(() => link.device.disconnect(queue: any(named: 'queue'))).called(1);
        expect(lobby.state.status, LobbyStatus.idle);
      });

      test('leaving a game names the host as the winner', () async {
        await startGame();
        await lobby.leaveLobby();

        expect(goodbyes().single.winner, 0x02);
        verify(() => link.device.disconnect(queue: any(named: 'queue'))).called(1);
      });

      test('a host that leaves the lobby makes the guest hang up', () async {
        await join();
        await settle();
        receive(hostLeaves);
        await settle();

        expect(lobby.state.status, LobbyStatus.error);
        expect(lobby.state.lastError, 'Your opponent left the game.');
        expect(goodbyes(), isEmpty);
        verify(() => link.device.disconnect(queue: any(named: 'queue'))).called(1);
      });

      test('a host that leaves a game loses it', () async {
        await startGame();
        receive(hostLeaves);
        await settle();

        final result = gameController.state!.result!;
        expect(result.reason, GameEndReason.disconnect);
        expect(result.winner, Winner.white);
        expect(manager.state, cm.ConnectionState.disconnected);
        verify(() => link.device.disconnect(queue: any(named: 'queue'))).called(1);
      });

      test('a host that leaves a finished game changes no result', () async {
        await startGame();
        gameController.resign(PieceColor.white);
        final result = gameController.state!.result;
        receive(hostLeaves);
        await settle();

        expect(gameController.state!.result, result);
        verify(() => link.device.disconnect(queue: any(named: 'queue'))).called(1);
      });

      test('leaving while a retry waits does not connect', () async {
        final (joining, release) = await failWithSlowCleanup();
        lobby.reset();
        final retry = join();
        await settle();
        final leaving = lobby.leaveLobby();

        release.complete();
        await Future.wait([joining, retry, leaving]);
        await settle();

        expect(link.connectCalls, 1);
        expect(
          controller.state.connectionStatus,
          BleConnectionStatus.disconnected,
        );
        expect(controller.state.lastError, isNull);
      });
    });
  });
}

fbp.FlutterBluePlusException _fbpError(String description) =>
    fbp.FlutterBluePlusException(
      fbp.ErrorPlatform.fbp,
      'connect',
      1,
      description,
    );

const _sameName = '<same>';

final class _FakePlatform extends FlutterBluePlusPlatform {
  final _scan = StreamController<BmScanResponse>.broadcast();
  void Function() onScan = () {};
  final scans = <BmScanSettings>[];
  Error? startError;
  Future<void> Function()? beforeStart;

  @override
  Stream<BmScanResponse> get onScanResponse => _scan.stream;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(
    BmBluetoothAdapterStateRequest request,
  ) async => BmBluetoothAdapterState(adapterState: BmAdapterStateEnum.on);

  @override
  Future<bool> startScan(BmScanSettings request) async {
    scans.add(request);
    await beforeStart?.call();
    if (startError case final error?) throw error;
    Timer.run(onScan);
    return true;
  }

  void failScan() => _scan.add(
    BmScanResponse(
      success: false,
      errorCode: 2,
      errorString: 'failed',
      advertisements: const [],
    ),
  );

  void advertise(
    String id,
    String name, {
    String? advertisedName = _sameName,
    bool withService = true,
  }) => _scan.add(
    BmScanResponse(
      success: true,
      errorCode: 0,
      errorString: '',
      advertisements: [
        BmScanAdvertisement(
          remoteId: DeviceIdentifier(id),
          platformName: name,
          advName: identical(advertisedName, _sameName) ? name : advertisedName,
          connectable: true,
          txPowerLevel: null,
          appearance: null,
          manufacturerData: const {},
          serviceData: const {},
          serviceUuids: [
            if (withService) fbp.Guid(BleConstants.serviceUuid),
          ],
          rssi: -50,
        ),
      ],
    ),
  );
}

class _MockDevice extends Mock implements fbp.BluetoothDevice {}

class _MockService extends Mock implements fbp.BluetoothService {}

class _MockCharacteristic extends Mock
    implements fbp.BluetoothCharacteristic {}

/// Scriptable remote device; connects and exposes the chess service by default.
class _FakeDevice {
  _FakeDevice() {
    onConnect = () async => setConnected(true);
    onDiscover = chessServices;
    onDisconnect = () async => setConnected(false);
    onHandshake = replyToHandshake;
    when(() => device.remoteId).thenReturn(const DeviceIdentifier(_oldId));
    when(() => device.platformName).thenReturn(_lobby);
    when(() => device.isConnected).thenAnswer((_) => _connected);
    when(() => device.connectionState).thenAnswer((_) => _link.stream);
    when(() => device.bondState).thenAnswer((_) => bond.stream);
    when(() => device.disconnectReason).thenAnswer((_) => lossReason);
    when(() => device.requestMtu(any())).thenAnswer((_) async => 247);
    when(() => device.clearGattCache()).thenAnswer((_) async {});
    when(
      () => device.disconnect(queue: any(named: 'queue')),
    ).thenAnswer((_) => onDisconnect());
    when(() => device.discoverServices()).thenAnswer((_) async => onDiscover());
    when(
      () => device.connect(
        license: any(named: 'license'),
        mtu: any(named: 'mtu'),
        timeout: any(named: 'timeout'),
      ),
    ).thenAnswer((_) {
      connectCalls++;
      return onConnect();
    });
  }

  final device = _MockDevice();
  final bond = StreamController<fbp.BluetoothBondState>.broadcast();
  final _link = StreamController<fbp.BluetoothConnectionState>.broadcast();
  bool _connected = false;
  int connectCalls = 0;
  fbp.DisconnectReason? lossReason;
  late Future<void> Function() onConnect;
  late List<fbp.BluetoothService> Function() onDiscover;
  late Future<void> Function() onDisconnect;

  // Runs when the client sends its first message, the handshake.
  late void Function() onHandshake;
  int handshakes = 0;
  final _incoming = StreamController<List<int>>.broadcast();
  final List<Uint8List> written = [];

  void receive(List<int> bytes) => _incoming.add(bytes);

  void replyToHandshake({int version = BleConstants.protocolVersion}) =>
      _incoming.add(
        const MessageCodec().encode(
          HandshakeMessage(
            messageId: 1,
            protocolVersion: version,
            role: BleConstants.roleHost,
            hostColor: 0x02,
          ),
        ),
      );

  // ignore: avoid_positional_boolean_parameters
  void setConnected(bool connected) {
    _connected = connected;
    if (_link.isClosed) return;
    _link.add(
      connected
          ? fbp.BluetoothConnectionState.connected
          : fbp.BluetoothConnectionState.disconnected,
    );
  }

  List<fbp.BluetoothService> chessServices() {
    final service = _MockService();
    final characteristics = [
      BleConstants.moveCharacteristicUuid,
      BleConstants.stateNotifyCharacteristicUuid,
      BleConstants.controlCharacteristicUuid,
    ].map((uuid) {
      final characteristic = _MockCharacteristic();
      when(() => characteristic.uuid).thenReturn(Guid(uuid));
      when(
        () => characteristic.properties,
      ).thenReturn(const fbp.CharacteristicProperties(notify: true));
      when(
        () => characteristic.setNotifyValue(any()),
      ).thenAnswer((_) async => true);
      when(
        () => characteristic.onValueReceived,
      ).thenAnswer(
        (_) => uuid == BleConstants.stateNotifyCharacteristicUuid
            ? _incoming.stream
            : const Stream.empty(),
      );
      when(() => characteristic.write(any())).thenAnswer((call) async {
        final bytes = call.positionalArguments.first as List<int>;
        written.add(Uint8List.fromList(bytes));
        // Later messages are not handshakes.
        if (const MessageCodec().decode(written.last) is! HandshakeMessage) {
          return;
        }
        handshakes++;
        onHandshake();
      });
      return characteristic;
    }).toList();
    when(() => service.uuid).thenReturn(Guid(BleConstants.serviceUuid));
    when(() => service.characteristics).thenReturn(characteristics);
    return [service];
  }

  void dispose() {
    unawaited(bond.close());
    unawaited(_link.close());
    unawaited(_incoming.close());
  }
}
