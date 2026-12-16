import Combine
import Foundation
import SQLite3

/// Valu: the I/O for Verus dlight wallet starts (VRSC and VRSCTEST): server requests with a
/// deadline, bundled checkpoints, and the wallet database files. The decisions are in
/// `VerusStartRules` (pure, tested in tests/native).
///
/// Rules that protect funds:
/// - A wallet starts at a height S above the Sapling activation only when the server's block S and
///   block S + 1 prove that Rust numbers the notes of block S + 1 from the frontier's leaf count
///   (`VerusStartRules.firstBlockCheck`). Else the next candidate, then the Sapling activation.
/// - A wallet database is used only when its first account is the key the app passes and its
///   birthday is not later than the birthday JS passes (`VerusStartRules.databaseDecision`).
/// - Only Verus checkpoint files are bundled (see the podspec). A Zcash file cannot load.
enum VerusBirthday {
  /// Version of the recent-birthday support that JS checks before it stores a recent birthday.
  static let recentBirthdaySupport = 1

  /// Deadline of one server request in a wallet start or a new wallet birthday.
  static let requestDeadline: Double = 8

  /// Time for all start checks of one new wallet database. After it, the Sapling activation.
  static let startChecksBudget: Double = 15

  static func chainName(_ network: ZcashNetwork) -> String {
    network.networkType == .mainnet ? "VRSC" : "VRSCTEST"
  }

  static func saplingActivation(_ network: ZcashNetwork) -> Checkpoint {
    network.networkType == .mainnet ? Checkpoint.mainnetMin : Checkpoint.testnetMin
  }

  // MARK: Deadline

