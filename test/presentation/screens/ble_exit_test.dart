import 'package:btchess/application/controllers/bluetooth_controller.dart';
import 'package:btchess/application/controllers/game_controller.dart';
import 'package:btchess/application/controllers/lobby_controller.dart';
import 'package:btchess/application/providers/bluetooth_provider.dart';
import 'package:btchess/application/providers/game_provider.dart';
import 'package:btchess/application/providers/persistence_provider.dart';
import 'package:btchess/application/states/bluetooth_state.dart';
import 'package:btchess/application/states/lobby_state.dart';
import 'package:btchess/domain/models/game_mode.dart';
import 'package:btchess/domain/models/game_state.dart';
import 'package:btchess/domain/models/piece.dart';
import 'package:btchess/infrastructure/bluetooth/bluetooth_service.dart';
import 'package:btchess/infrastructure/bluetooth/connection_manager.dart' as cm;
import 'package:btchess/infrastructure/bluetooth/message_models.dart';
import 'package:btchess/presentation/routes/app_router.dart';
import 'package:btchess/presentation/screens/game_over_screen.dart';
import 'package:btchess/presentation/screens/game_screen.dart';
import 'package:btchess/presentation/screens/home_screen.dart';
import 'package:btchess/presentation/screens/lobby_screen.dart';
import 'package:btchess/presentation/screens/mode_selection_screen.dart';
import 'package:btchess/presentation/screens/pgn_viewer_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart'
    show BluetoothAdapterState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../mocks/mock_bluetooth_service.dart';
import '../../mocks/mock_connection_manager.dart';
import '../../mocks/mock_game_repository.dart';

class _Bluetooth extends BluetoothController {
  _Bluetooth(GameController game, BluetoothService service)
    : super(
        bluetoothService: service,
        connectionManager: _connection(),
        gameController: game,
      );

  static cm.ConnectionManager _connection() {
    final connection = MockConnectionManager();
    when(() => connection.stateStream).thenAnswer((_) => const Stream.empty());
    when(() => connection.messages).thenAnswer((_) => const Stream.empty());
    when(connection.dispose).thenAnswer((_) async {});
    return connection;
  }

  // ignore: use_setters_to_change_properties
  void show(BluetoothState next) => state = next;

  void startRematch() =>
      state = state.copyWith(rematchStartSignal: state.rematchStartSignal + 1);
}

class _Lobby extends LobbyController {
  _Lobby(_Bluetooth bluetooth, GameController game)
    : super(
        bluetoothController: bluetooth,
        gameController: game,
        bluetoothStateNotifier: bluetooth,
      );

  int leaves = 0;

  @override
  Future<void> leaveLobby() {
    leaves++;
    state = LobbyState.initial();
    // Never completes: the screens must not wait for it.
    return Future.any([]);
  }

  // ignore: use_setters_to_change_properties
  void show(LobbyState next) => state = next;
}

