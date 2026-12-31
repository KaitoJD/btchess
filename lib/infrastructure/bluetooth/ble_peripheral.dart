import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:ble_peripheral/ble_peripheral.dart';
import '../../core/constants/ble_constants.dart';
import '../../core/constants/timing_constants.dart';
import '../../core/errors/ble_exception.dart';
import '../../core/utils/logger.dart';
import 'ble_setup.dart';
import 'message_codec.dart';
import 'message_models.dart';

// Callback type for when a client connects to the peripheral
typedef OnClientConnected = void Function(String deviceId);

// Callback type for when a client disconnects from the peripheral
typedef OnClientDisconnected = void Function(String deviceId);

/* Manages BLE peripheral (GATT server) operations for the host device
 *
 * Sets up a GATT server with the Chess Game Service containing three characteristics:
 * MOVE (write), STATE_NOTIFY (notify), and CONTROL (write + notify)
 */
class BlePeripheralManager {
  BlePeripheralManager({
    this.setupTimeout = const Duration(
      milliseconds: TimingConstants.hostSetupTimeoutMs,
    ),
  });

  /// How long a connected peer may hold the only slot without becoming ready.
  final Duration setupTimeout;

  final MessageCodec _codec = const MessageCodec();
  bool _isAdvertising = false;
  bool _acceptingPeers = false;
  String? _advertisingGameName;

  // A peer is deliberately kept separate from a protocol-ready client: any LE
  // link reaches the GATT server, but only an opponent subscribes to
  // STATE_NOTIFY.  A pending peer always has a live link.  Bonding is never
  // required, because nothing in the game service needs it.
  String? _pendingClientId;
  String? _connectedClientId;
  BleSetupPhase? _setupPhase;
  int _setupAttemptId = 0;
  Timer? _setupDeadlineTimer;
  HandshakeMessage? _earlyHandshake;

  // Whether the ready client's transport listens to [messages] yet.
  bool _transportListening = false;

  // Stream controller for incoming messages from the client
  final StreamController<BleMessage> _messageController =
      StreamController<BleMessage>.broadcast();

  // Stream controller for client connection events
  final StreamController<String> _clientConnectedController =
      StreamController<String>.broadcast();

  // Stream controller for client disconnection events
  final StreamController<String> _clientDisconnectedController =
      StreamController<String>.broadcast();

  // Fine-grained host setup transitions.  The controller uses these to keep
  // the lobby open while a peer is being set up.
  final StreamController<PeerSetupEvent> _setupEventsController =
      StreamController<PeerSetupEvent>.broadcast();

  // Reasons why nobody can find this host although it should be advertising.
  final StreamController<String> _advertisingFailuresController =
      StreamController<String>.broadcast();

  // Whether Bluetooth went off since the last initialization began
  bool _isBluetoothOff = false;

  // Whether Bluetooth went off while a lobby was advertised
  bool _wasAdvertisingWhenOff = false;

  // Whether the GATT server has been initialized
  bool _isInitialized = false;

  // iOS can deliver the first handshake write before the peer has fully
  // settled notify subscriptions; defer forwarding once per session.
  bool _didDeferInitialHandshakeForward = false;

  // Diagnostic counters for runtime triage.
  int _controlUpdateFailureCount = 0;
  int _controlToStateFallbackCount = 0;

  bool get isAdvertising => _isAdvertising;
  String? get connectedClientId => _connectedClientId;
  bool get hasConnectedClient => _connectedClientId != null;
  Stream<BleMessage> get messages => _messageController.stream;
  Stream<String> get clientConnected => _clientConnectedController.stream;
  Stream<String> get clientDisconnected =>
      _clientDisconnectedController.stream;
  Stream<PeerSetupEvent> get setupEvents => _setupEventsController.stream;
  Stream<String> get advertisingFailures =>
      _advertisingFailuresController.stream;
  BleSetupPhase? get setupPhase => _setupPhase;
  int get activeSetupAttemptId => _setupAttemptId;

