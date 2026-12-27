import Combine
import Foundation
import MnemonicSwift
import os
import React

/// Valu: the live wallets by alias. A lock, because the bridge methods run on many threads.
final class WalletMap {
  private let lock = NSLock()
  private var wallets: [String: WalletSynchronizer] = [:]

  subscript(alias: String) -> WalletSynchronizer? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return wallets[alias]
    }
    set {
      lock.lock()
      defer { lock.unlock() }
      wallets[alias] = newValue
    }
  }
}

var SynchronizerMap = WalletMap()

/// Valu: one ordered lifecycle per wallet alias. `initialize`, `start`, `stop`, `rescan` and
/// `stopAndDeleteWallet` of one alias run one after the other, in the order JS called them, and
/// each resolves only when its work is done. A lock (not an actor) keeps the call order.
final class WalletLifecycle {
  static let shared = WalletLifecycle()
  private let lock = NSLock()
  private var tails: [String: Task<Void, Never>] = [:]

  func enqueue(_ alias: String, _ operation: @escaping () async -> Void) {
    lock.lock()
    defer { lock.unlock() }
    let previous = tails[alias]
    tails[alias] = Task {
      await previous?.value
      await operation()
    }
  }
}

struct VerusInitError: Error, CustomStringConvertible {
  let description: String
}

struct TxData {
  var category: String?
  var status: String?
  var minedHeight: Int
  var toAddress: String?
  //var raw: String?
  var rawTransactionId: String
  var blockTimeInSeconds: Int
  var value: String
  var fee: String?
  var memos: [String]?
  var dictionary: [String: Any?] {
    return [
      "status": status,
      "category": category,
      "height": minedHeight,
      "address": toAddress,
      //"raw": raw,
      "txid": rawTransactionId,
      "time": blockTimeInSeconds,
      "amount": value,
      "fee": fee,
      "memos": memos ?? [],
    ]
  }
  var nsDictionary: NSDictionary {
    return dictionary as NSDictionary
  }
}

struct TotalBalances {
  var transparentAvailableZatoshi: Zatoshi
  var transparentTotalZatoshi: Zatoshi
  var saplingAvailableZatoshi: Zatoshi
  var saplingTotalZatoshi: Zatoshi
  var dictionary: [String: Any] {
    return [
      "transparentAvailableZatoshi": String(transparentAvailableZatoshi.amount),
      "transparentTotalZatoshi": String(transparentTotalZatoshi.amount),
      "saplingAvailableZatoshi": String(saplingAvailableZatoshi.amount),
      "saplingTotalZatoshi": String(saplingTotalZatoshi.amount),
    ]
  }
  var nsDictionary: NSDictionary {
    return dictionary as NSDictionary
  }
}

struct ProcessorState {
  var scanProgress: Int
  var networkBlockHeight: Int
  var lastScannedHeight: Int
  var dictionary: [String: Any] {
    return [
      "scanProgress": scanProgress,
      "networkBlockHeight": networkBlockHeight,
      "lastScannedHeight": lastScannedHeight
    ]
  }
  var nsDictionary: NSDictionary {
    return dictionary as NSDictionary
  }
}

// Used when calling reject where there isn't an error object
let genericError = NSError(domain: "", code: 0)

enum HexDataError: Error {
    case invalidLength
    case invalidByte(String)
}

@objc(VerusLightClient)
class VerusLightClient: RCTEventEmitter {

  override static func requiresMainQueueSetup() -> Bool {
    return true
  }
    

  private func getNetworkParams(_ network: String) -> ZcashNetwork {
    switch network {
    case "VRSCTEST":
      return ZcashNetworkBuilder.network(for: .testnet)
    default:
      return ZcashNetworkBuilder.network(for: .mainnet)
    }
  }

  // Valu: JS reads this before it stores a recent birthday for a new wallet.
  @objc override func constantsToExport() -> [AnyHashable: Any]! {
    ["recentBirthdaySupport": VerusBirthday.recentBirthdaySupport]
  }

  // Synchronizer
  @objc func initialize(
    _ seed: String, _ wif: String, _ extsk: String, _ birthdayHeight: Int, _ alias: String, _ networkName: String,
    _ defaultHost: String, _ defaultPort: Int, _ newWallet: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    // Valu: when JS stops waiting for this call (its init timeout), it calls `stop`, which this
    // queue runs after the call: no wallet runs that JS does not know.
    WalletLifecycle.shared.enqueue(alias) {
      do {
        try await self.openWallet(
          seed: seed, extsk: extsk, birthdayHeight: birthdayHeight, alias: alias, networkName: networkName,
          host: defaultHost, port: defaultPort, newWallet: newWallet)
        resolve(nil)
      } catch {
        NSLog("VerusLightClient: initialize failed: \(error)")
        reject("InitializeError", "Synchronizer failed to initialize", error)
      }
    }
  }

  /// Valu: the account-0 viewing key of the key JS passes, as Rust stores it in the wallet database
  /// (`accounts.ufvk`): the same derivation (`UnifiedSpendingKey::from_seed`, account 0) and encoding.
  private func expectedViewingKey(seedBytes: [UInt8], extskBytes: [UInt8], network: ZcashNetwork) throws -> String {
    let tool = DerivationTool(networkType: network.networkType)
    let spendingKey = try tool.deriveUnifiedSpendingKey(
      transparent_key: [], extsk: extskBytes, seed: seedBytes, accountIndex: 0)
    return try tool.deriveUnifiedFullViewingKey(from: spendingKey).stringEncoded
  }

  /// Valu: lets a new synchronizer use the alias of one that is discarded.
  private func releaseAlias(_ synchronizer: SDKSynchronizer) {
    UsedAliasesChecker.stopUsing(alias: synchronizer.initializer.alias, id: synchronizer.initializer.id)
  }

  /// Valu: removes a live wallet from the map after it is stopped. A sync that does not stop keeps
  /// the wallet in the map and fails the call: no file is touched while the SDK may still write.
  private func discardLiveWallet(_ wallet: WalletSynchronizer, alias: String) async throws {
    guard await wallet.synchronizer.stopAndWait(timeout: 10) else {
      throw VerusInitError(description: "the live wallet did not stop within 10 s")
    }
    wallet.cancellables.forEach { $0.cancel() }
    wallet.cancellables.removeAll()
    if SynchronizerMap[alias] === wallet { SynchronizerMap[alias] = nil }
    releaseAlias(wallet.synchronizer)
  }

