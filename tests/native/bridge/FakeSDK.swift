// Stand-in for the SDK (ZCashLightClientKit) that the real ios/VerusLightClient.swift and
// ios/VerusBirthday.swift compile against. Only `SDKSynchronizer` behaves; the rest is types.
// Its behaviour is what the SDK documents: `rewind` and `wipe` complete once, `wipe` removes the
// database near its end and cannot be cancelled, `start` throws when the wallet is not prepared.
import Combine
import Foundation
import SQLite3

typealias BlockHeight = Int
enum NetworkType { case mainnet, testnet }
struct NetworkConstants { let defaultDbNamePrefix = "Test_" }
struct ZcashNetwork { let networkType: NetworkType; let constants = NetworkConstants() }
enum ZcashNetworkBuilder { static func network(for type: NetworkType) -> ZcashNetwork { ZcashNetwork(networkType: type) } }
enum ZcashSDK {
  static let defaultCacheDbName = "caches.db", defaultDataDbName = "data.db", defaultFsCacheName = "fs_cache"
}
enum ZcashError: Error { case derivationToolEncryptionAddressInvalidIndex, synchronizerNotPrepared }

struct Checkpoint: Decodable {
  let height: BlockHeight, hash: String, time: UInt32, saplingTree: String, orchardTree: String?
  static let mainnetMin = Checkpoint(height: 1, hash: "", time: 0, saplingTree: "", orchardTree: nil)
  static let testnetMin = mainnetMin
}
protocol CheckpointSource {
  func latestKnownCheckpoint() -> Checkpoint
  func birthday(for height: BlockHeight) -> Checkpoint
}

struct Zatoshi { let amount: Int64; init(_ amount: Int64) { self.amount = amount } }
struct Memo { init(string: String) throws {} }
struct MemoText { func toString() -> String? { nil } }
struct Encoded { let stringEncoded = "key"; let bytes: [UInt8] = []; let account: UInt32 = 0 }
typealias UnifiedSpendingKey = Encoded
typealias UnifiedFullViewingKey = Encoded
typealias SaplingSpendingKey = Encoded
struct Recipient { init(_ text: String, network: NetworkType) throws {} }
struct ChannelKeys {
  let address = "", fullViewingKey: [UInt8] = [], incomingViewingKey: [UInt8] = [], spendingKey: [UInt8]? = nil
}
struct EncryptedPayload { let ephemeralPublicKey: [UInt8] = [], encryptedData: [UInt8] = [], symmetricKey: [UInt8]? = nil }
struct DecryptedData { let data: [UInt8] = [] }
enum Bech32EncodingError: Error { case invalidDataLength }
enum Bech32 {
  static func decode(_ text: String) throws -> (String, [UInt8]) { ("", []) }
  static func encode(hrp: String, data: [UInt8]) throws -> String { "" }
}

struct DerivationTool {
  let networkType: NetworkType
  func deriveUnifiedSpendingKey(transparent_key: [UInt8], extsk: [UInt8], seed: [UInt8], accountIndex: Int) throws -> UnifiedSpendingKey { Encoded() }
  func deriveSaplingSpendingKey(seed: [UInt8], accountIndex: Int) throws -> SaplingSpendingKey { Encoded() }
  func deriveUnifiedFullViewingKey(from: UnifiedSpendingKey) throws -> UnifiedFullViewingKey { Encoded() }
  func deriveShieldedAddress(from: String) throws -> String { "" }
  func isValidUnifiedFullViewingKey(_ key: String) -> Bool { true }
  func isValidUnifiedAddress(_ text: String) -> Bool { true }
  func isValidSaplingAddress(_ text: String) -> Bool { true }
  func isValidTransparentAddress(_ text: String) -> Bool { true }
  func zGetEncryptionAddress(seed: [UInt8]?, extsk: [UInt8]?, hdIndex: Int, encryptionIndex: Int, fromId: [UInt8]?, toId: [UInt8]?, returnSecret: Bool) throws -> ChannelKeys { ChannelKeys() }
  func encryptVerusData(address: [UInt8], dataToEncrypt: [UInt8], returnSsk: Bool) throws -> EncryptedPayload { EncryptedPayload() }
  func decryptVerusData(incomingViewingKey: [UInt8]?, ephemeralPublicKey: [UInt8]?, dataToDecrypt: [UInt8], symmetricKey: [UInt8]?) throws -> DecryptedData { DecryptedData() }
}

