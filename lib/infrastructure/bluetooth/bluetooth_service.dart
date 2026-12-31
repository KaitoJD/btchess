import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import '../../core/constants/ble_constants.dart';
import '../../core/constants/timing_constants.dart';
import '../../core/errors/app_exception.dart';
import '../../core/errors/ble_exception.dart';
import '../../core/utils/logger.dart';
import 'ble_connection.dart';
import 'ble_peripheral.dart';
import 'ble_setup.dart';

class BleDeviceInfo {
  const BleDeviceInfo({
    required this.id,
    required this.name,
    required this.rssi,
    required this.device,
  });

  final String id;
  final String name;
  final int rssi;
  final BluetoothDevice device;
}

/// Durations of scanning and of one central-side setup attempt. Tests use
/// shorter ones.
class BleSetupTimings {
  const BleSetupTimings({
    this.setup = const Duration(
      milliseconds: TimingConstants.connectionSetupTimeoutMs,
    ),
    this.firstLink = const Duration(
      milliseconds: TimingConstants.connectionRecoveryBudgetMs,
    ),
    this.pairingWait = const Duration(
      milliseconds: TimingConstants.pairingWaitTimeoutMs,
    ),
    this.pairingReconnect = const Duration(
      milliseconds: TimingConstants.pairingReconnectTimeoutMs,
    ),
    this.pairingObservation = const Duration(
      milliseconds: TimingConstants.pairingObservationDelayMs,
    ),
    this.retryDelay = const Duration(
      milliseconds: TimingConstants.connectionRetryDelayMs,
    ),
    this.rescanTimeout = const Duration(
      milliseconds: TimingConstants.staleHandleRescanTimeoutMs,
    ),
    this.rescanSettle = const Duration(
      milliseconds: TimingConstants.staleHandleRescanSettleMs,
    ),
    this.scanFallbackDelay = const Duration(
      seconds: BleConstants.scanFallbackDelaySeconds,
    ),
    this.lobbyGoneAfter = const Duration(
      seconds: BleConstants.lobbyGoneAfterSeconds,
    ),
  });

  final Duration setup;
  final Duration firstLink;
  final Duration pairingWait;
  final Duration pairingReconnect;
  final Duration pairingObservation;
  final Duration retryDelay;
  final Duration rescanTimeout;
  final Duration rescanSettle;
  final Duration scanFallbackDelay;
  final Duration lobbyGoneAfter;
}

/// Owns one central-side connect/pair/reconnect attempt.
///
/// BTChess never needs or requests pairing, but the system or an older host may
/// start it.  This object only observes its progress, pauses app-level GATT
/// work for a bounded time while it is in progress, and makes late callbacks
/// harmless once the user cancels or a newer attempt starts.
class BleConnectionAttempt {
  BleConnectionAttempt({
    required this.id,
    required this.isHost,
    required this.deadline,
    required this.platform,
  }) {
    final timeout = deadline.difference(DateTime.now());
    _deadlineTimer = Timer(timeout.isNegative ? Duration.zero : timeout, () {
      const error = BleTimeoutException(
        'Bluetooth setup timed out',
        timeout: Duration(
          milliseconds: TimingConstants.connectionSetupTimeoutMs,
        ),
      );
      fail(error, reason: timeoutReason);
    });
    // The controller normally awaits [connection], while callers that only
    // render phaseStream may never subscribe to [result].  Mark both internal
    // futures as observed without changing the error seen by real callers.
    _connectionCompleter.future.ignore();
    _resultCompleter.future.ignore();
  }

  final int id;
  final bool isHost;
  final DateTime deadline;
  final String platform;

  final StreamController<PeerSetupEvent> _phaseController =
      StreamController<PeerSetupEvent>.broadcast();
  final Completer<BleConnection> _connectionCompleter =
      Completer<BleConnection>();
  final Completer<BleConnection> _resultCompleter = Completer<BleConnection>();
  final Completer<BleSetupPhase> _terminalCompleter =
      Completer<BleSetupPhase>();

  Timer? _deadlineTimer;
  Future<void> Function()? _cancelAction;
  BleSetupPhase? _phase;
  BleConnection? _preparedConnection;
  bool _cancelled = false;

  // The latest result of a pairing that ran during this attempt, if any.
  BluetoothBondState? _observedPairing;
  bool _isBonded = false;
  int _linkCount = 0;

  // Where and why the latest try failed after the link was up.
  String? _failureDetail;

  /// Explains a setup or handshake timeout, blaming pairing only if it was
  /// actually seen to be unfinished or refused.
  String get timeoutReason {
    if (_observedPairing == BluetoothBondState.bonding) {
      return 'Pairing timed out';
    }
    if (_observedPairing == BluetoothBondState.none) return pairingRejected;
    // Phones that were paired earlier encrypt by themselves. If the other one
    // has lost its key, Android 16 drops every link shortly after it opens.
    if (_isBonded && _linkCount > 2) return stalePairing;
    return 'Connection setup timed out';
  }

  static const String pairingRejected = 'Pairing was cancelled or rejected';
  static const String setupFailed = 'Could not finish connecting';
  static const String stalePairing =
      'Stale pairing information. Forget this device on both phones, then scan again.';

  /// Receives every meaningful setup phase for this attempt.
  Stream<PeerSetupEvent> get phaseStream => _phaseController.stream;

  /// Completes after a fresh GATT connection has discovered its services and
  /// subscribed to notifications.  The caller then runs the protocol
  /// handshake and calls [complete] using this same attempt.
  Future<BleConnection> get connection => _connectionCompleter.future;

  /// Completes only when the full setup attempt is ready, including the
  /// controller-owned protocol handshake.
  Future<BleConnection> get result => _resultCompleter.future;

  /// Alias for [result], matching the setup contract's completion wording.
  Future<BleConnection> get completion => result;

  /// Completes when this attempt is ready, failed, or cancelled.  Internal
  /// waits race against it so cancellation does not leave a 90-second timer
  /// alive in the background.
  Future<BleSetupPhase> get terminal => _terminalCompleter.future;

