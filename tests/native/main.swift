// Valu: tests of VerusStartRules. Expected values come from the rules and from the chain
// (block 4,300,000 and 4,300,001 of VRSC as lightwalletd serves them), not from the code.
import Foundation

var failures = 0
var count = 0

func check(_ condition: Bool, _ name: String, file: StaticString = #file, line: UInt = #line) {
  count += 1
  if !condition {
    failures += 1
    print("FAIL \(name) (line \(line))")
  }
}

func hex(_ text: String) -> [UInt8] {
  var bytes: [UInt8] = []
  var index = text.startIndex
  while index < text.endIndex {
    let next = text.index(index, offsetBy: 2)
    bytes.append(UInt8(text[index..<next], radix: 16)!)
    index = next
  }
  return bytes
}

typealias Rules = VerusStartRules
let zeroNode = String(repeating: "00", count: 32)
let oneNode = "01" + String(repeating: "00", count: 31)  // value 1, little-endian
// r (the BLS12-381 scalar field modulus) and r - 1, little-endian hex.
let modulusLE = "01000000fffffffffe5bfeff02a4bd5305d8a10908d83933487d9d2953a7ed73"
let modulusMinusOneLE = "00000000fffffffffe5bfeff02a4bd5305d8a10908d83933487d9d2953a7ed73"

// MARK: Sapling tree

check(Rules.saplingTreeSize(hex: "000000") == 0, "empty tree has 0 leaves")
check(Rules.saplingTreeSize(hex: "01" + oneNode + "0000") == 1, "left leaf only: 1")
check(Rules.saplingTreeSize(hex: "01" + oneNode + "01" + oneNode + "00") == 2, "left and right: 2")
check(Rules.saplingTreeSize(hex: "01" + oneNode + "01" + oneNode + "0101" + oneNode) == 4, "two leaves + parent at level 1: 4")
check(Rules.saplingTreeSize(hex: "01" + oneNode + "00" + "02" + "00" + "01" + oneNode) == 5, "left + parent at level 2: 1 + 4")
check(Rules.saplingTreeSize(hex: "00" + "01" + oneNode + "00") == nil, "right without left")
check(Rules.saplingTreeSize(hex: "00" + "00" + "01" + "01" + oneNode) == nil, "parents without left leaf (Rust panics)")
check(Rules.saplingTreeSize(hex: "01" + modulusLE + "0000") == nil, "node equal to r is not canonical")
check(Rules.saplingTreeSize(hex: "01" + String(repeating: "ff", count: 32) + "0000") == nil, "node above r")
check(Rules.saplingTreeSize(hex: "01" + modulusMinusOneLE + "0000") == 1, "node r - 1 is canonical")
check(Rules.saplingTreeSize(hex: "01" + zeroNode + "0000") == 1, "zero node is canonical")
check(Rules.saplingTreeSize(hex: "01" + oneNode + "00" + "20" + String(repeating: "00", count: 32)) == nil, "32 parents")
check(Rules.saplingTreeSize(hex: "01" + oneNode + "0000" + "00") == nil, "trailing byte")
check(Rules.saplingTreeSize(hex: "0") == nil, "odd hex")
check(Rules.saplingTreeSize(hex: "") == nil, "empty text")
check(Rules.saplingTreeSize(hex: "02" + oneNode + "0000") == nil, "bad presence flag")
check(Rules.saplingTreeSize(hex: "01" + "00") == nil, "short node")

// Bundled checkpoint vrsc/4300000.json; the server's block 4,300,000 says 1,250,855 leaves.
let tree4300000 = "0114dce2ecd38d776fdcc020394a1f581a7c01b7af4e9c57ff214d11729472b92e001401319d2f6baebf6ad92bc0495e842a53913a4ddd3644122ee412ff730cdd14844801572d8df694f19da0bac04a545e09b680009dcd9bc0fbd166c7389c0a6df0f407000001c2b6af47cf2bf2edca4905ea20daafd5769ea78dc0b335abdb398326b1c5654a00000001fb99e069004e70a2a51fc20f8971a6f86025a87d3e5bdbbf703e4e4216c2e2450152af84404a80aa2f064078c7f85451570f3aa0226c57d017aaa93b5a1e88c10e0001cf6eb9f808963dfb6273f6254089510388b5ca585a71f217854043c0ab1ea32b000000014532bb3b86cb18b72a4dbffe6470d3678b84a951271a57e3a23fe055b609db5b0114e70db114f0ded20f680b3a1e49a679cc1441fbf334519dd3bfcb5a742fc906000001efdf8f97c351c845d742d4b121bfc1bb829bb5027b63c6dcdf0aa047324b7e0c"
check(Rules.saplingTreeSize(hex: tree4300000) == 1_250_855, "checkpoint 4300000 has the block's tree size")