// MARK: Server

struct LightWalletEndpoint { let address: String, port: Int, secure: Bool }
struct ZcashCompactBlock { let data: Data }
struct CompactBlock {
  struct Metadata { let saplingCommitmentTreeSize: UInt32 }
  struct Tx { let outputs: [Int] }
  let height: UInt64, hash: Data, prevHash: Data, hasChainMetadata: Bool, chainMetadata: Metadata, vtx: [Tx]
  init(serializedData: Data) throws { throw ZcashError.synchronizerNotPrepared }
}
struct BlockID { var height: UInt64 = 0 }
struct TreeState { let network: String, height: UInt64, hash: String, time: UInt32, saplingTree: String }
struct ServerInfo { let chainName: String, saplingActivationHeight: UInt64, blockHeight: UInt64 }
protocol LightWalletService {
  func blockRange(_ range: ClosedRange<BlockHeight>) -> AsyncThrowingStream<ZcashCompactBlock, Error>
  func getTreeState(_ id: BlockID) async throws -> TreeState
  func getInfo() async throws -> ServerInfo
  func latestBlockHeight() async throws -> BlockHeight
  func closeConnection()
}
struct LightWalletGRPCService: LightWalletService {
  init(endpoint: LightWalletEndpoint) {}
  func blockRange(_ range: ClosedRange<BlockHeight>) -> AsyncThrowingStream<ZcashCompactBlock, Error> { AsyncThrowingStream { $0.finish() } }
  func getTreeState(_ id: BlockID) async throws -> TreeState { throw ZcashError.synchronizerNotPrepared }
  func getInfo() async throws -> ServerInfo { throw ZcashError.synchronizerNotPrepared }
  func latestBlockHeight() async throws -> BlockHeight { throw ZcashError.synchronizerNotPrepared }
  func closeConnection() {}
}

// MARK: Wallet data

struct RawID { func toHexStringTxId() -> String { "" } }
extension Data { func hexEncodedString() -> String { "" } }
enum ZcashTransaction {
  struct Overview {
    let minedHeight: Int?, rawID = RawID(), raw: Data?, blockTime: Double?, value = Zatoshi(0), fee: Zatoshi?
    let isSentTransaction = false, memoCount = 0, isExpiredUmined: Bool?
    func isPending(currentHeight: BlockHeight) -> Bool { false }
  }
}
enum TransactionRecipient { case address(Encoded), internalAccount }
struct PoolBalance { static let zero = PoolBalance(); let spendableValue = Zatoshi(0); func total() -> Zatoshi { Zatoshi(0) } }
struct AccountBalance { let unshielded = Zatoshi(0), saplingBalance = PoolBalance.zero, orchardBalance = PoolBalance.zero }
enum InternalSyncStatus { case unprepared, syncing(Float), synced, stopped, disconnected, error(Error) }
struct SynchronizerState {
  let internalSyncStatus: InternalSyncStatus, latestBlockHeight = 0, lastScannedHeight = 0, accountBalance: AccountBalance? = nil
}
enum SynchronizerEvent { case minedTransaction(ZcashTransaction.Overview), foundTransactions([ZcashTransaction.Overview], ClosedRange<Int>?), other }

enum ZcashSynchronizerAlias: Hashable { case custom(String) }
extension URL { func updateLastPathComponent(with alias: ZcashSynchronizerAlias) -> URL? { self } }
enum UsedAliasesChecker { static func stopUsing(alias: ZcashSynchronizerAlias, id: UUID) {} }
struct SaplingParamsSourceURL { static let `default` = SaplingParamsSourceURL() }
enum WalletInitMode { case newWallet, existingWallet }
enum RewindPolicy { case birthday }
final class Container { func register<T>(type: T.Type, isSingleton: Bool, _ make: @escaping (Container) -> T) {} }
final class Initializer {
  let alias: ZcashSynchronizerAlias, id = UUID(), container = Container(), dataDbURL: URL
  init(
    cacheDbURL: URL?, fsBlockDbRoot: URL, generalStorageURL: URL, dataDbURL: URL, endpoint: LightWalletEndpoint,
    network: ZcashNetwork, spendParamsURL: URL, outputParamsURL: URL, saplingParamsSourceURL: SaplingParamsSourceURL,
    alias: ZcashSynchronizerAlias
  ) { self.alias = alias; self.dataDbURL = dataDbURL }
}