  private func openWallet(
    seed: String, extsk: String, birthdayHeight: Int, alias: String, networkName: String,
    host: String, port: Int, newWallet: Bool
  ) async throws {
    let network = getNetworkParams(networkName)
    let chain = VerusBirthday.chainName(network)

    let extskBytes = try (extsk.isEmpty ? [] : bytes(from: extsk))
    let seedBytes = try (seed.isEmpty ? [] : Mnemonic.deterministicSeedBytes(from: seed))
    let seedLen = seedBytes.count
    guard seedLen == 0 || seedLen == 32 || seedLen == 64 else {
      throw NSError(
        domain: "InitializeError",
        code: 2,
        userInfo: [
          NSLocalizedDescriptionKey: "Invalid seedBytes length \(seedLen). Expected 0, 32, or 64 bytes."
        ]
      )
    }
    // Valu: the owner check compares this key with the key of a live wallet and of the database.
    let ufvk = try expectedViewingKey(seedBytes: seedBytes, extskBytes: extskBytes, network: network)

    // Valu: a live wallet (stopped by a lock or a profile switch) starts again, but only for the
    // same key and network and with a start not later than this birthday (the rule of the database
    // check below). A profile name used again for another seed has the same alias, and the same seed
    // imported again has an earlier birthday: a late start would hide its older funds.
    if let live = SynchronizerMap[alias] {
      if VerusStartRules.mayReuseLiveWallet(
        liveNetwork: live.network, liveDatabase: live.database, network: chain, ufvk: ufvk, birthday: birthdayHeight
      ) {
        NSLog("VerusLightClient: owner check: live wallet matches, starting it again")
        live.resetSyncStatus()
        try await live.synchronizer.start()
        return
      }
      NSLog("VerusLightClient: owner check: live wallet is another key or network, or starts too late, closing it")
      try await discardLiveWallet(live, alias: alias)
    }

    let dataDbURL = try dataDbURLHelper(alias, network)
    let fsBlockDbRootURL = try fsBlockDbRootURLHelper(alias, network)
    // Valu: the SDK adds the alias prefix to each file name (`URL.updateLastPathComponent`,
    // "VRSC_..."). The checks and removals below must use the files the SDK really opens.
    let syncAlias = ZcashSynchronizerAlias.custom(alias)
    let walletDataDbURL = dataDbURL.updateLastPathComponent(with: syncAlias) ?? dataDbURL
    let walletFsBlockDbRootURL = fsBlockDbRootURL.updateLastPathComponent(with: syncAlias) ?? fsBlockDbRootURL

    // Valu: owner check and birthday guard. A database of another key, or with a later birthday
    // than this wallet needs, is removed; a database that cannot be read stops the open.
    let state = VerusBirthday.databaseState(dataDb: walletDataDbURL, network: network)
    let decision = VerusStartRules.databaseDecision(state, expectedUfvk: ufvk, birthday: birthdayHeight)
    NSLog("VerusLightClient: owner check: \(VerusBirthday.describe(state, expectedUfvk: ufvk)), birthday \(birthdayHeight): \(decision)")
    switch decision {
    case let .stop(reason):
      throw VerusInitError(description: reason)
    case .remove:
      try VerusBirthday.removeWalletFiles(dataDb: walletDataDbURL, fsBlockDbRoot: walletFsBlockDbRootURL)
    case .create:
      try VerusBirthday.removeSideFiles(dataDb: walletDataDbURL)
    case .keep:
      break
    }

    // Valu: the block cache is disposable and its files are written without fsync. Delete it
    // before the first sync of this process, so no partly written file from a crash is read.
    // A cache that cannot be removed stops the open (no scan over an old cache).
    try VerusBirthday.removeCache(fsBlockDbRoot: walletFsBlockDbRootURL)

    clearLegacyDBs(networkName, alias)

    let initMode = newWallet ? WalletInitMode.newWallet : WalletInitMode.existingWallet
    let activation = VerusBirthday.saplingActivation(network)

    func makeWallet(_ checkpoint: Checkpoint) throws -> WalletSynchronizer {
      let initializer = Initializer(
        cacheDbURL: try cacheDbURLHelper(alias, network),
        fsBlockDbRoot: fsBlockDbRootURL,
        generalStorageURL: try generalStorageURLHelper(alias, network),
        dataDbURL: dataDbURL,
        endpoint: LightWalletEndpoint(address: host, port: port, secure: true),
        network: network,
        spendParamsURL: try spendParamsURLHelper(alias),
        outputParamsURL: try outputParamsURLHelper(alias),
        saplingParamsSourceURL: SaplingParamsSourceURL.default,
        alias: syncAlias
      )
      initializer.container.register(type: CheckpointSource.self, isSingleton: true) { _ in
        VerusCheckpointSource(network: network.networkType, saplingActivation: activation, resolved: checkpoint)
      }
      let wallet = try WalletSynchronizer(alias: alias, initializer: initializer, emitter: sendToJs)
      wallet.network = chain
      wallet.dataDbURL = walletDataDbURL
      wallet.fsBlockDbRootURL = walletFsBlockDbRootURL
      return wallet
    }

    func prepare(_ wallet: WalletSynchronizer, _ checkpoint: Checkpoint) async throws {
      _ = try await wallet.synchronizer.prepare(
        transparent_key: [],
        extsk: extskBytes,
        seed: seedBytes,
        walletBirthday: checkpoint.height,
        for: initMode
      )
    }

    var opened: WalletSynchronizer?
    if decision == .keep {
      // The account exists and keeps the tree it was made with. This checkpoint only sets the
      // in-memory birthday, as before.
      let checkpoint = VerusBirthday.existingAccountStart(birthday: birthdayHeight, network: network)
      NSLog("VerusLightClient: birthday \(birthdayHeight) opens the existing account (in-memory start \(checkpoint.height))")
      let wallet = try makeWallet(checkpoint)
      try await prepare(wallet, checkpoint)
      opened = wallet
    } else {
      // A new account: try each start in order. A start is used only when it passes its checks
      // and Rust accepts its tree; a start that Rust rejects leads to the next one.
      let candidates = VerusStartRules.startCandidates(
        birthday: birthdayHeight, activation: activation.height,
        bundledHeights: VerusBirthday.bundledHeights(network))
      // Only a recent start needs the server; an activation start makes no connection here.
      let service = candidates.contains { $0 != .activation }
        ? LightWalletGRPCService(endpoint: LightWalletEndpoint(address: host, port: port, secure: true)) : nil
      defer { service?.closeConnection() }
      let checksStarted = Date()
      var serverDown = false
      for candidate in candidates {
        if candidate != .activation && Date().timeIntervalSince(checksStarted) > VerusBirthday.startChecksBudget {
          NSLog("VerusLightClient: start checks took longer than \(Int(VerusBirthday.startChecksBudget)) s, skipping \(candidate)")
          continue
        }
        let checked = await VerusBirthday.checkStart(candidate, network: network, service: service, serverDown: serverDown)
        if checked.outcome == .serverUnreachable { serverDown = true }
        guard
          VerusStartRules.acceptStart(candidate, outcome: checked.outcome),
          let checkpoint = checked.checkpoint
        else {
          if checked.outcome == .serverUnreachable {
            NSLog("VerusLightClient: server unreachable, \(candidate) is not used without its check")
          }
          continue
        }
        if checked.outcome == .serverUnreachable {
          NSLog("VerusLightClient: server unreachable, \(candidate) is used without the runtime check (the checkpoint script checked it)")
        }
        let wallet = try makeWallet(checkpoint)
        do {
          try await prepare(wallet, checkpoint)
          NSLog("VerusLightClient: birthday \(birthdayHeight) starts from \(candidate) tree state at \(checkpoint.height), new account")
          opened = wallet
          break
        } catch {
          if candidate == .activation { throw error }
          NSLog("VerusLightClient: Rust rejected the start \(candidate): \(error); trying the next start")
          releaseAlias(wallet.synchronizer)
          // The failed database has no account: Rust makes the account in one transaction.
          try VerusBirthday.removeWalletFiles(dataDb: walletDataDbURL, fsBlockDbRoot: walletFsBlockDbRootURL)
        }
      }
    }
    guard let wallet = opened else { throw VerusInitError(description: "no wallet start") }
    wallet.database = VerusBirthday.databaseState(dataDb: walletDataDbURL, network: network)

    try await wallet.synchronizer.start()
    wallet.subscribe()
    SynchronizerMap[alias] = wallet
  }