  static const String _serviceUuid = BleConstants.serviceUuid;
  static const String _moveCharUuid = BleConstants.moveCharacteristicUuid;
  static const String _stateNotifyCharUuid =
      BleConstants.stateNotifyCharacteristicUuid;
  static const String _controlCharUuid =
      BleConstants.controlCharacteristicUuid;

  Future<void> initialize() async {
    if (_isInitialized) return;

    _isBluetoothOff = false;
    try {
      // Registered first: Bluetooth can go off while this is still running.
      BlePeripheral.setBleStateChangeCallback(_handleBleStateChange);
      await BlePeripheral.initialize();
      await _setupGattServer();
      if (_isBluetoothOff) {
        throw const BleNotAvailableException('Bluetooth is turned off');
      }

      // Register every raw setup callback before advertising.  Readiness comes
      // from the subscription; bond state is only shown to the user.
      BlePeripheral.setWriteRequestCallback(_handleWriteRequest);
      BlePeripheral.setReadRequestCallback(_handleReadRequest);
      BlePeripheral.setConnectionStateChangeCallback(
          _handleConnectionStateChange);
      BlePeripheral.setBondStateChangeCallback(_handleBondStateChange);
      BlePeripheral.setCharacteristicSubscriptionChangeCallback(
        _handleCharacteristicSubscriptionChange,
      );
      BlePeripheral.setAdvertisingStatusUpdateCallback(
        _handleAdvertisingStatus,
      );

      _isInitialized = true;
    } catch (e) {
      throw BleConnectionException(
        'Failed to initialize BLE peripheral: $e',
        originalError: e,
      );
    }
  }

  Future<void> _setupGattServer() async {
    if (Platform.isIOS) {
      // iOS peripheral manager can need a short settle period after initialize.
      await Future.delayed(
        const Duration(milliseconds: TimingConstants.peripheralInitSettleDelayMs),
      );
    }

    var firstError = true;
    for (;;) {
      try {
        await _addService().timeout(
          const Duration(milliseconds: TimingConstants.peripheralServiceAddTimeoutMs),
        );
        if (Platform.isIOS) {
          // Give CoreBluetooth time to materialize all service attributes
          // before accepting client interactions.
          await Future.delayed(
            const Duration(milliseconds: TimingConstants.peripheralServiceReadyDelayMs),
          );
        }
        return;
      } catch (e) {
        if (!Platform.isIOS || !firstError) {
          rethrow;
        }

        firstError = false;
        Logger.warn(
          'Initial GATT service setup failed on iOS, retrying once: $e',
          tag: 'BlePeripheralManager',
        );
        await Future.delayed(
          const Duration(milliseconds: TimingConstants.peripheralServiceAddRetryDelayMs),
        );
      }
    }
  }

  Future<void> _addService() async {
    // iOS keeps its services while Bluetooth is off, and an earlier try may
    // have got as far as adding one. Never register the service twice.
    await BlePeripheral.clearServices();
    await BlePeripheral.addService(
      _buildChessService(),
    );
  }

  BleService _buildChessService() {
    final controlProperties = Platform.isIOS
        ? <int>[
            CharacteristicProperties.write.index,
            CharacteristicProperties.writeWithoutResponse.index,
          ]
        : <int>[
            CharacteristicProperties.write.index,
            CharacteristicProperties.writeWithoutResponse.index,
            CharacteristicProperties.notify.index,
            CharacteristicProperties.read.index,
          ];

    final controlPermissions = Platform.isIOS
        ? <int>[
            AttributePermissions.writeable.index,
          ]
        : <int>[
            AttributePermissions.readable.index,
            AttributePermissions.writeable.index,
          ];

    return BleService(
      uuid: _serviceUuid,
      primary: true,
      characteristics: [
        BleCharacteristic(
          uuid: _moveCharUuid,
          properties: [
            CharacteristicProperties.write.index,
            CharacteristicProperties.writeWithoutResponse.index,
          ],
          permissions: [
            AttributePermissions.writeable.index,
          ],
        ),
        BleCharacteristic(
          uuid: _stateNotifyCharUuid,
          properties: [
            CharacteristicProperties.notify.index,
            CharacteristicProperties.read.index,
          ],
          permissions: [
            AttributePermissions.readable.index,
          ],
        ),
        BleCharacteristic(
          uuid: _controlCharUuid,
          properties: controlProperties,
          permissions: controlPermissions,
        ),
      ],
    );
  }