  final class Once {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if done { return false }
      done = true
      return true
    }
  }

  /// The result of `work`, or nil when it throws or takes longer than `seconds`. Returns at the
  /// deadline even when `work` does not react to cancellation.
  static func withDeadline<T>(_ seconds: Double, _ work: @escaping () async throws -> T) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
      let once = Once()
      let task = Task {
        let value = try? await work()
        if once.claim() { continuation.resume(returning: value) }
      }
      Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        if once.claim() {
          task.cancel()
          continuation.resume(returning: nil)
        }
      }
    }
  }

  // MARK: Bundled checkpoints

  static func bundledCheckpointDirectory(_ network: ZcashNetwork) -> URL? {
    Bundle.main.url(
      forResource: network.networkType == .mainnet ? "verus-vrsc" : "verus-vrsctest",
      withExtension: "bundle"
    )
  }

  static func bundledHeights(_ network: ZcashNetwork) -> [Int] {
    guard
      let directory = bundledCheckpointDirectory(network),
      let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
    else { return [] }
    return names
      .filter { $0.hasSuffix(".json") }
      .compactMap { Int($0.dropLast(5)) }
      .sorted()
  }

  /// Loads one bundled checkpoint: network name, height and a tree Rust can read, under exactly one
  /// of the keys `tree` and `saplingTree` (the same rule as scripts/verus-checkpoints.py).
  static func bundledCheckpoint(height: Int, network: ZcashNetwork) -> Checkpoint? {
    guard
      let directory = bundledCheckpointDirectory(network),
      let data = try? Data(contentsOf: directory.appendingPathComponent("\(height).json")),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      (json["network"] as? String) == chainName(network),
      (json["tree"] == nil) != (json["saplingTree"] == nil),
      let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: data),
      checkpoint.height == height,
      VerusStartRules.saplingTreeSize(hex: checkpoint.saplingTree) != nil
    else { return nil }
    return checkpoint
  }

  /// The newest bundled checkpoint that loads, above the Sapling activation.
  static func newestBundledHeight(_ network: ZcashNetwork) -> Int? {
    let activation = saplingActivation(network).height
    return bundledHeights(network).reversed().first { height in
      height > activation && bundledCheckpoint(height: height, network: network) != nil
    }
  }

  // MARK: Server

  static func blockFacts(_ block: ZcashCompactBlock) -> VerusStartRules.BlockFacts? {
    guard let compact = try? CompactBlock(serializedData: block.data) else { return nil }
    return VerusStartRules.BlockFacts(
      height: Int(compact.height),
      hash: [UInt8](compact.hash),
      prevHash: [UInt8](compact.prevHash),
      saplingTreeSize: compact.hasChainMetadata ? compact.chainMetadata.saplingCommitmentTreeSize : nil,
      saplingOutputs: compact.vtx.reduce(0) { $0 + $1.outputs.count }
    )
  }

  enum StartBlocks {
    case blocks(atStart: VerusStartRules.BlockFacts, first: VerusStartRules.BlockFacts)
    /// The server sent the blocks, but they cannot be read.
    case unreadable
    /// Block S arrived and can be read, then the request failed or ran out of time.
    case startOnly(VerusStartRules.BlockFacts)
    /// No answer in time, or the request failed.
    case unreachable
  }

  private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var facts: VerusStartRules.BlockFacts?
    var value: VerusStartRules.BlockFacts? {
      get { lock.lock(); defer { lock.unlock() }; return facts }
      set { lock.lock(); defer { lock.unlock() }; facts = newValue }
    }
  }

  /// Blocks `start` and `start + 1` from the server.
  static func startBlocks(_ start: Int, service: LightWalletService) async -> StartBlocks {
    let seen = Seen()
    let answer = await withDeadline(requestDeadline) { () async throws -> [VerusStartRules.BlockFacts]? in
      var facts: [VerusStartRules.BlockFacts] = []
      for try await block in service.blockRange(start...(start + 1)) {
        guard let fact = blockFacts(block) else { return nil }
        facts.append(fact)
        if facts.count == 1 { seen.value = fact }
        if facts.count == 2 { break }
      }
      return facts.count == 2 ? facts : nil
    }
    guard let answer else { return seen.value.map { .startOnly($0) } ?? .unreachable }
    guard let facts = answer else { return .unreadable }
    return .blocks(atStart: facts[0], first: facts[1])
  }

  /// Checks one start candidate. Returns its checkpoint (nil when there is none to use) and the
  /// outcome; `VerusStartRules.acceptStart` decides. With `serverDown`, no request is made.
  static func checkStart(
    _ candidate: VerusStartRules.Candidate,
    network: ZcashNetwork,
    service: LightWalletService?,
    serverDown: Bool
  ) async -> (checkpoint: Checkpoint?, outcome: VerusStartRules.CheckOutcome) {
    let checkpoint: Checkpoint
    switch candidate {
    case .activation:
      return (saplingActivation(network), .passed)

    case let .server(height):
      guard !serverDown, let service else { return (nil, .serverUnreachable) }
      var request = BlockID()
      request.height = UInt64(height)
      let blockID = request
      guard let treeState = await withDeadline(requestDeadline, { try await service.getTreeState(blockID) }) else {
        NSLog("VerusBirthday: no server tree state at \(height)")
        return (nil, .serverUnreachable)
      }
      guard treeState.height == UInt64(height), treeState.network == chainName(network) else {
        NSLog("VerusBirthday: server tree state is \(treeState.network) at \(treeState.height), asked \(chainName(network)) at \(height)")
        return (nil, .failed)
      }
      checkpoint = Checkpoint(
        height: height,
        hash: treeState.hash.lowercased(),
        time: treeState.time,
        saplingTree: treeState.saplingTree,
        orchardTree: nil
      )

    case let .bundled(height):
      guard let bundled = bundledCheckpoint(height: height, network: network) else {
        NSLog("VerusBirthday: bundled checkpoint \(height) does not load")
        return (nil, .failed)
      }
      checkpoint = bundled
    }
    guard !serverDown, let service else { return (checkpoint, .serverUnreachable) }

    guard let frontierSize = VerusStartRules.saplingTreeSize(hex: checkpoint.saplingTree) else {
      NSLog("VerusBirthday: \(candidate) tree does not parse")
      return (nil, .failed)
    }
    switch await startBlocks(checkpoint.height, service: service) {
    case .unreachable:
      NSLog("VerusBirthday: no server blocks \(checkpoint.height) and \(checkpoint.height + 1) in time")
      return (checkpoint, .serverUnreachable)
    case let .startOnly(atStart):
      // Block S alone: a contradiction rejects the start; else it counts as no answer.
      if let problem = VerusStartRules.startBlockCheck(
        start: checkpoint.height, startHash: checkpoint.hash, frontierSize: frontierSize, atStart: atStart
      ) {
        NSLog("VerusBirthday: \(candidate) fails the check of block \(checkpoint.height): \(problem)")
        return (checkpoint, .failed)
      }
      NSLog("VerusBirthday: block \(checkpoint.height + 1) did not arrive in time")
      return (checkpoint, .serverUnreachable)
    case .unreadable:
      NSLog("VerusBirthday: server blocks \(checkpoint.height) and \(checkpoint.height + 1) cannot be read")
      return (checkpoint, .failed)
    case let .blocks(atStart, first):
      if let problem = VerusStartRules.firstBlockCheck(
        start: checkpoint.height,
        startHash: checkpoint.hash,
        frontierSize: frontierSize,
        atStart: atStart,
        first: first
      ) {
        NSLog("VerusBirthday: \(candidate) fails the first-block check: \(problem)")
        return (checkpoint, .failed)
      }
      NSLog("VerusBirthday: \(candidate) passes the first-block check (frontier \(frontierSize) leaves, block \(checkpoint.height + 1) starts at \(frontierSize))")
      return (checkpoint, .passed)
    }
  }

  /// The checkpoint that only sets the in-memory birthday of a wallet whose account exists (the
  /// account keeps the tree it was made with). The same as before this change.
  static func existingAccountStart(birthday: Int, network: ZcashNetwork) -> Checkpoint {
    let activation = saplingActivation(network)
    guard VerusStartRules.recentStartsAllowed(chain: chainName(network)), birthday > activation.height else {
      return activation
    }
    for height in bundledHeights(network).reversed() where height <= birthday && height > activation.height {
      if let checkpoint = bundledCheckpoint(height: height, network: network) { return checkpoint }
    }
    return activation
  }

  /// The birthday for a wallet whose seed the app has just made. Takes at most `requestDeadline`.
  static func newWalletBirthday(host: String, port: Int, network: ZcashNetwork) async -> (height: Int, source: String) {
    let chain = chainName(network)
    let activation = saplingActivation(network).height
    guard VerusStartRules.recentStartsAllowed(chain: chain) else { return (activation, "sapling") }

    let service = LightWalletGRPCService(endpoint: LightWalletEndpoint(address: host, port: port, secure: true))
    defer { service.closeConnection() }
    // Each call has its own deadline (in parallel), so a getInfo answer is kept when the tip fails.
    async let infoAnswer = withDeadline(requestDeadline) { try await service.getInfo() }
    async let latestAnswer = withDeadline(requestDeadline) { try await service.latestBlockHeight() }
    let (serverInfo, latestHeight) = await (infoAnswer, latestAnswer)
    var tip: VerusStartRules.ServerTip?
    if let serverInfo, let latestHeight {
      tip = VerusStartRules.ServerTip(
        chainName: serverInfo.chainName,
        saplingActivation: Int(serverInfo.saplingActivationHeight),
        infoHeight: Int(serverInfo.blockHeight),
        latestHeight: latestHeight
      )
    }
    if tip == nil { NSLog("VerusBirthday: no server tip in \(Int(requestDeadline)) s for a new wallet birthday") }
    return VerusStartRules.newWalletBirthday(
      chain: chain,
      activation: activation,
      server: tip,
      newestBundled: tip == nil ? newestBundledHeight(network) : nil,
      serverInfo: serverInfo.map { ($0.chainName, Int($0.saplingActivationHeight)) }
    )
  }

  // MARK: Wallet database

  /// The state of the wallet database: absent, unreadable, no account, or its first account.
  static func databaseState(dataDb: URL, network: ZcashNetwork) -> VerusStartRules.DatabaseState {
    guard FileManager.default.fileExists(atPath: dataDb.path) else { return .absent }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    // Read-write without create: a WAL database may need its -shm file to be made for a read.
    let openCode = sqlite3_open_v2(dataDb.path, &db, SQLITE_OPEN_READWRITE, nil)
    guard openCode == SQLITE_OK else { return .unreadable("open \(openCode)") }
    sqlite3_busy_timeout(db, 2000)

    func query(_ sql: String, _ read: (OpaquePointer?) -> VerusStartRules.DatabaseState?) -> VerusStartRules.DatabaseState? {
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
      return read(statement)
    }

    // A database without the accounts table has no account (the SDK never finished making it).
    var hasTable = false
    let tableQuery = query("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'accounts'") { statement in
      guard sqlite3_step(statement) == SQLITE_ROW else { return .unreadable("schema \(sqlite3_errcode(db))") }
      hasTable = sqlite3_column_int(statement, 0) > 0
      return .noAccount
    }
    guard let tableResult = tableQuery else { return .unreadable("schema \(sqlite3_errcode(db))") }
    if case .unreadable = tableResult { return tableResult }
    guard hasTable else { return .noAccount }

    let accountQuery = query("SELECT ufvk, birthday_height FROM accounts ORDER BY id LIMIT 1") { statement in
      switch sqlite3_step(statement) {
      case SQLITE_DONE:
        return .noAccount
      case SQLITE_ROW:
        // All bytes of the text (SQLite count), not up to a NUL: a key with an embedded NUL or
        // invalid UTF-8 is unreadable.
        var ufvk: String?
        if sqlite3_column_type(statement, 0) == SQLITE_TEXT, let text = sqlite3_column_text(statement, 0) {
          let count = Int(sqlite3_column_bytes(statement, 0))
          ufvk = VerusStartRules.keyText([UInt8](UnsafeBufferPointer(start: text, count: count)))
        }
        let birthday = sqlite3_column_type(statement, 1) == SQLITE_INTEGER
          ? Int(sqlite3_column_int64(statement, 1)) : nil
        let decodes = ufvk.map { DerivationTool(networkType: network.networkType).isValidUnifiedFullViewingKey($0) } ?? false
        return VerusStartRules.accountRow(ufvk: ufvk, ufvkDecodes: decodes, birthday: birthday)
      default:
        return .unreadable("accounts \(sqlite3_errcode(db))")
      }
    }
    return accountQuery ?? .unreadable("accounts \(sqlite3_errcode(db))")
  }

  /// A short description of a database state for the log (no keys).
  static func describe(_ state: VerusStartRules.DatabaseState, expectedUfvk: String) -> String {
    switch state {
    case .absent: return "no wallet database"
    case let .unreadable(reason): return "wallet database not readable (\(reason))"
    case .noAccount: return "wallet database without account"
    case let .account(ufvk, birthday):
      return "wallet database birthday \(birthday), owner \(ufvk == expectedUfvk ? "matches" : "does not match")"
    }
  }

  enum FileError: Error, CustomStringConvertible {
    case stillThere(String)
    var description: String {
      switch self {
      case let .stillThere(path): return "could not remove \(path)"
      }
    }
  }

  private static func remove(_ url: URL) throws {
    let fileManager = FileManager.default
    if fileManager.fileExists(atPath: url.path) {
      try fileManager.removeItem(at: url)
    }
    if fileManager.fileExists(atPath: url.path) { throw FileError.stillThere(url.lastPathComponent) }
  }

  /// Removes the SQLite side files of a database whose main file is gone. Throws on any failure.
  static func removeSideFiles(dataDb: URL) throws {
    guard !FileManager.default.fileExists(atPath: dataDb.path) else { throw FileError.stillThere(dataDb.lastPathComponent) }
    for suffix in ["-wal", "-shm", "-journal"] {
      try remove(URL(fileURLWithPath: dataDb.path + suffix))
    }
  }

  /// Removes the block cache (disposable). Throws when it stays.
  static func removeCache(fsBlockDbRoot: URL) throws {
    try remove(fsBlockDbRoot)
  }

  /// Removes the wallet database and the block cache of one wallet. The main file goes first;
  /// its side files go only when it is gone. Throws on any failure. The seed is not stored here.
  static func removeWalletFiles(dataDb: URL, fsBlockDbRoot: URL) throws {
    try remove(dataDb)
    try removeSideFiles(dataDb: dataDb)
    try removeCache(fsBlockDbRoot: fsBlockDbRoot)
  }
}

/// Valu: gives the SDK the start that `VerusBirthday` checked.
struct VerusCheckpointSource: CheckpointSource {
  let network: NetworkType
  let saplingActivation: Checkpoint
  let resolved: Checkpoint

  func latestKnownCheckpoint() -> Checkpoint { resolved }

  func birthday(for height: BlockHeight) -> Checkpoint {
    height >= resolved.height ? resolved : saplingActivation
  }
}

/// Valu: waits for the completion of an SDK publisher (for example `wipe()`).
final class VerusCompletion {
  private var cancellable: AnyCancellable?

  static func wait(for publisher: AnyPublisher<Void, Error>) async throws {
    let holder = VerusCompletion()
    defer { holder.cancellable = nil }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      holder.cancellable = publisher.sink(
        receiveCompletion: { completion in
          switch completion {
          case .finished: continuation.resume()
          case let .failure(error): continuation.resume(throwing: error)
          }
        },
        receiveValue: { _ in }
      )
    }
  }
}
