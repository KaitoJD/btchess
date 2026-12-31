import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../application/controllers/game_controller.dart';
import '../../application/providers/audio_provider.dart';
import '../../application/providers/bluetooth_provider.dart';
import '../../application/providers/game_provider.dart';
import '../../application/providers/services_provider.dart';
import '../../application/providers/settings_provider.dart';
import '../../application/states/bluetooth_state.dart';
import '../../domain/enums/promotion_piece.dart';
import '../../domain/models/game_mode.dart';
import '../../domain/models/game_state.dart';
import '../../domain/models/move.dart';
import '../../domain/models/piece.dart';
import '../../domain/models/square.dart';
import '../../domain/services/pgn_service.dart';
import '../../core/utils/user_error_formatter.dart';
import '../routes/app_router.dart';
import '../themes/board_themes.dart';
import '../widgets/board/board_widget.dart';
import '../widgets/dialogs/exit_game_dialog.dart';
import '../widgets/dialogs/promotion_dialog.dart';
import '../widgets/dialogs/resign_confirmation_dialog.dart';
import '../widgets/dialogs/draw_offer_dialog.dart';
import '../widgets/game/game.dart';
import 'game_over_screen.dart';

class GameScreen extends ConsumerStatefulWidget {
  const GameScreen({super.key});

