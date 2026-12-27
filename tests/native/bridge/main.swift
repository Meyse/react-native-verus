// Valu: tests of the order and the answers of `rescan`, `stop` and `stopAndDeleteWallet` in the real
// ios/VerusLightClient.swift, with the SDK of FakeSDK.swift. The tests run at the same time, each on
// its own wallet alias; the longest one waits 16 s, longer than an old 15 s answer limit.
import Foundation

let results = NSLock()
var failures = 0
var count = 0

func check(_ condition: Bool, _ name: String, line: UInt = #line) {
  results.lock()
  defer { results.unlock() }
  count += 1
  if !condition {
    failures += 1
    print("FAIL \(name) (line \(line))")
  }
}

/// One bridge call as JS sees it: every answer, and whether the wallet file existed at the first one.
final class Call {
  private let lock = NSLock()
  private var answers: [String] = []
  private var fileAtAnswer: Bool?
  private let file: URL
  init(_ file: URL) { self.file = file }
  private func add(_ answer: String) {
    let exists = FileManager.default.fileExists(atPath: file.path)
    lock.withLock { answers.append(answer); if fileAtAnswer == nil { fileAtAnswer = exists } }
  }
  var resolve: (Any?) -> Void { { _ in self.add("resolved") } }
  var reject: (String?, String?, Error?) -> Void { { code, _, _ in self.add("rejected \(code ?? "")") } }
  var all: [String] { lock.withLock { answers } }
  var fileExistedAtAnswer: Bool? { lock.withLock { fileAtAnswer } }
  /// Waits for the first answer, at most `seconds`.
  func answer(within seconds: Double) async -> String {
    let end = Date().addingTimeInterval(seconds)
    while all.isEmpty && Date() < end { await pause(0.01) }
    return all.first ?? "no answer"
  }
}

func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

// The bridge keeps wallet files in the Documents folder: run.sh points that to a temporary home.
guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
  try documentsDirectoryHelper().resolvingSymlinksInPath().path.hasPrefix(URL(fileURLWithPath: home).resolvingSymlinksInPath().path)
else { fatalError("run these tests with tests/native/run.sh") }