  Future<void> startAdvertising(String gameName) async {
    if (!_isInitialized) {
      throw const BleConnectionException(
        'BLE peripheral not initialized. Call initialize() first',
      );
    }

    if (_isAdvertising) return;

    // A new advertisement looks for a new opponent. Without this, a client
    // whose disconnect was never reported would keep the only slot.
    _resetSetupState(emitCancelled: false);
    _resetSendDiagnostics();

    final advertisingName = _advertisedName(gameName);
    _advertisingGameName = gameName;
    // Native start is asynchronous: setup callbacks can arrive as soon as the
    // advertiser becomes connectable, and so can a failure.
    _isAdvertising = true;
    _acceptingPeers = true;
    try {
      await BlePeripheral.startAdvertising(
        services: [_serviceUuid],
        localName: advertisingName,
      );
      Logger.debug(
        'Advertising started (platform=${Platform.operatingSystem}, service=$_serviceUuid, '
        'stateChar=$_stateNotifyCharUuid, controlChar=$_controlCharUuid)',
        tag: 'BlePeripheralManager',
      );
    } catch (e) {
      await stopAdvertising();
      throw BleConnectionException(
        'Failed to start advertising: $e',
        originalError: e,
      );
    }
  }

  // A longer name makes Android refuse to advertise at all, and iOS may shorten
  // it. Clients take whatever they see as the exact name of the lobby.
  static String _advertisedName(String gameName) {
    final name = StringBuffer('${BleConstants.deviceNamePrefix}-');
    var bytes = name.length;
    for (final rune in gameName.runes) {
      final character = String.fromCharCode(rune);
      bytes += utf8.encode(character).length;
      if (bytes > BleConstants.maxAdvertisedNameBytes) break;
      name.write(character);
    }
    return name.toString().trimRight();
  }

  /// Stops hosting: ends advertising and the session with the current peer.
  Future<void> stopAdvertising() async {
    final wasAdvertising = _isAdvertising;
    final hadReadyPeer = _connectedClientId != null;
    final hadPeer = hadReadyPeer || _pendingClientId != null;
    // Refuse the peer at once, not only when the native calls have finished.
    _isAdvertising = false;
    _acceptingPeers = false;
    _advertisingGameName = null;
    _resetSetupState(emitCancelled: true);
    _resetSendDiagnostics();

    if (wasAdvertising) {
      try {
        await BlePeripheral.stopAdvertising();
      } catch (_) {
        // Bluetooth may already be off.
      }
    }
    if (hadPeer) {
      if (hadReadyPeer) {
        // The last notification, such as a goodbye, is only queued so far. Let
        // it go out before the link is cancelled.
        await Future<void>.delayed(
          const Duration(milliseconds: TimingConstants.leaveFlushDelayMs),
        );
        // A new advertisement already released the old peer.
        if (_isAdvertising) return;
      }
      try {
        await BlePeripheral.disconnectPeer();
      } catch (_) {
        // Best effort; the peer gets no answers from now on in any case.
      }
    }
  }

  // The operating system drops every link and the Android GATT server when
  // Bluetooth is switched off. The next lobby initializes everything again.
  void _handleBleStateChange(bool isOn) {
    _isBluetoothOff = !isOn;
    if (isOn) {
      // That lobby is closed. Make sure the system does not resume it.
      if (_wasAdvertisingWhenOff && !_isAdvertising) {
        unawaited(BlePeripheral.stopAdvertising().catchError((Object _) {}));
      }
      _wasAdvertisingWhenOff = false;
      return;
    }

    if (_isAdvertising) _wasAdvertisingWhenOff = true;
    _isInitialized = false;
    _isAdvertising = false;
    _acceptingPeers = false;
    _advertisingGameName = null;
    final clientId = _connectedClientId;
    if (clientId != null) _disconnectReadyClient(clientId);
    _resetSetupState(emitCancelled: true);
    _resetSendDiagnostics();
  }

