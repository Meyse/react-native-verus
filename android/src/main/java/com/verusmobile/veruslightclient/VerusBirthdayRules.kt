package com.verusmobile.veruslightclient

import java.util.Locale

/**
 * Valu: the pure rules for the birthday (first block to scan) of a Verus dlight wallet.
 * No Android types here, so the unit tests run on a plain JVM.
 *
 * How verus-android-sdk 2.1.2 maps a birthday H to a start tree state (`CheckpointTool.loadNearest`):
 * it lists the asset folder `co.electriccoin.zcash/checkpoint/<ZcashNetwork.networkName>` (`vrsc` for
 * mainnet, `vrsctest` for testnet), takes the file names `<height>.json` with height <= H, newest first,
 * and uses the first one that parses (keys `height`, `hash`, `time`, `tree`). The account is created at
 * that tree state, so the scan starts at that height + 1, never above H.
 */
object VerusBirthdayRules {
    /** Version of the recent-birthday support that JS checks (`recentBirthdaySupport`) before it stores one. */
    const val RECENT_BIRTHDAY_SUPPORT = 1

    /** Blocks below the server tip for the birthday of a new wallet (about 100 minutes on Verus). */
    const val REORG_MARGIN = 100L

    /** The SDK's asset folder of the checkpoints of one network (`CheckpointTool.checkpointDirectory`). */
    fun checkpointDirectory(sdkNetworkName: String): String =
        "co.electriccoin.zcash/checkpoint/${sdkNetworkName.lowercase(Locale.ROOT)}"

    /** The chain name in the `network` field of a Verus checkpoint file, or null for any other network. */
    fun chainName(sdkNetworkName: String): String? =
        when (sdkNetworkName.lowercase(Locale.ROOT)) {
            "vrsc" -> "VRSC"
            "vrsctest" -> "VRSCTEST"
            else -> null
        }

    /** The height in a checkpoint file name (`<height>.json`), or null for any other name. */
    fun heightFromFileName(fileName: String): Long? {
        if (!fileName.endsWith(".json")) return null
        val digits = fileName.removeSuffix(".json")
        if (digits.isEmpty() || !digits.all { it in '0'..'9' }) return null
        return digits.toLongOrNull()
    }

    /** The checkpoint the SDK starts from for birthday [birthday]: the newest height at or below it. */
    fun sdkCheckpointHeight(heights: Collection<Long>, birthday: Long): Long? =
        heights.filter { it <= birthday }.maxOrNull()

    /**
     * Number of leaves in a legacy Sapling commitment tree (hex, as in `z_gettreestate`), or null
     * when the text is not exactly one tree. Same parser as `VerusBirthday.saplingTreeSize` (iOS) and
     * `scripts/verus-checkpoints.py`.
     */
    fun saplingTreeSize(hex: String): Long? {
        if (hex.isEmpty() || hex.length % 2 != 0) return null
        val bytes = ByteArray(hex.length / 2)
        for (i in bytes.indices) {
            val high = Character.digit(hex[2 * i], 16)
            val low = Character.digit(hex[2 * i + 1], 16)
            if (high < 0 || low < 0) return null
            bytes[i] = ((high shl 4) or low).toByte()
        }

        var position = 0
        // null: does not parse; false: no node; true: a node of 32 bytes.
        fun readOptionalNode(): Boolean? {
            if (position >= bytes.size) return null
            val flag = bytes[position].toInt() and 0xff
            position += 1
            return when (flag) {
                0 -> false
                1 -> {
                    if (position + 32 > bytes.size) return null
                    position += 32
                    true
                }
                else -> null
            }
        }

        val hasLeft = readOptionalNode() ?: return null
        val hasRight = readOptionalNode() ?: return null
        // A right leaf without a left leaf is not a valid tree.
        if (hasRight && !hasLeft) return null
        if (position >= bytes.size) return null
        val parentCount = bytes[position].toInt() and 0xff
        position += 1
        // CompactSize values of 0xfd and above are never used for a depth-32 tree.
        if (parentCount > 31) return null

        var size = (if (hasLeft) 1L else 0L) + (if (hasRight) 1L else 0L)
        for (level in 0 until parentCount) {
            val hasParent = readOptionalNode() ?: return null
            if (hasParent) size += 1L shl (level + 1)
        }
        return if (position == bytes.size) size else null
    }

    /** A bundled checkpoint passes when its network, height and tree are right for its file. */
    fun isValidCheckpoint(
        network: String?,
        height: Long?,
        tree: String?,
        expectedChain: String,
        fileHeight: Long,
    ): Boolean =
        network == expectedChain &&
            height == fileHeight &&
            tree != null &&
            saplingTreeSize(tree) != null

    data class NewWalletBirthday(val height: Long, val source: String)

    /**
     * The birthday for a wallet whose seed the app has just made: the server tip minus [REORG_MARGIN],
     * else the newest valid bundled Verus checkpoint, else the Sapling activation. Never the device clock.
     */
    fun newWalletBirthday(
        serverTip: Long?,
        newestValidBundled: Long?,
        saplingActivation: Long,
    ): NewWalletBirthday {
        if (serverTip != null) {
            val height = serverTip - REORG_MARGIN
            if (height > saplingActivation) return NewWalletBirthday(height, "server")
        }
        if (newestValidBundled != null && newestValidBundled >= saplingActivation) {
            return NewWalletBirthday(newestValidBundled, "bundle")
        }
        return NewWalletBirthday(saplingActivation, "sapling")
    }

    /**
     * Rule e: the wallet database must never start later than the birthday JS passes. The SDK creates
     * the account at the tree state of height C and gives it the birthday C + 1, with C <= birthday.
     * So a database birthday above `birthday + 1` was made for a later birthday (for example a profile
     * name used again for an older seed) and must be removed. Unknown (null): keep, as before.
     */
    fun shouldRemoveWalletDb(databaseBirthday: Long?, birthday: Long): Boolean =
        databaseBirthday != null && databaseBirthday > birthday + 1

    /** Same rule as the SDK's `validateAlias`: only such an alias reaches a file name. */
    fun isSafeAlias(alias: String): Boolean =
        alias.length in 1..99 && alias.all { it.isLetterOrDigit() || it == '_' || it == '-' }

    // File names of one wallet, as `DatabaseCoordinator.newDatabaseFilePointer` builds them for a
    // custom alias: "<alias>_<networkName>_<name>" (no second "_" when the alias ends with one).
    private fun filePrefix(alias: String, sdkNetworkName: String): String =
        (if (alias.endsWith('_')) alias else "${alias}_") + sdkNetworkName + "_"

    /** The wallet database in `<noBackupFilesDir>/co.electricoin.zcash/`. */
    fun dataDbFileName(alias: String, sdkNetworkName: String): String =
        filePrefix(alias, sdkNetworkName) + "data.sqlite3"

    /** The legacy wallet database in the app's database folder (moved by the SDK when found). */
    fun legacyDataDbFileName(alias: String, sdkNetworkName: String): String =
        filePrefix(alias, sdkNetworkName) + "Data.db"

    /** The block cache folder in `<noBackupFilesDir>/co.electricoin.zcash/`. */
    fun blockCacheDirName(alias: String, sdkNetworkName: String): String =
        filePrefix(alias, sdkNetworkName) + "fs_cache"
}