// MARK: First block after a start

let hash4300000 = hex("5dec0f969ac985cde3bdbda856dc0e864158c0436f0885326227a403126d253a")
let block4300000 = Rules.BlockFacts(
  height: 4_300_000, hash: hash4300000,
  prevHash: hex("581ad9e6a4d513d1ad982d5139b42576ae398a9626f3a220be6790b0c7c539f3"),
  saplingTreeSize: 1_250_855, saplingOutputs: 0)
let block4300001 = Rules.BlockFacts(
  height: 4_300_001, hash: hex("174f40703726fcfc941adc04058916ff7deb7f2b9df63294e8530b0000000000"),
  prevHash: hash4300000, saplingTreeSize: 1_250_855, saplingOutputs: 0)
let startHash4300000 = "3a256d1203a427623285086f43c05841860edc56a8bdbde3cd85c99a960fec5d"  // from the file

check(Rules.displayHex(hash4300000) == startHash4300000, "display hex is the reversed block hash")
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                        atStart: block4300000, first: block4300001) == nil,
  "VRSC 4300000 passes")

// A block with 3 outputs whose tree size is 1,250,858 starts its count at 1,250,855.
let withOutputs = Rules.BlockFacts(height: 4_300_001, hash: [], prevHash: hash4300000, saplingTreeSize: 1_250_858, saplingOutputs: 3)
check(Rules.rustStartCount(withOutputs) == 1_250_855, "Rust start count is size minus outputs")
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                        atStart: block4300000, first: withOutputs) == nil,
  "first block with outputs passes")

// The review's VRSCTEST case: checkpoint 1,200,000 (3,293 leaves); blocks 1,200,000 and
// 1,200,001 carry no chain metadata, so Rust would start at 0 (the output count).
let testHash = [UInt8](repeating: 7, count: 32)
let test1200000 = Rules.BlockFacts(height: 1_200_000, hash: testHash, prevHash: [], saplingTreeSize: nil, saplingOutputs: 0)
let test1200001 = Rules.BlockFacts(height: 1_200_001, hash: [], prevHash: testHash, saplingTreeSize: nil, saplingOutputs: 0)
check(Rules.rustStartCount(test1200001) == nil, "no metadata: no usable start count")
check(
  Rules.firstBlockCheck(start: 1_200_000, startHash: Rules.displayHex(testHash), frontierSize: 3_293,
                        atStart: test1200000, first: test1200001) != nil,
  "VRSCTEST 1200000 without metadata fails (check at S is mandatory)")
let test1200000WithSize = Rules.BlockFacts(height: 1_200_000, hash: testHash, prevHash: [], saplingTreeSize: 3_293, saplingOutputs: 0)
check(
  Rules.firstBlockCheck(start: 1_200_000, startHash: Rules.displayHex(testHash), frontierSize: 3_293,
                        atStart: test1200000WithSize, first: test1200001) != nil,
  "first block without metadata fails")
// The review's VRSCTEST tip case: 3,338 leaves, block metadata says 44.
let offsetStart = Rules.BlockFacts(height: 1_346_565, hash: testHash, prevHash: [], saplingTreeSize: 44, saplingOutputs: 0)
check(
  Rules.firstBlockCheck(start: 1_346_565, startHash: Rules.displayHex(testHash), frontierSize: 3_338,
                        atStart: offsetStart, first: test1200001) != nil,
  "offset block tree size fails")

let wrongCount = Rules.BlockFacts(height: 4_300_001, hash: [], prevHash: hash4300000, saplingTreeSize: 1_250_860, saplingOutputs: 3)
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                        atStart: block4300000, first: wrongCount) != nil,
  "count 1,250,857 is not 1,250,855")
let tooManyOutputs = Rules.BlockFacts(height: 4_300_001, hash: [], prevHash: hash4300000, saplingTreeSize: 2, saplingOutputs: 3)
check(Rules.rustStartCount(tooManyOutputs) == nil, "size below outputs: Rust rejects")
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: String(repeating: "0", count: 64), frontierSize: 1_250_855,
                        atStart: block4300000, first: block4300001) != nil,
  "start hash differs")