  BleSetupPhase? get phase => _phase;
  bool get isCancelled => _cancelled;
  bool get isActive => !_cancelled && !(_phase?.isTerminal ?? false);
  Duration get remaining {
    final duration = deadline.difference(DateTime.now());
    return duration.isNegative ? Duration.zero : duration;
  }

  /// Lets the controller include its handshaking/ready phases in the same
  /// attempt timeline.  Calls after cancellation or terminal failure are
  /// deliberately ignored.
  void reportPhase(BleSetupPhase phase, {String? reason}) {
    if (!isActive || phase.isTerminal) return;
    _emit(phase, reason: reason);
  }

  /// Marks the protocol as ready after the caller finishes its handshake.
  void complete() {
    if (!isActive) return;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    _emit(BleSetupPhase.ready);
    final connection = _preparedConnection;
    if (!_resultCompleter.isCompleted) {
      if (connection == null) {
        _resultCompleter.completeError(
          const BleConnectionException(
            'Bluetooth setup completed before a transport was prepared',
          ),
        );
      } else {
        _resultCompleter.complete(connection);
      }
    }
    _completeTerminal(BleSetupPhase.ready);
    _closePhaseStream();
  }

  /// Marks the attempt failed and invalidates all pending callbacks.
  void fail(Object error, {String? reason, StackTrace? stackTrace}) {
    if (!isActive) return;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    _emit(BleSetupPhase.failed, reason: reason ?? 'setup failed');
    if (!_connectionCompleter.isCompleted) {
      _connectionCompleter.completeError(error, stackTrace);
    }
    if (!_resultCompleter.isCompleted) {
      _resultCompleter.completeError(error, stackTrace);
    }
    _completeTerminal(BleSetupPhase.failed);
    final cancelAction = _cancelAction;
    if (cancelAction != null) {
      unawaited(cancelAction());
    }
    _closePhaseStream();
  }

  /// Cancels this app-level attempt.  It intentionally does not attempt to
  /// dismiss the operating system's pairing dialog or delete a saved bond.
  Future<void> cancel() async {
    if (!isActive) return;
    _cancelled = true;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    _emit(BleSetupPhase.cancelled, reason: 'cancelled by user or superseded');

    final cancelAction = _cancelAction;
    if (cancelAction != null) {
      try {
        await cancelAction();
      } catch (_) {
        // Cancellation must remain idempotent even when GATT has already
        // disappeared due to the system pairing flow.
      }
    }

    if (!_connectionCompleter.isCompleted) {
      _connectionCompleter.completeError(
        const BleDisconnectedException('Bluetooth setup attempt cancelled'),
      );
    }
    if (!_resultCompleter.isCompleted) {
      _resultCompleter.completeError(
        const BleDisconnectedException('Bluetooth setup attempt cancelled'),
      );
    }
    _completeTerminal(BleSetupPhase.cancelled);
    _closePhaseStream();
  }

  void _setCancelAction(Future<void> Function() cancelAction) {
    _cancelAction = cancelAction;
    if (_cancelled) {
      unawaited(cancelAction());
    }
  }

  void _completeConnection(BleConnection connection) {
    if (!isActive || _connectionCompleter.isCompleted) return;
    _preparedConnection = connection;
    _connectionCompleter.complete(connection);
  }

  void _emit(BleSetupPhase phase, {String? reason}) {
    _phase = phase;
    final event = PeerSetupEvent(
      attemptId: id,
      phase: phase,
      isHost: isHost,
      platform: platform,
      occurredAt: DateTime.now(),
      reason: reason,
    );
    if (!_phaseController.isClosed) {
      _phaseController.add(event);
    }
    Logger.debug(
      'BLE setup attempt=$id role=${isHost ? 'host' : 'client'} '
      'platform=$platform phase=${phase.name}'
      '${reason == null ? '' : ' reason=$reason'}',
      tag: 'BluetoothService',
    );
  }

  void _closePhaseStream() {
    if (!_phaseController.isClosed) {
      unawaited(_phaseController.close());
    }
  }

  void _completeTerminal(BleSetupPhase phase) {
    if (!_terminalCompleter.isCompleted) {
      _terminalCompleter.complete(phase);
    }
  }
}

class BluetoothService {
  BluetoothService({
    BleSetupTimings timings = const BleSetupTimings(),
    @visibleForTesting bool? isAndroid,
    @visibleForTesting bool? isIOS,
  }) : _timings = timings,
       _isAndroid = isAndroid ?? Platform.isAndroid,
       _isIOS = isIOS ?? Platform.isIOS;

  final BleSetupTimings _timings;
  final bool _isAndroid;
  final bool _isIOS;

  // iOS does not say whether an error is temporary. Try a few times, then show
  // what went wrong instead of repeating a lasting problem until the deadline.
  static const int _maxIosSetupTries = 3;

  // BLE peripheral manager for host advertising mode
  final BlePeripheralManager _peripheralManager = BlePeripheralManager();

  // Stream controller for scanned devices
  final StreamController<List<BleDeviceInfo>> _devicesController =
      StreamController<List<BleDeviceInfo>>.broadcast();

  // Tells that a scan ended without a call to [stopScanning]
  final StreamController<void> _scanEndedController =
      StreamController<void>.broadcast();

  static final Guid _chessService = Guid(BleConstants.serviceUuid);

  // Lobbies that are open now, and when each was last heard
  final Map<String, BleDeviceInfo> _discoveredDevices = {};
  final Map<String, DateTime> _lastSeen = {};

  // Whether a signal strength changed since the list was last published
  bool _signalsChanged = false;

  // Scan subscription
  StreamSubscription<List<ScanResult>>? _scanSubscription;

  StreamSubscription<bool>? _scanEndSubscription;

  // Optional timer for switching from service-filter scan to broad scan
  Timer? _scanFallbackTimer;

  // Removes lobbies that are no longer heard
  Timer? _expiryTimer;