  @objc func start(
    _ alias: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    WalletLifecycle.shared.enqueue(alias) {
      if let wallet = SynchronizerMap[alias] {
        do {
          // Valu: the wallet is subscribed since it opened; a second subscription would double
          // every event. A restart reports its catch-up again.
          wallet.resetSyncStatus()
          try await wallet.synchronizer.start()
          resolve(nil)
        } catch {
          reject("StartError", "Synchronizer failed to start", error)
        }
      } else {
        reject("StartError", "Wallet does not exist", genericError)
      }
    }
  }

  @objc func stop(
    _ alias: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    // Valu: the wallet stays in the map, so `initialize` can start it again (after its owner
    // check). Resolves when the sync has really stopped, so a quick unlock starts a new sync and is
    // not consumed by the ending one. A sync that does not stop within 10 s rejects.
    WalletLifecycle.shared.enqueue(alias) {
      if let wallet = SynchronizerMap[alias] {
        guard await wallet.synchronizer.stopAndWait(timeout: 10) else {
          NSLog("VerusLightClient: stop: the sync did not end within 10 s")
          reject("StopError", "The sync did not stop within 10 s", genericError)
          return
        }
      }
      resolve(nil)
    }
  }

  /// Valu: seconds from the delete call to the start of the wipe. Verus Mobile makes the call only
  /// with at least 11 s left of its own limit (DLIGHT_ERASE_MARGIN_MS); the stop takes up to 10 s.
  static let deleteStartLimit: Double = 11

  @objc func stopAndDeleteWallet(
    _ alias: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    // Valu: resolves only when the wallet database and its block cache are really gone. No file is
    // removed until the sync has stopped: a sync that does not stop rejects and keeps the wallet in
    // the map. The SDK wipe leaves the synchronizer unprepared on both outcomes, so once it ends the
    // wallet leaves the map (the next open is a cold prepare through the owner check). A wipe error
    // rejects and removes no more files.
    // The answer comes only after the last file operation, so after a rejection nothing is removed.
    // A running wipe has no time limit here, because it cannot be cancelled: the caller sets the
    // limit for its user. The wipe starts only within `deleteStartLimit` of the call; later the
    // caller may have given up, so the call rejects and removes nothing.
    let called = DispatchTime.now().uptimeNanoseconds
    WalletLifecycle.shared.enqueue(alias) {
      guard let wallet = SynchronizerMap[alias] else {
        reject("DeleteWalletError", "Something went wrong trying to wipe DB", genericError)
        return
      }
      guard await wallet.synchronizer.stopAndWait(timeout: 10) else {
        NSLog("VerusLightClient: delete: the sync did not end within 10 s, nothing removed")
        reject("DeleteWalletError", "The sync did not stop within 10 s", genericError)
        return
      }
      let waited = Double(DispatchTime.now().uptimeNanoseconds - called) / 1_000_000_000
      guard waited <= Self.deleteStartLimit else {
        NSLog("VerusLightClient: delete: \(Int(waited)) s passed before the wipe could start, nothing removed")
        reject("DeleteWalletError", "The wallet was busy for too long", genericError)
        return
      }
      // The processor is idle, so the SDK wipes now (not in a hook after a sync).
      var wipeError: Error?
      do { try await VerusCompletion.wait(for: wallet.synchronizer.wipe()) } catch { wipeError = error }
      wallet.cancellables.forEach { $0.cancel() }
      wallet.cancellables.removeAll()
      SynchronizerMap[alias] = nil
      self.releaseAlias(wallet.synchronizer)
      if let wipeError {
        NSLog("VerusLightClient: delete: the SDK wipe failed, wallet \(alias) closed: \(wipeError)")
        reject("DeleteWalletError", "The wallet wipe failed", wipeError)
        return
      }
      do {
        // What the wipe leaves: side files of the database, an empty cache folder.
        if let dataDb = wallet.dataDbURL, let cache = wallet.fsBlockDbRootURL {
          try VerusBirthday.removeWalletFiles(dataDb: dataDb, fsBlockDbRoot: cache)
        }
        NSLog("VerusLightClient: wallet \(alias) deleted")
        resolve(true)
      } catch {
        NSLog("VerusLightClient: wallet \(alias) files could not be removed: \(error)")
        reject("DeleteWalletError", "Could not remove the wallet files", error)
      }
    }
  }