let bridge = VerusLightClient()
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("verus-bridge-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

/// An open, syncing wallet in the bridge map, with a database file on disk.
struct Fixture {
  let alias: String, wallet: WalletSynchronizer, sdk: SDKSynchronizer, file: URL
  let events = Events()
  var fileExists: Bool { FileManager.default.fileExists(atPath: file.path) }
  final class Events {
    private let lock = NSLock()
    private var names: [String] = []
    func add(_ name: String) { lock.withLock { names.append(name) } }
    func count(_ name: String) -> Int { lock.withLock { names.filter { $0 == name }.count } }
  }

  init(_ alias: String) async throws {
    self.alias = alias
    let file = folder.appendingPathComponent("\(alias).db")
    self.file = file
    try Data("wallet".utf8).write(to: file)
    let initializer = Initializer(
      cacheDbURL: nil, fsBlockDbRoot: folder, generalStorageURL: folder, dataDbURL: file,
      endpoint: LightWalletEndpoint(address: "", port: 0, secure: true), network: ZcashNetworkBuilder.network(for: .testnet),
      spendParamsURL: folder, outputParamsURL: folder, saplingParamsSourceURL: .default, alias: .custom(alias))
    let events = self.events
    wallet = try WalletSynchronizer(alias: alias, initializer: initializer) { name, _ in events.add(name) }
    wallet.dataDbURL = file
    wallet.fsBlockDbRootURL = folder.appendingPathComponent("\(alias)-cache")
    sdk = wallet.synchronizer
    sdk.walletFile = file
    try await sdk.start()
    wallet.subscribe()
    SynchronizerMap[alias] = wallet
  }

  func rescan() -> Call { let call = Call(file); bridge.rescan(alias, resolver: call.resolve, rejecter: call.reject); return call }
  func stop() -> Call { let call = Call(file); bridge.stop(alias, resolver: call.resolve, rejecter: call.reject); return call }
  func delete() -> Call { let call = Call(file); bridge.stopAndDeleteWallet(alias, resolver: call.resolve, rejecter: call.reject); return call }
}

// MARK: rescan

func rescanRestartsTheSync() async throws {
  let f = try await Fixture("rescan")
  let answer = await f.rescan().answer(within: 5)
  check(answer == "resolved", "rescan resolves (\(answer))")
  check(f.sdk.running, "the sync runs after a rescan")
  check(f.sdk.log.suffix(3) == ["rewind", "rewound", "start"], "rescan rewinds, then starts \(f.sdk.log)")
  f.wallet.synchronizer.stateStream.send(SynchronizerState(internalSyncStatus: .syncing(0.5)))
  check(f.events.count("StatusEvent") == 1, "one status event per change after a rescan (\(f.events.count("StatusEvent")))")
}

func stopDuringRescanWins() async throws {
  let f = try await Fixture("lock")
  f.sdk.rewindSeconds = 0.5
  let rescan = f.rescan()
  let stop = f.stop()
  let answers = await (rescan.answer(within: 5), stop.answer(within: 5))
  await pause(0.3)
  check(answers.0 == "resolved", "the rescan resolves (\(answers.0))")
  check(answers.1 == "resolved", "stop resolves (\(answers.1))")
  check(!f.sdk.running, "no sync runs after a stop that JS called during a rescan \(f.sdk.log)")
}

func rescanRejectsWhenTheRestartFails() async throws {
  let f = try await Fixture("restart-fails")
  f.sdk.startFails = true
  let answer = await f.rescan().answer(within: 3)
  check(answer == "rejected RescanError", "a failed restart rejects (\(answer))")
}

func rescanRejectsWhenTheRewindFails() async throws {
  let f = try await Fixture("rewind-fails")
  f.sdk.rewindFails = true
  let answer = await f.rescan().answer(within: 3)
  check(answer == "rejected RescanError", "a failed rewind rejects (\(answer))")
  check(f.sdk.log.filter { $0 == "start" }.count == 1, "a failed rewind does not start the sync")
}

func rescanRewindsOnlyAStoppedSync() async throws {
  let f = try await Fixture("rescan-stuck")
  f.sdk.neverStops = true
  let answer = await f.rescan().answer(within: 3)
  check(answer == "rejected RescanError", "a sync that does not stop rejects the rescan (\(answer))")
  check(!f.sdk.log.contains("rewind"), "a sync that does not stop is not rewound")
}

// MARK: delete

func deleteAnswersAfterASlowWipe() async throws {
  let f = try await Fixture("slow-wipe")
  f.sdk.wipeSeconds = 16
  let call = f.delete()
  let answer = await call.answer(within: 25)
  await pause(2)
  check(answer == "resolved", "a slow wipe that works resolves (\(answer))")
  check(call.fileExistedAtAnswer == f.fileExists, "no file is removed after the answer")
  check(call.all.count == 1, "one answer \(call.all)")
  check(!f.fileExists, "the wallet file is gone")
}

func deleteThatStartsTooLateRemovesNothing() async throws {
  // The wallet is busy for 12 s, longer than `deleteStartLimit` (11 s): the app may have given up.
  let f = try await Fixture("late-delete")
  f.sdk.rewindSeconds = 12
  let rescan = f.rescan()
  let answer = await f.delete().answer(within: 20)
  await pause(1)
  check(rescan.all == ["resolved"], "the rescan before it resolves \(rescan.all)")
  check(answer == "rejected DeleteWalletError", "a delete that could not start in time rejects (\(answer))")
  check(f.fileExists, "it removes nothing")
  check(SynchronizerMap["late-delete"] != nil, "the wallet stays in the map")
}

func deleteDuringRescanIsLast() async throws {
  let f = try await Fixture("delete-rescan")
  f.sdk.rewindSeconds = 0.5
  let rescan = f.rescan()
  let answer = await f.delete().answer(within: 5)
  let rescanAnswer = await rescan.answer(within: 2)
  check(rescanAnswer == "resolved", "the rescan before it resolves (\(rescanAnswer))")
  check(answer == "resolved", "delete during a rescan resolves (\(answer))")
  check(f.sdk.log.last == "wiped", "nothing runs after the wipe \(f.sdk.log)")
  check(!f.fileExists && SynchronizerMap["delete-rescan"] == nil, "the wallet is gone")
}

func deleteOfAStuckSyncRemovesNothing() async throws {
  let f = try await Fixture("delete-stuck")
  f.sdk.neverStops = true
  let answer = await f.delete().answer(within: 3)
  check(answer == "rejected DeleteWalletError", "a sync that does not stop rejects the delete (\(answer))")
  check(f.fileExists && !f.sdk.log.contains("wipe"), "it removes nothing")
}

// MARK: open again

/// Opens the wallet as JS does (VRSCTEST, no server answer).
func open(_ alias: String, birthday: Int) async -> String {
  let call = Call(folder)
  bridge.initialize(
    "seed", "", "", birthday, alias, "VRSCTEST", "server.invalid", 1, false, resolver: call.resolve, rejecter: call.reject)
  return await call.answer(within: 10)
}

/// A wallet whose database starts at 1,378,252, opened with that birthday and stopped.
func stoppedRecentWallet(_ alias: String) async throws -> (wallet: WalletSynchronizer, file: URL) {
  let network = ZcashNetworkBuilder.network(for: .testnet)
  let file = try dataDbURLHelper(alias, network)
  try SDKSynchronizer.makeDatabase(file, birthday: 1_378_253)
  let opened = await open(alias, birthday: 1_378_252)
  check(opened == "resolved", "\(alias): the first open resolves (\(opened))")
  let wallet = SynchronizerMap[alias]!
  let stop = Call(folder)
  bridge.stop(alias, resolver: stop.resolve, rejecter: stop.reject)
  let stopped = await stop.answer(within: 5)
  check(stopped == "resolved" && !wallet.synchronizer.running, "\(alias): stopped (\(stopped))")
  return (wallet, file)
}

func birthday(_ file: URL) -> VerusStartRules.DatabaseState {
  VerusBirthday.databaseState(dataDb: file, network: ZcashNetworkBuilder.network(for: .testnet))
}

func openWithAnEarlierBirthdayReplacesAStoppedWallet() async throws {
  let (old, file) = try await stoppedRecentWallet("earlier")
  let answer = await open("earlier", birthday: 1)
  check(answer == "resolved", "open with birthday 1 resolves (\(answer))")
  check(birthday(file) == .account(ufvk: "key", birthday: 2), "the database starts at block 1 (\(birthday(file)))")
  check(SynchronizerMap["earlier"] !== old, "the late wallet left the map")
  check(!old.synchronizer.running && SynchronizerMap["earlier"]?.synchronizer.running == true, "only the new wallet syncs")
}

func openWithTheSameBirthdayKeepsAStoppedWallet() async throws {
  let (old, file) = try await stoppedRecentWallet("same")
  let answer = await open("same", birthday: 1_378_252)
  check(answer == "resolved", "open with the same birthday resolves (\(answer))")
  check(SynchronizerMap["same"] === old && old.synchronizer.running, "the same wallet syncs again")
  check(birthday(file) == .account(ufvk: "key", birthday: 1_378_253), "its database stays (\(birthday(file)))")
}

try await withThrowingTaskGroup(of: Void.self) { group in
  for test in [
    rescanRestartsTheSync, stopDuringRescanWins, rescanRejectsWhenTheRestartFails, rescanRejectsWhenTheRewindFails,
    rescanRewindsOnlyAStoppedSync, deleteAnswersAfterASlowWipe, deleteThatStartsTooLateRemovesNothing,
    deleteDuringRescanIsLast, deleteOfAStuckSyncRemovesNothing,
    openWithAnEarlierBirthdayReplacesAStoppedWallet, openWithTheSameBirthdayKeepsAStoppedWallet,
  ] { group.addTask { try await test() } }
  try await group.waitForAll()
}
try? FileManager.default.removeItem(at: folder)
print(failures == 0 ? "bridge: \(count) checks passed" : "bridge: \(failures) of \(count) checks failed")
exit(failures == 0 ? 0 : 1)