let otherParent = Rules.BlockFacts(height: 4_300_001, hash: [], prevHash: testHash, saplingTreeSize: 1_250_855, saplingOutputs: 0)
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                        atStart: block4300000, first: otherParent) != nil,
  "first block does not follow the start block")
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_854,
                        atStart: block4300000, first: block4300001) != nil,
  "frontier size is not the start block's tree size")
check(
  Rules.firstBlockCheck(start: 4_299_999, startHash: startHash4300000, frontierSize: 1_250_855,
                        atStart: block4300000, first: block4300001) != nil,
  "block at the start has another height")

// Review 2: each check at S alone rejects a start whose block S + 1 is right.
let wrongSizeAtStart = Rules.BlockFacts(height: 4_300_000, hash: hash4300000, prevHash: block4300000.prevHash,
                                        saplingTreeSize: 1_250_800, saplingOutputs: 0)
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                        atStart: wrongSizeAtStart, first: block4300001) != nil,
  "only the tree size at S is wrong: fails")
let noMetadataAtStart = Rules.BlockFacts(height: 4_300_000, hash: hash4300000, prevHash: block4300000.prevHash,
                                         saplingTreeSize: nil, saplingOutputs: 0)
check(
  Rules.firstBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                        atStart: noMetadataAtStart, first: block4300001) != nil,
  "only block S has no metadata: fails")

// I6: block S alone (S + 1 did not arrive). A contradiction rejects; a match is no answer.
check(Rules.startBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                            atStart: wrongSizeAtStart) != nil, "S alone, wrong size: rejected")
check(Rules.startBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                            atStart: noMetadataAtStart) != nil, "S alone, no metadata: rejected")
check(Rules.startBlockCheck(start: 4_300_000, startHash: String(repeating: "0", count: 64), frontierSize: 1_250_855,
                            atStart: block4300000) != nil, "S alone, other hash: rejected")
check(Rules.startBlockCheck(start: 4_300_000, startHash: startHash4300000, frontierSize: 1_250_855,
                            atStart: block4300000) == nil, "S alone, matches: no contradiction")

// MARK: Start candidates

let bundled = [227_520, 3_600_000, 3_700_000, 3_800_000, 3_900_000, 4_000_000, 4_100_000, 4_200_000, 4_300_000]
check(
  Rules.startCandidates(birthday: 4_367_205, activation: 227_520, bundledHeights: bundled)
    == [.server(4_367_205), .bundled(4_300_000), .bundled(4_200_000), .bundled(4_100_000), .activation],
  "VRSC: server, three newest bundled at or below the birthday, activation")
check(
  Rules.startCandidates(birthday: 3_650_000, activation: 227_520, bundledHeights: bundled)
    == [.server(3_650_000), .bundled(3_600_000), .activation],
  "VRSC: activation file is not a bundled candidate")
check(
  Rules.startCandidates(birthday: 4_300_000, activation: 227_520, bundledHeights: bundled).prefix(2)
    == [.server(4_300_000), .bundled(4_300_000)],
  "bundled at the birthday itself")
check(
  Rules.startCandidates(birthday: 227_520, activation: 227_520, bundledHeights: bundled) == [.activation],
  "birthday at activation")
check(
  Rules.startCandidates(birthday: 1_378_252, activation: 1, bundledHeights: [1, 992_386, 1_300_000, 1_370_000])
    == [.server(1_378_252), .bundled(1_370_000), .bundled(1_300_000), .bundled(992_386), .activation],
  "VRSCTEST: the same candidate order as VRSC")
check(
  Rules.startCandidates(birthday: 1, activation: 1, bundledHeights: [1, 1_300_000, 1_370_000]) == [.activation],
  "VRSCTEST import or old account (birthday 1): activation only")

// MARK: Accepting a start

typealias Outcome = Rules.CheckOutcome
check(Rules.acceptStart(.server(4_367_205), outcome: .passed), "server start that passed: used")
check(!Rules.acceptStart(.server(4_367_205), outcome: .failed), "server start that failed: not used")
check(!Rules.acceptStart(.server(4_367_205), outcome: .serverUnreachable), "server start without server: not used")
check(Rules.acceptStart(.bundled(4_300_000), outcome: .passed), "bundled that passed: used")
check(!Rules.acceptStart(.bundled(4_300_000), outcome: .failed), "bundled that failed: not used")
check(Rules.acceptStart(.bundled(4_300_000), outcome: .serverUnreachable),
      "bundled, server unreachable: used (the checkpoint script checked it)")
check(Rules.acceptStart(.activation, outcome: .serverUnreachable), "activation: always used")