  @objc func bech32Decode(
    _ bech32String: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
      let (hrp, data) = try Bech32.decode(bech32String)
      let hex = data.map { String(format: "%02x", $0) }.joined()
      resolve(hex)
    } catch (let error) {
      reject("bech32DecodeError", "Decoding Bech32 string failed", error)
    }
  }

  @objc func getLatestNetworkHeight(
    _ alias: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        do {
          let height = try await wallet.synchronizer.latestHeight()
          resolve(height)
        } catch {
          reject("getLatestNetworkHeight", "Failed to query blockheight", error)
        }
      } else {
        reject("getLatestNetworkHeightError", "Wallet does not exist", genericError)
      }
    }
  }

  // A convenience method to get the block height when the synchronizer isn't running
  @objc func getBirthdayHeight(
    _ host: String, _ port: Int, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      do {
        let endpoint = LightWalletEndpoint(address: host, port: port, secure: true)
        let lightwalletd: LightWalletService = LightWalletGRPCService(endpoint: endpoint)
        let height = try await lightwalletd.latestBlockHeight()
        lightwalletd.closeConnection()
        resolve(height)
      } catch {
        reject("getLatestNetworkHeightGrpc", "Failed to query blockheight", error)
      }
    }
  }

  // Valu: the birthday for a wallet whose seed the app has just made.
  @objc func getNewWalletBirthday(
    _ host: String, _ port: Int, _ networkName: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      let result = await VerusBirthday.newWalletBirthday(
        host: host, port: port, network: getNetworkParams(networkName))
      resolve(["height": result.height, "source": result.source])
    }
  }

  @objc func getInfo(
    _ alias: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        do {
          
          let networkHeight = try await wallet.synchronizer.latestHeight()
          let status = wallet.status
          
          let processorScannedHeight = wallet.processorState.lastScannedHeight
          var scanProgress: Double = 0.0

          if status.description.lowercased() == "synced" {
            scanProgress = 100.0
          } else {
            scanProgress = Double(((try await wallet.synchronizer.linearScanProgressForNetworkHeight(networkHeight: networkHeight) * 10000).rounded()) / 100)
          }
        
          let resultMap: [String: Any] = [
            "percent": scanProgress,
            "longestchain": String(networkHeight),
            "status": status.description.lowercased(),
            "blocks": String(processorScannedHeight)
          ]
    
          resolve(resultMap)
        } catch {
          reject("getInfoError", "Failed to getInfo", error)
        }
      } else {
        reject("getInfoError", "Wallet does not exist", genericError)
      }
    }
  }

  @objc func getPrivateBalance(
    _ alias: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        do {
          let saplingAvailable = wallet.balances.saplingAvailableZatoshi.amount
          let saplingTotal = wallet.balances.saplingTotalZatoshi.amount
          let saplingPending = saplingTotal - saplingAvailable

          let resultMap: [String: Any] = [
            "confirmed": String(saplingAvailable),
            "total": String(saplingTotal),
            "pending": String(saplingPending)
          ]

          resolve(resultMap)
        } catch {
          reject("getPrivateBalanceError", "Failed to getPrivateBalance", error)
        }
      } else {
        reject("getPrivateBalanceError", "Wallet does not exist", genericError)
      }
    }
  }

  @objc func getPrivateTransactions(
    _ alias: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        do {
          let txList = try await wallet.synchronizer.allTransactions()
          var out: [NSDictionary] = []
          let currentHeight = BlockHeight(wallet.processorState.networkBlockHeight)

          for tx in txList {
            if tx.isExpiredUmined ?? false { continue }

            do {
              var txData = await wallet.parseTx(tx: tx)
              if tx.isPending(currentHeight: currentHeight) {
                txData.status = "pending"
              } else {
                txData.status = "confirmed"
              }
              out.append(txData.nsDictionary)
            }
          }

          let resultMap: [String: Any] = [
            "transactions": NSArray(array: out)
          ]
          resolve(resultMap)
        } catch {
          reject("getPrivateTransactionsError", "Failed to collect transactions", error)
        }
      } else {
        reject("getPrivateTransactionsError", "Wallet does not exist", genericError)
      }
    }
  }

  @objc func sendToAddress(
    _ alias: String, _ zatoshi: String, _ toAddress: String, _ memo: String, _ extsk: String, _ mnemonicSeed: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        let amount = Int64(zatoshi)
        if amount == nil {
          reject("SpendToAddressError", "Amount is invalid", genericError)
          return
        }

        do {
          let spendingKey = try deriveUnifiedSpendingKey(extsk, mnemonicSeed, wallet.synchronizer.network)
          var sdkMemo: Memo? = nil
          if memo != "" {
            sdkMemo = try Memo(string: memo)
          }
          let broadcastTx = try await wallet.synchronizer.sendToAddress(
            spendingKey: spendingKey,
            zatoshi: Zatoshi(amount!),
            toAddress: Recipient(toAddress, network: wallet.synchronizer.network.networkType),
            memo: sdkMemo
          )

          let tx: NSMutableDictionary = ["txid": broadcastTx.rawID.toHexStringTxId()]
          if broadcastTx.raw != nil {
            tx["raw"] = broadcastTx.raw?.hexEncodedString()
          }
          resolve(tx)
        } catch {
          reject("SpendToAddressError", "Failed to spend", error)
        }
      } else {
        reject("SpendToAddressError", "Wallet does not exist", genericError)
      }
    }
  }

  /*@objc func shieldFunds(
    _ alias: String, _ seed: String, _ memo: String, _ threshold: String,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        if !wallet.fullySynced {
          reject("shieldFunds", "Wallet is not synced", genericError)
          return
        }

        do {
          let spendingKey = try deriveUnifiedSpendingKey(seed, wallet.synchronizer.network)
          let sdkMemo = try Memo(string: memo)
          let shieldingThreshold = Int64(threshold) ?? 10000

          let tx = try await wallet.synchronizer.shieldFunds(
            spendingKey: spendingKey,
            memo: sdkMemo,
            shieldingThreshold: Zatoshi(shieldingThreshold)
          )

          var txData = await wallet.parseTx(tx: tx)

          // Hack: Memos aren't ready to be queried right after broadcast
          txData.memos = [memo]
          resolve(txData.nsDictionary)
        } catch {
          reject("shieldFunds", "Failed to shield funds", genericError)
        }
      } else {
        reject("shieldFunds", "Wallet does not exist", genericError)
      }
    }
  }*/

  @objc func rescan(
    _ alias: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    // Valu: in the queue of this alias, so a `stop` or delete that JS calls during a rescan runs after
    // its restart, and the sync stays stopped. The sync ends first: a restart while it still ends
    // would be lost. After a rejection the sync is stopped; `initialize` or `start` starts it again.
    WalletLifecycle.shared.enqueue(alias) {
      guard let wallet = SynchronizerMap[alias] else {
        reject("RescanError", "Wallet does not exist", genericError)
        return
      }
      guard await wallet.synchronizer.stopAndWait(timeout: 10) else {
        NSLog("VerusLightClient: rescan: the sync did not end within 10 s, nothing rewound")
        reject("RescanError", "The sync did not stop within 10 s", genericError)
        return
      }
      do {
        try await VerusCompletion.wait(for: wallet.synchronizer.rewind(.birthday))
        // The wallet is subscribed since it opened; a second subscription would double every event.
        wallet.resetSyncStatus()
        wallet.restart = true
        wallet.initializeProcessorState()
        try await wallet.synchronizer.start()
        resolve(nil)
      } catch {
        NSLog("VerusLightClient: rescan failed: \(error)")
        reject("RescanError", "Failed to rescan wallet", error)
      }
    }
  }

  private func bytes(from hex: String) throws -> [UInt8] {
      guard hex.count % 2 == 0 else { throw HexDataError.invalidLength }
      return try stride(from: 0, to: hex.count, by: 2).map { i in
          let start = hex.index(hex.startIndex, offsetBy: i)
          let end   = hex.index(start, offsetBy: 2)
          let byteStr = hex[start..<end]
          guard let b = UInt8(byteStr, radix: 16) else {
              throw HexDataError.invalidByte(String(byteStr))
          }
          return b
      }
  }
  
  // Derivation Tool
  private func getDerivationToolForNetwork(_ network: String) -> DerivationTool {
    switch network {
    case "VRSCTEST":
      return DerivationTool(networkType: ZcashNetworkBuilder.network(for: .testnet).networkType)
    default:
      return DerivationTool(networkType: ZcashNetworkBuilder.network(for: .mainnet).networkType)
    }
  }

  private func deriveUnifiedSpendingKey(_ extsk: String, _ seed: String, _ network: ZcashNetwork) throws
    -> UnifiedSpendingKey
  {
    //TODO: move extskBytes calculation into Mnemonic.deterministicSeedBytes() to create byte array
    // then pass to deriveUnifiedSpendingKey, i.e. remove 'bytes()' function. Not urgent.

    let derivationTool = DerivationTool(networkType: network.networkType)
    let seedBytes = try (seed.isEmpty ? [] : Mnemonic.deterministicSeedBytes(from: seed))
    let extskBytes = try (extsk.isEmpty ? [] : bytes(from: extsk))
    
    let spendingKey = try derivationTool.deriveUnifiedSpendingKey(transparent_key: [], extsk: extskBytes, seed: seedBytes, accountIndex: 0)
    return spendingKey
  }

  private func deriveSaplingSpendingKey(_ seed: String, _ network: ZcashNetwork) throws
    -> SaplingSpendingKey
  {
    let derivationTool = DerivationTool(networkType: network.networkType)
    let seedBytes = try Mnemonic.deterministicSeedBytes(from: seed)
    let spendingKey = try derivationTool.deriveSaplingSpendingKey(seed: seedBytes, accountIndex: 0)
    return spendingKey
  }

  private func deriveUnifiedViewingKey(_ extsk: String, _ seed: String, _ network: ZcashNetwork) throws
    -> UnifiedFullViewingKey
  {
    let spendingKey = try deriveUnifiedSpendingKey(extsk, seed, network)
    let derivationTool = DerivationTool(networkType: network.networkType)
    let viewingKey = try derivationTool.deriveUnifiedFullViewingKey(from: spendingKey)
    return viewingKey
  }

  private func decodeSaplingAddress(_ saplingAddress: String) throws -> [UInt8] {
    let (hrp, data) = try Bech32.decode(saplingAddress)
    //TODO: check hrp == 'zs'
    guard data.count == 43 else {
      throw Bech32EncodingError.invalidDataLength
    }
    return data
  }

  private func encodeSaplingSpendingKey(_ data: [UInt8]) throws -> String {
    let hrp = "secret-extended-key-main"
    guard data.count == 169 else {
      throw Bech32EncodingError.invalidDataLength
    }
    return try Bech32.encode(hrp: hrp, data: data)
  }

  private func encodeSaplingExtendedFvk(_ data: [UInt8]) throws -> String {
    let hrp = "zxviews"
    guard data.count == 169 else {
        throw Bech32EncodingError.invalidDataLength
    }
    return try Bech32.encode(hrp: hrp, data: data)
  }

  private func zGetEncryptionAddress(_ mnemonicSeed: String?, _ extsk: String?, _ fromId: String?,
    _ toId: String?,  _ hdIndex: Int, _ encryptionIndex: Int, _ returnSecret: Bool ) throws -> ChannelKeys
  {
    let seedBytes: [UInt8]? =
        try mnemonicSeed.map { seed in
            try Mnemonic.deterministicSeedBytes(from: seed)
        }
    let extskBytes: [UInt8]? = try extsk.map { hex in try bytes(from: hex) }

    let fromIdBytes: [UInt8]? = try fromId.map { hex in try bytes(from: hex) }
    let toIdBytes: [UInt8]? = try toId.map { hex in try bytes(from: hex) }

    // mainnet is always fine here, irrelevant for Verus
    let derivationTool = DerivationTool(networkType: .mainnet)

    let channelKeys = try derivationTool.zGetEncryptionAddress(
        seed: seedBytes,
        extsk: extskBytes,
        hdIndex: hdIndex,
        encryptionIndex: encryptionIndex,
        fromId: fromIdBytes,
        toId: toIdBytes,
        returnSecret: returnSecret
    )
    return channelKeys
  }

  @objc func zGetEncryptionAddress(_ mnemonicSeed: String?, _ extsk: String?, _ fromId: String?, _ toId: String?,
    _ hdIndex: NSNumber, _ encryptionIndex: NSNumber, _ returnSecret: Bool, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
        // TS 'number' to Swift Int needs narrowing check too
        guard let hdIndexInt = Int(exactly: hdIndex) else {
            throw ZcashError.derivationToolEncryptionAddressInvalidIndex
          //TODO: figure out how to deal with errors here
        }
        guard let encryptionIndexInt = Int(exactly: encryptionIndex) else {
            throw ZcashError.derivationToolEncryptionAddressInvalidIndex
        }

        let channelKeys = try zGetEncryptionAddress(
            mnemonicSeed,
            extsk,
            fromId,
            toId,
            hdIndexInt,
            encryptionIndexInt,
            returnSecret
        )

        //TODO: move this outside of function for reuse across file
        func hexEncode(_ bytes: [UInt8]) -> String {
            bytes.map { String(format: "%02x", $0) }.joined()
        }

        //TODO: fvk and spendingKey should be Bech32 encoded prior to return here
        var result: [String: Any] = [
            "address": channelKeys.address,
            "extfvk": try encodeSaplingExtendedFvk(channelKeys.fullViewingKey),
            "ivk": hexEncode(channelKeys.incomingViewingKey)
        ]

        if let sk = channelKeys.spendingKey {
            result["spendingKey"] = try encodeSaplingSpendingKey(sk)
        }

        resolve(result)
    } catch {
        reject("ZGetEncryptionAddressError", "Failed to derive encryption address", error)
    }
  }

  @objc func encryptVerusData(_ address: String, _ data: String, _ returnSsk: Bool, 
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
        let address_bytes = try decodeSaplingAddress(address)
        let data_bytes = try bytes(from: data)

        // mainnet is always fine here, irrelevant for Verus
        let derivationTool = DerivationTool(networkType: .mainnet)

        let encryptedPayload = try derivationTool.encryptVerusData(
            address: address_bytes,
            dataToEncrypt: data_bytes,
            returnSsk: returnSsk
        )

        //TODO: move this outside of function for reuse across file
        func hexEncode(_ bytes: [UInt8]) -> String {
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        
        var result: [String: Any] = [
            "ephemeralPublicKey":  hexEncode(encryptedPayload.ephemeralPublicKey),
            "encryptedData": hexEncode(encryptedPayload.encryptedData),
        ]

        if let ssk = encryptedPayload.symmetricKey {
            result["symmetricKey"] = hexEncode(ssk)
        }

        resolve(result)
    } catch {
        reject("encryptVerusData", "Failed to encrypt data", error)
    }
  }

  @objc func decryptVerusData(_ ivkHex: String?, _ epkHex: String?,  _ dataToDecrypt: String, _ sskHex: String?, 
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
        
        let ivk_bytes: [UInt8]? = try ivkHex.map { hex in try bytes(from: hex) }
        let epk_bytes: [UInt8]? = try epkHex.map { hex in try bytes(from: hex) }
        let data_bytes = try bytes(from: dataToDecrypt)
        let ssk_bytes: [UInt8]? = try sskHex.map { hex in try bytes(from: hex) }

        // mainnet is always fine here, irrelevant for Verus
        let derivationTool = DerivationTool(networkType: .mainnet)

        //TODO: move this outside of function for reuse across file
        func hexEncode(_ bytes: [UInt8]) -> String {
            bytes.map { String(format: "%02x", $0) }.joined()
        }

        let decryptedData = try derivationTool.decryptVerusData(
            incomingViewingKey: ivk_bytes,
            ephemeralPublicKey: epk_bytes,
            dataToDecrypt: data_bytes,
            symmetricKey: ssk_bytes
        )

        resolve(hexEncode(decryptedData.data))
    } catch {
        reject("decryptVerusData", "Failed to decrypt data", error)
    }
  }

  @objc func deriveViewingKey(
    _ extsk: String, _ seed: String, _ network: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
      let zcashNetwork = getNetworkParams(network)
      let viewingKey = try deriveUnifiedViewingKey(extsk, seed, zcashNetwork)
      resolve(viewingKey.stringEncoded)
    } catch {
      reject("DeriveViewingKeyError", "Failed to derive viewing key", error)
    }
  }

  @objc func deriveSaplingSpendingKey(
    _ seed: String, _ network: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
      let zcashNetwork = getNetworkParams(network)
      let spendingKey = try deriveSaplingSpendingKey(seed, zcashNetwork)
      let result: [String: Any] = [
          //TODO: safe integer conversion. typescript expects an int here, and account below is a swift Uint32
          "account": String(spendingKey.account),
          "extsk": spendingKey.bytes.map { String(format: "%02x", $0) }.joined()
      ]
      resolve(result)
    } catch {
      reject("DeriveSpendingKeyError", "Failed to derive spending key", error)
    }
  }

  //
  // AddressTool
  // State-driven, fetches unified address from a running synchronizer
  //

  @objc func getUnifiedAddress(
    _ alias: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        do {
          let unifiedAddress = try await wallet.synchronizer.getUnifiedAddress(accountIndex: 0)
          let saplingAddress = try await wallet.synchronizer.getSaplingAddress(accountIndex: 0)
          let transparentAddress = try await wallet.synchronizer.getTransparentAddress(
            accountIndex: 0)
          let addresses: NSDictionary = [
            "unifiedAddress": unifiedAddress.stringEncoded,
            "saplingAddress": saplingAddress.stringEncoded,
            "transparentAddress": transparentAddress.stringEncoded,
          ]
          resolve(addresses)
          return
        } catch {
          reject("getUnifiedAddress", "Failed to derive unified address", error)
        }
      } else {
        reject("getUnifiedAddress", "Wallet does not exist", genericError)
      }
    }
  }

  //
  // AddressTool
  // State-driven, fetches sapling address from a running synchronizer
  //

  @objc func getSaplingAddress(
    _ alias: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        do {
          let saplingAddress = try await wallet.synchronizer.getSaplingAddress(accountIndex: 0)
          resolve(saplingAddress.stringEncoded)
          return
        } catch {
          reject("getSaplingAddress", "Failed to derive sapling address", error)
        }
      } else {
        reject("getSaplingAddress", "Wallet does not exist", genericError)
      }
    }
  }

  //
  // AddressTool
  // Stateless, derives a sapling address without a running synchronizer
  //

  @objc func deriveShieldedAddress(
    _ extsk: String, _ seed: String, _ network: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
      let zcashNetwork = getNetworkParams(network)
      let viewingKey = try deriveUnifiedViewingKey(extsk, seed, zcashNetwork)
      let ufvk = viewingKey.stringEncoded
      let derivationTool = DerivationTool(networkType: zcashNetwork.networkType)
      let saplingAddress = try derivationTool.deriveShieldedAddress(from: ufvk)
      resolve(saplingAddress)
    } catch {
      reject("DeriveShieldedAddressError", "Failed to derive shieldedAddress", error)
    }
  }

  @objc func isValidAddress(
    _ address: String, _ network: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    //TODO: this needs modified probably, needed a change in Android SDK
    let derivationTool = getDerivationToolForNetwork(network)
    if derivationTool.isValidUnifiedAddress(address)
      || derivationTool.isValidSaplingAddress(address)
      || derivationTool.isValidTransparentAddress(address)
    {
      resolve(true)
    } else {
      resolve(false)
    }
  }

  @objc func deterministicSeedBytes(
    _ seed: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    do {
      let seedBytes = try Mnemonic.deterministicSeedBytes(from: seed)
      let hexString = seedBytes.map { String(format: "%02x", $0) }.joined()
      resolve(hexString)
    } catch {
      reject("DeterministicSeedBytesError", "Failed to calculate deterministicSeedBytes from mnemonic", error)
    }
  }

  // Events
  public func sendToJs(name: String, data: Any) {
    self.sendEvent(withName: name, body: data)
  }

  override func supportedEvents() -> [String] {
    return ["BalanceEvent", "StatusEvent", "TransactionEvent", "UpdateEvent"]
  }
}