  // Identifies the latest scan, so that a stopped one cannot continue.
  int _scanGeneration = 0;

  // Whether currently scanning
  bool _isScanning = false;

  // Only one central-side setup attempt may own a remote device at a time.
  // Replacing it cancels the old generation so stale platform callbacks cannot
  // revive an abandoned lobby.
  BleConnectionAttempt? _activeCentralAttempt;
  int _nextConnectionAttemptId = 0;

  // Stream of discovered devices
  Stream<List<BleDeviceInfo>> get discoveredDevices =>
      _devicesController.stream;

  // A scan ended by itself, after a timeout or an error
  Stream<void> get scanEnded => _scanEndedController.stream;

  // Whether BLE is supported on this device
  Future<bool> get isSupported async {
    return FlutterBluePlus.isSupported;
  }

  // Whether Bluetooth is currently on
  Future<bool> get isBluetoothOn async {
    final state = await FlutterBluePlus.adapterState.first;
    return state == BluetoothAdapterState.on;
  }

  // Stream of Bluetooth adapter state changes
  Stream<BluetoothAdapterState> get adapterState =>
      FlutterBluePlus.adapterState;

  // Whether currently scanning
  bool get isScanning => _isScanning;

  // Checks if all required permission are granted
  Future<bool> checkPermissions() async {
    // flutter_blue_plus handles permission requests internally
    // This is a simplified check
    try {
      final isSupported = await FlutterBluePlus.isSupported;
      if (!isSupported) return false;

      final state = await FlutterBluePlus.adapterState.first;
      return state == BluetoothAdapterState.on;
    } catch (e) {
      return false;
    }
  }

  // Request Bluetooth to be turned on
  Future<void> requestBluetoothOn() async {
    await FlutterBluePlus.turnOn();
  }

  // Starts scanning for BTChess devices
  Future<void> startScanning() async {
    if (_isScanning) return;

    _isScanning = true;
    final generation = ++_scanGeneration;
    bool stopped() => generation != _scanGeneration;
    _discoveredDevices.clear();
    _lastSeen.clear();
    _signalsChanged = false;

    try {
      if (!await isBluetoothOn) {
        throw const BleNotAvailableException('Bluetooth is not enabled');
      }
      if (stopped()) return;
      // Without a running scan, onScanResults leaves out the results of the
      // previous one. Those would list lobbies that closed long ago.
      await FlutterBluePlus.stopScan();
      if (stopped()) return;
      _scanSubscription = FlutterBluePlus.onScanResults.listen(
        _handleScanResults,
        onError: _handleScanError,
      );

      Logger.debug(
        _isIOS
            ? 'Starting compatibility-first broad scan on iOS'
            : 'Starting service-filtered scan',
        tag: 'BluetoothService',
      );
      await _startPlatformScan(filtered: !_isIOS);
      if (stopped()) return;
      _watchScanEnd();
      _expiryTimer = Timer.periodic(
        _timings.lobbyGoneAfter ~/ 6,
        (_) => _dropClosedLobbies(),
      );
      if (!_isIOS) _scheduleScanFallback(generation);
    } catch (_) {
      // Whoever stopped this scan is not interested in its outcome.
      if (stopped()) return;
      _releaseScan();
      rethrow;
    }
  }

  // Reports every single advertisement, so that a lobby which stops
  // advertising can be told from one that is still open.
  Future<void> _startPlatformScan({required bool filtered}) {
    return FlutterBluePlus.startScan(
      withServices: [if (filtered) _chessService],
      timeout: const Duration(seconds: BleConstants.scanTimeoutSeconds),
      continuousUpdates: true,
      oneByOne: true,
    );
  }

  void _scheduleScanFallback(int generation) {
    _scanFallbackTimer = Timer(_timings.scanFallbackDelay, () async {
      if (_discoveredDevices.isNotEmpty) return;

      Logger.debug(
        'No devices found with service-filtered scan, retrying without '
        'service filter',
        tag: 'BluetoothService',
      );
      try {
        // Restarting ends the filtered scan, which is not the end of ours.
        unawaited(_scanEndSubscription?.cancel());
        _scanEndSubscription = null;
        await _startPlatformScan(filtered: false);
      } catch (error) {
        Logger.warn(
          'Failed to switch to scan fallback mode (${error.runtimeType})',
          tag: 'BluetoothService',
        );
      }
      // Also notices a scan that could not be started again.
      if (generation == _scanGeneration) _watchScanEnd();
    });
  }

  // The scan can end by itself: after its timeout, or with Bluetooth.
  void _watchScanEnd() {
    _scanEndSubscription = FlutterBluePlus.isScanning.listen((isRunning) {
      if (!isRunning) _endScan('Scan ended');
    });
  }

  void _handleScanResults(List<ScanResult> results) {
    var listChanged = false;
    for (final result in results) {
      final id = result.device.remoteId.str;
      final known = _discoveredDevices[id];
      final name = _lobbyName(result, known?.name);
      if (name == null) continue;

      _lastSeen[id] = result.timeStamp;
      if (known?.name == name && known?.rssi == result.rssi) continue;
      _discoveredDevices[id] = BleDeviceInfo(
        id: id,
        name: name,
        rssi: result.rssi,
        device: result.device,
      );
      if (known?.name == name) {
        _signalsChanged = true;
      } else {
        listChanged = true;
      }
    }

    if (listChanged) _publishDevices();
  }

  // The name of the lobby that sent this advertisement, or null if it is not
  // from an open lobby. Every open lobby advertises our service. A name alone
  // proves nothing: the system remembers it, and an iPhone can go on sending it
  // with its other advertisements after it has stopped hosting.
  String? _lobbyName(ScanResult result, String? knownName) {
    bool isLobbyName(String name) =>
        name.startsWith(BleConstants.deviceNamePrefix);

    final advertisement = result.advertisementData;
    if (!advertisement.serviceUuids.contains(_chessService)) return null;
    final advertisedName = advertisement.advName.trim();
    if (isLobbyName(advertisedName)) return advertisedName;
    // The name can arrive in a separate packet.
    if (knownName != null) return knownName;
    final systemName = result.device.platformName.trim();
    return isLobbyName(systemName) ? systemName : null;
  }

