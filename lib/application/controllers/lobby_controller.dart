import 'dart:async';
import 'package:flutter_riverpod/legacy.dart' show StateNotifier;
import '../../domain/models/game_mode.dart';
import '../../domain/models/piece.dart';
import '../../domain/models/player.dart';
import '../../infrastructure/bluetooth/bluetooth_service.dart';
import '../../core/utils/user_error_formatter.dart';
import '../controllers/bluetooth_controller.dart';
import '../controllers/game_controller.dart';
import '../states/bluetooth_state.dart';
import '../states/lobby_state.dart';

// Manages the lobby lifecycle for BLE multiplayer games
//
// Coordinates with [BluetoothController] for connection state transitions
//  and [GameController] for starting the actual chess game
class LobbyController extends StateNotifier<LobbyState> {
  LobbyController({
    required BluetoothController bluetoothController,
    required GameController gameController,
    required StateNotifier<BluetoothState> bluetoothStateNotifier,
  })  : _bluetoothController = bluetoothController,
        _gameController = gameController,
        super(LobbyState.initial()) {
    // Listen to Bluetooth state changes to drive lobby transitions
    _bleStateSubscription = bluetoothStateNotifier
        .addListener(_onBluetoothStateChanged);
  }

  final BluetoothController _bluetoothController;
  final GameController _gameController;

  Function? _bleStateSubscription;

  // Creates a lobby as host and starts advertising
  //
  // [gameName] is the advertised device name
  // [playerName] is the host player's display name
  // [hostColor] determines which color the host plays
  Future<void> createLobby({
    required String gameName,
    required String playerName,
    PieceColor hostColor = PieceColor.white,
  }) async {
    if (state.isActive) return;

    state = state.copyWith(
      status: LobbyStatus.creating,
      lobbyName: gameName,
      hostPlayerName: playerName,
      isHost: true,
      hostColor: hostColor,
      clearError: true,
    );

    try {
      // Inform BluetoothController of the host's color choice so it's
      // included in the BLE handshake response to the client.
      _bluetoothController.setHostColor(hostColor);

      await _bluetoothController.createLobby(gameName);

      // The user may have left, or hosting may have failed, in the meantime.
      if (state.status == LobbyStatus.creating) {
        state = state.copyWith(status: LobbyStatus.waitingForOpponent);
      }
    } catch (e) {
      if (!state.isActive) return;
      state = state.copyWith(
        status: LobbyStatus.error,
        lastError: UserErrorFormatter.formatError(
          e,
          context: 'Failed to create lobby',
        ),
      );
    }
  }

  // Joins a discovered host game
  //
  // [device] is the BLE device info from scanning
  // [playerName] is the client player's display name
  Future<void> joinGame({
    required BleDeviceInfo device,
    required String playerName,
  }) async {
    if (state.isActive) return;

    state = state.copyWith(
      status: LobbyStatus.joining,
      lobbyName: device.name,
      clientPlayerName: playerName,
      isHost: false,
      clearError: true,
    );

    try {
      await _bluetoothController.joinGame(device);
      // Further transitions are driven by _onBluetoothStateChanged
    } catch (e) {
      state = state.copyWith(
        status: LobbyStatus.error,
        lastError: UserErrorFormatter.formatError(
          e,
          context: 'Failed to join game',
        ),
      );
    }
  }

  // Transitions from the lobby to an active game (host only)
  //
  // Sends GAME_START to the client via BLE, then both sides enter the game.
  Future<void> startGame() async {
    if (state.status != LobbyStatus.ready) return;
    if (!state.isHost) return;

    state = state.copyWith(status: LobbyStatus.starting, clearError: true);

    try {
      await _bluetoothController.sendGameStart();
      if (state.status != LobbyStatus.starting) return;
      _transitionToGame();
    } catch (e) {
      // Leaving or losing the link already moved the lobby on.
      if (state.status != LobbyStatus.starting) return;
      state = state.copyWith(
        status: LobbyStatus.ready,
        lastError: UserErrorFormatter.formatError(
          e,
          context: 'Failed to start game',
        ),
      );
    }
  }