class WalletSynchronizer: NSObject {
  public var alias: String
  public var synchronizer: SDKSynchronizer
  var status: String
  var emit: (String, Any) -> Void
  var fullySynced: Bool
  var restart: Bool
  var processorState: ProcessorState
  var cancellables: [AnyCancellable] = []
  var balances: TotalBalances
  // Valu: the chain name of this live wallet, its database as it opened (owner key and birthday),
  // and its files.
  var network: String = ""
  var database: VerusStartRules.DatabaseState = .absent
  var dataDbURL: URL?
  var fsBlockDbRootURL: URL?

  init(alias: String, initializer: Initializer, emitter: @escaping (String, Any) -> Void) throws {
    self.alias = alias
    self.synchronizer = SDKSynchronizer(initializer: initializer)
    self.status = "STOPPED"
    self.emit = emitter
    self.fullySynced = false
    self.restart = false
    self.processorState = ProcessorState(
      scanProgress: 0,
      networkBlockHeight: 0,
      lastScannedHeight: 0
    )
    self.balances = TotalBalances(
      transparentAvailableZatoshi: Zatoshi(0),
      transparentTotalZatoshi: Zatoshi(0),
      saplingAvailableZatoshi: Zatoshi(0),
      saplingTotalZatoshi: Zatoshi(0))
  }