  void _dropClosedLobbies() {
    final now = DateTime.now();
    final closed = [
      for (final MapEntry(key: id, value: seen) in _lastSeen.entries)
        if (now.difference(seen) > _timings.lobbyGoneAfter) id,
    ];
    for (final id in closed) {
      _lastSeen.remove(id);
      _discoveredDevices.remove(id);
    }
    // Signal strength changes all the time; once per check is often enough.
    if (closed.isNotEmpty || _signalsChanged) _publishDevices();
  }

  void _publishDevices() {
    _signalsChanged = false;
    if (_devicesController.isClosed) return;
    _devicesController.add(_discoveredDevices.values.toList());
  }

  ({String name, String source}) _extractDeviceName(ScanResult result) {
    String? fromLocalName;
    String? fromAdvName;

    // Access advertisement fields dynamically so we remain compatible
    // across minor plugin API differences.
    final advData = result.advertisementData as dynamic;
    try {
      fromLocalName = advData.localName as String?;
    } catch (_) {}
    try {
      fromAdvName = advData.advName as String?;
    } catch (_) {}

    final localName = (fromLocalName ?? '').trim();
    if (localName.isNotEmpty) {
      return (name: localName, source: 'advertisement.localName');
    }

    final advName = (fromAdvName ?? '').trim();
    if (advName.isNotEmpty) {
      return (name: advName, source: 'advertisement.advName');
    }

    final platformName = result.device.platformName.trim();
    return (name: platformName, source: 'device.platformName');
  }

  void _handleScanError(Object error) {
    Logger.error('Scan error (${error.runtimeType})', tag: 'BluetoothService');
    _endScan('Scan failed');
  }

  void _endScan(String reason) {
    if (!_isScanning) return;
    Logger.debug(reason, tag: 'BluetoothService');
    unawaited(stopScanning().catchError((Object _) {}));
    if (!_scanEndedController.isClosed) _scanEndedController.add(null);
  }

  // Stops scanning
  Future<void> stopScanning() async {
    if (!_isScanning) return;

    _releaseScan();
    // Waits its turn behind a scan that is still starting.
    await FlutterBluePlus.stopScan();
  }

  // Ends our side at once: no timer or late result may act on this scan while
  // the platform is still stopping it.
  void _releaseScan() {
    _scanGeneration++;
    _isScanning = false;
    _scanFallbackTimer?.cancel();
    _scanFallbackTimer = null;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    unawaited(_scanEndSubscription?.cancel());
    _scanEndSubscription = null;
    unawaited(_scanSubscription?.cancel());
    _scanSubscription = null;
  }

  /// Starts a central/client connection attempt immediately.
  ///
  /// The returned object owns the 90-second setup deadline.  Its GATT
  /// transport becomes available through [BleConnectionAttempt.connection];
  /// callers should then report `handshaking`/`ready` on the same attempt so
  /// the UI observes one continuous connect → pair → reconnect flow.
  BleConnectionAttempt startConnectionAttempt(
    BleDeviceInfo deviceInfo, {
    bool asHost = false,
  }) {
    final previous = _activeCentralAttempt;
    if (previous != null && previous.isActive) {
      unawaited(previous.cancel());
    }

    final attempt = BleConnectionAttempt(
      id: ++_nextConnectionAttemptId,
      isHost: asHost,
      deadline: DateTime.now().add(_timings.setup),
      platform: _platformLabel,
    );
    _activeCentralAttempt = attempt;

    // Starting in a microtask gives the controller a chance to subscribe to
    // phaseStream before the first `connecting` event is emitted.
    unawaited(
      Future<void>.microtask(
        () => _runCentralAttempt(attempt, deviceInfo, asHost: asHost),
      ),
    );
    return attempt;
  }

  /// Compatibility wrapper for callers that only need a connected transport.
  /// New setup flows should use [startConnectionAttempt] to surface pairing
  /// progress and preserve cancellation identity through the handshake.
  Future<BleConnection> connect(
    BleDeviceInfo deviceInfo, {
    bool asHost = false,
  }) async {
    final attempt = startConnectionAttempt(deviceInfo, asHost: asHost);
    final connection = await attempt.connection;
    attempt.complete();
    return connection;
  }