  @override
  ConsumerState<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends ConsumerState<GameScreen> {
  Square? _selectedSquare;
  List<Square> _legalMoves = [];
  bool _isFlipped = false;
  bool _navigatingToGameOver = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initializeBoardOrientation();
      _listenForGameEnd();
      _listenForAudio();
      _listenForDrawResponse();
    });
  }

  void _listenForDrawResponse() {
    ref.listenManual<GameState?>(gameControllerProvider, (previous, next) {
      if (previous == null || next == null) return;
      // Draw offer was cleared (declined) while game is still in progress
      if (previous.drawOffered && !next.drawOffered && next.isInProgress) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Draw offer was declined'),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ),
        );
      }
    });
  }

  void _listenForAudio() {
    ref.listenManual<GameState?>(gameControllerProvider, (previous, next) {
      if (next == null || previous == null) return;
      if (next.moves.length <= previous.moves.length) return;

      final lastMove = next.lastMove;
      if (lastMove == null) return;

      final audioService = ref.read(audioServiceProvider);
      audioService.playMoveSound(
        isCheckmate: lastMove.isCheckmate,
        isGameEnd: next.isEnded,
        isCapture: lastMove.isCapture,
        isCastling: lastMove.isCastling,
      );
    });
  }

  void _listenForGameEnd() {
    ref.listenManual<GameState?>(gameControllerProvider, (previous, next) {
      if (next != null &&
          next.isEnded &&
          !(previous?.isEnded ?? false) &&
          !_navigatingToGameOver) {
        _navigatingToGameOver = true;
        // Delay to let the player see the final board position
        Future.delayed(const Duration(milliseconds: 1500), () {
          if (mounted) {
            _navigateToGameOver(next);
          }
        });
      }
    });
  }

  void _navigateToGameOver(GameState gameState) {
    final pgnService = ref.read(pgnServiceProvider);
    final pgn = pgnService.generate(
      moves: gameState.moves,
      headers: PgnHeaders.newGame(
        whiteName: gameState.whitePlayer.name,
        blackName: gameState.blackPlayer.name,
      ),
      result: gameState.result,
    );

    AppRouter.navigateAndReplace(
      context,
      AppRoutes.gameOver,
      arguments: GameOverScreenArgs(
        result: gameState.result!,
        mode: gameState.mode,
        moveCount: gameState.moveCount,
        pgn: pgn,
        whitePlayerName: gameState.whitePlayer.name,
        blackPlayerName: gameState.blackPlayer.name,
      ),
    );
  }

  void _initializeBoardOrientation() {
    final gameState = ref.read(gameControllerProvider);
    if (gameState == null) return;

    if (gameState.mode.isBle) {
      // BLE mode: always flip the board when playing as black
      if (gameState.blackPlayer.isLocal) {
        setState(() => _isFlipped = true);
      }
    } else if (gameState.mode.isHotseat) {
      final settings = ref.read(settingsControllerProvider);
      if (settings.autoFlipBoard) {
        // Start flipped if it's black's turn, and listen for turn changes
        setState(() => _isFlipped = gameState.isBlackTurn);
        _listenForAutoFlip();
      }
    }
  }

  void _listenForAutoFlip() {
    ref.listenManual<GameState?>(gameControllerProvider, (previous, next) {
      if (next == null || previous == null) return;
      if (!next.mode.isHotseat) return;
      final settings = ref.read(settingsControllerProvider);
      if (!settings.autoFlipBoard) return;
      if (previous.currentTurn != next.currentTurn) {
        setState(() => _isFlipped = next.isBlackTurn);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final gameState = ref.watch(gameControllerProvider);
    final showLegalMoves = ref.watch(showLegalMovesProvider);
    final showCoordinates = ref.watch(showCoordinatesProvider);
    final boardTheme = ref.watch(boardThemeProvider);
    final pieceTheme = ref.watch(pieceThemeProvider);
    final autoFlipBoard = ref.watch(autoFlipBoardProvider);

    if (gameState == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Game')),
        body: const Center(child: Text('No active game')),
      );
    }

    final gameController = ref.read(gameControllerProvider.notifier);
    final isInProgress = gameState.isInProgress;
    final isBleGame = gameState.mode.isBle;

    // BLE-specific state
    final hasPendingMove = isBleGame && ref.watch(hasPendingMoveProvider);
    final bleConnectionStatus = isBleGame
        ? ref.watch(bleConnectionStatusProvider)
        : null;

    // Listen for BLE errors and show snackbar
    if (isBleGame) {
      ref.listen<String?>(bleErrorProvider, (previous, next) {
        if (next != null && next.isNotEmpty && mounted) {
          final hint = UserErrorFormatter.fixHintForMessage(next);
          final contentText = hint == null ? next : '$next\n$hint';
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Row(
                children: [
                  const Icon(Icons.error_outline, color: Colors.white),
                  const SizedBox(width: 8),
                  Expanded(child: Text(contentText)),
                ],
              ),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 3),
            ),
          );
        }
      });
    }

    final isDisconnected =
        isBleGame &&
        isInProgress &&
        (bleConnectionStatus == BleConnectionStatus.disconnected ||
            bleConnectionStatus == BleConnectionStatus.reconnecting ||
            bleConnectionStatus == BleConnectionStatus.error);
    final isReconnecting =
        bleConnectionStatus == BleConnectionStatus.reconnecting;

    return PopScope(
      canPop: !isInProgress,
      onPopInvokedWithResult: (didPop, result) async {
        // Every pop ends the game. Moving on to game over replaces the route
        // instead, so it does not get here.
        if (didPop) _leaveBleSession(isBleGame);
        if (!didPop && isInProgress) {
          final shouldExit = await showExitGameDialog(
            context,
            isBleGame: isBleGame,
          );
          if (shouldExit && context.mounted) {
            _exitToHome();
          }
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_getTitle(gameState.mode)),
          centerTitle: true,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => _handleBack(isInProgress, isBleGame),
          ),
        ),
        body: SafeArea(
          child: Stack(
            children: [
              Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: PlayerInfoWidget(
                      player: _isFlipped
                          ? gameState.whitePlayer
                          : gameState.blackPlayer,
                      isActive: _isFlipped
                          ? gameState.isWhiteTurn
                          : gameState.isBlackTurn,
                      isInCheck:
                          gameState.isCheck &&
                          ((_isFlipped && gameState.isWhiteTurn) ||
                              (!_isFlipped && gameState.isBlackTurn)),
                      capturedPieces: _getCapturedPieces(
                        gameState.moves,
                        _isFlipped ? PieceColor.white : PieceColor.black,
                      ),
                      materialAdvantage: _getMaterialAdvantage(
                        gameState.moves,
                        _isFlipped ? PieceColor.white : PieceColor.black,
                      ),
                      isTopPlayer: true,
                      pieceTheme: pieceTheme,
                    ),
                  ),
                  Expanded(
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Stack(
                          children: [
                            BoardWidget(
                              pieces: _getPiecesMap(gameController),
                              selectedSquare: _selectedSquare,
                              legalMoves: showLegalMoves ? _legalMoves : [],
                              lastMove: gameState.lastMove,
                              checkSquare: _getCheckSquare(
                                gameState,
                                gameController,
                              ),
                              isFlipped: _isFlipped,
                              showCoordinates: showCoordinates,
                              interactive:
                                  isInProgress &&
                                  !hasPendingMove &&
                                  !isDisconnected,
                              interactiveColor: _getInteractiveColor(gameState),
                              theme: BoardThemesColors.fromTheme(boardTheme),
                              pieceTheme: pieceTheme,
                              rotateBlackPieces:
                                  gameState.mode.isHotseat && !autoFlipBoard,
                              onSquareSelected: (square) =>
                                  _handleSquareSelected(
                                    square,
                                    gameState,
                                    gameController,
                                  ),
                              onMove: (from, to) => _handleMove(
                                from,
                                to,
                                gameState,
                                gameController,
                              ),
                            ),
                            // Spinner overlay while waiting for host ACK
                            if (hasPendingMove)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: Container(
                                    color: Colors.black26,
                                    child: const Center(
                                      child: CircularProgressIndicator(),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: PlayerInfoWidget(
                      player: _isFlipped
                          ? gameState.blackPlayer
                          : gameState.whitePlayer,
                      isActive: _isFlipped
                          ? gameState.isBlackTurn
                          : gameState.isWhiteTurn,
                      isInCheck:
                          gameState.isCheck &&
                          ((_isFlipped && gameState.isBlackTurn) ||
                              (!_isFlipped && gameState.isWhiteTurn)),
                      capturedPieces: _getCapturedPieces(
                        gameState.moves,
                        _isFlipped ? PieceColor.black : PieceColor.white,
                      ),
                      materialAdvantage: _getMaterialAdvantage(
                        gameState.moves,
                        _isFlipped ? PieceColor.black : PieceColor.white,
                      ),
                      pieceTheme: pieceTheme,
                    ),
                  ),
                  Container(
                    height: 60,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: MoveListWidget(moves: gameState.moves),
                  ),
                  GameActionBar(
                    isGameInProgress: isInProgress,
                    canUndo: ref.watch(canUndoProvider),
                    isDrawOffered: gameState.drawOffered,
                    isDrawOfferedByLocalPlayer: _isDrawOfferedByLocalPlayer(
                      gameState,
                    ),
                    isLocalPlayerTurn: gameController.isLocalPlayerTurn(),
                    isBleGame: isBleGame,
                    isWaitingForAck: hasPendingMove,
                    onResign: () =>
                        _handleResign(gameState.currentTurn, isBleGame),
                    onOfferDraw: () =>
                        _handleOfferDraw(gameState.currentTurn, isBleGame),
                    onAcceptDraw: () => _handleAcceptDraw(isBleGame),
                    onRejectDraw: () => _handleRejectDraw(isBleGame),
                    onUndo: () => gameController.undoMove(),
                    onFlipBoard: () => setState(() => _isFlipped = !_isFlipped),
                    onNewGame: _handleNewGame,
                  ),
                ],
              ),
              // Banners overlaid on top so they don't shift the layout
              if (isDisconnected)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: _buildConnectionBanner(
                    context,
                    isReconnecting: isReconnecting,
                  ),
                ),
              if (gameState.isEnded)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: GameStatusWidget(
                    status: gameState.status,
                    currentTurn: gameState.currentTurn,
                    result: gameState.result,
                    asBanner: true,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _getTitle(GameMode mode) {
    switch (mode) {
      case GameMode.hotseat:
        return 'Local Game';
      case GameMode.bleHost:
        return 'Bluetooth (Host)';
      case GameMode.bleClient:
        return 'Bluetooth';
    }
  }

  Map<int, Piece> _getPiecesMap(GameController gameController) {
    final allPieces = gameController.getAllPieces();
    return Map.fromEntries(
      allPieces.entries.map((e) => MapEntry(e.key.index, e.value)),
    );
  }

  Square? _getCheckSquare(GameState gameState, GameController gameController) {
    if (!gameState.isCheck) return null;
    return gameController.getKingSquare(gameState.currentTurn);
  }

  PieceColor? _getInteractiveColor(GameState gameState) {
    if (gameState.mode == GameMode.hotseat) return null;
    if (gameState.whitePlayer.isLocal) return PieceColor.white;
    if (gameState.blackPlayer.isLocal) return PieceColor.black;
    return null;
  }

  bool _isDrawOfferedByLocalPlayer(GameState gameState) {
    if (!gameState.drawOffered || gameState.drawOfferedBy == null) return false;
    if (gameState.mode == GameMode.hotseat) return false;
    final localColor = gameState.whitePlayer.isLocal
        ? PieceColor.white
        : PieceColor.black;
    return gameState.drawOfferedBy == localColor;
  }

  List<Piece> _getCapturedPieces(List<Move> moves, PieceColor capturedByColor) {
    final captured = <Piece>[];
    for (final move in moves) {
      final capturedPiece = move.capturedPiece;
      if (capturedPiece != null && capturedPiece.color != capturedByColor) {
        captured.add(capturedPiece);
      }
    }
    return captured;
  }

  int _getMaterialAdvantage(List<Move> moves, PieceColor color) {
    int balance = 0;
    for (final move in moves) {
      if (move.capturedPiece != null) {
        final capturedPiece = move.capturedPiece!;
        final value = _pieceValue(capturedPiece.type);
        if (capturedPiece.color != color) {
          balance += value;
        } else {
          balance -= value;
        }
      }
    }
    return balance > 0 ? balance : 0;
  }

  int _pieceValue(PieceType type) {
    switch (type) {
      case PieceType.queen:
        return 9;
      case PieceType.rook:
        return 5;
      case PieceType.bishop:
      case PieceType.knight:
        return 3;
      case PieceType.pawn:
        return 1;
      case PieceType.king:
        return 0;
    }
  }

  void _handleSquareSelected(
    Square square,
    GameState gameState,
    GameController gameController,
  ) {
    final piece = gameController.getPieceAt(square);
    final interactiveColor = _getInteractiveColor(gameState);
    if (piece != null &&
        piece.color == gameState.currentTurn &&
        (interactiveColor == null || piece.color == interactiveColor)) {
      setState(() {
        _selectedSquare = square;
        _legalMoves = gameController.getLegalMoves(square);
      });
      return;
    }

    if (_selectedSquare != null && _legalMoves.contains(square)) {
      _handleMove(_selectedSquare!, square, gameState, gameController);
      return;
    }

    setState(() {
      _selectedSquare = null;
      _legalMoves = [];
    });
  }

  Future<void> _handleMove(
    Square from,
    Square to,
    GameState gameState,
    GameController gameController,
  ) async {
    final isBleGame = gameState.mode.isBle;
    PromotionPiece? promotion;

    if (gameController.requiresPromotion(from, to)) {
      final piece = gameController.getPieceAt(from);
      if (piece != null) {
        promotion = await showPromotionDialog(
          context,
          color: piece.color,
          pieceTheme: ref.read(settingsControllerProvider).pieceTheme,
        );
        if (promotion == null) {
          // User cancelled promotion dialog
          setState(() {
            _selectedSquare = null;
            _legalMoves = [];
          });
          return;
        }
      }
    }

    if (isBleGame) {
      // BLE mode: send move to host via BluetoothController; it applies on ACK OK
      final move = Move(from: from, to: to, promotion: promotion);
      ref.read(bluetoothControllerProvider.notifier).sendMove(move);
    } else {
      // Hotseat mode: apply move locally
      gameController.makeMove(from: from, to: to, promotion: promotion);
    }

    setState(() {
      _selectedSquare = null;
      _legalMoves = [];
    });
  }

  Future<void> _handleResign(PieceColor currentTurn, bool isBleGame) async {
    final confirmed = await showResignConfirmationDialog(context);
    if (confirmed) {
      if (isBleGame) {
        ref.read(bluetoothControllerProvider.notifier).sendResign();
      } else {
        ref.read(gameControllerProvider.notifier).resign(currentTurn);
      }
    }
  }

  Future<void> _handleOfferDraw(PieceColor currentTurn, bool isBleGame) async {
    final confirmed = await showDrawOfferDialog(context);
    if (confirmed) {
      if (isBleGame) {
        ref.read(bluetoothControllerProvider.notifier).sendDrawOffer();
      } else {
        ref.read(gameControllerProvider.notifier).offerDraw(currentTurn);
      }
    }
  }

  void _handleAcceptDraw(bool isBleGame) {
    if (isBleGame) {
      ref
          .read(bluetoothControllerProvider.notifier)
          .sendDrawResponse(accepted: true);
    } else {
      ref.read(gameControllerProvider.notifier).acceptDraw();
    }
  }

  void _handleRejectDraw(bool isBleGame) {
    if (isBleGame) {
      ref
          .read(bluetoothControllerProvider.notifier)
          .sendDrawResponse(accepted: false);
    } else {
      ref.read(gameControllerProvider.notifier).rejectDraw();
    }
  }

  Widget _buildConnectionBanner(
    BuildContext context, {
    required bool isReconnecting,
  }) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: colorScheme.errorContainer,
      child: Row(
        children: [
          Icon(
            isReconnecting ? Icons.sync : Icons.bluetooth_disabled,
            size: 20,
            color: colorScheme.onErrorContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  isReconnecting ? 'Reconnecting...' : 'Connection lost',
                  style: TextStyle(
                    color: colorScheme.onErrorContainer,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (isReconnecting)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: LinearProgressIndicator(),
                  ),
              ],
            ),
          ),
          if (!isReconnecting)
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(
                'Exit',
                style: TextStyle(color: colorScheme.onErrorContainer),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _handleBack(bool isInProgress, bool isBleGame) async {
    if (isInProgress) {
      final shouldExit = await showExitGameDialog(
        context,
        isBleGame: isBleGame,
      );
      if (shouldExit && mounted) {
        _exitToHome();
      }
    } else {
      Navigator.of(context).pop();
    }
  }

  void _handleNewGame() {
    _exitToHome();
  }

  void _leaveBleSession(bool isBleGame) {
    if (!isBleGame) return;
    unawaited(ref.read(lobbyControllerProvider.notifier).leaveLobby());
  }

  void _exitToHome() {
    _leaveBleSession(ref.read(gameControllerProvider)?.mode.isBle ?? false);
    AppRouter.navigateAndClear(context, AppRoutes.home);
  }
}
