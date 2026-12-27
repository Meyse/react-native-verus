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
 * that tree state, so the scan starts at that height + 1, never above H. The module passes the SDK the
 * start S it has chosen ([chooseStart]), so `loadNearest` picks exactly the file of S.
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

    /** What lightwalletd said, for a new wallet's birthday (R4). */
    data class ServerTip(
        val chainName: String,
        val saplingActivation: Long,
        val infoHeight: Long,
        val tip: Long,
    )

    /** Most blocks the two tip answers of one server may differ (asked a few seconds apart). */
    const val TIP_AGREEMENT = 10L

    /** VRSC and VRSCTEST get a recent birthday and a recent start, by the same rules; no other chain does. */
    fun allowsRecentStart(chain: String?): Boolean = chain == "VRSC" || chain == "VRSCTEST"

    /**
     * The asset with the heights of one network that the checkpoint script has checked with the
     * first-block rule.
     */
    fun verifiedAsset(sdkNetworkName: String): String =
        "verus/${sdkNetworkName.lowercase(Locale.ROOT)}-first-block-verified.json"

    /**
     * The birthday for a wallet whose seed the app has just made. Never the device clock.
     * - Any chain but VRSC and VRSCTEST: the Sapling activation.
     * - Server answered: tip minus [REORG_MARGIN] when the server is on [chain] with the same Sapling
     *   activation and its two tip answers agree; a tip at or below the activation, or any
     *   contradiction, gives the activation.
     * - No answer ([server] null): the newest verified bundled checkpoint, never above [knownTip]
     *   when one is known; else the activation.
     */
    fun newWalletBirthday(
        chain: String?,
        saplingActivation: Long,
        server: ServerTip?,
        newestVerifiedBundled: Long?,
        knownTip: Long? = null,
    ): NewWalletBirthday {
        val activation = NewWalletBirthday(saplingActivation, "sapling")
        if (!allowsRecentStart(chain)) return activation
        if (server != null) {
            if (server.chainName != chain || server.saplingActivation != saplingActivation) return activation
            if (server.tip < server.infoHeight - TIP_AGREEMENT || server.tip > server.infoHeight + TIP_AGREEMENT) {
                return activation
            }
            val height = server.tip - REORG_MARGIN
            return if (height > saplingActivation) NewWalletBirthday(height, "server") else activation
        }
        if (newestVerifiedBundled != null &&
            newestVerifiedBundled > saplingActivation &&
            (knownTip == null || newestVerifiedBundled <= knownTip)
        ) {
            return NewWalletBirthday(newestVerifiedBundled, "bundle")
        }
        return activation
    }

    /**
     * The birthday the module uses for [chain]: JS's birthday, never below the Sapling activation
     * (an existing or imported wallet gets the activation from JS); the activation for an unknown chain.
     */
    fun effectiveBirthday(chain: String?, jsBirthday: Long, saplingActivation: Long): Long =
        if (!allowsRecentStart(chain) || jsBirthday < saplingActivation) saplingActivation else jsBirthday

    /**
     * R2, the first-block rule. The Rust scanner of a wallet that starts at checkpoint S takes the
     * first note position from block S + 1: its Sapling tree size minus its Sapling outputs. A start
     * at S is allowed only when that block carries the tree size (above zero) and that difference
     * equals the leaves of the checkpoint tree at S.
     */
    fun firstBlockPasses(checkpointLeaves: Long, blockTreeSize: Long?, blockSaplingOutputs: Long): Boolean =
        blockTreeSize != null && blockTreeSize > 0 && blockTreeSize - blockSaplingOutputs == checkpointLeaves

    /**
     * The Sapling tree size in the `chainMetadata` (field 8, its field 1) of a serialized
     * `CompactBlock`, or null when the block does not carry it or does not parse. A small
     * protobuf reader: the SDK keeps the protobuf runtime off the module's compile classpath.
     */
    fun compactBlockSaplingTreeSize(bytes: ByteArray): Long? {
        var position = 0
        fun readVarint(end: Int): Long? {
            var result = 0L
            var shift = 0
            while (position < end && shift < 64) {
                val b = bytes[position].toInt() and 0xff
                position += 1
                result = result or ((b and 0x7f).toLong() shl shift)
                if (b and 0x80 == 0) return result
                shift += 7
            }
            return null
        }
        // Skips one field of wire type [wireType]; false when it does not parse.
        fun skip(wireType: Int, end: Int): Boolean {
            when (wireType) {
                0 -> return readVarint(end) != null
                1 -> position += 8
                2 -> {
                    val length = readVarint(end) ?: return false
                    if (length < 0 || length > end - position) return false
                    position += length.toInt()
                }
                5 -> position += 4
                else -> return false
            }
            return position <= end
        }

        var treeSize: Long? = null
        val end = bytes.size
        while (position < end) {
            val key = readVarint(end) ?: return null
            val field = (key ushr 3).toInt()
            val wireType = (key and 7).toInt()
            if (field == 8 && wireType == 2) {
                val length = readVarint(end) ?: return null
                if (length < 0 || length > end - position) return null
                val metadataEnd = position + length.toInt()
                var size: Long? = null
                while (position < metadataEnd) {
                    val innerKey = readVarint(metadataEnd) ?: return null
                    if ((innerKey ushr 3).toInt() == 1 && (innerKey and 7).toInt() == 0) {
                        size = readVarint(metadataEnd) ?: return null
                    } else if (!skip((innerKey and 7).toInt(), metadataEnd)) {
                        return null
                    }
                }
                if (position != metadataEnd) return null
                // proto3: a missing field 1 means 0, which the rule treats as not carried.
                treeSize = size ?: 0L
            } else if (!skip(wireType, end)) {
                return null
            }
        }
        return treeSize
    }

    /** The server's answer about block S + 1 for checkpoint S. */
    enum class Probe { PASS, FAIL, UNREACHABLE }

    data class Start(val height: Long, val source: String)

    /** How many bundled checkpoints a new wallet tries with the server before the activation. */
    const val START_TRIES = 2

    /**
     * R2. The start of a new wallet account (the SDK loads exactly the checkpoint file at this height).
     * [candidates]: valid bundled checkpoints at or below the birthday, above the activation, newest
     * first. [verified]: heights the checkpoint script has checked with the first-block rule.
     * The newest candidate that the server passes, then the next one; when the server cannot be
     * reached, the newest verified candidate not failed by the server; else the Sapling activation.
     */
    suspend fun chooseStart(
        chain: String?,
        birthday: Long,
        saplingActivation: Long,
        candidates: List<Long>,
        verified: Set<Long>,
        probe: suspend (Long) -> Probe,
    ): Start {
        val activation = Start(saplingActivation, "sapling")
        if (!allowsRecentStart(chain) || birthday <= saplingActivation) return activation
        val usable = candidates.filter { it in (saplingActivation + 1)..birthday }.sortedDescending()
        val failed = mutableSetOf<Long>()
        for (height in usable.take(START_TRIES)) {
            when (probe(height)) {
                Probe.PASS -> return Start(height, "server-checked")
                Probe.FAIL -> failed.add(height)
                Probe.UNREACHABLE -> {
                    val offline = usable.firstOrNull { it !in failed && it in verified }
                    return if (offline != null) Start(offline, "bundle-verified") else activation
                }
            }
        }
        return activation
    }

    /** What the guard found on disk for the wallet database (R1, R3). */
    sealed class DbState {
        object Absent : DbState()
        data class Unreadable(val reason: String) : DbState()
        /**
         * [hasUfvkColumn] false: a schema older than the SDK's UFVK migration (about 2022; `extfvk`
         * only), whose owner cannot be checked. [hasBirthdayColumn] false: a schema older than the
         * `birthday_height` column, whose birthday cannot be read.
         */
        data class Present(
            val accountCount: Long,
            val firstAccountUfvk: String?,
            val birthday: Long?,
            val hasUfvkColumn: Boolean = true,
            val hasBirthdayColumn: Boolean = true,
        ) : DbState()
    }

    sealed class DbDecision {
        /** No database: the SDK creates one. */
        object CreateNew : DbDecision()
        /** The database belongs to this key and does not start too late. */
        object Keep : DbDecision()
        /** Remove it with the SDK's erase (database and block cache), then create a new one. */
        data class Erase(val reason: String) : DbDecision()
        /** Stop `initialize` with an error; never open this database. */
        data class Fail(val reason: String) : DbDecision()
    }

    /** Highest block height the SDK accepts (`BlockHeight` is a UInt32 in the Rust backend). */
    const val MAX_HEIGHT = 0xFFFF_FFFFL

    /**
     * R1, R3, rule e. A wallet database is opened only when it is proven to belong to the key JS
     * passes: its first account's viewing key (UFVK, network-encoded, so the network is part of it)
     * equals the UFVK the SDK derives from that seed or spending key; and when its birthday is at
     * most [birthday] + 1 (the SDK gives an account the checkpoint height + 1, checkpoint <= birthday).
     * A database with no account (an empty file, or a creation that was interrupted) holds nothing
     * to keep. A database that cannot be opened or read, whose birthday column holds an invalid value
     * in any account ([DbState.Present.birthday] null, not positive or above [MAX_HEIGHT]; checked before
     * the owner), whose first account's viewing key is NULL or not text, or differs and does not decode
     * with the SDK ([decodes] false or throwing; called only for a different key), fails: only a
     * decodable, different key or a too-late valid birthday erases.
     *
     * Old schemas: a database without the UFVK column (older than about 2022) cannot be checked for
     * its owner, so it is kept and opened as before this guard (the SDK migrates it); the birthday
     * rule still removes it when its birthday starts too late. A database without the birthday
     * column keeps the owner check and skips the birthday rule.
     */
    suspend fun walletDbDecision(
        state: DbState,
        expectedUfvk: String?,
        birthday: Long,
        decodes: suspend (String) -> Boolean,
    ): DbDecision {
        if (state is DbState.Absent) return DbDecision.CreateNew
        if (state is DbState.Unreadable) return DbDecision.Fail("wallet database not readable: ${state.reason}")
        state as DbState.Present
        if (state.accountCount == 0L) return DbDecision.Erase("no account")
        if (state.hasBirthdayColumn && (state.birthday == null || state.birthday !in 1..MAX_HEIGHT)) {
            return DbDecision.Fail("wallet database has an account without a valid birthday")
        }
        val tooLate = state.hasBirthdayColumn && shouldRemoveWalletDb(state.birthday, birthday)
        if (state.hasUfvkColumn) {
            val stored = state.firstAccountUfvk
                // NULL or not text: no evidence of another owner, so nothing is erased.
                ?: return DbDecision.Fail("wallet database viewing key not readable")
            if (expectedUfvk.isNullOrEmpty()) return DbDecision.Fail("no viewing key to check the wallet database with")
            if (stored != expectedUfvk) {
                // A different value that the SDK cannot decode is damage, not another owner.
                val decoded = try { decodes(stored) } catch (t: Throwable) { false }
                return if (decoded) DbDecision.Erase("belongs to another key")
                else DbDecision.Fail("wallet database viewing key not decodable")
            }
        }
        return if (tooLate) DbDecision.Erase("birthday ${state.birthday} is later than $birthday") else DbDecision.Keep
    }

    /**
     * Rule e: the wallet database must never start later than the birthday JS passes. The SDK creates
     * the account at the tree state of height C and gives it the birthday C + 1, with C <= birthday.
     * So a database birthday above `birthday + 1` was made for a later birthday (for example a profile
     * name used again for an older seed) and must be removed.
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