  Future<void> _runCentralAttempt(
    BleConnectionAttempt attempt,
    BleDeviceInfo initialDeviceInfo, {
    required bool asHost,
  }) async {
    var deviceInfo = initialDeviceInfo;
    var device = deviceInfo.device;
    StreamSubscription<BluetoothConnectionState>? linkSubscription;
    StreamSubscription<BluetoothBondState>? bondSubscription;
    var linkConnected = false;
    var hasEverConnected = false;
    var linkGeneration = 0;
    var pairingInProgress = false;
    var pairingWasObserved = false;
    var pairingRefusals = 0;
    var observedLinkGeneration = 0;
    DateTime? lastStaleHandleRescanAt;
    Completer<void>? pairingSettled;
    var setupTries = 0;
    DisconnectReason? linkLossReason;

    void updateLinkState({required bool connected}) {
      if (connected && !linkConnected) {
        linkGeneration++;
        attempt._linkCount = linkGeneration;
      }
      linkConnected = connected;
      hasEverConnected = hasEverConnected || connected;
    }

    void ensureAttemptActive() {
      if (!attempt.isActive) {
        throw const BleDisconnectedException(
          'Bluetooth setup attempt is no longer active',
        );
      }
      if (attempt.remaining.inMilliseconds <= 0) {
        throw const BleTimeoutException(
          'Bluetooth setup timed out',
          timeout: Duration(
            milliseconds: TimingConstants.connectionSetupTimeoutMs,
          ),
        );
      }
    }

    DateTime boundedDeadline([DateTime? secondaryDeadline]) {
      if (secondaryDeadline == null ||
          secondaryDeadline.isAfter(attempt.deadline)) {
        return attempt.deadline;
      }
      return secondaryDeadline;
    }

    Future<T> awaitForAttempt<T>(
      Future<T> operation, {
      DateTime? secondaryDeadline,
    }) async {
      // It has already started. If the checks below throw first, nobody would
      // handle its error.
      operation.ignore();
      ensureAttemptActive();
      final deadline = boundedDeadline(secondaryDeadline);
      final remaining = deadline.difference(DateTime.now());
      if (remaining.inMilliseconds <= 0) {
        throw const BleTimeoutException(
          'Bluetooth setup timed out',
          timeout: Duration(
            milliseconds: TimingConstants.connectionSetupTimeoutMs,
          ),
        );
      }

      return Future.any<T>([
        operation,
        Future<T>.delayed(
          remaining,
          () => throw const BleTimeoutException(
            'Bluetooth setup timed out',
            timeout: Duration(
              milliseconds: TimingConstants.connectionSetupTimeoutMs,
            ),
          ),
        ),
        attempt.terminal.then<T>(
          (_) => throw const BleDisconnectedException(
            'Bluetooth setup attempt ended before the operation completed',
          ),
        ),
      ]);
    }

    Future<void> delayForAttempt(
      Duration duration, {
      DateTime? secondaryDeadline,
    }) {
      return awaitForAttempt<void>(
        Future<void>.delayed(duration),
        secondaryDeadline: secondaryDeadline,
      );
    }

    Future<void> cancelSubscriptions() async {
      await linkSubscription?.cancel();
      await bondSubscription?.cancel();
      linkSubscription = null;
      bondSubscription = null;
    }

    Future<void> replaceObservedDevice(BleDeviceInfo replacement) async {
      await cancelSubscriptions();
      deviceInfo = replacement;
      device = replacement.device;
      updateLinkState(connected: false);
      pairingInProgress = false;
      pairingSettled = null;
      if (attempt._observedPairing == BluetoothBondState.bonding) {
        // The state of the new handle is not the outcome of this pairing.
        attempt._observedPairing = null;
      }

      linkSubscription = device.connectionState.listen((connectionState) {
        if (!attempt.isActive) return;

        if (connectionState == BluetoothConnectionState.connected) {
          updateLinkState(connected: true);
          return;
        }

        if (!hasEverConnected) return;
        updateLinkState(connected: false);
        final reason = device.disconnectReason;
        // Our own disconnects explain nothing.
        if (reason?.code != _canceledByUsCode) linkLossReason = reason;
        if (pairingInProgress) {
          attempt.reportPhase(
            BleSetupPhase.awaitingReconnect,
            reason: 'GATT link changed during pairing',
          );
        }
      });

      if (_isAndroid) {
        bondSubscription = device.bondState.listen((bondState) {
          if (!attempt.isActive) return;
          attempt._isBonded = bondState == BluetoothBondState.bonded;

          if (bondState == BluetoothBondState.bonding) {
            pairingWasObserved = true;
            attempt._observedPairing = bondState;
            if (!pairingInProgress) {
              pairingInProgress = true;
              pairingSettled = Completer<void>();
            }
            attempt.reportPhase(BleSetupPhase.pairing);
            return;
          }

          // The stream starts with the current state, which is no outcome.
          if (attempt._observedPairing != BluetoothBondState.bonding) return;
          attempt._observedPairing = bondState;
          if (bondState == BluetoothBondState.none) pairingRefusals++;
          pairingInProgress = false;
          pairingSettled?.complete();
          pairingSettled = null;

          if (bondState == BluetoothBondState.bonded && !linkConnected) {
            attempt.reportPhase(
              BleSetupPhase.awaitingReconnect,
              reason: 'bond completed; waiting for GATT reconnect',
            );
          }
        });
      }
    }

    attempt._setCancelAction(() async {
      await cancelSubscriptions();
      try {
        await device.disconnect();
      } catch (_) {
        // GATT can already be gone after a system-managed pairing transition.
      }
    });

    Future<void> runConnectLoop({
      required bool reconnecting,
      DateTime? reconnectDeadline,
    }) async {
      // The first-link budget no longer applies once any link has been up.
      DateTime retryDeadline() => boundedDeadline(
        reconnecting || !hasEverConnected ? reconnectDeadline : null,
      );
      var physicalAttempt = 0;

      while (true) {
        ensureAttemptActive();
        if (retryDeadline().difference(DateTime.now()).inMilliseconds <= 0) {
          throw BleTimeoutException(
            'Timed out opening BLE link',
            timeout: reconnecting ? _timings.pairingReconnect : _timings.setup,
          );
        }

        physicalAttempt++;
        attempt.reportPhase(
          reconnecting
              ? BleSetupPhase.awaitingReconnect
              : BleSetupPhase.connecting,
          reason: reconnecting ? 'reconnect attempt $physicalAttempt' : null,
        );

        try {
          if (!device.isConnected) {
            final remainingMs = retryDeadline()
                .difference(DateTime.now())
                .inMilliseconds
                .clamp(1, TimingConstants.connectionTimeoutMs)
                .toInt();
            await awaitForAttempt<void>(
              device.connect(
                license: License.nonprofit,
                // MTU is requested later, once any system pairing has settled.
                mtu: null,
                timeout: Duration(milliseconds: remainingMs),
              ),
              secondaryDeadline: retryDeadline(),
            );
          }
          ensureAttemptActive();
          updateLinkState(connected: device.isConnected);
          return;
        } catch (error) {
          if (!attempt.isActive) rethrow;
          if (_isApplePairingLost(error, null)) throw _stalePairingError;
          if (!_isRecoverableConnectFailure(error) ||
              retryDeadline().difference(DateTime.now()).inMilliseconds <= 0) {
            rethrow;
          }

          final canRescanStaleHandle =
              lastStaleHandleRescanAt == null ||
              DateTime.now()
                      .difference(lastStaleHandleRescanAt!)
                      .inMilliseconds >=
                  TimingConstants.staleHandleRescanCooldownMs;
          if (_shouldRescanForStaleHandle(error) && canRescanStaleHandle) {
            lastStaleHandleRescanAt = DateTime.now();
            final replacement = await rescanExactLobby(
              expectedName: deviceInfo.name,
              staleId: deviceInfo.id,
              attempt: attempt,
              deadline: retryDeadline(),
            );
            if (replacement != null) {
              await replaceObservedDevice(replacement);
            }
          }

          Logger.warn(
            'BLE setup attempt=${attempt.id} retrying link after '
            '${error.runtimeType}',
            tag: 'BluetoothService',
          );
          await delayForAttempt(
            _timings.retryDelay,
            secondaryDeadline: retryDeadline(),
          );
        }
      }
    }

    Future<void> connectLink({
      required bool reconnecting,
      DateTime? reconnectDeadline,
    }) async {
      try {
        await runConnectLoop(
          reconnecting: reconnecting,
          reconnectDeadline: reconnectDeadline,
        );
      } catch (error) {
        // The window can run out inside a connect call, a rescan or a retry
        // delay. Whichever it was, a paired peer that never came back points to
        // a stale bond, and one that left after a refusal wants the pairing.
        // The overall setup deadline is not evidence of either.
        final windowExpired =
            reconnectDeadline != null &&
            reconnectDeadline.isBefore(attempt.deadline) &&
            // Timers may fire marginally before the wall clock gets there.
            reconnectDeadline.difference(DateTime.now()).inMilliseconds <= 50;
        if (!attempt.isActive ||
            !windowExpired ||
            !_isRecoverableConnectFailure(error)) {
          rethrow;
        }
        if (pairingRefusals > 0) throw _pairingRejectedError;
        if (pairingWasObserved) {
          throw BleTimeoutException(
            _reconnectAfterPairingExpired,
            timeout: _timings.pairingReconnect,
          );
        }
        if (!hasEverConnected) {
          throw BleTimeoutException(
            _hostUnreachable,
            timeout: _timings.firstLink,
          );
        }
        rethrow;
      }
    }

    Future<void> waitForPairingAndUsableLink() async {
      ensureAttemptActive();
      if (_isAndroid) {
        // An older host, or the system for phones that were paired before, can
        // start pairing just after the link opens. Look for that once per link,
        // before any app-level MTU/discovery/subscribe operation.
        if (observedLinkGeneration != linkGeneration) {
          observedLinkGeneration = linkGeneration;
          await delayForAttempt(_timings.pairingObservation);
        }

        final settled = pairingSettled;
        if (pairingInProgress && settled != null) {
          attempt.reportPhase(BleSetupPhase.pairing);
          await awaitForAttempt<void>(
            settled.future.timeout(
              _timings.pairingWait,
              onTimeout: () {
                // The game does not need the bond, so carry on without it.
                pairingInProgress = false;
                Logger.warn(
                  'BLE setup attempt=${attempt.id} stopped waiting for pairing',
                  tag: 'BluetoothService',
                );
              },
            ),
          );
        }
        // One refusal is fine if the link still works or can be reopened. A
        // host that asks again insists on pairing.
        if (pairingRefusals > 1) throw _pairingRejectedError;
      }

      if (linkConnected && device.isConnected) return;

      await connectLink(
        reconnecting: hasEverConnected || pairingWasObserved,
        reconnectDeadline: DateTime.now().add(_timings.pairingReconnect),
      );

      // Pairing can start again on the new link.
      if (_isAndroid) await waitForPairingAndUsableLink();
    }

    Future<BleConnection> initializeFreshGatt() async {
      await waitForPairingAndUsableLink();

      if (_isAndroid) {
        try {
          await awaitForAttempt<int>(device.requestMtu(BleConstants.maxMtu));
        } catch (error) {
          if (!device.isConnected || pairingInProgress) rethrow;
          Logger.warn(
            'BLE setup attempt=${attempt.id} could not negotiate MTU '
            '(${error.runtimeType}); continuing with the platform MTU',
            tag: 'BluetoothService',
          );
        }
      }

      await waitForPairingAndUsableLink();
      final setupLinkGeneration = linkGeneration;
      final connection = BleConnection(device: device, isHost: asHost);
      await connection.initialize(
        beforeDiscovery: waitForPairingAndUsableLink,
        beforeSubscription: waitForPairingAndUsableLink,
        onPhase: (phase) {
          switch (phase) {
            case BleConnectionInitializationPhase.discovering:
              attempt.reportPhase(BleSetupPhase.discovering);
              break;
            case BleConnectionInitializationPhase.subscribing:
              attempt.reportPhase(BleSetupPhase.subscribing);
              break;
          }
        },
      );
      await waitForPairingAndUsableLink();
      if (linkGeneration != setupLinkGeneration) {
        throw const BleDisconnectedException(
          'GATT link changed during setup; fresh characteristics are required',
        );
      }
      return connection;
    }

    try {
      await stopScanning();
      await replaceObservedDevice(deviceInfo);
      await connectLink(
        reconnecting: false,
        reconnectDeadline: DateTime.now().add(_timings.firstLink),
      );

      while (true) {
        BleConnection? connection;
        setupTries++;
        linkLossReason = null;
        try {
          connection = await initializeFreshGatt();
          ensureAttemptActive();
          attempt._completeConnection(connection);
          return;
        } catch (error) {
          if (!attempt.isActive) return;
          if (_isPairingRejected(error) || _isReconnectWindowExpired(error)) {
            rethrow;
          }

          attempt._failureDetail = _describeSetupFailure(
            error,
            phase: attempt.phase,
            linkLossReason: linkLossReason,
          );
          Logger.error(
            'BLE setup attempt=${attempt.id} try=$setupTries failed '
            '(${attempt._failureDetail})',
            tag: 'BluetoothService',
          );
          if (_isApplePairingLost(error, linkLossReason)) {
            throw _stalePairingError;
          }
          if (_isIOS && setupTries >= _maxIosSetupTries) rethrow;

          final shouldRecover = _isRecoverableInitialSetupFailure(
            error,
            pairingWasObserved: pairingWasObserved,
            linkConnected: linkConnected,
          );
          if (!shouldRecover) rethrow;

          if (connection != null) {
            await connection.disconnect();
          } else if (device.isConnected && !pairingInProgress) {
            try {
              await device.disconnect();
            } catch (_) {
              // The next connect attempt is still valid if this cleanup loses
              // a race with Android's pairing-triggered disconnect.
            }
          }
          updateLinkState(connected: false);

          Logger.warn(
            'BLE setup attempt=${attempt.id} recovering initial GATT setup '
            'after ${error.runtimeType}',
            tag: 'BluetoothService',
          );
          await delayForAttempt(_timings.retryDelay);
          await connectLink(
            reconnecting: true,
            reconnectDeadline: DateTime.now().add(_timings.pairingReconnect),
          );
        }
      }
    } catch (error, stackTrace) {
      if (attempt.isActive) {
        final normalized = error is BleException
            ? error
            : BleConnectionException(
                'Failed to establish Bluetooth connection',
                originalError: error,
              );
        attempt.fail(
          normalized,
          stackTrace: stackTrace,
          reason: _failureReason(attempt, error),
        );
      }
    } finally {
      await cancelSubscriptions();
    }
  }

