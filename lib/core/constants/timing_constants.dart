abstract class TimingConstants {
  // Timeouts

  static const int ackTimeoutMs = 3000;
  static const int chunkReassemblyTimeoutMs = 10000;
  static const int pingIntervalMs = 15000;
  static const int disconnectTimeoutMs = 30000;
  static const int connectionTimeoutMs = 10000;
  // One client-side deadline covers the initial link, any reconnect, GATT
  // setup, and the protocol handshake.
  static const int connectionSetupTimeoutMs = 90000;
  // How long a connected peer may hold the host's only slot before it has
  // subscribed. No person has to confirm anything, but the client may first
  // wait pairingWaitTimeoutMs for a pairing that the system started.
  static const int hostSetupTimeoutMs = 45000;
  static const int pairingWaitTimeoutMs = 30000;
  static const int pairingReconnectTimeoutMs = 30000;
  static const int pairingObservationDelayMs = 500;
  static const int staleHandleRescanCooldownMs = 6000;
  // Kept well below the reconnect window so there is time left to connect.
  static const int staleHandleRescanTimeoutMs = 8000;
  // After the first match, keep listening briefly for a lobby of the same name.
  static const int staleHandleRescanSettleMs = 1500;
  // Limits opening the very first link, so an unreachable host fails early.
  static const int connectionRecoveryBudgetMs = 30000;
  static const int connectionRetryDelayMs = 1200;
  static const int handshakeTimeoutMs = 45000;
  // Both together bound how long leaving waits for the opponent to be told.
  static const int leaveSendTimeoutMs = 400;
  static const int leaveFlushDelayMs = 200;
  static const int peripheralInitSettleDelayMs = 250;
  static const int peripheralServiceAddTimeoutMs = 6000;
  static const int peripheralServiceAddRetryDelayMs = 600;
  static const int peripheralHandshakeForwardDelayMs = 150;
  static const int peripheralServiceReadyDelayMs = 400;

  // Retries

  static const int maxMoveRetries = 2;
  static const int totalMoveAttempts = 3;
  static const List<int> retryBackoffMs = [500, 1000];

  // Rate Limiting

  static const int maxMovesPerSecond = 2;
  static const int drawOfferCooldownMs = 30000;
  static const int syncRequestCooldownMs = 5000;
}