/// The wallet under test. The test sets how long each step takes and which step fails.
final class SDKSynchronizer {
  let initializer: Initializer
  let network = ZcashNetworkBuilder.network(for: .testnet)
  let stateStream = PassthroughSubject<SynchronizerState, Never>()
  let eventStream = PassthroughSubject<SynchronizerEvent, Never>()

  var rewindSeconds = 0.0, wipeSeconds = 0.0
  var startFails = false, rewindFails = false, neverStops = false
  /// The files that `wipe` removes when it ends.
  var walletFile: URL?

  private let lock = NSLock()
  private var state = (running: false, log: [String]())
  var running: Bool { lock.withLock { state.running } }
  var log: [String] { lock.withLock { state.log } }
  private func note(_ step: String, running: Bool? = nil) {
    lock.withLock { state.log.append(step); if let running { state.running = running } }
  }

  init(initializer: Initializer) { self.initializer = initializer }

  func start() async throws {
    if startFails { note("start failed"); throw ZcashError.synchronizerNotPrepared }
    note("start", running: true)
  }
  func stopAndWait(timeout: TimeInterval) async -> Bool {
    if neverStops { note("stop timed out"); return false }
    note("stop", running: false)
    return true
  }
  private func after(_ seconds: Double, _ end: @escaping () throws -> Void) -> AnyPublisher<Void, Error> {
    let subject = PassthroughSubject<Void, Error>()
    Task {
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      do { try end(); subject.send(completion: .finished) } catch { subject.send(completion: .failure(error)) }
    }
    return subject.eraseToAnyPublisher()
  }
  func rewind(_ policy: RewindPolicy) -> AnyPublisher<Void, Error> {
    note("rewind", running: false)
    return after(rewindSeconds) {
      if self.rewindFails { throw ZcashError.synchronizerNotPrepared }
      self.note("rewound")
    }
  }
  func wipe() -> AnyPublisher<Void, Error> {
    note("wipe")
    return after(wipeSeconds) {
      if let file = self.walletFile { try FileManager.default.removeItem(at: file) }
      self.note("wiped")
    }
  }

  func prepare(transparent_key: [UInt8], extsk: [UInt8], seed: [UInt8], walletBirthday: BlockHeight, for: WalletInitMode) async throws -> Bool {
    // As Rust: an existing account stays; a new one gets a birthday one above its start.
    if !FileManager.default.fileExists(atPath: initializer.dataDbURL.path) {
      try Self.makeDatabase(initializer.dataDbURL, birthday: walletBirthday + 1)
    }
    return true
  }
  static func makeDatabase(_ file: URL, birthday: Int) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    let sql = "CREATE TABLE accounts (id INTEGER, ufvk TEXT, birthday_height INTEGER);"
      + "INSERT INTO accounts VALUES (0, '\(Encoded().stringEncoded)', \(birthday));"
    guard sqlite3_open(file.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
      throw ZcashError.synchronizerNotPrepared
    }
  }
  func latestHeight() async throws -> BlockHeight { 0 }
  func linearScanProgressForNetworkHeight(networkHeight: BlockHeight) async throws -> Float { 0 }
  func allTransactions() async throws -> [ZcashTransaction.Overview] { [] }
  func sendToAddress(spendingKey: UnifiedSpendingKey, zatoshi: Zatoshi, toAddress: Recipient, memo: Memo?) async throws -> ZcashTransaction.Overview { throw ZcashError.synchronizerNotPrepared }
  func getUnifiedAddress(accountIndex: Int) async throws -> Encoded { Encoded() }
  func getSaplingAddress(accountIndex: Int) async throws -> Encoded { Encoded() }
  func getTransparentAddress(accountIndex: Int) async throws -> Encoded { Encoded() }
  func getRecipients(for: ZcashTransaction.Overview) async -> [TransactionRecipient] { [] }
  func getMemos(for: ZcashTransaction.Overview) async throws -> [MemoText] { [] }
}
