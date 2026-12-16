import Foundation

/// Valu: the pure rules for where a Verus dlight wallet may start, and whether an existing wallet
/// database may be used. No SDK types and no I/O, so `tests/native/run.sh` tests them with `swiftc`.
/// `VerusBirthday` and `VerusLightClient` do the I/O and call these rules.
enum VerusStartRules {
  /// Blocks below the server tip for the birthday of a new wallet (about 100 minutes on Verus).
  static let reorgMargin = 100

  /// The most bundled checkpoints that a wallet start tries (each costs a server request).
  static let maxBundledCandidates = 3

  /// Recent starts (a server tree state or a bundled checkpoint above the Sapling activation) are
  /// for VRSC only. A VRSCTEST wallet starts at the Sapling activation, whatever birthday JS passes,
  /// as before this work.
  static func recentStartsAllowed(chain: String) -> Bool {
    chain == "VRSC"
  }

  // MARK: Sapling tree

  /// The BLS12-381 scalar field modulus r, little-endian. A Sapling tree node must be below it.
  static let fieldModulusLE: [UInt8] = Array([
    0x73, 0xed, 0xa7, 0x53, 0x29, 0x9d, 0x7d, 0x48, 0x33, 0x39, 0xd8, 0x08, 0x09, 0xa1, 0xd8, 0x05,
    0x53, 0xbd, 0xa4, 0x02, 0xff, 0xfe, 0x5b, 0xfe, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01,
  ].reversed())

  /// True when 32 little-endian bytes are a canonical field element (what Rust's node decoder needs).
  static func isCanonicalNode(_ node: ArraySlice<UInt8>) -> Bool {
    guard node.count == 32 else { return false }
    let bytes = Array(node)
    for index in stride(from: 31, through: 0, by: -1) {
      if bytes[index] < fieldModulusLE[index] { return true }
      if bytes[index] > fieldModulusLE[index] { return false }
    }
    return false  // equal to r
  }

  /// The number of leaves in a legacy Sapling commitment tree (hex, as `z_gettreestate` gives it),
  /// or nil when the text is not one tree that Rust can read (structure, depth and node encoding).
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
        guard position + 32 <= bytes.count, isCanonicalNode(bytes[position..<position + 32]) else { return nil }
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
    // CompactSize values of 0xfd and above are never used for a depth-32 tree (at most 31 parents).
    guard parentCount <= 31 else { return nil }

