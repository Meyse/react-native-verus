package com.verusmobile.veruslightclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import kotlinx.coroutines.runBlocking
import org.junit.Test

// Expected values come from the rules (handoff rules a to g, SDK 2.1.2 CheckpointTool and
// DatabaseCoordinator), not from the code under test.
class VerusBirthdayRulesTest {
    private val vrscActivation = 227_520L
    private val vrsctestActivation = 1L
    private val node = "01" + "ab".repeat(32)

    // Birthday choice for a new wallet (R4)

    private fun vrscServer(tip: Long, infoHeight: Long = tip, chainName: String = "VRSC", activation: Long = vrscActivation) =
        VerusBirthdayRules.ServerTip(chainName, activation, infoHeight, tip)

    @Test
    fun newWalletBirthdayIsServerTipMinus100() {
        val result = VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(4_367_400), 4_360_000)
        assertEquals(VerusBirthdayRules.NewWalletBirthday(4_367_300, "server"), result)
    }

    @Test
    fun newWalletBirthdayWithoutServerIsNewestVerifiedBundledCheckpoint() {
        val result = VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, null, 4_360_000)
        assertEquals(VerusBirthdayRules.NewWalletBirthday(4_360_000, "bundle"), result)
    }

    @Test
    fun bundledFallbackIsNeverAboveAKnownTip() {
        // The info call gave tip 4,300,000, the tip call failed: the 4,360,000 file is above it.
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, null, 4_360_000, knownTip = 4_300_000)
        )
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(4_360_000, "bundle"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, null, 4_360_000, knownTip = 4_367_400)
        )
    }

    @Test
    fun newWalletBirthdayWithNothingValidIsSaplingActivation() {
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, null, null)
        )
        // A bundled height at or below the activation is not a recent birthday either.
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, null, vrscActivation)
        )
    }

    @Test
    fun serverOnAnotherChainOrWithContradictionsGivesActivation() {
        val activation = VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling")
        // Testnet server for a VRSC wallet, or a Zcash server.
        assertEquals(activation, VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(1_350_000, chainName = "VRSCTEST"), 4_360_000))
        assertEquals(activation, VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(3_000_000, chainName = "main"), 4_360_000))
        // Another Sapling activation.
        assertEquals(activation, VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(4_367_400, activation = 419_200), 4_360_000))
        // The two tip answers disagree by more than 10 blocks.
        assertEquals(activation, VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(4_367_400, infoHeight = 4_367_389), 4_360_000))
        assertEquals(activation, VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(4_367_400, infoHeight = 4_367_411), 4_360_000))
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(4_367_300, "server"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(4_367_400, infoHeight = 4_367_390), 4_360_000)
        )
    }

    @Test
    fun serverTipAtOrBelowActivationGivesActivation() {
        // tip - 100 must be above the activation; 227,620 - 100 = 227,520 is not. No bundle then.
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(227_620), 4_360_000)
        )
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(100_000), 4_360_000)
        )
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(227_521, "server"),
            VerusBirthdayRules.newWalletBirthday("VRSC", vrscActivation, vrscServer(227_621), 4_360_000)
        )
    }

    // The public VRSCTEST server on 2026-12-27: tip 1,378,352, Sapling activation 1.
    private fun testnetServer(tip: Long, infoHeight: Long = tip, chainName: String = "VRSCTEST", activation: Long = vrsctestActivation) =
        VerusBirthdayRules.ServerTip(chainName, activation, infoHeight, tip)

    @Test
    fun testnetNewWalletBirthdayFollowsTheVrscRules() {
        fun birthday(server: VerusBirthdayRules.ServerTip?, bundled: Long? = 1_370_000, knownTip: Long? = null) =
            VerusBirthdayRules.newWalletBirthday("VRSCTEST", vrsctestActivation, server, bundled, knownTip)
        val activation = VerusBirthdayRules.NewWalletBirthday(vrsctestActivation, "sapling")

        assertEquals(VerusBirthdayRules.NewWalletBirthday(1_378_252, "server"), birthday(testnetServer(1_378_352)))
        // No server: the newest verified file, never above a known tip.
        assertEquals(VerusBirthdayRules.NewWalletBirthday(1_370_000, "bundle"), birthday(null))
        assertEquals(activation, birthday(null, knownTip = 1_369_999))
        assertEquals(activation, birthday(null, bundled = null))
        // Another chain, another activation, contradicting tips, or a tip too close to the activation.
        assertEquals(activation, birthday(testnetServer(4_367_400, chainName = "VRSC", activation = vrscActivation)))
        assertEquals(activation, birthday(testnetServer(1_378_352, activation = 2)))
        assertEquals(activation, birthday(testnetServer(1_378_352, infoHeight = 1_378_000)))
        assertEquals(activation, birthday(testnetServer(101)))
    }

    @Test
    fun unknownChainNeverGetsARecentStart() {
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrsctestActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday(null, vrsctestActivation, null, 1_370_000)
        )
        assertEquals(vrsctestActivation, VerusBirthdayRules.effectiveBirthday(null, 1_378_252, vrsctestActivation))
        assertFalse(VerusBirthdayRules.allowsRecentStart("main"))
        assertFalse(VerusBirthdayRules.allowsRecentStart("test"))
        assertTrue(VerusBirthdayRules.allowsRecentStart("VRSC"))
        assertTrue(VerusBirthdayRules.allowsRecentStart("VRSCTEST"))
    }

    @Test
    fun effectiveBirthday() {
        assertEquals(4_367_300L, VerusBirthdayRules.effectiveBirthday("VRSC", 4_367_300, vrscActivation))
        assertEquals(vrscActivation, VerusBirthdayRules.effectiveBirthday("VRSC", vrscActivation, vrscActivation))
        assertEquals(vrscActivation, VerusBirthdayRules.effectiveBirthday("VRSC", 1, vrscActivation))
        // VRSCTEST: the same. An existing or imported wallet gets the activation (1) from JS.
        assertEquals(1_378_252L, VerusBirthdayRules.effectiveBirthday("VRSCTEST", 1_378_252, vrsctestActivation))
        assertEquals(1L, VerusBirthdayRules.effectiveBirthday("VRSCTEST", 1, vrsctestActivation))
        assertEquals(1L, VerusBirthdayRules.effectiveBirthday("VRSCTEST", 0, vrsctestActivation))
    }

    // First-block rule and start choice (R2)

    @Test
    fun firstBlockRule() {
        // Mainnet, read with grpcurl: checkpoint 4,360,000 has 1,252,216 leaves; block 4,360,001
        // carries tree size 1,252,216 and has 0 Sapling outputs.
        assertTrue(VerusBirthdayRules.firstBlockPasses(1_252_216, 1_252_216, 0))
        assertTrue(VerusBirthdayRules.firstBlockPasses(1_252_216, 1_252_218, 2))
        // Testnet 1,346,565: 3,338 leaves in the tree, 44 in the block metadata.
        assertFalse(VerusBirthdayRules.firstBlockPasses(3_338, 44, 0))
        // No metadata (testnet 1,200,001), or a size of 0.
        assertFalse(VerusBirthdayRules.firstBlockPasses(3_338, null, 0))
        assertFalse(VerusBirthdayRules.firstBlockPasses(0, 0, 0))
        assertFalse(VerusBirthdayRules.firstBlockPasses(1_252_216, 1_252_216, 2))
    }

    private val bundled = listOf(4_360_000L, 4_300_000L, 4_200_000L, 3_509_698L)
    private val allVerified = bundled.toSet()

    private fun start(
        birthday: Long,
        answers: Map<Long, VerusBirthdayRules.Probe>,
        chain: String = "VRSC",
        verified: Set<Long> = allVerified,
        activation: Long = vrscActivation,
        asked: MutableList<Long> = mutableListOf(),
        candidates: List<Long> = bundled,
    ) = runBlocking {
        VerusBirthdayRules.chooseStart(chain, birthday, activation, candidates, verified) { height ->
            asked.add(height)
            answers[height] ?: error("asked about $height")
        }
    }

    @Test
    fun startIsNewestCheckpointAtOrBelowBirthdayThatPasses() {
        val asked = mutableListOf<Long>()
        assertEquals(
            VerusBirthdayRules.Start(4_360_000, "server-checked"),
            start(4_367_300, mapOf(4_360_000L to VerusBirthdayRules.Probe.PASS), asked = asked)
        )
        assertEquals(listOf(4_360_000L), asked)
        // A birthday exactly at a checkpoint uses it; just below uses the older one.
        assertEquals(VerusBirthdayRules.Start(4_300_000, "server-checked"), start(4_300_000, mapOf(4_300_000L to VerusBirthdayRules.Probe.PASS)))
        assertEquals(VerusBirthdayRules.Start(4_200_000, "server-checked"), start(4_299_999, mapOf(4_200_000L to VerusBirthdayRules.Probe.PASS)))
    }

    @Test
    fun startTriesTheNextCheckpointThenActivation() {
        val passNext = mapOf(4_360_000L to VerusBirthdayRules.Probe.FAIL, 4_300_000L to VerusBirthdayRules.Probe.PASS)
        assertEquals(VerusBirthdayRules.Start(4_300_000, "server-checked"), start(4_367_300, passNext))
        val asked = mutableListOf<Long>()
        val bothFail = mapOf(4_360_000L to VerusBirthdayRules.Probe.FAIL, 4_300_000L to VerusBirthdayRules.Probe.FAIL)
        assertEquals(VerusBirthdayRules.Start(vrscActivation, "sapling"), start(4_367_300, bothFail, asked = asked))
        // Two tries, not more.
        assertEquals(listOf(4_360_000L, 4_300_000L), asked)
    }

    @Test
    fun startWithoutServerUsesOnlyAVerifiedCheckpoint() {
        val down = mapOf(4_360_000L to VerusBirthdayRules.Probe.UNREACHABLE)
        assertEquals(VerusBirthdayRules.Start(4_360_000, "bundle-verified"), start(4_367_300, down))
        // 4,360,000 not verified: the newest verified one below it.
        assertEquals(VerusBirthdayRules.Start(4_300_000, "bundle-verified"), start(4_367_300, down, verified = setOf(4_300_000L, 4_200_000L)))
        // Nothing verified: the activation.
        assertEquals(VerusBirthdayRules.Start(vrscActivation, "sapling"), start(4_367_300, down, verified = emptySet()))
        // The server failed 4,360,000, then went away: never the failed one.
        val failThenDown = mapOf(4_360_000L to VerusBirthdayRules.Probe.FAIL, 4_300_000L to VerusBirthdayRules.Probe.UNREACHABLE)
        assertEquals(VerusBirthdayRules.Start(4_300_000, "bundle-verified"), start(4_367_300, failThenDown))
    }

    @Test
    fun startAtActivationWithoutAsking() {
        // Birthday at the activation (every restore), or below the oldest checkpoint above it.
        assertEquals(VerusBirthdayRules.Start(vrscActivation, "sapling"), start(vrscActivation, emptyMap()))
        assertEquals(VerusBirthdayRules.Start(vrscActivation, "sapling"), start(3_000_000, emptyMap()))
    }

    // The two shipped VRSCTEST files, then the newest two of the SDK.
    private val testnetBundled = listOf(1_370_000L, 1_300_000L, 992_386L, 990_001L)
    private val testnetSapling = VerusBirthdayRules.Start(vrsctestActivation, "sapling")

    private fun testnetStart(
        birthday: Long,
        answers: Map<Long, VerusBirthdayRules.Probe>,
        verified: Set<Long> = testnetBundled.toSet(),
        asked: MutableList<Long> = mutableListOf(),
    ) = start(birthday, answers, "VRSCTEST", verified, vrsctestActivation, asked, testnetBundled)

    /** The module's probe result for a block that carries [treeSize] with [outputs] Sapling outputs. */
    private fun probe(leaves: Long, treeSize: Long?, outputs: Long = 0) =
        if (VerusBirthdayRules.firstBlockPasses(leaves, treeSize, outputs)) VerusBirthdayRules.Probe.PASS
        else VerusBirthdayRules.Probe.FAIL

    @Test
    fun testnetNewWalletStartsAtTheNewestCheckpointThatPasses() {
        // Read with grpcurl: 3,359 leaves at 1,370,000 and 3,322 at 1,300,000; the next blocks agree.
        val good = mapOf(1_370_000L to probe(3_359, 3_359), 1_300_000L to probe(3_322, 3_322))
        assertEquals(VerusBirthdayRules.Start(1_370_000, "server-checked"), testnetStart(1_378_252, good))
        // Never above the birthday.
        assertEquals(VerusBirthdayRules.Start(1_300_000, "server-checked"), testnetStart(1_369_999, good))
    }

    @Test
    fun testnetBadTreeSizeFallsBackToTheActivation() {
        // The old fault of the public server: the block counts from a later start (44, not 3,359).
        val asked = mutableListOf<Long>()
        val wrong = mapOf(1_370_000L to probe(3_359, 44), 1_300_000L to probe(3_322, 7))
        assertEquals(testnetSapling, testnetStart(1_378_252, wrong, asked = asked))
        assertEquals(listOf(1_370_000L, 1_300_000L), asked)
        // No tree size in the block, or one that is off by a single note.
        val missing = mapOf(1_370_000L to probe(3_359, null), 1_300_000L to probe(3_322, 3_322, outputs = 1))
        assertEquals(testnetSapling, testnetStart(1_378_252, missing))
        // Failed once, then no server: only a verified file the server did not fail.
        val failThenDown = mapOf(1_370_000L to probe(3_359, 44), 1_300_000L to VerusBirthdayRules.Probe.UNREACHABLE)
        assertEquals(VerusBirthdayRules.Start(1_300_000, "bundle-verified"), testnetStart(1_378_252, failThenDown))
    }

    @Test
    fun testnetWithoutServerUsesOnlyAVerifiedCheckpoint() {
        val down = mapOf(1_370_000L to VerusBirthdayRules.Probe.UNREACHABLE)
        assertEquals(VerusBirthdayRules.Start(1_370_000, "bundle-verified"), testnetStart(1_378_252, down))
        assertEquals(testnetSapling, testnetStart(1_378_252, down, verified = emptySet()))
    }

    @Test
    fun testnetImportStartsAtTheActivationWithoutAsking() {
        val asked = mutableListOf<Long>()
        val birthday = VerusBirthdayRules.effectiveBirthday("VRSCTEST", 1, vrsctestActivation)
        assertEquals(testnetSapling, testnetStart(birthday, emptyMap(), asked = asked))
        assertTrue(asked.isEmpty())
    }

    @Test
    fun shippedTestnetCheckpointsAreValidAndVerified() {
        // The unit tests run in the module folder (android/).
        val assets = java.io.File("src/main/assets")
        val list = java.io.File(assets, VerusBirthdayRules.verifiedAsset("vrsctest")).readText()
        assertTrue(list.contains("\"network\": \"VRSCTEST\"") && list.contains("\"rule\": \"first-block\""))
        val verified = Regex("[0-9]+").findAll(list.substringAfter("\"heights\"")).map { it.value.toLong() }.toSet()
        val files = java.io.File(assets, VerusBirthdayRules.checkpointDirectory("vrsctest")).listFiles()!!
        assertEquals(setOf(1_300_000L, 1_370_000L), files.map { VerusBirthdayRules.heightFromFileName(it.name) }.toSet())
        for (file in files) {
            val height = VerusBirthdayRules.heightFromFileName(file.name)!!
            val text = file.readText()
            fun value(key: String) = Regex("\"$key\": \"?([^\",]*)\"?").find(text)?.groupValues?.get(1)
            assertTrue(VerusBirthdayRules.isValidCheckpoint(value("network"), value("height")?.toLong(), value("tree"), "VRSCTEST", height))
            assertTrue(height in verified)
        }
        assertFalse(vrsctestActivation in verified)
    }

    // Serialized CompactBlock (protobuf wire format, written here by hand)

    private fun varint(value: Long): ByteArray {
        val out = mutableListOf<Byte>()
        var v = value
        while (true) {
            if (v and 0x7fL.inv() == 0L) { out.add(v.toByte()); break }
            out.add(((v and 0x7f) or 0x80).toByte())
            v = v ushr 7
        }
        return out.toByteArray()
    }

    private fun field(number: Int, wireType: Int) = varint(((number shl 3) or wireType).toLong())

    private fun lengthDelimited(number: Int, body: ByteArray) = field(number, 2) + varint(body.size.toLong()) + body

    @Test
    fun compactBlockTreeSize() {
        val hash = ByteArray(32) { 7 }
        val tx = lengthDelimited(2, ByteArray(32)) // a CompactTx with a hash only
        val head = field(1, 0) + varint(1) + field(2, 0) + varint(4_360_001) + lengthDelimited(3, hash) +
            field(5, 0) + varint(1_765_000_000) + lengthDelimited(7, tx)
        val metadata = lengthDelimited(8, field(1, 0) + varint(1_252_216) + field(2, 0) + varint(0))
        assertEquals(1_252_216L, VerusBirthdayRules.compactBlockSaplingTreeSize(head + metadata))
        // Metadata first, then the rest.
        assertEquals(1_252_216L, VerusBirthdayRules.compactBlockSaplingTreeSize(metadata + head))
        // No metadata: not carried.
        assertNull(VerusBirthdayRules.compactBlockSaplingTreeSize(head))
        // Metadata without field 1 (proto3 zero): 0, which the rule refuses.
        assertEquals(0L, VerusBirthdayRules.compactBlockSaplingTreeSize(head + lengthDelimited(8, ByteArray(0))))
        // Cut short: does not parse.
        val whole = head + metadata
        assertNull(VerusBirthdayRules.compactBlockSaplingTreeSize(whole.copyOf(whole.size - 1)))
    }

    // Wallet database decision (R1, R3, rule e, R5)

    // ZIP 316 test UFVKs (zcash_address, the backend's encoder): decodable, different owners.
    private val ufvkA = "uview12z384wdq76ceewlsu0esk7d97qnd23v2qnvhujxtcf2lsq8g4hwzpx44fwxssnm5tg8skyh4tnc8gydwxefnnm0hd0a6c6etmj0pp9jqkdsllkr70u8gpf7ndsfqcjlqn6dec3faumzqlqcmtjf8vp92h7kj38ph2786zx30hq2wru8ae3excdwc8w0z3t9fuw7mt7xy5sn6s4e45kwm0cjp70wytnensgdnev286t3vew3yuwt2hcz865y037k30e428dvgne37xvyeal2vu8yjnznphf9t2rw3gdp0hk5zwq00ws8f3l3j5n3qkqgsyzrwx4qzmgq0xwwk4vz2r6vtsykgz089jncvycmem3535zjwvvtvjw8v98y0d5ydwte575gjm7a7k"
    private val ufvkB = "uview1cgrqnry478ckvpr0f580t6fsahp0a5mj2e9xl7hv2d2jd4ldzy449mwwk2l9yeuts85wjls6hjtghdsy5vhhvmjdw3jxl3cxhrg3vs296a3czazrycrr5cywjhwc5c3ztfyjdhmz0exvzzeyejamyp0cr9z8f9wj0953fzht0m4lenk94t70ruwgjxag2tvp63wn9ftzhtkh20gyre3w5s24f6wlgqxnjh40gd2lxe75sf3z8h5y2x0atpxcyf9t3em4h0evvsftluruqne6w4sm066sw0qe5y8qg423grple5fftxrqyy7xmqmatv7nzd7tcjadu8f7mqz4l83jsyxy4t8pkayytyk7nrp467ds85knekdkvnd7hqkfer8mnqd7pv"

    private fun present(ufvk: String?, birthday: Long?, count: Long = 1) =
        VerusBirthdayRules.DbState.Present(count, ufvk, birthday)

    // Stands in for the SDK's decoder (JNI, not on the JVM): only ufvkA and ufvkB decode.
    private fun decide(
        state: VerusBirthdayRules.DbState,
        expected: String?,
        birthday: Long,
        decodes: suspend (String) -> Boolean = { it == ufvkA || it == ufvkB },
    ) = runBlocking { VerusBirthdayRules.walletDbDecision(state, expected, birthday, decodes) }

    @Test
    fun dbDecisionNoDatabaseCreatesOne() {
        assertEquals(VerusBirthdayRules.DbDecision.CreateNew, decide(VerusBirthdayRules.DbState.Absent, null, vrscActivation))
    }

    @Test
    fun dbDecisionUnreadableFails() {
        assertTrue(
            decide(VerusBirthdayRules.DbState.Unreadable("SQLiteException"), ufvkA, vrscActivation)
                is VerusBirthdayRules.DbDecision.Fail
        )
    }

    @Test
    fun dbDecisionAnotherKeyErases() {
        // A profile name used again for another seed: same file, other account-zero viewing key.
        assertTrue(decide(present(ufvkB, 227_521), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Erase)
        // No account (empty file, or a creation that was interrupted): nothing to keep.
        assertTrue(decide(present(null, null, count = 0), null, vrscActivation) is VerusBirthdayRules.DbDecision.Erase)
    }

    @Test
    fun dbDecisionUnreadableViewingKeyOrBirthdayFailsAndErasesNothing() {
        // A NULL or non-text key (the reader gives null) is no evidence of another owner.
        assertTrue(decide(present(null, 227_521), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        // Nor is a different value the SDK's decoder refuses or throws on (a damaged key, or a
        // Bech32m string with a valid checksum that is no viewing key).
        val damaged = ufvkB.dropLast(1)
        assertTrue(decide(present(damaged, 227_521), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        val checksummedNonKey = "uview1tg6rpjgju2s2j37gkgjq79qrh5lvzr6e0ed3n4sf4hu5qd35vmsh7avl80xa6mx7ryqce9hztwaqwrdthetpy4pc0kce25x453hwcmax02p80pg5savlg865sft9reat07c5vlactr6l2pxtlqtqunt2j9gmvr8spcuzf07af80h5qmut38h0gvcfa9k4rwujacwwca9vu8jev7wq6c725huv8qjmhss3hdj2vh8cfxhpqcm2qzc34msyrfxk5u6dqttt4vv2mr0aajreww5yufpk0gn4xkfm888467k7v6fmw7syqq6cceu078yw8xja502jxr0jgum43lhvpzmf7eu5dmnn6cr6f7p43yw8znzgxg598mllewnx076hljlvynhzwn5es94yrv65tdg3utuz2u3sras0wfcq4adxwdvlk387d22g3q98t5z74quw2fa4wed32escx8dwh4mw35t4jwf35xyfxnu83mk5s4kw2glkgsshmxk"
        assertTrue(decide(present(checksummedNonKey, 227_521), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        val throwing: suspend (String) -> Boolean = { throw RuntimeException("Error while deriving viewing key") }
        assertTrue(decide(present(ufvkB, 227_521), ufvkA, vrscActivation, throwing) is VerusBirthdayRules.DbDecision.Fail)
        // The decoder is never asked about the expected key itself.
        val never: suspend (String) -> Boolean = { error("decoder called for the expected key") }
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(present("uview1aaaa", 227_521), "uview1aaaa", vrscActivation, never))
        // An invalid birthday (NULL, not an integer, not positive: the reader gives null) fails before the
        // owner check, so also with another, decodable key (before: Erase).
        assertTrue(decide(present(ufvkA, null), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        assertTrue(decide(present(ufvkB, null), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        assertTrue(decide(present(ufvkB, 0), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        // Old schema without a viewing key: an invalid birthday fails too.
        val noUfvkNoBirthday = VerusBirthdayRules.DbState.Present(1, null, null, hasUfvkColumn = false)
        assertTrue(decide(noUfvkNoBirthday, ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
    }

    @Test
    fun dbDecisionBirthdayAboveUInt32FailsInsteadOfErasing() {
        // The SDK's heights are UInt32: 4,294,967,296 is no height, so it is not "too late" but damage.
        assertTrue(decide(present(ufvkA, 4_294_967_296), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        assertTrue(decide(present(ufvkB, 4_294_967_296), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        // The highest UInt32 is a valid, later birthday: the late-start reset stays.
        assertTrue(decide(present(ufvkA, 4_294_967_295), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Erase)
    }

    @Test
    fun dbDecisionWithoutExpectedKeyFails() {
        assertTrue(decide(present(ufvkA, 227_521), null, vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
        assertTrue(decide(present(ufvkA, 227_521), "", vrscActivation) is VerusBirthdayRules.DbDecision.Fail)
    }

    @Test
    fun dbDecisionSameKeyKeepsUnlessItStartsTooLate() {
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(present(ufvkA, 227_521), ufvkA, vrscActivation))
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(present(ufvkA, 4_360_001), ufvkA, 4_367_300))
        assertTrue(decide(present(ufvkA, 4_360_001), ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Erase)
    }

    @Test
    fun r5OldTestnetDatabaseIsErasedOnceButNeverAnOldVrscDatabase() {
        // Old VRSCTEST databases started at checkpoint 220,001 (birthday 220,002); JS passes 1.
        val testnetBirthday = VerusBirthdayRules.effectiveBirthday("VRSCTEST", 1, vrsctestActivation)
        assertTrue(decide(present(ufvkA, 220_002), ufvkA, testnetBirthday) is VerusBirthdayRules.DbDecision.Erase)
        // The new one (birthday 2) is kept: erased once.
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(present(ufvkA, 2), ufvkA, testnetBirthday))
        // An old VRSC database (birthday 227,521) with JS passing 227,520 is kept.
        val vrscBirthday = VerusBirthdayRules.effectiveBirthday("VRSC", 227_520, vrscActivation)
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(present(ufvkA, 227_521), ufvkA, vrscBirthday))
    }

    @Test
    fun recentTestnetDatabaseIsKeptForItsOwnWalletAndErasedForAnImport() {
        // A new wallet with birthday 1,378,252 started at 1,370,000: database birthday 1,370,001.
        val recent = VerusBirthdayRules.effectiveBirthday("VRSCTEST", 1_378_252, vrsctestActivation)
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(present(ufvkA, 1_370_001), ufvkA, recent))
        // The same key imported (JS passes 1), or an earlier birthday: never reused.
        assertTrue(decide(present(ufvkA, 1_370_001), ufvkA, vrsctestActivation) is VerusBirthdayRules.DbDecision.Erase)
        assertTrue(decide(present(ufvkA, 1_370_001), ufvkA, 1_300_000) is VerusBirthdayRules.DbDecision.Erase)
        // A new wallet that fell back to the activation (birthday 2) keeps its database.
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(present(ufvkA, 2), ufvkA, recent))
    }

    @Test
    fun dbDecisionOldSchemaWithoutViewingKeyIsKept() {
        // Before about 2022 the accounts table had no `ufvk`: the owner cannot be checked, so the
        // database is kept and the SDK migrates it, whatever key JS passes (even none).
        val noUfvk = VerusBirthdayRules.DbState.Present(1, null, null, hasUfvkColumn = false, hasBirthdayColumn = false)
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(noUfvk, ufvkA, vrscActivation))
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(noUfvk, null, vrscActivation))
        // Its birthday, when it can be read, still applies.
        val noUfvkOldBirthday = VerusBirthdayRules.DbState.Present(1, null, 227_521, hasUfvkColumn = false)
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(noUfvkOldBirthday, ufvkA, vrscActivation))
        val noUfvkLateBirthday = VerusBirthdayRules.DbState.Present(1, null, 4_360_001, hasUfvkColumn = false)
        assertTrue(decide(noUfvkLateBirthday, ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Erase)
        // No account: still nothing to keep.
        val noUfvkEmpty = VerusBirthdayRules.DbState.Present(0, null, null, hasUfvkColumn = false, hasBirthdayColumn = false)
        assertTrue(decide(noUfvkEmpty, null, vrscActivation) is VerusBirthdayRules.DbDecision.Erase)
        // Only a database that cannot be opened or read stops initialize.
        assertTrue(
            decide(VerusBirthdayRules.DbState.Unreadable("SQLiteCantOpenDatabaseException"), ufvkA, vrscActivation)
                is VerusBirthdayRules.DbDecision.Fail
        )
    }

    @Test
    fun dbDecisionWithoutBirthdayColumnChecksOwnerOnly() {
        val sameKey = VerusBirthdayRules.DbState.Present(1, ufvkA, null, hasBirthdayColumn = false)
        assertEquals(VerusBirthdayRules.DbDecision.Keep, decide(sameKey, ufvkA, vrscActivation))
        val otherKey = VerusBirthdayRules.DbState.Present(1, ufvkB, null, hasBirthdayColumn = false)
        assertTrue(decide(otherKey, ufvkA, vrscActivation) is VerusBirthdayRules.DbDecision.Erase)
    }

    @Test
    fun checkpointFolderIsTheVerusNetworkNeverZcash() {
        assertEquals("co.electriccoin.zcash/checkpoint/vrsc", VerusBirthdayRules.checkpointDirectory("vrsc"))
        assertEquals("co.electriccoin.zcash/checkpoint/vrsctest", VerusBirthdayRules.checkpointDirectory("vrsctest"))
        assertEquals("VRSC", VerusBirthdayRules.chainName("vrsc"))
        assertEquals("VRSCTEST", VerusBirthdayRules.chainName("vrsctest"))
        assertNull(VerusBirthdayRules.chainName("mainnet"))
    }

    @Test
    fun checkpointFileNames() {
        assertEquals(4_300_000L, VerusBirthdayRules.heightFromFileName("4300000.json"))
        assertNull(VerusBirthdayRules.heightFromFileName("notes.txt"))
        assertNull(VerusBirthdayRules.heightFromFileName("-1.json"))
        assertNull(VerusBirthdayRules.heightFromFileName(".json"))
    }

    @Test
    fun checkpointValidity() {
        val tree = node + "00" + "00"
        assertTrue(VerusBirthdayRules.isValidCheckpoint("VRSC", 4_300_000, tree, "VRSC", 4_300_000))
        // Zcash files say "main"; a testnet file in the mainnet folder says VRSCTEST.
        assertFalse(VerusBirthdayRules.isValidCheckpoint("main", 4_300_000, tree, "VRSC", 4_300_000))
        assertFalse(VerusBirthdayRules.isValidCheckpoint("VRSCTEST", 4_300_000, tree, "VRSC", 4_300_000))
        assertFalse(VerusBirthdayRules.isValidCheckpoint("VRSC", 4_200_000, tree, "VRSC", 4_300_000))
        assertFalse(VerusBirthdayRules.isValidCheckpoint("VRSC", 4_300_000, null, "VRSC", 4_300_000))
        assertFalse(VerusBirthdayRules.isValidCheckpoint("VRSC", 4_300_000, "02", "VRSC", 4_300_000))
    }

    @Test
    fun saplingTreeSize() {
        // Empty tree: no left, no right, no parents.
        assertEquals(0L, VerusBirthdayRules.saplingTreeSize("000000"))
        // Left only: 1 leaf.
        assertEquals(1L, VerusBirthdayRules.saplingTreeSize(node + "00" + "00"))
        // Left and right, parents [absent, present]: 2 + 4 = 6 leaves.
        assertEquals(6L, VerusBirthdayRules.saplingTreeSize(node + node + "02" + "00" + node))
        // Right without left, trailing bytes, bad flags, odd length, not hex: no tree.
        assertNull(VerusBirthdayRules.saplingTreeSize("00" + node + "00"))
        assertNull(VerusBirthdayRules.saplingTreeSize(node + "00" + "00" + "00"))
        assertNull(VerusBirthdayRules.saplingTreeSize("020000"))
        assertNull(VerusBirthdayRules.saplingTreeSize("00000"))
        assertNull(VerusBirthdayRules.saplingTreeSize("zz0000"))
        assertNull(VerusBirthdayRules.saplingTreeSize(""))
        // More than 31 parents is not a depth-32 tree.
        assertNull(VerusBirthdayRules.saplingTreeSize("0000" + "20" + "00".repeat(32)))
    }

    // DB guard decision (rule e)

    @Test
    fun guardKeepsExistingAccountsAtSaplingActivation() {
        // The SDK gives the account the birthday checkpoint + 1.
        assertFalse(VerusBirthdayRules.shouldRemoveWalletDb(227_521, vrscActivation))
        assertFalse(VerusBirthdayRules.shouldRemoveWalletDb(2, vrsctestActivation))
    }

    @Test
    fun guardKeepsANewWalletDatabaseStartedFromAnOlderCheckpoint() {
        // Birthday 4,367,300 starts from checkpoint 4,300,000: database birthday 4,300,001.
        assertFalse(VerusBirthdayRules.shouldRemoveWalletDb(4_300_001, 4_367_300))
        assertFalse(VerusBirthdayRules.shouldRemoveWalletDb(4_367_301, 4_367_300))
    }

    @Test
    fun guardRemovesADatabaseWithALaterBirthday() {
        // Restore (Sapling activation) over a leftover new-wallet database.
        assertTrue(VerusBirthdayRules.shouldRemoveWalletDb(4_300_001, vrscActivation))
        assertTrue(VerusBirthdayRules.shouldRemoveWalletDb(227_522, vrscActivation))
        assertTrue(VerusBirthdayRules.shouldRemoveWalletDb(1_200_001, vrsctestActivation))
    }

    @Test
    fun walletFileNamesAreTheSdkNames() {
        assertEquals("a1b2_vrsc_data.sqlite3", VerusBirthdayRules.dataDbFileName("a1b2", "vrsc"))
        assertEquals("a1b2_vrsctest_data.sqlite3", VerusBirthdayRules.dataDbFileName("a1b2", "vrsctest"))
        assertEquals("a1b2_vrsc_data.sqlite3", VerusBirthdayRules.dataDbFileName("a1b2_", "vrsc"))
        assertEquals("a1b2_vrsc_Data.db", VerusBirthdayRules.legacyDataDbFileName("a1b2", "vrsc"))
        assertEquals("a1b2_vrsc_fs_cache", VerusBirthdayRules.blockCacheDirName("a1b2", "vrsc"))
    }

    @Test
    fun onlySafeAliasesReachAFileName() {
        assertTrue(VerusBirthdayRules.isSafeAlias("0d09a83e8659dd37b875e43498823459b3e27b42299d80960557d443f6bf98e0"))
        assertFalse(VerusBirthdayRules.isSafeAlias("../x"))
        assertFalse(VerusBirthdayRules.isSafeAlias(""))
        assertFalse(VerusBirthdayRules.isSafeAlias("a".repeat(100)))
    }
}