  // Creates players and initializes the game via GameController
  void _transitionToGame() {
    final mode = state.isHost ? GameMode.bleHost : GameMode.bleClient;
    final localColor = state.localColor;

    Player whitePlayer;
    Player blackPlayer;

    if (state.isHost) {
      if (state.hostColor == PieceColor.white) {
        whitePlayer = Player.local(name: state.hostPlayerName, color: PieceColor.white, isHost: true);
        blackPlayer = Player.remote(
          id: 'remote_client',
          name: state.clientPlayerName.isNotEmpty ? state.clientPlayerName : 'Opponent',
          color: PieceColor.black,
        );
      } else {
        whitePlayer = Player.remote(
          id: 'remote_client',
          name: state.clientPlayerName.isNotEmpty ? state.clientPlayerName : 'Opponent',
          color: PieceColor.white,
        );
        blackPlayer = Player.local(name: state.hostPlayerName, color: PieceColor.black, isHost: true);
      }
    } else {
      // Client: host color is known, client gets the opposite
      if (state.hostColor == PieceColor.white) {
        whitePlayer = Player.remote(
          id: 'remote_host',
          name: state.hostPlayerName.isNotEmpty ? state.hostPlayerName : 'Host',
          color: PieceColor.white,
        );
        blackPlayer = Player.local(name: state.clientPlayerName, color: PieceColor.black);
      } else {
        whitePlayer = Player.local(name: state.clientPlayerName, color: PieceColor.white);
        blackPlayer = Player.remote(
          id: 'remote_host',
          name: state.hostPlayerName.isNotEmpty ? state.hostPlayerName : 'Host',
          color: PieceColor.black,
        );
      }
    }

    _gameController.newGame(
      mode: mode,
      whitePlayer: whitePlayer,
      blackPlayer: blackPlayer,
      localPlayerColor: localColor,
    );

    state = state.copyWith(status: LobbyStatus.inGame);
  }

  // Changes the host's color assignment
  void setHostColor(PieceColor color) {
    if (state.isInGame) return;
    state = state.copyWith(hostColor: color);
  }

  // Updates the client player name
  void setClientPlayerName(String name) {
    state = state.copyWith(clientPlayerName: name);
  }

  // Updates the host player name
  void setHostPlayerName(String name) {
    state = state.copyWith(hostPlayerName: name);
  }

  /// The one way out of a BLE lobby or game, for host and client: tells the
  /// opponent, ends the link and resets the lobby and Bluetooth states.
  ///
  /// The states are reset before this returns; only the Bluetooth teardown
  /// takes longer, so navigation should not wait for it.
  Future<void> leaveLobby() {
    state = LobbyState.initial();
    return _bluetoothController.leave();
  }

  // Resets the lobby to idle state
  void reset() {
    state = LobbyState.initial();
  }

  void _onBluetoothStateChanged(BluetoothState bleState) {
    if (!mounted) return;

    final newStatus = bleState.connectionStatus;

    // Drive lobby transitions based on connection state changes
    switch (newStatus) {
      case BleConnectionStatus.connecting:
      case BleConnectionStatus.pairing:
      case BleConnectionStatus.handshaking:
        // Setup is in progress. Pairing is owned by the operating system, so
        // keep the lobby active while the user completes its system prompt.
        if (state.status == LobbyStatus.joining ||
            state.status == LobbyStatus.waitingForOpponent) {
          // Keep the current joining/waiting status.
        }

      case BleConnectionStatus.connected:
        // Handshake complete — both sides are ready
        if (state.status == LobbyStatus.joining ||
            state.status == LobbyStatus.waitingForOpponent ||
            state.status == LobbyStatus.creating) {
          // Client: pick up the host's color from the BLE handshake
          if (!state.isHost && bleState.hostColor != null) {
            state = state.copyWith(
              status: LobbyStatus.ready,
              hostColor: bleState.hostColor,
            );
          } else {
            state = state.copyWith(status: LobbyStatus.ready);
          }
        }

        // Client: auto-start when host sends GAME_START signal
        if (!state.isHost &&
            bleState.gameStartReceived &&
            state.status == LobbyStatus.ready) {
          _transitionToGame();
          _bluetoothController.clearGameStartReceived();
        }

      case BleConnectionStatus.disconnected:
        // A peer can drop or fail before the host is ready. Keep the lobby
        // open so it, or somebody else, can join again.
        if (state.isHost &&
            (state.status == LobbyStatus.creating ||
                state.status == LobbyStatus.waitingForOpponent)) {
          state = state.copyWith(
            status: LobbyStatus.waitingForOpponent,
            clearError: true,
          );
          break;
        }

        // For all other active pre-game states, disconnected means failure.
        if (state.isActive && state.status != LobbyStatus.inGame) {
          state = state.copyWith(
            status: LobbyStatus.error,
            lastError: UserErrorFormatter.formatMessage('Connection lost'),
          );
        }

      case BleConnectionStatus.error:
        if (state.isActive) {
          state = state.copyWith(
            status: LobbyStatus.error,
            lastError: bleState.lastError ??
                UserErrorFormatter.formatMessage('Connection error'),
          );
        }

      case BleConnectionStatus.reconnecting:
        // During reconnection, keep current lobby state — UI should show reconnecting indicator
        break;

      default:
        break;
    }
  }

  @override
  void dispose() {
    _bleStateSubscription?.call();
    super.dispose();
  }
}
