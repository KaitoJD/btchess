import 'dart:typed_data';

import 'package:ble_peripheral/ble_peripheral.dart';
import 'package:btchess/infrastructure/bluetooth/message_codec.dart';
import 'package:btchess/infrastructure/bluetooth/message_models.dart';

/// Stands in for the native plugin on the host.
class FakePeripheral extends BlePeripheralInterface {
  bool advertising = false;
  int advertisingStarts = 0;

  /// The order of the calls that matter for a teardown.
  final List<String> calls = [];

  /// Messages sent to the client.
  final List<BleMessage> notifications = [];

  /// The name of the latest advertisement.
  String? advertisedName;

  /// Runs while the service is being added.
  void Function() onAddService = () {};

  /// Can delay or fail the start of advertising.
  Future<void> Function() onStart = () async {};

  /// Makes stopping the advertiser fail.
  Exception? stopError;
  AdvertisementStatusUpdateCallback? _advertisingStatus;
  BleStateCallback? _bleState;
  WriteRequestCallback? _writeRequest;
  BondStateCallback? _bondStateChange;
  CharacteristicSubscriptionChangeCallback? _subscriptionChange;
  ConnectionStateChangeCallback? _connectionStateChange;

  @override
  Future<void> addService(BleService service, {Duration? timeout}) async {
    calls.add('addService');
    onAddService();
  }

  @override
  Future<bool> askBlePermission() async => true;

  @override
  Future<void> clearServices() async => calls.add('clearServices');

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
  ) {
    _advertisingStatus = callback;
  }

  @override
  void setBleStateChangeCallback(BleStateCallback callback) {
    _bleState = callback;
  }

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
    advertisedName = localName;
    await onStart();
    advertising = true;
    advertisingStarts++;
  }

  @override
  Future<void> stopAdvertising() async {
    calls.add('stopAdvertising');
    if (stopError case final error?) throw error;
    advertising = false;
    // The plugin reports a normal stop as well.
    _advertisingStatus?.call(false, null);
  }

  @override
  Future<void> disconnectPeer() async => calls.add('disconnectPeer');

  @override
  Future<void> updateCharacteristic({
    required String characteristicId,
    required Uint8List value,
    String? deviceId,
  }) async {
    final message = const MessageCodec().decode(value);
    notifications.add(message);
    calls.add('notify ${message.type.name}');
  }

  void emitAdvertisingFailure(String error) {
    advertising = false;
    _advertisingStatus?.call(false, error);
  }

  // ignore: avoid_positional_boolean_parameters
  void emitBluetooth(bool isOn) => _bleState?.call(isOn);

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