  bool _isRecoverableConnectFailure(Object error) {
    final text = error.toString().toLowerCase();

    // Permission and adapter-state failures need an explicit user action;
    // retrying them for the setup deadline only hides the real problem.
    if (text.contains('permission')) return false;
    if (_isBluetoothOff(text)) return false;

    // Common transient failures while the OS finishes pairing/bonding or
    // while private addresses rotate and are re-resolved.
    if (text.contains('device not found')) return true;
    if (text.contains('bond')) return true;
    if (text.contains('pair')) return true;
    if (text.contains('status 133')) return true;
    if (text.contains('android-code: 133')) return true; // flutter_blue_plus
    if (text.contains('gatt error')) return true;
    if (text.contains('timeout')) return true;
    if (text.contains('timed out')) return true; // flutter_blue_plus

    // Core Bluetooth does not expose a bond state.  During initial setup, a
    // disconnect or GATT error can simply mean that system pairing UI is still
    // resolving access, so treat it as recoverable until the common deadline.
    if (_isIOS) return true;

    return false;
  }

  bool _isRecoverableInitialSetupFailure(
    Object error, {
    required bool pairingWasObserved,
    required bool linkConnected,
  }) {
    if (_isPairingRejected(error)) return false;
    if (_isRecoverableConnectFailure(error)) return true;
    if (error is BleDisconnectedException || error is BleTimeoutException) {
      return true;
    }

    // Android needs this extra allowance for a service discovery operation
    // interrupted by a bond that the system or an older host created.
    return pairingWasObserved || !linkConnected;
  }