// MARK: Database decision

let keyA = "uview1aaaa"
let keyB = "uview1bbbb"
check(Rules.databaseDecision(.absent, expectedUfvk: keyA, birthday: 227_520) == .create, "no database: create")
func isStop(_ decision: Rules.DatabaseDecision) -> Bool { if case .stop = decision { return true }; return false }
func isRemove(_ decision: Rules.DatabaseDecision) -> Bool { if case .remove = decision { return true }; return false }
check(isStop(Rules.databaseDecision(.unreadable("open 14"), expectedUfvk: keyA, birthday: 227_520)), "unreadable: stop")
check(isRemove(Rules.databaseDecision(.noAccount, expectedUfvk: keyA, birthday: 227_520)), "no account: remove")
check(isRemove(Rules.databaseDecision(.account(ufvk: keyB, birthday: 227_521), expectedUfvk: keyA, birthday: 227_520)), "another key at the same birthday: remove (F1)")
// I4: an account row that cannot be read stops the open (nothing removed); only a readable
// other key is a mismatch.
check(isStop(Rules.databaseDecision(Rules.accountRow(ufvk: nil, ufvkDecodes: false, birthday: 227_521),
                                    expectedUfvk: keyA, birthday: 227_520)), "NULL or non-text key: stop")
check(isStop(Rules.databaseDecision(Rules.accountRow(ufvk: "uviewtest1garbage", ufvkDecodes: false, birthday: 227_521),
                                    expectedUfvk: keyA, birthday: 227_520)), "key that does not decode: stop")
check(isStop(Rules.databaseDecision(Rules.accountRow(ufvk: keyB, ufvkDecodes: true, birthday: nil),
                                    expectedUfvk: keyA, birthday: 227_520)), "birthday not an integer: stop")
check(isRemove(Rules.databaseDecision(Rules.accountRow(ufvk: keyB, ufvkDecodes: true, birthday: 227_521),
                                      expectedUfvk: keyA, birthday: 227_520)), "readable other key: remove")
check(Rules.databaseDecision(Rules.accountRow(ufvk: keyA, ufvkDecodes: true, birthday: 227_521),
                             expectedUfvk: keyA, birthday: 227_520) == .keep, "readable same key: keep")
// F06: the key text uses all SQLite bytes; birthdays only in 1...UInt32.max.
check(Rules.keyText(Array("uview1abc".utf8)) == "uview1abc", "plain key text reads")
check(Rules.keyText(Array("uview1abc".utf8) + [0] + Array("junk".utf8)) == nil, "embedded NUL: no text")
check(Rules.keyText([0x75, 0xff, 0xfe]) == nil, "invalid UTF-8: no text")
check(isStop(Rules.databaseDecision(Rules.accountRow(ufvk: keyA, ufvkDecodes: true, birthday: 4_294_967_296),
                                    expectedUfvk: keyA, birthday: 227_520)), "birthday above UInt32.max: stop, not remove")
check(isStop(Rules.databaseDecision(Rules.accountRow(ufvk: keyA, ufvkDecodes: true, birthday: 0),
                                    expectedUfvk: keyA, birthday: 227_520)), "birthday 0: stop")
check(isStop(Rules.databaseDecision(Rules.accountRow(ufvk: keyB, ufvkDecodes: true, birthday: -5),
                                    expectedUfvk: keyA, birthday: 227_520)), "negative birthday, other key: stop")
check(Rules.databaseDecision(Rules.accountRow(ufvk: keyA, ufvkDecodes: true, birthday: 4_294_967_295),
                             expectedUfvk: keyA, birthday: 4_294_967_295) == .keep, "birthday UInt32.max: readable")
check(Rules.databaseDecision(.account(ufvk: keyA, birthday: 227_521), expectedUfvk: keyA, birthday: 227_520) == .keep,
      "same key, activation database: keep")
check(Rules.databaseDecision(.account(ufvk: keyA, birthday: 4_367_206), expectedUfvk: keyA, birthday: 4_367_205) == .keep,
      "same key, database birthday = birthday + 1: keep")
check(Rules.databaseDecision(.account(ufvk: keyA, birthday: 4_300_001), expectedUfvk: keyA, birthday: 4_367_205) == .keep,
      "same key, older start (bundled fallback): keep")
check(isRemove(Rules.databaseDecision(.account(ufvk: keyA, birthday: 4_367_206), expectedUfvk: keyA, birthday: 227_520)), "same key, later database birthday: remove")