void main() {
  late _Bluetooth bluetooth;
  late _Lobby lobby;
  late GameController game;
  late NavigatorState navigator;

  setUpAll(() {
    registerFallbackValue(
      GameState.newGame(id: 'fallback', mode: GameMode.hotseat),
    );
    registerFallbackValue(const MoveMessage(messageId: 0, from: 0, to: 0));
  });

  Future<void> open(
    WidgetTester tester,
    String route, {
    GameMode mode = GameMode.bleHost,
    Object? arguments,
  }) async {
    final repository = MockGameRepository();
    when(repository.init).thenAnswer((_) async {});
    when(repository.getMostRecentGame).thenAnswer((_) async => null);
    when(() => repository.saveGame(any())).thenAnswer((_) async {});
    final service = MockBluetoothService();
    when(() => service.discoveredDevices).thenAnswer((_) => const Stream.empty());
    when(() => service.scanEnded).thenAnswer((_) => const Stream.empty());
    when(() => service.adapterState).thenAnswer(
      (_) => const Stream<BluetoothAdapterState>.empty(),
    );
    when(() => service.isBluetoothOn).thenAnswer((_) async => true);

    final container = ProviderContainer(
      overrides: [
        gameRepositoryProvider.overrideWithValue(repository),
        bluetoothControllerProvider.overrideWith(
          (ref) => _Bluetooth(
            ref.read(gameControllerProvider.notifier),
            service,
          ),
        ),
        lobbyControllerProvider.overrideWith(
          (ref) => _Lobby(
            ref.read(bluetoothControllerProvider.notifier) as _Bluetooth,
            ref.read(gameControllerProvider.notifier),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    game = container.read(gameControllerProvider.notifier);
    bluetooth =
        container.read(bluetoothControllerProvider.notifier) as _Bluetooth;
    lobby = container.read(lobbyControllerProvider.notifier) as _Lobby;
    game.newGame(mode: mode);
    bluetooth.show(
      BluetoothState.initial().copyWith(
        connectionStatus: BleConnectionStatus.connected,
      ),
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          onGenerateRoute: AppRouter.onGenerateRoute,
          home: HomeScreen(),
        ),
      ),
    );
    navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.pushNamed(route, arguments: arguments);
    await tester.pumpAndSettle();
    expect(lobby.leaves, 0);
  }

  Future<void> openGameOver(WidgetTester tester, {GameMode? mode}) async {
    await open(tester, AppRoutes.game, mode: mode ?? GameMode.bleHost);
    game.resign(PieceColor.white);
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pumpAndSettle();
    expect(find.byType(GameOverScreen), findsOneWidget);
    // The normal way to game over keeps the link for a rematch.
    expect(lobby.leaves, 0);
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  group('game screen', () {
    testWidgets('leaves with the back button', (tester) async {
      await open(tester, AppRoutes.game);
      await tap(tester, find.byIcon(Icons.arrow_back));
      expect(lobby.leaves, 0);
      await tap(tester, find.widgetWithText(FilledButton, 'Exit'));

      expect(find.byType(GameScreen), findsNothing);
      expect(lobby.leaves, 1);
    });

    testWidgets('leaves with the system back gesture', (tester) async {
      await open(tester, AppRoutes.game);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tap(tester, find.widgetWithText(FilledButton, 'Exit'));

      expect(find.byType(GameScreen), findsNothing);
      expect(lobby.leaves, 1);
    });

    testWidgets('stays after "Stay"', (tester) async {
      await open(tester, AppRoutes.game);
      await tap(tester, find.byIcon(Icons.arrow_back));
      await tap(tester, find.text('Stay'));

      expect(find.byType(GameScreen), findsOneWidget);
      expect(lobby.leaves, 0);
    });

    testWidgets('leaves with Exit in the connection banner', (tester) async {
      await open(tester, AppRoutes.game);
      bluetooth.show(
        BluetoothState.initial().copyWith(
          connectionStatus: BleConnectionStatus.disconnected,
        ),
      );
      await tester.pumpAndSettle();
      await tap(tester, find.widgetWithText(TextButton, 'Exit'));

      expect(find.byType(GameScreen), findsNothing);
      expect(lobby.leaves, 1);
    });

    testWidgets('leaves with back just after the game ended', (tester) async {
      await open(tester, AppRoutes.game);
      game.resign(PieceColor.white);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      expect(find.byType(GameScreen), findsNothing);
      expect(find.byType(GameOverScreen), findsNothing);
      expect(lobby.leaves, 1);
    });

    testWidgets('does not touch Bluetooth in a local game', (tester) async {
      await open(tester, AppRoutes.game, mode: GameMode.hotseat);
      await tap(tester, find.byIcon(Icons.arrow_back));
      await tap(tester, find.widgetWithText(FilledButton, 'Exit'));

      expect(find.byType(GameScreen), findsNothing);
      expect(lobby.leaves, 0);
    });
  });

  group('game over screen', () {
    testWidgets('leaves with Home', (tester) async {
      await openGameOver(tester);
      await tap(tester, find.text('Home'));

      expect(find.byType(GameOverScreen), findsNothing);
      expect(lobby.leaves, 1);
    });

    testWidgets('leaves with system back', (tester) async {
      await openGameOver(tester);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byType(GameOverScreen), findsNothing);
      expect(lobby.leaves, 1);
    });

    testWidgets('leaves with New Game', (tester) async {
      await openGameOver(tester);
      await tap(tester, find.text('New Game'));

      expect(find.byType(ModeSelectionScreen), findsOneWidget);
      expect(lobby.leaves, 1);
    });

    testWidgets('stays connected for the PGN and a rematch', (tester) async {
      await openGameOver(tester);
      await tap(tester, find.text('View PGN'));
      expect(find.byType(PgnViewerScreen), findsOneWidget);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.byType(GameOverScreen), findsOneWidget);

      game.resetGame(swapPlayerColors: true);
      bluetooth.startRematch();
      await tester.pumpAndSettle();

      expect(find.byType(GameScreen), findsOneWidget);
      expect(lobby.leaves, 0);
    });

    testWidgets('does not touch Bluetooth after a local game', (tester) async {
      await openGameOver(tester, mode: GameMode.hotseat);
      await tap(tester, find.text('Home'));

      expect(lobby.leaves, 0);
    });
  });

  group('lobby screen', () {
    Future<void> openLobby(
      WidgetTester tester,
      LobbyStatus status,
      BleConnectionStatus connection,
    ) async {
      await open(
        tester,
        AppRoutes.lobby,
        arguments: const LobbyScreenArgs(isHost: true),
      );
      bluetooth.show(
        BluetoothState.initial().copyWith(connectionStatus: connection),
      );
      lobby.show(LobbyState.initial().copyWith(status: status, isHost: true));
      await tester.pump(const Duration(seconds: 1));
    }

    for (final (name, status, connection) in [
      ('ready', LobbyStatus.ready, BleConnectionStatus.connected),
      ('failed', LobbyStatus.error, BleConnectionStatus.error),
      ('idle', LobbyStatus.idle, BleConnectionStatus.disconnected),
    ]) {
      testWidgets('back leaves a lobby that is $name', (tester) async {
        await openLobby(tester, status, connection);
        await tap(tester, find.byIcon(Icons.arrow_back));

        expect(find.byType(LobbyScreen), findsNothing);
        expect(find.byType(AlertDialog), findsNothing);
        expect(lobby.leaves, 1);
      });

      testWidgets('system back leaves a lobby that is $name', (tester) async {
        await openLobby(tester, status, connection);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(find.byType(LobbyScreen), findsNothing);
        expect(lobby.leaves, 1);
      });
    }

    testWidgets('Cancel leaves a failed lobby', (tester) async {
      await openLobby(tester, LobbyStatus.error, BleConnectionStatus.error);
      final cancel = find.text('Cancel').last;
      await tester.ensureVisible(cancel);
      await tap(tester, cancel);

      expect(find.byType(LobbyScreen), findsNothing);
      expect(lobby.leaves, 1);
    });

    testWidgets('entering the game keeps the link', (tester) async {
      await openLobby(tester, LobbyStatus.ready, BleConnectionStatus.connected);
      lobby.show(lobby.state.copyWith(status: LobbyStatus.inGame));
      await tester.pumpAndSettle();

      expect(find.byType(GameScreen), findsOneWidget);
      expect(lobby.leaves, 0);
    });
  });
}
