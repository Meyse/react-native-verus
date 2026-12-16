import Foundation
import SQLite3

/// Valu: birthday and tree state rules for Verus dlight wallets (VRSC and VRSCTEST).
///
/// Rules that protect funds:
/// - The tree state the wallet starts from is always at or below the birthday it was given.
/// - A tree state is used only when it is checked: from the server (height, tree, block hash and,
///   when the block carries it, the tree size), else from a bundled Verus checkpoint (network name,
///   height, tree), else the Sapling activation. Anything that fails a check falls back; nothing
///   here throws.
/// - Only Verus checkpoint files are bundled (see the podspec). A Zcash file cannot load.
enum VerusBirthday {
  /// Version of the recent-birthday support that JS checks before it stores a recent birthday.
  static let recentBirthdaySupport = 1

  /// Blocks below the server tip for the birthday of a new wallet (about 100 minutes on Verus).
  static let reorgMargin = 100

  static func chainName(_ network: ZcashNetwork) -> String {
    network.networkType == .mainnet ? "VRSC" : "VRSCTEST"
  }

  static func saplingActivation(_ network: ZcashNetwork) -> Checkpoint {
    network.networkType == .mainnet ? Checkpoint.mainnetMin : Checkpoint.testnetMin
  }

  // MARK: Sapling tree

  /// Parses a legacy Sapling commitment tree (hex, as in `z_gettreestate`).
  /// Returns its number of leaves, or nil when the text is not exactly one tree.
  static func saplingTreeSize(hex: String) -> UInt64? {
    guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
      bytes.append(byte)
      index = next
    }

    var position = 0
    func readOptionalNode() -> Bool? {
      guard position < bytes.count else { return nil }
      let flag = bytes[position]
      position += 1
      switch flag {
      case 0: return false
      case 1:
        guard position + 32 <= bytes.count else { return nil }
        position += 32
        return true
      default: return nil
      }
    }

    guard let hasLeft = readOptionalNode(), let hasRight = readOptionalNode() else { return nil }
    // A right leaf without a left leaf is not a valid tree.
    if hasRight && !hasLeft { return nil }

    guard position < bytes.count else { return nil }
    let parentCount = Int(bytes[position])
    position += 1
    // CompactSize values of 0xfd and above are never used for a depth-32 tree.
    guard parentCount <= 31 else { return nil }

    var size: UInt64 = (hasLeft ? 1 : 0) + (hasRight ? 1 : 0)
    for level in 0..<parentCount {
      guard let hasParent = readOptionalNode() else { return nil }
      if hasParent { size += UInt64(1) << UInt64(level + 1) }
    }
    guard position == bytes.count else { return nil }
    return size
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