func reuse(_ live: Rules.DatabaseState, network: String = "VRSC", ufvk: String = keyA, birthday: Int) -> Bool {
  Rules.mayReuseLiveWallet(liveNetwork: "VRSC", liveDatabase: live, network: network, ufvk: ufvk, birthday: birthday)
}
let liveRecent = Rules.DatabaseState.account(ufvk: keyA, birthday: 4_367_206)
check(reuse(liveRecent, birthday: 4_367_205), "live: same key, network and birthday")
check(reuse(.account(ufvk: keyA, birthday: 227_521), birthday: 4_367_205), "live: an earlier start")
check(!reuse(liveRecent, birthday: 227_520), "live: a start later than asked")
check(!reuse(liveRecent, ufvk: keyB, birthday: 4_367_205), "live: other key")
check(!reuse(liveRecent, network: "VRSCTEST", birthday: 4_367_205), "live: other network")
check(!reuse(.unreadable("open 14"), birthday: 4_367_205), "live: unknown database, checked again in a cold open")

// MARK: New wallet birthday

let goodTip = Rules.ServerTip(chainName: "VRSC", saplingActivation: 227_520, infoHeight: 4_367_383, latestHeight: 4_367_383)
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: goodTip, newestBundled: nil) == (4_367_283, "server"),
      "tip minus 100")
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: goodTip, newestBundled: 4_300_000).height == 4_367_283,
      "a known tip never gives a bundled checkpoint")
let otherChain = Rules.ServerTip(chainName: "VRSCTEST", saplingActivation: 1, infoHeight: 9_000_000, latestHeight: 9_000_000)
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: otherChain, newestBundled: 4_300_000).height == 227_520,
      "another chain gives activation")
let otherActivation = Rules.ServerTip(chainName: "VRSC", saplingActivation: 1, infoHeight: 4_367_383, latestHeight: 4_367_383)
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: otherActivation, newestBundled: nil).height == 227_520,
      "another activation height gives activation")
let disagree = Rules.ServerTip(chainName: "VRSC", saplingActivation: 227_520, infoHeight: 4_367_383, latestHeight: 4_367_484)
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: disagree, newestBundled: nil).height == 227_520,
      "tips 101 apart: activation")
let closeTips = Rules.ServerTip(chainName: "VRSC", saplingActivation: 227_520, infoHeight: 4_367_383, latestHeight: 4_367_390)
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: closeTips, newestBundled: nil).height == 4_367_283,
      "the lower of two close tips")
let lowTip = Rules.ServerTip(chainName: "VRSC", saplingActivation: 227_520, infoHeight: 227_620, latestHeight: 227_620)
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: lowTip, newestBundled: 4_300_000).height == 227_520,
      "tip - 100 at activation: activation, never the bundle")
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: nil, newestBundled: 4_300_000) == (4_300_000, "bundle"),
      "no server: newest bundled")
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: nil, newestBundled: nil).height == 227_520,
      "no server, no bundle: activation")
// I7: getInfo answered, the tip call failed.
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: nil, newestBundled: 4_300_000,
                              serverInfo: ("VRSCTEST", 227_520)).height == 227_520,
      "tip failed, getInfo of another chain: activation, not the bundle")
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: nil, newestBundled: 4_300_000,
                              serverInfo: ("VRSC", 1)).height == 227_520,
      "tip failed, getInfo of another activation: activation")
check(Rules.newWalletBirthday(chain: "VRSC", activation: 227_520, server: nil, newestBundled: 4_300_000,
                              serverInfo: ("VRSC", 227_520)) == (4_300_000, "bundle"),
      "tip failed, getInfo of this chain: the bundle as before")
let testTip = Rules.ServerTip(chainName: "VRSCTEST", saplingActivation: 1, infoHeight: 1_363_382, latestHeight: 1_363_382)
check(Rules.newWalletBirthday(chain: "VRSCTEST", activation: 1, server: testTip, newestBundled: 1_300_000) == (1_363_282, "server"),
      "VRSCTEST: tip minus 100, as VRSC")
check(Rules.newWalletBirthday(chain: "VRSCTEST", activation: 1, server: nil, newestBundled: 1_370_000) == (1_370_000, "bundle"),
      "VRSCTEST, no server: newest bundled, as VRSC")
check(Rules.newWalletBirthday(chain: "VRSCTEST", activation: 1, server: goodTip, newestBundled: 1_370_000).height == 1,
      "VRSCTEST wallet on a VRSC server: activation")

print("\(count - failures) of \(count) checks pass")
exit(failures == 0 ? 0 : 1)