  static const _pairingRejectedError = BleConnectionException(
    'Pairing was cancelled or rejected. Confirm the code on both devices and retry.',
  );

  static const _stalePairingError = BleConnectionException(
    BleConnectionAttempt.stalePairing,
  );

  // Set by flutter_blue_plus on iOS when the app itself ended the link.
  static const int _canceledByUsCode = 23789258;

  static FlutterBluePlusException? _pluginError(Object error) {
    if (error is FlutterBluePlusException) return error;
    final original = error is AppException ? error.originalError : null;
    return original == null ? null : _pluginError(original);
  }

  /// Whether iOS ended the link because the other phone no longer has, or does
  /// not accept, the keys of an earlier pairing. Trying again cannot help.
  static bool _isApplePairingLost(Object error, DisconnectReason? linkLoss) {
    // CBError.peerRemovedPairingInformation and CBError.encryptionTimedOut.
    // Other functions report CBATTError codes, which mean something else.
    const codes = {14, 15};
    final plugin = _pluginError(error);
    return (plugin != null &&
            plugin.platform == ErrorPlatform.apple &&
            plugin.function == 'connect' &&
            codes.contains(plugin.code)) ||
        (linkLoss != null &&
            linkLoss.platform == ErrorPlatform.apple &&
            codes.contains(linkLoss.code));
  }

  /// Names the failed step and the system's error code, without device data, so
  /// that a player can report them.
  static String _describeSetupFailure(
    Object error, {
    required BleSetupPhase? phase,
    required DisconnectReason? linkLossReason,
  }) {
    final plugin = _pluginError(error);
    return [
      phase?.name ?? 'connecting',
      if (plugin != null)
        '${plugin.function} ${plugin.platform.name} ${plugin.code}'
      else if (error.toString().contains('service not found'))
        'no game service'
      else if (error.toString().contains('characteristics not found'))
        'incomplete game service',
      if (linkLossReason != null)
        'link lost ${linkLossReason.platform.name} ${linkLossReason.code}',
    ].join(', ');
  }

  bool _isPairingRejected(Object error) =>
      identical(error, _pairingRejectedError);

  bool _isBluetoothOff(String lowerCaseError) {
    return lowerCaseError.contains('bluetooth is not enabled') ||
        lowerCaseError.contains('bluetooth must be turned on') ||
        lowerCaseError.contains('bluetooth adapter is off');
  }

  static const String _hostUnreachable =
      'Could not reach the other device. Keep both devices nearby and retry.';

  static const String _reconnectAfterPairingExpired =
      'Timed out waiting for BLE reconnect after pairing';

  bool _isReconnectWindowExpired(Object error) {
    return error is BleTimeoutException &&
        error.message == _reconnectAfterPairingExpired;
  }

  bool _shouldRescanForStaleHandle(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('device not found') ||
        text.contains('remote device') ||
        text.contains('invalid handle');
  }