  public func subscribe() {
    self.synchronizer.stateStream
      .sink(receiveValue: { [weak self] state in self?.updateSyncStatus(event: state) })
      .store(in: &cancellables)
    self.synchronizer.stateStream
      .sink(receiveValue: { [weak self] state in self?.updateProcessorState(event: state) })
      .store(in: &cancellables)
    self.synchronizer.eventStream
      .sink { SynchronizerEvent in
        switch SynchronizerEvent {
        case .minedTransaction(let transaction):
          self.emitTxs(transactions: [transaction])
        case .foundTransactions(let transactions, _):
          self.emitTxs(transactions: transactions)
        default:
          return
        }
      }
      .store(in: &cancellables)
  }

  func updateSyncStatus(event: SynchronizerState) {
    var status = self.status

    if !self.fullySynced {
      switch event.internalSyncStatus {
      case .syncing:
        status = "SYNCING"
        self.restart = false
      case .synced:
        if self.restart {
          // The synchronizer emits "synced" status after starting a rescan. We need to ignore these.
          return
        }
        status = "SYNCED"

        self.fullySynced = true
      default:
        break
      }

      if status == self.status { return }
      self.status = status
      let data: NSDictionary = ["alias": self.alias, "name": self.status]
      emit("StatusEvent", data)
    }
  }