    var size: UInt64 = (hasLeft ? 1 : 0) + (hasRight ? 1 : 0)
    for level in 0..<parentCount {
      guard let hasParent = readOptionalNode() else { return nil }
      if hasParent { size += UInt64(1) << UInt64(level + 1) }
    }
    guard position == bytes.count else { return nil }
    // A tree with parents but no left leaf makes Rust panic when it builds the frontier.
    if size > 0 && !hasLeft { return nil }
    return size
  }

  // MARK: First block after a start

  /// What a start check needs from one compact block.
  struct BlockFacts: Equatable {
    let height: Int
    /// Block hash bytes as in the compact block (internal order).
    let hash: [UInt8]
    let prevHash: [UInt8]
    /// `chainMetadata.saplingCommitmentTreeSize`, or nil when the block has no chain metadata.
    let saplingTreeSize: UInt32?
    /// Sapling outputs in all transactions of the block.
    let saplingOutputs: Int
  }

  /// Hash bytes in display order (reversed), lowercase hex, as in tree states and checkpoint files.
  static func displayHex(_ bytes: [UInt8]) -> String {
    bytes.reversed().map { String(format: "%02x", $0) }.joined()
  }

  /// The note position count that Rust starts with at `block` when the wallet database has no row
  /// for the block before it (zcash_client_backend `scan_block_with_runners`): the block's tree size
  /// minus its outputs. Nil when Rust would not take it from the tree size (no chain metadata: Rust
  /// then counts the block's outputs only) or when Rust rejects the size (smaller than the outputs).
  static func rustStartCount(_ block: BlockFacts) -> UInt64? {
    guard let size = block.saplingTreeSize else { return nil }
    guard Int(size) >= block.saplingOutputs else { return nil }
    return UInt64(size) - UInt64(block.saplingOutputs)
  }

  /// The check for a start at height S with a frontier of `frontierSize` leaves and block hash
  /// `startHash` (display hex). Rust inserts the frontier at S and numbers the notes of block S + 1
  /// from `rustStartCount(first)`; both must agree. Returns nil when the start passes, else why not.
  static func firstBlockCheck(
    start: Int,
    startHash: String,
    frontierSize: UInt64,
    atStart: BlockFacts,
    first: BlockFacts
  ) -> String? {
    if let problem = startBlockCheck(start: start, startHash: startHash, frontierSize: frontierSize, atStart: atStart) {
      return problem
    }
    guard first.height == start + 1 else { return "first block has height \(first.height), not \(start + 1)" }
    guard first.prevHash == atStart.hash else { return "block \(start + 1) does not follow block \(start)" }
    guard let count = rustStartCount(first) else { return "block \(start + 1) has no usable tree size" }
    guard count == frontierSize else {
      return "block \(start + 1) starts its note count at \(count), not at the frontier size \(frontierSize)"
    }
    return nil
  }

  /// The part of `firstBlockCheck` that needs only block S. A problem here rejects the start also
  /// when block S + 1 did not arrive.
  static func startBlockCheck(start: Int, startHash: String, frontierSize: UInt64, atStart: BlockFacts) -> String? {
    guard atStart.height == start else { return "block at \(start) has height \(atStart.height)" }
    guard displayHex(atStart.hash) == startHash.lowercased() else { return "block hash at \(start) is not the start hash" }
    guard let startSize = atStart.saplingTreeSize else { return "block \(start) has no tree size" }
    guard UInt64(startSize) == frontierSize else {
      return "block \(start) tree size \(startSize) is not the frontier size \(frontierSize)"
    }
    return nil
  }

  // MARK: Start candidates

  enum Candidate: Equatable {
    /// The server tree state at the birthday.
    case server(Int)
    /// A bundled checkpoint at or below the birthday.
    case bundled(Int)
    /// The Sapling activation, as before recent birthdays (no check needed: the old behaviour).
    case activation
  }

  /// The starts to try, in order, for a new wallet database with birthday `birthday`. Every start
  /// before `.activation` is used only when `acceptStart` allows it (and Rust accepts its tree).
  static func startCandidates(
    birthday: Int,
    activation: Int,
    chain: String,
    bundledHeights: [Int]
  ) -> [Candidate] {
    guard recentStartsAllowed(chain: chain), birthday > activation else { return [.activation] }
    let bundled = bundledHeights
      .filter { $0 > activation && $0 <= birthday }
      .sorted(by: >)
      .prefix(maxBundledCandidates)
      .map { Candidate.bundled($0) }
    return [.server(birthday)] + bundled + [.activation]
  }

  /// The result of the runtime check of one start.
  enum CheckOutcome: Equatable {
    /// The server answered and `firstBlockCheck` passed.
    case passed
    /// The server answered, but the start fails a check (or its tree or file is not usable).
    case failed
    /// The server did not answer in time, or the request failed.
    case serverUnreachable
  }

  /// True when a wallet may start at `candidate` after a check with `outcome`.
  /// - activation: always (no check needed, the old behaviour).
  /// - server tree state: only when the check passed.
  /// - bundled: when the check passed, or when the server cannot be reached: the bundled VRSC
  ///   files pass the same first-block rule in scripts/verus-checkpoints.py. Never on VRSCTEST.
  static func acceptStart(_ candidate: Candidate, chain: String, outcome: CheckOutcome) -> Bool {
    guard recentStartsAllowed(chain: chain) else { return candidate == .activation }
    switch candidate {
    case .activation:
      return true
    case .server:
      return outcome == .passed
    case .bundled:
      return outcome == .passed || outcome == .serverUnreachable
    }
  }

  // MARK: Existing wallet database

  enum DatabaseState: Equatable {
    /// No main database file.
    case absent
    /// The file exists, but it cannot be opened or read (busy, damaged, no permission).
    case unreadable(String)
    /// The file has no account yet.
    case noAccount
    /// The first account (lowest id): its encoded unified full viewing key and birthday height.
    case account(ufvk: String, birthday: Int)
  }

  /// The text of a stored key from all its bytes: nil with an embedded NUL or invalid UTF-8.
  static func keyText(_ bytes: [UInt8]) -> String? {
    guard !bytes.contains(0) else { return nil }
    return String(bytes: bytes, encoding: .utf8)
  }

  /// The state of the first account row as SQLite returns it. A viewing key that is NULL, not text
  /// or does not decode, or a birthday that is not an integer, makes the database unreadable: the
  /// open stops and nothing is removed. Only a readable key of another owner is a mismatch.
  /// - `ufvk`: nil when the column is NULL or not text.
  /// - `birthday`: nil when the column is not an integer.
  static func accountRow(ufvk: String?, ufvkDecodes: Bool, birthday: Int?) -> DatabaseState {
    guard let ufvk else { return .unreadable("viewing key is not text") }
    guard ufvkDecodes else { return .unreadable("viewing key does not decode") }
    guard let birthday else { return .unreadable("birthday is not an integer") }
    // The same bounds as Android: a block height is a positive UInt32.
    guard (1...Int(UInt32.max)).contains(birthday) else { return .unreadable("birthday \(birthday) is out of range") }
    return .account(ufvk: ufvk, birthday: birthday)
  }

  enum DatabaseDecision: Equatable {
    /// No database: the SDK creates one at the chosen start.
    case create
    /// Use the database as it is.
    case keep
    /// Remove the database and its block cache, then create a new one at the chosen start.
    case remove(String)
    /// Do not open the wallet.
    case stop(String)
  }

  /// `expectedUfvk` is the encoded viewing key of account 0 of the key the app passes (seed or
  /// spending key), for the network of this database. `birthday` is the height JS passes.
  static func databaseDecision(_ state: DatabaseState, expectedUfvk: String, birthday: Int) -> DatabaseDecision {
    switch state {
    case .absent:
      return .create
    case let .unreadable(reason):
      return .stop("wallet database cannot be read (\(reason))")
    case .noAccount:
      return .remove("wallet database has no account")
    case let .account(ufvk, databaseBirthday):
      guard ufvk == expectedUfvk else { return .remove("wallet database belongs to another key") }
      // Rust stores a birthday one above the start height (the frontier height).
      if databaseBirthday > birthday + 1 {
        return .remove("wallet database birthday \(databaseBirthday) is later than \(birthday)")
      }
      return .keep
    }
  }

  /// A live wallet in the bridge map may be started again only for the same network and key.
  static func mayReuseLiveWallet(liveNetwork: String, liveUfvk: String, network: String, ufvk: String) -> Bool {
    liveNetwork == network && liveUfvk == ufvk
  }

  // MARK: New wallet birthday

  /// What the server said about itself and its tip (`GetLightdInfo` and `GetLatestBlock`).
  struct ServerTip: Equatable {
    let chainName: String
    let saplingActivation: Int
    let infoHeight: Int
    let latestHeight: Int
  }

  /// The birthday of a wallet whose seed the app has just made. Never the device clock.
  /// - `server`: nil when the server did not answer in time.
  /// - A known tip never gives a bundled checkpoint.
  /// - `serverInfo`: the getInfo answer alone. A server of another chain or activation gives the
  ///   activation also when the tip call failed.
  static func newWalletBirthday(
    chain: String,
    activation: Int,
    server: ServerTip?,
    newestBundled: Int?,
    serverInfo: (chainName: String, saplingActivation: Int)? = nil
  ) -> (height: Int, source: String) {
    guard recentStartsAllowed(chain: chain) else { return (activation, "sapling") }
    if let serverInfo, serverInfo.chainName != chain || serverInfo.saplingActivation != activation {
      return (activation, "sapling (server is not \(chain))")
    }
    if let server {
      guard server.chainName == chain, server.saplingActivation == activation else {
        return (activation, "sapling (server is not \(chain))")
      }
      guard abs(server.infoHeight - server.latestHeight) <= reorgMargin else {
        return (activation, "sapling (server tips \(server.infoHeight) and \(server.latestHeight) disagree)")
      }
      let height = min(server.infoHeight, server.latestHeight) - reorgMargin
      guard height > activation else { return (activation, "sapling (server tip at or below activation)") }
      return (height, "server")
    }
    if let newestBundled, newestBundled > activation {
      return (newestBundled, "bundle")
    }
    return (activation, "sapling")
  }
}