  /// Looks for the lobby [expectedName] under a new address, because the phone
  /// may have rotated the private address [staleId] it was found with.
  ///
  /// Returns null, meaning "retry the original device", if [staleId] is still
  /// advertising, or if zero or several other devices match.
  @visibleForTesting
  Future<BleDeviceInfo?> rescanExactLobby({
    required String expectedName,
    required String staleId,
    required BleConnectionAttempt attempt,
    required DateTime deadline,
  }) async {
    final candidates = <String, BleDeviceInfo>{};
    final remaining = deadline.difference(DateTime.now());
    if (!attempt.isActive || remaining.inMilliseconds <= 0) return null;

    // Always leave at least half of the remaining time to connect.
    final half = remaining ~/ 2;
    final scanWindow = half < _timings.rescanTimeout
        ? half
        : _timings.rescanTimeout;

    var originalStillPresent = false;
    final finished = Completer<void>();
    void finish() {
      if (!finished.isCompleted) finished.complete();
    }

    Timer? settleTimer;
    StreamSubscription<List<ScanResult>>? subscription;
    try {
      // Stop first: while a scan is running, onScanResults replays its results.
      await FlutterBluePlus.stopScan();
      subscription = FlutterBluePlus.onScanResults.listen((results) {
        for (final result in results) {
          final name = _extractDeviceName(result).name;
          // The service UUID filter below and exact name match prevent a stale
          // remote handle from silently switching the user to another lobby.
          if (name != expectedName) continue;
          final id = result.device.remoteId.str;
          if (id == staleId) {
            originalStillPresent = true;
            finish();
            return;
          }
          candidates[id] = BleDeviceInfo(
            id: id,
            name: name,
            rssi: result.rssi,
            device: result.device,
          );
          settleTimer ??= Timer(_timings.rescanSettle, finish);
        }
      }, onError: (Object _) => finish());
      await FlutterBluePlus.startScan(
        withServices: [Guid(BleConstants.serviceUuid)],
        timeout: scanWindow,
      );
      await _awaitAttemptOperation<void>(
        attempt,
        finished.future,
        deadline: DateTime.now().add(scanWindow),
      );
    } catch (_) {
      // A stale-handle scan is best effort.  The ordinary reconnect loop will
      // continue to use the original device if no unambiguous replacement is
      // found before its deadline.
    } finally {
      settleTimer?.cancel();
      try {
        await FlutterBluePlus.stopScan();
      } catch (_) {}
      await subscription?.cancel();
    }

    if (originalStillPresent) {
      Logger.debug(
        'BLE setup attempt=${attempt.id} original address is still advertising',
        tag: 'BluetoothService',
      );
      return null;
    }

    if (!attempt.isActive || candidates.length != 1) {
      Logger.warn(
        'BLE setup attempt=${attempt.id} stale-handle scan produced '
        '${candidates.isEmpty ? 'no' : 'multiple'} exact matches',
        tag: 'BluetoothService',
      );
      return null;
    }

    Logger.debug(
      'BLE setup attempt=${attempt.id} replaced a stale remote handle after '
      'one exact lobby match',
      tag: 'BluetoothService',
    );
    return candidates.values.single;
  }

  Future<T> _awaitAttemptOperation<T>(
    BleConnectionAttempt attempt,
    Future<T> operation, {
    required DateTime deadline,
  }) {
    final remaining = deadline.difference(DateTime.now());
    if (!attempt.isActive || remaining.inMilliseconds <= 0) {
      return Future<T>.error(
        const BleDisconnectedException('Bluetooth setup attempt is inactive'),
      );
    }

    return Future.any<T>([
      operation,
      Future<T>.delayed(
        remaining,
        () => throw const BleTimeoutException(
          'Bluetooth setup timed out',
          timeout: Duration(
            milliseconds: TimingConstants.connectionSetupTimeoutMs,
          ),
        ),
      ),
      attempt.terminal.then<T>(
        (_) => throw const BleDisconnectedException(
          'Bluetooth setup attempt ended before scan completed',
        ),
      ),
    ]);
  }

  String _failureReason(BleConnectionAttempt attempt, Object error) {
    if (_isReconnectWindowExpired(error) ||
        identical(error, _stalePairingError)) {
      return BleConnectionAttempt.stalePairing;
    }
    if (_isPairingRejected(error)) return BleConnectionAttempt.pairingRejected;
    if (error is BleTimeoutException && error.message == _hostUnreachable) {
      return _hostUnreachable;
    }
    final text = error.toString().toLowerCase();
    if (text.contains('permission')) return 'Bluetooth permissions not granted';
    if (_isBluetoothOff(text)) return 'Bluetooth is turned off';
    if (error is BleTimeoutException || error is TimeoutException) {
      return attempt.timeoutReason;
    }
    final detail = attempt._failureDetail;
    if (detail != null) return '${BleConnectionAttempt.setupFailed} ($detail)';
    if (error is BleDisconnectedException) return 'GATT link disconnected';
    return 'setup failed (${error.runtimeType})';
  }

  String get _platformLabel {
    if (_isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    return Platform.operatingSystem;
  }

  // The peripheral manager for host mode
  BlePeripheralManager get peripheralManager => _peripheralManager;

  // Starts advertising as a host using BlePeripheralManager
  Future<void> startAdvertising(String gameName) async {
    await _peripheralManager.initialize();
    await _peripheralManager.startAdvertising(gameName);
  }

  // Stops advertising
  Future<void> stopAdvertising() async {
    await _peripheralManager.stopAdvertising();
  }

  // Gets currently connected devices
  Future<List<BluetoothDevice>> getConnectedDevices() async {
    return FlutterBluePlus.connectedDevices;
  }

  // Disposes resources
  void dispose() {
    final activeAttempt = _activeCentralAttempt;
    if (activeAttempt != null && activeAttempt.isActive) {
      unawaited(activeAttempt.cancel());
    }
    _activeCentralAttempt = null;
    unawaited(stopScanning().catchError((Object _) {}));
    _peripheralManager.dispose();
    _devicesController.close();
    _scanEndedController.close();
  }
}