  /// Loads one bundled checkpoint and checks its network name, height and tree.
  static func bundledCheckpoint(height: Int, network: ZcashNetwork) -> Checkpoint? {
    guard
      let directory = bundledCheckpointDirectory(network),
      let data = try? Data(contentsOf: directory.appendingPathComponent("\(height).json")),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      (json["network"] as? String) == chainName(network),
      let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: data),
      checkpoint.height == height,
      saplingTreeSize(hex: checkpoint.saplingTree) != nil
    else { return nil }
    return checkpoint
  }

  /// The newest valid bundled checkpoint at or below `height`.
  static func bundledCheckpoint(atOrBelow height: Int, network: ZcashNetwork) -> Checkpoint? {
    let activation = saplingActivation(network).height
    for candidate in bundledHeights(network).reversed() where candidate <= height && candidate >= activation {
      if let checkpoint = bundledCheckpoint(height: candidate, network: network) {
        return checkpoint
      }
      NSLog("VerusBirthday: bundled checkpoint \(candidate) failed its check, trying an older one")
    }
    return nil
  }

  // MARK: Server tree state

  /// The tree state at `height` from lightwalletd, used only when every check passes.
  static func serverCheckpoint(height: Int, network: ZcashNetwork, service: LightWalletService) async -> Checkpoint? {
    do {
      var blockID = BlockID()
      blockID.height = UInt64(height)
      let treeState = try await service.getTreeState(blockID)
      guard treeState.height == UInt64(height) else {
        NSLog("VerusBirthday: server tree state has height \(treeState.height), asked \(height)")
        return nil
      }
      guard treeState.network == chainName(network) else {
        NSLog("VerusBirthday: server tree state is for network \(treeState.network)")
        return nil
      }
      guard let treeSize = saplingTreeSize(hex: treeState.saplingTree) else {
        NSLog("VerusBirthday: server tree state at \(height) does not parse")
        return nil
      }

      var blocks = service.blockRange(height...height).makeAsyncIterator()
      guard let block = try await blocks.next(), block.height == height else {
        NSLog("VerusBirthday: server has no block at \(height)")
        return nil
      }
      guard block.meta.hash.toHexStringTxId() == treeState.hash.lowercased() else {
        NSLog("VerusBirthday: tree state hash is not the block hash at \(height)")
        return nil
      }
      if
        let compactBlock = try? CompactBlock(serializedData: block.data),
        compactBlock.hasChainMetadata,
        compactBlock.chainMetadata.saplingCommitmentTreeSize > 0,
        UInt64(compactBlock.chainMetadata.saplingCommitmentTreeSize) != treeSize
      {
        NSLog("VerusBirthday: tree size \(treeSize) is not the block's tree size at \(height)")
        return nil
      }

      return Checkpoint(
        height: height,
        hash: treeState.hash.lowercased(),
        time: treeState.time,
        saplingTree: treeState.saplingTree,
        orchardTree: nil
      )
    } catch {
      NSLog("VerusBirthday: server tree state at \(height) failed: \(error)")
      return nil
    }
  }

  // MARK: Resolve

  /// The checked tree state to start a wallet with birthday `birthday` from. Never above `birthday`.
  /// Pass no `service` to skip the server (for example when the account already exists).
  static func resolve(
    birthday: Int,
    network: ZcashNetwork,
    service: LightWalletService?
  ) async -> (checkpoint: Checkpoint, source: String) {
    let activation = saplingActivation(network)
    guard birthday > activation.height else { return (activation, "sapling") }

    if let service, let checkpoint = await serverCheckpoint(height: birthday, network: network, service: service) {
      return (checkpoint, "server")
    }
    if let checkpoint = bundledCheckpoint(atOrBelow: birthday, network: network) {
      return (checkpoint, "bundle")
    }
    return (activation, "sapling")
  }

  /// The birthday for a wallet whose seed the app has just made: the server tip minus the reorg
  /// margin, else the newest bundled checkpoint, else the Sapling activation. Never the device clock.
  static func newWalletBirthday(host: String, port: Int, network: ZcashNetwork) async -> (height: Int, source: String) {
    let activation = saplingActivation(network).height
    let service = LightWalletGRPCService(endpoint: LightWalletEndpoint(address: host, port: port, secure: true))
    defer { service.closeConnection() }
    do {
      let tip = try await service.latestBlockHeight()
      let height = tip - reorgMargin
      if height > activation { return (height, "server") }
    } catch {
      NSLog("VerusBirthday: no server tip for a new wallet birthday: \(error)")
    }
    if let checkpoint = bundledCheckpoint(atOrBelow: Int.max, network: network) {
      return (checkpoint.height, "bundle")
    }
    return (activation, "sapling")
  }

  // MARK: Wallet database

  /// The lowest account birthday in the wallet database, or nil when it has no account or cannot be read.
  static func accountBirthday(dataDb: URL) -> Int? {
    guard FileManager.default.fileExists(atPath: dataDb.path) else { return nil }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(dataDb.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard
      sqlite3_prepare_v2(db, "SELECT MIN(birthday_height) FROM accounts", -1, &statement, nil) == SQLITE_OK,
      sqlite3_step(statement) == SQLITE_ROW,
      sqlite3_column_type(statement, 0) != SQLITE_NULL
    else { return nil }
    return Int(sqlite3_column_int64(statement, 0))
  }

  /// Removes the wallet database and the block cache of one wallet. The seed is not stored here.
  static func removeWalletFiles(dataDb: URL, fsBlockDbRoot: URL) {
    let fileManager = FileManager.default
    for suffix in ["", "-wal", "-shm", "-journal"] {
      let url = URL(fileURLWithPath: dataDb.path + suffix)
      if fileManager.fileExists(atPath: url.path) {
        try? fileManager.removeItem(at: url)
      }
    }
    try? fileManager.removeItem(at: fsBlockDbRoot)
  }
}

/// Valu: gives the SDK the tree state that `VerusBirthday.resolve` checked.
struct VerusCheckpointSource: CheckpointSource {
  let network: NetworkType
  let saplingActivation: Checkpoint
  let resolved: Checkpoint

  func latestKnownCheckpoint() -> Checkpoint { resolved }

  func birthday(for height: BlockHeight) -> Checkpoint {
    height >= resolved.height ? resolved : saplingActivation
  }
}