  void _handleAdvertisingStatus(bool advertising, String? error) {
    // A normal stop is reported without an error.
    if (advertising || error == null || !_isAdvertising) return;
    // A peer that got through does not need the advertisement any more.
    if (_connectedClientId != null) return;
    _reportAdvertisingFailure(error);
  }

  void _reportAdvertisingFailure(Object error) {
    Logger.error('Advertising failed: $error', tag: 'BlePeripheralManager');
    _isAdvertising = false;
    _acceptingPeers = false;
    if (!_advertisingFailuresController.isClosed) {
      _advertisingFailuresController.add('Advertising failed');
    }
  }

  // Stops only the advertiser after a peer is protocol-ready.  Unlike the
  // public [stopAdvertising], this must not invalidate the ready session or
  // its delayed initial-handshake forwarding callback.
  Future<void> _stopAdvertisingForReadyPeer() async {
    if (!_isAdvertising) return;

    _acceptingPeers = false;
    final attemptId = _setupAttemptId;
    try {
      await BlePeripheral.stopAdvertising();
    } catch (_) {
      // The lobby may still be visible. Leaving it as advertising makes
      // [stopAdvertising] try again when the host leaves.
      return;
    }
    // A newer lobby has its own advertisement.
    if (_setupAttemptId == attemptId) _isAdvertising = false;
  }

  void _resetSendDiagnostics() {
    _didDeferInitialHandshakeForward = false;
    _controlUpdateFailureCount = 0;
    _controlToStateFallbackCount = 0;
  }

  /* Handles write requests from the client
   *
   * Returns a [WriteRequestResult] with status 0 (GATT_SUCCESS) on success, or a non-zero status on failure
   */
  WriteRequestResult? _handleWriteRequest(
    String deviceId,
    String characteristicId,
    int offset,
    Uint8List? value,
  ) {
    Logger.debug(
      'Write request: peer=${_redactedPeer(deviceId)}, char=$characteristicId, '
      'offset=$offset, bytes=${value?.length ?? 0}',
      tag: 'BlePeripheralManager',
    );

    try {
      final data = value ?? Uint8List(0);
      if (data.isEmpty) {
        return WriteRequestResult(status: 0);
      }

      final message = _codec.decode(data);

      // iOS can deliver an initial write before its subscription callback,
      // while Android normally sends a raw connection callback first.  Begin
      // a provisional setup in either case, but never treat that write as a
      // game-ready connection.  Only a HELLO comes from a new opponent: a
      // former one whose link stayed up may still be sending pings.
      if (message is HandshakeMessage) _ensurePendingPeer(deviceId);

      if (!_isActivePeer(deviceId)) {
        Logger.warn(
          'Rejected write from a second peer while attempt=$_setupAttemptId is active',
          tag: 'BlePeripheralManager',
        );
        return WriteRequestResult(status: 0x0D);
      }

      // A client can send its HELLO before the CCCD write reaches us, or right
      // after it, while the host transport is still being created.  Buffer
      // exactly one handshake until somebody listens.
      final isReady = _connectedClientId == deviceId;
      if (message is HandshakeMessage &&
          _earlyHandshake == null &&
          !(isReady && _transportListening)) {
        _earlyHandshake = message;
        Logger.debug(
          'Buffered early handshake (attempt=$_setupAttemptId, '
          'phase=${_setupPhase?.name ?? 'unknown'})',
          tag: 'BlePeripheralManager',
        );
        return WriteRequestResult(status: 0);
      }

      // Reject every other protocol message until readiness.
      if (!isReady) {
        Logger.warn(
          'Rejected ${message.runtimeType} before protocol readiness '
          '(attempt=$_setupAttemptId, phase=${_setupPhase?.name ?? 'unknown'})',
          tag: 'BlePeripheralManager',
        );
        return WriteRequestResult(status: 0x0D);
      }

      if (Platform.isIOS &&
          !_didDeferInitialHandshakeForward &&
          message is HandshakeMessage) {
        _didDeferInitialHandshakeForward = true;
        Future.delayed(
          const Duration(milliseconds: TimingConstants.peripheralHandshakeForwardDelayMs),
          () {
            if (!_messageController.isClosed) {
              _messageController.add(message);
            }
          },
        );
      } else {
        _messageController.add(message);
      }

      return WriteRequestResult(status: 0); // GATT_SUCCESS
    } catch (e) {
      Logger.error(
        'Failed to handle write request on char=$characteristicId: $e',
        tag: 'BlePeripheralManager',
      );
      return WriteRequestResult(status: 0x0D); // error
    }
  }

