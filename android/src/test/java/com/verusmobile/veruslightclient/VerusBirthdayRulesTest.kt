package com.verusmobile.veruslightclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

// Expected values come from the rules (handoff rules a to g, SDK 2.1.2 CheckpointTool and
// DatabaseCoordinator), not from the code under test.
class VerusBirthdayRulesTest {
    private val vrscActivation = 227_520L
    private val vrsctestActivation = 1L
    private val node = "01" + "ab".repeat(32)

    // Birthday choice for a new wallet

    @Test
    fun newWalletBirthdayIsServerTipMinus100() {
        val result = VerusBirthdayRules.newWalletBirthday(4_367_400, 4_300_000, vrscActivation)
        assertEquals(VerusBirthdayRules.NewWalletBirthday(4_367_300, "server"), result)
    }

    @Test
    fun newWalletBirthdayWithoutServerIsNewestBundledCheckpoint() {
        val result = VerusBirthdayRules.newWalletBirthday(null, 4_300_000, vrscActivation)
        assertEquals(VerusBirthdayRules.NewWalletBirthday(4_300_000, "bundle"), result)
    }

    @Test
    fun newWalletBirthdayWithNothingValidIsSaplingActivation() {
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday(null, null, vrscActivation)
        )
        // A bundled height below the activation is not valid either.
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(vrscActivation, "sapling"),
            VerusBirthdayRules.newWalletBirthday(null, 1_000, vrscActivation)
        )
    }

    @Test
    fun serverTipTooLowFallsBackToBundle() {
        // tip - 100 must be above the activation; 227,620 - 100 = 227,520 is not.
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(4_300_000, "bundle"),
            VerusBirthdayRules.newWalletBirthday(227_620, 4_300_000, vrscActivation)
        )
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(227_521, "server"),
            VerusBirthdayRules.newWalletBirthday(227_621, 4_300_000, vrscActivation)
        )
    }

    @Test
    fun testnetNewWalletBirthday() {
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(1_249_900, "server"),
            VerusBirthdayRules.newWalletBirthday(1_250_000, 1_200_000, vrsctestActivation)
        )
        assertEquals(
            VerusBirthdayRules.NewWalletBirthday(1_200_000, "bundle"),
            VerusBirthdayRules.newWalletBirthday(null, 1_200_000, vrsctestActivation)
        )
    }

    // Checkpoint choice (mirror of CheckpointTool.loadNearest: newest file height <= birthday)

    @Test
    fun sdkCheckpointIsNewestAtOrBelowBirthday() {
        val heights = listOf(227_520L, 3_509_698L, 3_600_000L, 4_200_000L, 4_300_000L)
        assertEquals(4_300_000L, VerusBirthdayRules.sdkCheckpointHeight(heights, 4_367_300))
        assertEquals(4_300_000L, VerusBirthdayRules.sdkCheckpointHeight(heights, 4_300_000))
        assertEquals(4_200_000L, VerusBirthdayRules.sdkCheckpointHeight(heights, 4_299_999))
        assertEquals(227_520L, VerusBirthdayRules.sdkCheckpointHeight(heights, 227_520))
        assertEquals(227_520L, VerusBirthdayRules.sdkCheckpointHeight(heights, 3_509_697))
        assertNull(VerusBirthdayRules.sdkCheckpointHeight(heights, 227_519))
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
    fun guardKeepsWhenTheDatabaseBirthdayIsUnknown() {
        assertFalse(VerusBirthdayRules.shouldRemoveWalletDb(null, vrscActivation))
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