  func updateProcessorState(event: SynchronizerState) {
    var scanProgress = 0

    switch event.internalSyncStatus {
    case .syncing(let progress):
      scanProgress = Int(floor(progress * 100))
    case .synced:
      scanProgress = 100
    case .unprepared, .disconnected, .stopped:
      scanProgress = 0
    default:
      return
    }

    if scanProgress == self.processorState.scanProgress
      && event.latestBlockHeight == self.processorState.networkBlockHeight
    {
      return
    }

    self.processorState = ProcessorState(
      scanProgress: scanProgress, networkBlockHeight: event.latestBlockHeight, lastScannedHeight: event.lastScannedHeight)
    let data: NSDictionary = [
      "alias": self.alias, "scanProgress": self.processorState.scanProgress,
      "networkBlockHeight": self.processorState.networkBlockHeight,
      "lastScannedHeight": self.processorState.lastScannedHeight
    ]
    emit("UpdateEvent", data)
    updateBalanceState(event: event)
  }

  /// Valu: a restart of a kept wallet (unlock, profile switch back) reports its catch-up again,
  /// not 100% from its last sync.
  func resetSyncStatus() {
    fullySynced = false
    restart = false
    status = "STOPPED"
  }

  func initializeProcessorState() {
    self.processorState = ProcessorState(
      scanProgress: 0,
      networkBlockHeight: 0,
      lastScannedHeight: 0
    )
    self.balances = TotalBalances(
      transparentAvailableZatoshi: Zatoshi(0),
      transparentTotalZatoshi: Zatoshi(0),
      saplingAvailableZatoshi: Zatoshi(0),
      saplingTotalZatoshi: Zatoshi(0))
  }