  /* Handles read requests from the client
   * 
   * Returns empty data since actual data is sent via notifications
   */
  ReadRequestResult? _handleReadRequest(
    String _,
    String _,
    int _,
    Uint8List? _,
  ) {
    return ReadRequestResult(value: Uint8List(0), status: 0);
  }

  // Handles connection state changes for connected devices
  void _handleConnectionStateChange(String deviceId, bool connected) {
    if (connected) {
      _handleRawLinkConnected(deviceId);
    } else {
      _handleRawLinkDisconnected(deviceId);
    }
  }

  Future<void> sendStateNotification(BleMessage message) async {
    if (!hasConnectedClient) {
      throw const BleDisconnectedException(
        'No client connected to send state notification',
      );
    }

    final bytes = _codec.encode(message);
    Logger.debug(
      'sendStateNotification type=${message.type.value} msgId=${message.messageId} '
      'bytes=${bytes.length} peer=${_redactedPeer(_connectedClientId!)}',
      tag: 'BlePeripheralManager',
    );
    await BlePeripheral.updateCharacteristic(
      characteristicId: _stateNotifyCharUuid,
      value: bytes,
      deviceId: _connectedClientId,
    );
  }

  Future<void> sendControl(BleMessage message) async {
    if (!hasConnectedClient) {
      throw const BleDisconnectedException(
        'No client connected to send control message',
      );
    }

    final bytes = _codec.encode(message);
    if (Platform.isIOS) {
      _controlToStateFallbackCount++;
      Logger.warn(
        'iOS sendControl rerouted to state notify '
        '(type=${message.type.value}, msgId=${message.messageId}, bytes=${bytes.length}, '
        'fallbackCount=$_controlToStateFallbackCount)',
        tag: 'BlePeripheralManager',
      );

      await BlePeripheral.updateCharacteristic(
        characteristicId: _stateNotifyCharUuid,
        value: bytes,
        deviceId: _connectedClientId,
      );
      return;
    }

    try {
      Logger.debug(
        'sendControl type=${message.type.value} msgId=${message.messageId} '
        'bytes=${bytes.length} peer=${_redactedPeer(_connectedClientId!)}',
        tag: 'BlePeripheralManager',
      );
      await BlePeripheral.updateCharacteristic(
        characteristicId: _controlCharUuid,
        value: bytes,
        deviceId: _connectedClientId,
      );
    } catch (e) {
      // iOS peripheral implementations can fail to resolve CONTROL
      // characteristic updates in some sessions. Fallback to STATE_NOTIFY
      // keeps protocol bytes intact while avoiding connection failure.
      if (!Platform.isIOS) rethrow;

      _controlUpdateFailureCount++;

      Logger.warn(
        'sendControl failed on iOS, falling back to state notification '
        '(failureCount=$_controlUpdateFailureCount): $e',
        tag: 'BlePeripheralManager',
      );

      await BlePeripheral.updateCharacteristic(
        characteristicId: _stateNotifyCharUuid,
        value: bytes,
        deviceId: _connectedClientId,
      );
    }
  }

  /// Handles a raw GATT link.  This is intentionally not the public
  /// `clientConnected` event: a peer still has to subscribe to STATE_NOTIFY
  /// before game protocol traffic is allowed.
  void _handleRawLinkConnected(String deviceId) {
    _ensurePendingPeer(deviceId);
    if (!_isUnfinishedPeer(deviceId)) return;
    _emitSetupPhase(BleSetupPhase.subscribing);
  }

