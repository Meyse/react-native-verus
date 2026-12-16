import Combine
import Foundation
import MnemonicSwift
import os
import React

var SynchronizerMap = [String: WalletSynchronizer]()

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
    Task {
      // Valu: `stop` (lock, profile switch) leaves the wallet in the map, stopped. Start it again,
      // so the sync resumes after unlock. Before, this branch only resolved and the sync stayed off.
      if let wallet = SynchronizerMap[alias] {
        do {
          try await wallet.synchronizer.start()
          resolve(nil)
        } catch {
          reject("InitializeError", "Synchronizer failed to restart", error)
        }
        return
      }

      let network = getNetworkParams(networkName)
      let endpoint = LightWalletEndpoint(address: defaultHost, port: defaultPort, secure: true)
      let dataDbURL = try! dataDbURLHelper(alias, network)
      let fsBlockDbRootURL = try! fsBlockDbRootURLHelper(alias, network)
      // Valu: the SDK adds the alias prefix to each file name (`URL.updateLastPathComponent`,
      // "VRSC_..."). The guard and the cache wipe below must use the files the SDK really opens.
      let syncAlias = ZcashSynchronizerAlias.custom(alias)
      let walletDataDbURL = dataDbURL.updateLastPathComponent(with: syncAlias) ?? dataDbURL
      let walletFsBlockDbRootURL = fsBlockDbRootURL.updateLastPathComponent(with: syncAlias) ?? fsBlockDbRootURL

      // Valu: a wallet database must never start later than the birthday this wallet needs.
      // An existing account with a later birthday (for example a profile name used again for an
      // older seed) is removed, and the wallet scans again from the birthday JS gives.
      var accountBirthday = VerusBirthday.accountBirthday(dataDb: walletDataDbURL)
      if let existing = accountBirthday, existing > birthdayHeight + 1 {
        NSLog("VerusLightClient: wallet database birthday \(existing) is later than \(birthdayHeight), removing it")
        VerusBirthday.removeWalletFiles(dataDb: walletDataDbURL, fsBlockDbRoot: walletFsBlockDbRootURL)
        accountBirthday = nil
      }

      // Valu: the block cache is disposable and its files are written without fsync. Delete it
      // before the first sync of this process, so no partly written file from a crash is read.
      try? FileManager.default.removeItem(at: walletFsBlockDbRootURL)

      let initializer = Initializer(
        cacheDbURL: try! cacheDbURLHelper(alias, network),
        fsBlockDbRoot: fsBlockDbRootURL,
        generalStorageURL: try! generalStorageURLHelper(alias, network),
        dataDbURL: dataDbURL,
        endpoint: endpoint,
        network: network,
        spendParamsURL: try! spendParamsURLHelper(alias),
        outputParamsURL: try! outputParamsURLHelper(alias),
        saplingParamsSourceURL: SaplingParamsSourceURL.default,
        alias: syncAlias
      )

      // Valu: resolve the checked tree state for the birthday. The server is asked only when the
      // account does not exist yet; an existing account keeps the tree it was created with.
      let resolved = await VerusBirthday.resolve(
        birthday: birthdayHeight,
        network: network,
        service: accountBirthday == nil ? initializer.container.resolve(LightWalletService.self) : nil
      )
      NSLog("VerusLightClient: birthday \(birthdayHeight) starts from \(resolved.source) tree state at \(resolved.checkpoint.height), wallet database birthday \(accountBirthday.map(String.init) ?? "none")")
      let activation = VerusBirthday.saplingActivation(network)
      initializer.container.register(type: CheckpointSource.self, isSingleton: true) { _ in
        VerusCheckpointSource(network: network.networkType, saplingActivation: activation, resolved: resolved.checkpoint)
      }

      do {
        let wallet = try WalletSynchronizer(
          alias: alias, initializer: initializer, emitter: sendToJs)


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

        let initMode = newWallet ? WalletInitMode.newWallet : WalletInitMode.existingWallet

        clearLegacyDBs(networkName, alias)

        _ = try await wallet.synchronizer.prepare(
          transparent_key: [],
          extsk: extskBytes,
          seed: seedBytes,
          walletBirthday: resolved.checkpoint.height,
          for: initMode
        )

        try await wallet.synchronizer.start()
        wallet.subscribe()
        SynchronizerMap[alias] = wallet
        resolve(nil)
      } catch {
        reject("InitializeError", "Synchronizer failed to initialize", error)
      }
    }
  }

  @objc func start(
    _ alias: String, resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    Task {
      if let wallet = SynchronizerMap[alias] {
        do {
          try await wallet.synchronizer.start()
          wallet.subscribe()
        } catch {
          reject("StartError", "Synchronizer failed to start", error)
        }
        resolve(nil)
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
    // Valu: the wallet stays in the map, so `initialize` can start it again (see there). The old
    // code removed it from a subscription that it never kept, so that removal never ran.
    SynchronizerMap[alias]?.synchronizer.stop()
    resolve(nil)
  }

    @objc func stopAndDeleteWallet(
      _ alias: String,
      resolver resolve: @escaping RCTPromiseResolveBlock,
      rejecter reject: @escaping RCTPromiseRejectBlock
    ) {
      guard let wallet = SynchronizerMap[alias] else {
        reject("DeleteWalletError", "Something went wrong trying to wipe DB", genericError)
        return
      }

      let _ = wallet.synchronizer.wipe()
      wallet.synchronizer.stop()

      let stoppedSub = wallet.synchronizer.stateStream
        .filter { state in state.syncStatus == .stopped }
        .prefix(1)
        .sink { _ in
            // only deallocate once we've stopped
            wallet.cancellables.forEach { $0.cancel() }
            SynchronizerMap[alias] = nil
        }

      wallet.cancellables.append(stoppedSub)

      resolve(true)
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
    Task {
      if let wallet = SynchronizerMap[alias] {
        wallet.synchronizer.rewind(.birthday).sink(
          receiveCompletion: { completion in
            Task {
              switch completion {
              case .finished:
                wallet.status = "STOPPED"
                wallet.fullySynced = false
                wallet.restart = true
                wallet.initializeProcessorState()
                wallet.cancellables.forEach { $0.cancel() }
                try await wallet.synchronizer.start()
                wallet.subscribe()
                resolve(nil)
              case .failure:
                reject("RescanError", "Failed to rescan wallet", genericError)
              }
            }
          }, receiveValue: { _ in }
        ).store(in: &wallet.cancellables)
      } else {
        reject("RescanError", "Wallet does not exist", genericError)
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