  func updateBalanceState(event: SynchronizerState) {
      let transparentBalance = event.accountBalance?.unshielded ?? Zatoshi(0)
      let shieldedBalance = event.accountBalance?.saplingBalance ?? PoolBalance.zero
      let orchardBalance = event.accountBalance?.orchardBalance ?? PoolBalance.zero
      let transparentAvailableZatoshi = transparentBalance
      let transparentTotalZatoshi = transparentBalance

      let saplingAvailableZatoshi = shieldedBalance.spendableValue
      let saplingTotalZatoshi = shieldedBalance.total()

      self.balances = TotalBalances(
        transparentAvailableZatoshi: transparentAvailableZatoshi,
        transparentTotalZatoshi: transparentTotalZatoshi,
        saplingAvailableZatoshi: saplingAvailableZatoshi,
        saplingTotalZatoshi: saplingTotalZatoshi
      )
      let data = NSMutableDictionary(dictionary: self.balances.nsDictionary)
      data["alias"] = self.alias
      emit("BalanceEvent", data)
  }

  func parseTx(tx: ZcashTransaction.Overview) async -> TxData {
    var txData = TxData(
      minedHeight: tx.minedHeight ?? 0,
      rawTransactionId: (tx.rawID.toHexStringTxId()),
      blockTimeInSeconds: Int(tx.blockTime ?? 0),
      value: String(describing: abs(tx.value.amount))
    )
    /*if tx.raw != nil {
      txData.raw = tx.raw!.hexEncodedString()
    }*/
    if tx.fee != nil {
      txData.fee = String(describing: abs(tx.fee!.amount))
    }
    if tx.isSentTransaction {
      txData.category = "sent"
      let recipients = await self.synchronizer.getRecipients(for: tx)
      if recipients.count > 0 {
        let addresses = recipients.compactMap {
          if case let .address(address) = $0 {
            return address
          } else {
            return nil
          }
        }
        if addresses.count > 0 {
          txData.toAddress = addresses.first!.stringEncoded
        }
      }
    } else {
        txData.toAddress = try? await self.synchronizer.getSaplingAddress(accountIndex: Int(0)).stringEncoded
        txData.category = "received"
    }


    if tx.memoCount > 0 {
      let memos = (try? await self.synchronizer.getMemos(for: tx)) ?? []
      let textMemos = memos.compactMap {
        return $0.toString()
      }
       //TODO: look into 2 memo copies (?)
       /* var seen = Set<String>()
        let unique = textMemos.compactMap { memo -> String? in
          let trimmed = memo.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !trimmed.isEmpty, !seen.contains(trimmed) else { return nil }
          seen.insert(trimmed)
          return trimmed
        }
        txData.memos = unique*/
      txData.memos = textMemos
    }
    return txData
  }

  func emitTxs(transactions: [ZcashTransaction.Overview]) {
    Task {
      var out: [NSDictionary] = []
      for tx in transactions {
        if tx.isExpiredUmined ?? false { continue }
        let txData = await parseTx(tx: tx)
        out.append(txData.nsDictionary)
      }

      let data: NSDictionary = ["alias": self.alias, "transactions": NSArray(array: out)]
      emit("TransactionEvent", data)
    }
  }
}

// Local file helper funcs
func documentsDirectoryHelper() throws -> URL {
  try FileManager.default.url(
    for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
}

func cacheDbURLHelper(_ alias: String, _ network: ZcashNetwork) throws -> URL {
  try documentsDirectoryHelper()
    .appendingPathComponent(
        network.constants.defaultDbNamePrefix + alias + ZcashSDK.defaultCacheDbName,
      isDirectory: false
    )
}

func dataDbURLHelper(_ alias: String, _ network: ZcashNetwork) throws -> URL {
  try documentsDirectoryHelper()
    .appendingPathComponent(
      network.constants.defaultDbNamePrefix + alias + ZcashSDK.defaultDataDbName,
      isDirectory: false
    )
}

func spendParamsURLHelper(_ alias: String) throws -> URL {
  try documentsDirectoryHelper().appendingPathComponent(
    alias + "sapling-spend.params"
  )
}

func outputParamsURLHelper(_ alias: String) throws -> URL {
  try documentsDirectoryHelper().appendingPathComponent(
    alias + "sapling-output.params"
  )
}

func fsBlockDbRootURLHelper(_ alias: String, _ network: ZcashNetwork) throws -> URL {
  try documentsDirectoryHelper()
    .appendingPathComponent(
      network.constants.defaultDbNamePrefix + alias + ZcashSDK.defaultFsCacheName,
      isDirectory: true
    )
}

func generalStorageURLHelper(_ alias: String, _ network: ZcashNetwork) throws -> URL {
  try documentsDirectoryHelper()
    .appendingPathComponent(
      network.constants.defaultDbNamePrefix + alias + "general_storage",
      isDirectory: true
    )
}

func clearLegacyDBs(_ networkName: String, _ alias: String) {
  let fm = FileManager.default
  do {
    let docs = try documentsDirectoryHelper()
    let contents = (try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []

    // Legacy pattern: <NETWORK>_<network>_<alias>_<suffix>
    let networkPrefix = networkName.uppercased()
    let networkLower = networkName.lowercased()

    let legacyTargets = [
      "\(networkPrefix)_\(networkLower)_\(alias)_pending.db",
      "\(networkPrefix)_\(networkLower)_\(alias)_fs_cache",
      "\(networkPrefix)_\(networkLower)_\(alias)_caches.db",
      "\(networkPrefix)_\(networkLower)_\(alias)_data.db"
    ]

    for url in contents {
      guard legacyTargets.contains(url.lastPathComponent) else { continue }

      if fm.fileExists(atPath: url.path) {
        do {
          try fm.removeItem(at: url)
          NSLog("clearLegacyDBs: Removed legacy file \(url.lastPathComponent)")
        } catch {
          NSLog("clearLegacyDBs: Could not remove \(url.lastPathComponent): \(error.localizedDescription)")
        }
      }
    }
  } catch {
    NSLog("clearLegacyDBs: Unable to enumerate Documents directory: \(error.localizedDescription)")
  }
}