  void _handleRawLinkDisconnected(String deviceId) {
    if (_connectedClientId == deviceId) {
      _disconnectReadyClient(deviceId);
    } else if (_pendingClientId == deviceId) {
      // Release the slot at once.  The opponent may come back under the same or
      // a new private address, and the advertiser is still running for it.
      _emitSetupPhase(
        BleSetupPhase.cancelled,
        reason: 'Peer disconnected before setup finished',
      );
      _clearPreReadyState();
    }
  }

  // A disconnect after protocol readiness is a real game disconnect.
  void _disconnectReadyClient(String deviceId) {
    _connectedClientId = null;
    _didDeferInitialHandshakeForward = false;
    _clientDisconnectedController.add(deviceId);
    _clearPreReadyState();
  }

  // Pairing is up to the operating system and only shown while it runs.  Its
  // outcome decides nothing: a link that is really lost is reported as such.
  void _handleBondStateChange(String deviceId, BondState bondState) {
    if (!_isUnfinishedPeer(deviceId)) return;

    _emitSetupPhase(
      bondState == BondState.bonding
          ? BleSetupPhase.pairing
          : BleSetupPhase.subscribing,
    );
  }

  void _handleCharacteristicSubscriptionChange(
    String deviceId,
    String characteristicId,
    bool isSubscribed,
    String? _,
  ) {
    if (!_isStateNotifyCharacteristic(characteristicId)) return;

    if (!isSubscribed) {
      // Losing the required subscription after readiness makes the transport
      // unusable even if Android has not delivered its disconnect callback.
      if (_connectedClientId == deviceId) _disconnectReadyClient(deviceId);
      return;
    }

    // On Apple platforms a subscription is the first dependable signal that a
    // central is interacting with our peripheral, so it may open the session.
    _ensurePendingPeer(deviceId);
    if (_isUnfinishedPeer(deviceId)) _promotePendingPeer(deviceId);
  }

  void _ensurePendingPeer(String deviceId) {
    if (_isActivePeer(deviceId)) return;

    if (_pendingClientId != null || _connectedClientId != null) {
      Logger.warn(
        'Ignoring second peer during active BLE setup '
        '(attempt=$_setupAttemptId, phase=${_setupPhase?.name ?? 'ready'})',
        tag: 'BlePeripheralManager',
      );
      return;
    }

    if (!_acceptingPeers) {
      Logger.debug(
        'Ignored stale peer callback after setup was cancelled',
        tag: 'BlePeripheralManager',
      );
      return;
    }

    _setupAttemptId++;
    _pendingClientId = deviceId;
    _earlyHandshake = null;
    _emitSetupPhase(BleSetupPhase.connecting, force: true);
    _armSetupDeadline(_setupAttemptId);

    Logger.debug(
      'Started host BLE setup attempt=$_setupAttemptId '
      '(role=host, platform=${Platform.operatingSystem})',
      tag: 'BlePeripheralManager',
    );
  }

  bool _isActivePeer(String deviceId) =>
      deviceId == _pendingClientId || deviceId == _connectedClientId;

  // Setup callbacks for a ready client must not emit a phase during the game.
  bool _isUnfinishedPeer(String deviceId) =>
      deviceId == _pendingClientId && _connectedClientId == null;

  bool _isStateNotifyCharacteristic(String characteristicId) =>
      characteristicId.toLowerCase() == _stateNotifyCharUuid.toLowerCase();

  void _promotePendingPeer(String peerId) {
    _setupDeadlineTimer?.cancel();
    _setupDeadlineTimer = null;
    _connectedClientId = peerId;
    _emitSetupPhase(BleSetupPhase.ready);
    _clientConnectedController.add(peerId);
    unawaited(_stopAdvertisingForReadyPeer());
  }

  /// Delivers a handshake that arrived before anybody listened, at most once.
  ///
  /// [messages] is a broadcast stream and drops events nobody hears, so the
  /// host transport calls this once its own consumer is listening.
  void deliverEarlyHandshake() {
    final peerId = _connectedClientId;
    if (peerId == null) return;
    _transportListening = true;
    final handshake = _earlyHandshake;
    if (handshake == null) return;
    _earlyHandshake = null;
    final attemptId = _setupAttemptId;

    void forward() {
      if (_connectedClientId != peerId ||
          _setupAttemptId != attemptId ||
          _messageController.isClosed) {
        return;
      }
      _messageController.add(handshake);
    }

    if (Platform.isIOS) {
      _didDeferInitialHandshakeForward = true;
      Future.delayed(
        const Duration(
          milliseconds: TimingConstants.peripheralHandshakeForwardDelayMs,
        ),
        forward,
      );
    } else {
      forward();
    }
  }

  void _armSetupDeadline(int attemptId) {
    _setupDeadlineTimer?.cancel();
    _setupDeadlineTimer = Timer(
      setupTimeout,
      () {
        if (_setupAttemptId != attemptId || _connectedClientId != null) return;
        _failPendingSetup(
          _setupPhase == BleSetupPhase.pairing
              ? 'Pairing timed out'
              : 'Connection setup timed out',
        );
      },
    );
  }

  void _failPendingSetup(String reason) {
    if (_pendingClientId == null || _connectedClientId != null) return;

    Logger.warn(
      'Host BLE setup failed (attempt=$_setupAttemptId, role=host, '
      'platform=${Platform.operatingSystem}, phase=${_setupPhase?.name ?? 'unknown'}, '
      'reason=$reason)',
      tag: 'BlePeripheralManager',
    );
    _emitSetupPhase(BleSetupPhase.failed, reason: reason, force: true);
    // Invalidate native peer generation before accepting the next opponent.
    // Restarting the advertiser also frees the native slot, which this peer's
    // link would otherwise keep.
    _acceptingPeers = false;
    _clearPreReadyState();
    unawaited(_restartAdvertisingAfterSetupFailure());
  }

  Future<void> _restartAdvertisingAfterSetupFailure() async {
    final gameName = _advertisingGameName;
    if (gameName == null || !_isInitialized) return;

    try {
      if (_isAdvertising) {
        await BlePeripheral.stopAdvertising();
        // The host may have left in the meantime.
        if (_advertisingGameName != gameName || !_isInitialized) return;
        _isAdvertising = false;
      }
      await startAdvertising(gameName);
    } catch (error) {
      _reportAdvertisingFailure(error);
    }
  }

  void _clearPreReadyState() {
    _setupDeadlineTimer?.cancel();
    _setupDeadlineTimer = null;
    _pendingClientId = null;
    _earlyHandshake = null;
    _transportListening = false;
  }

  void _resetSetupState({required bool emitCancelled}) {
    if (emitCancelled && _pendingClientId != null && _connectedClientId == null) {
      _emitSetupPhase(
        BleSetupPhase.cancelled,
        reason: 'Setup cancelled',
        force: true,
      );
    }
    _clearPreReadyState();
    _connectedClientId = null;
    _setupPhase = null;
    _setupAttemptId++;
  }

  void _emitSetupPhase(
    BleSetupPhase phase, {
    String? reason,
    bool force = false,
  }) {
    if (!force && _setupPhase == phase) return;
    _setupPhase = phase;
    if (_setupEventsController.isClosed) return;

    final event = PeerSetupEvent(
      attemptId: _setupAttemptId,
      phase: phase,
      isHost: true,
      platform: Platform.operatingSystem,
      occurredAt: DateTime.now(),
      reason: reason,
    );
    Logger.debug(event.toString(), tag: 'BlePeripheralManager');
    _setupEventsController.add(event);
  }

  String _redactedPeer(String deviceId) {
    if (deviceId.length <= 4) return 'peer';
    return '...${deviceId.substring(deviceId.length - 4)}';
  }

  Future<void> dispose() async {
    await stopAdvertising();
    _setupDeadlineTimer?.cancel();
    _setupDeadlineTimer = null;
    _connectedClientId = null;
    _pendingClientId = null;
    _didDeferInitialHandshakeForward = false;
    _controlUpdateFailureCount = 0;
    _controlToStateFallbackCount = 0;
    _isInitialized = false;
    await _messageController.close();
    await _clientConnectedController.close();
    await _clientDisconnectedController.close();
    await _setupEventsController.close();
    await _advertisingFailuresController.close();
  }
}
