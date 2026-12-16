package com.verusmobile.veruslightclient

import android.content.Context
import android.database.Cursor
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.os.Build
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.util.Log
import cash.z.ecc.android.sdk.Synchronizer
import cash.z.ecc.android.sdk.model.Account
import cash.z.ecc.android.sdk.model.ZcashNetwork
import cash.z.ecc.android.sdk.tool.DerivationTool
import co.electriccoin.lightwallet.client.LightWalletClient
import co.electriccoin.lightwallet.client.model.BlockHeightUnsafe
import co.electriccoin.lightwallet.client.model.LightWalletEndpoint
import co.electriccoin.lightwallet.client.model.Response
import co.electriccoin.lightwallet.client.new
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import java.io.File

/**
 * Valu: birthday, checkpoint and wallet-database rules for Verus dlight wallets (VRSC and VRSCTEST)
 * on Android. The pure rules are in [VerusBirthdayRules].
 *
 * Fund safety:
 * - A wallet database is opened only when its first account's viewing key is the one of the seed or
 *   spending key JS passes (a profile name used again maps to the same file), and when it does not
 *   start later than the birthday. Else the SDK's own erase removes it and its block cache first. A
 *   database that cannot be read, or that is still there after the erase, stops `initialize`.
 * - A new VRSC account starts at a bundled checkpoint S only when block S + 1 passes the first-block
 *   rule (server, or the checkpoint script's verified list when the server cannot be reached); else at
 *   the Sapling activation. VRSCTEST always starts at the activation.
 * - The SDK lists only the Verus folder (`vrsc`, `vrsctest`), never the Zcash ones.
 */
internal object VerusBirthday {
    private const val TAG = "ReactNative"

    // `Files.NO_BACKUP_SUBDIRECTORY` of the SDK (its spelling).
    private const val SDK_NO_BACKUP_SUBDIRECTORY = "co.electricoin.zcash"

    /** Written by `scripts/android-checkpoints.py sync`: VRSC heights checked with the first-block rule. */
    private const val VERIFIED_ASSET = "verus/vrsc-first-block-verified.json"

    /** Deadline of each server request when choosing a start (info, then up to two blocks). */
    private const val START_REQUEST_MS = 4_000L

    /** Deadline of the whole tip request for a new wallet's birthday. */
    const val TIP_DEADLINE_MS = 8_000L

    private fun chain(network: ZcashNetwork): String? = VerusBirthdayRules.chainName(network.networkName)

    /** Heights of the checkpoint files the SDK can load for [network], sorted. */
    fun bundledHeights(context: Context, network: ZcashNetwork): List<Long> {
        val names =
            try {
                context.assets.list(VerusBirthdayRules.checkpointDirectory(network.networkName))
            } catch (t: Throwable) {
                Log.w(TAG, "VerusBirthday: cannot list the bundled checkpoints", t)
                null
            } ?: return emptyList()
        return names.mapNotNull { VerusBirthdayRules.heightFromFileName(it) }.sorted()
    }

    /** The leaves of a bundled checkpoint's tree, or null when its network, height or tree is wrong. */
    private fun bundledCheckpointLeaves(context: Context, network: ZcashNetwork, height: Long): Long? {
        val chain = chain(network) ?: return null
        return try {
            val path = "${VerusBirthdayRules.checkpointDirectory(network.networkName)}/$height.json"
            val text = context.assets.open(path).bufferedReader().use { it.readText() }
            val json = JSONObject(text)
            val tree = json.optString("tree", "")
            val valid = VerusBirthdayRules.isValidCheckpoint(
                network = json.optString("network", ""),
                height = json.opt("height")?.toString()?.toLongOrNull(),
                tree = tree,
                expectedChain = chain,
                fileHeight = height,
            )
            if (valid) VerusBirthdayRules.saplingTreeSize(tree) else null
        } catch (t: Throwable) {
            null
        }
    }

    /** VRSC heights the checkpoint script has verified with the first-block rule; empty for VRSCTEST. */
    private fun verifiedHeights(context: Context, network: ZcashNetwork): Set<Long> {
        if (!VerusBirthdayRules.allowsRecentStart(chain(network))) return emptySet()
        return try {
            val json = JSONObject(context.assets.open(VERIFIED_ASSET).bufferedReader().use { it.readText() })
            if (json.optString("network") != "VRSC" || json.optString("rule") != "first-block") return emptySet()
            val heights = json.getJSONArray("heights")
            (0 until heights.length()).map { heights.getLong(it) }.toSet()
        } catch (t: Throwable) {
            Log.w(TAG, "VerusBirthday: no verified checkpoint list", t)
            emptySet()
        }
    }

    /** The newest valid bundled checkpoint that the script verified, or null (always null for VRSCTEST). */
    fun newestVerifiedBundledHeight(context: Context, network: ZcashNetwork): Long? {
        val verified = verifiedHeights(context, network)
        val activation = network.saplingActivationHeight.value
        for (height in bundledHeights(context, network).asReversed()) {
            if (height <= activation) break
            if (height !in verified) continue
            if (bundledCheckpointLeaves(context, network, height) != null) return height
        }
        return null
    }

    /** The wallet database files the SDK may open for this wallet: the current one, then the legacy one. */
    private fun dataDbFiles(context: Context, network: ZcashNetwork, alias: String): List<File> {
        val files = mutableListOf(
            File(
                File(context.noBackupFilesDir, SDK_NO_BACKUP_SUBDIRECTORY),
                VerusBirthdayRules.dataDbFileName(alias, network.networkName)
            )
        )
        context.getDatabasePath("unused.db").parentFile?.let { databaseDir ->
            files.add(File(databaseDir, VerusBirthdayRules.legacyDataDbFileName(alias, network.networkName)))
        }
        return files
    }

    /**
     * R3: no file, a file that cannot be read, or what the guard needs from it.
     *
     * The file is opened writable and never created (SQLite rolls back a hot journal left by a process death
     * before the first read; a read-only open cannot), with a corruption handler that deletes nothing (Android's
     * default one deletes the database and its companions). No locale table is added, and the journal mode is set
     * to the SQLite default the SDK uses, so Android's compatibility WAL never switches the file to WAL.
     */
    private fun readWalletDb(candidates: List<File>): VerusBirthdayRules.DbState {
        val (dataDb, size) = try {
            candidates.firstNotNullOfOrNull { file -> sizeIfExists(file)?.let { file to it } }
        } catch (e: ErrnoException) {
            return VerusBirthdayRules.DbState.Unreadable("stat: ${e.message}")
        } ?: return VerusBirthdayRules.DbState.Absent
        // An empty file is what SQLite makes before the first table; it holds no account.
        if (size == 0L) return VerusBirthdayRules.DbState.Present(0, null, null)
        return try {
            openWalletDbForProbe(dataDb).use { db ->
                val hasAccounts = db.rawQuery(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'accounts'", null
                ).use { it.moveToFirst() && it.getLong(0) > 0 }
                if (!hasAccounts) return VerusBirthdayRules.DbState.Present(0, null, null)
                // Old schemas lack `ufvk` (before about 2022) or `birthday_height`: read what exists.
                val columns = mutableSetOf<String>()
                db.rawQuery("PRAGMA table_info(accounts)", null).use {
                    val nameIndex = it.getColumnIndexOrThrow("name")
                    while (it.moveToNext()) columns.add(it.getString(nameIndex))
                }
                val hasUfvk = "ufvk" in columns
                val hasBirthday = "birthday_height" in columns
                val count = db.rawQuery("SELECT COUNT(*) FROM accounts", null).use {
                    if (it.moveToFirst()) it.getLong(0) else 0L
                }
                // Account zero: the first row (`id` now, `account` in old schemas; both alias rowid). A NULL or
                // non-text key reads as null: the guard then fails and erases nothing.
                val ufvk = if (!hasUfvk) null else db.rawQuery("SELECT ufvk FROM accounts ORDER BY rowid LIMIT 1", null).use {
                    if (it.moveToFirst() && it.getType(0) == Cursor.FIELD_TYPE_STRING) it.getString(0) else null
                }
                // A NULL, non-integer, non-positive or above-UInt32 birthday in any account reads as null (invalid).
                val birthday = if (!hasBirthday) null else db.rawQuery(
                    "SELECT MIN(birthday_height), SUM(typeof(birthday_height) <> 'integer' OR " +
                        "birthday_height <= 0 OR birthday_height > ${VerusBirthdayRules.MAX_HEIGHT}) FROM accounts",
                    null
                ).use {
                    if (it.moveToFirst() && !it.isNull(0) && it.getLong(1) == 0L) it.getLong(0) else null
                }
                VerusBirthdayRules.DbState.Present(count, ufvk, birthday, hasUfvk, hasBirthday)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "VerusBirthday: cannot read ${dataDb.name}", t)
            VerusBirthdayRules.DbState.Unreadable(t.javaClass.simpleName + ": " + t.message)
        }
    }

    /** The size of [file], or null when it does not exist (ENOENT); any other stat error throws. */
    private fun sizeIfExists(file: File): Long? =
        try {
            Os.stat(file.path).st_size
        } catch (e: ErrnoException) {
            if (e.errno == OsConstants.ENOENT) null else throw e
        }

    /** A corruption handler that only logs: the guard never deletes a wallet database it could not read. */
    private val keepOnCorruption = DatabaseErrorHandler { db ->
        Log.e(TAG, "VerusBirthday: wallet database reported corrupt, kept: ${db.path}")
    }

    private fun openWalletDbForProbe(dataDb: File): SQLiteDatabase {
        // Writable, never created; no `android_metadata` table.
        val flags = SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.NO_LOCALIZED_COLLATORS
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            // An explicit journal mode turns Android 9+'s compatibility WAL off for this connection.
            SQLiteDatabase.openDatabase(
                dataDb,
                SQLiteDatabase.OpenParams.Builder()
                    .setOpenFlags(flags)
                    .setErrorHandler(keepOnCorruption)
                    .setJournalMode("DELETE")
                    .build()
            )
        } else {
            SQLiteDatabase.openDatabase(dataDb.path, null, flags, keepOnCorruption)
        }
    }

    /**
     * The UFVK the SDK stores for this wallet's first account: `createAccount` derives the key with
     * `UnifiedSpendingKey::from_seed(params, transparentKey, extsk, seed, account 0)` and stores
     * `ufvk.encode(params)`; `DerivationTool` runs the same derivation and encoding.
     */
    private suspend fun expectedUfvk(
        network: ZcashNetwork,
        transparentKey: ByteArray,
        extendedSecretKey: ByteArray,
        seed: ByteArray,
    ): String {
        val tool = DerivationTool.getInstance()
        val usk = tool.deriveUnifiedSpendingKey(transparentKey, extendedSecretKey, seed, network, Account.DEFAULT)
        return tool.deriveUnifiedFullViewingKey(usk, network).encoding
    }

    /**
     * R1, R3, rule e. Call before `Synchronizer.new`. [GuardResult.createsAccount] is true when the SDK
     * will create a new account (no database, or the guard removed it), false when it opens the kept
     * database; then [GuardResult.keptDatabaseBirthday] is its account birthday when it can be read.
     * Throws when the database cannot be read or removed: `initialize` then fails and opens nothing.
     */
    suspend fun guardWalletDatabase(
        context: Context,
        network: ZcashNetwork,
        alias: String,
        birthday: Long,
        transparentKey: ByteArray,
        extendedSecretKey: ByteArray,
        seed: ByteArray,
    ): GuardResult {
        // An unsafe alias never reaches a file name; `Synchronizer.new` rejects it after this.
        if (!VerusBirthdayRules.isSafeAlias(alias)) return GuardResult(true, null)

        val state = readWalletDb(dataDbFiles(context, network, alias))
        val expected =
            if (state is VerusBirthdayRules.DbState.Present && state.accountCount > 0 && state.hasUfvkColumn) {
                expectedUfvk(network, transparentKey, extendedSecretKey, seed)
            } else {
                null
            }
        // The SDK's own decoder (`UnifiedFullViewingKey::decode`), only for a stored key that differs.
        val decision = VerusBirthdayRules.walletDbDecision(state, expected, birthday) { stored ->
            DerivationTool.getInstance().deriveUnifiedAddress(stored, network).isNotEmpty()
        }
        val databaseBirthday = (state as? VerusBirthdayRules.DbState.Present)?.birthday
        Log.i(
            TAG,
            "VerusLightClient: birthday $birthday, wallet database " +
                (if (state is VerusBirthdayRules.DbState.Absent) "none" else "birthday ${databaseBirthday ?: "none"}") +
                ((state as? VerusBirthdayRules.DbState.Present)?.takeIf { !it.hasUfvkColumn }
                    ?.let { " (old schema without a viewing key: owner not checked)" } ?: "") +
                ", decision ${decision.javaClass.simpleName}" +
                ((decision as? VerusBirthdayRules.DbDecision.Erase)?.let { ": ${it.reason}" } ?: "")
        )

        return when (decision) {
            is VerusBirthdayRules.DbDecision.CreateNew -> GuardResult(true, null)
            is VerusBirthdayRules.DbDecision.Keep -> GuardResult(false, databaseBirthday)
            is VerusBirthdayRules.DbDecision.Fail -> throw IllegalStateException(decision.reason)
            is VerusBirthdayRules.DbDecision.Erase -> {
                Log.w(TAG, "VerusLightClient: removing the wallet database (${decision.reason})")
                // Throws while a synchronizer of this wallet is open; then nothing is opened either.
                Synchronizer.erase(context.applicationContext, network, alias)
                check(dataDbFiles(context, network, alias).none { sizeIfExists(it) != null }) {
                    "The wallet database could not be removed (${decision.reason})"
                }
                GuardResult(true, null)
            }
        }
    }

    data class GuardResult(val createsAccount: Boolean, val keptDatabaseBirthday: Long?)

    /**
     * The files of this wallet that the SDK's erase removes and that still exist: the wallet database (current
     * and legacy place) with its journal, WAL and shared-memory files, and the block cache folder. Throws when a
     * file cannot be checked.
     */
    fun remainingWalletFiles(context: Context, network: ZcashNetwork, alias: String): List<File> {
        if (!VerusBirthdayRules.isSafeAlias(alias)) return emptyList()
        val files = dataDbFiles(context, network, alias).flatMap { db ->
            listOf(db, File(db.path + "-journal"), File(db.path + "-wal"), File(db.path + "-shm"))
        } + File(
            File(context.noBackupFilesDir, SDK_NO_BACKUP_SUBDIRECTORY),
            VerusBirthdayRules.blockCacheDirName(alias, network.networkName)
        )
        return files.filter { sizeIfExists(it) != null }
    }

    /**
     * R2. The height to pass to the SDK for a new account (`loadNearest` then picks exactly that file):
     * the Sapling activation for VRSCTEST; for VRSC the newest bundled checkpoint at or below
     * [birthday] whose next block passes the first-block rule on the server, then the next older one;
     * the newest verified one when the server cannot be reached; else the activation.
     */
    suspend fun chooseStart(
        context: Context,
        network: ZcashNetwork,
        birthday: Long,
        host: String,
        port: Int,
    ): VerusBirthdayRules.Start {
        val chain = chain(network)
        val activation = network.saplingActivationHeight.value
        if (!VerusBirthdayRules.allowsRecentStart(chain) || birthday <= activation) {
            return VerusBirthdayRules.Start(activation, "sapling")
        }
        val leaves = mutableMapOf<Long, Long>()
        val candidates = bundledHeights(context, network)
            .filter { it in (activation + 1)..birthday }
            .sortedDescending()
            .filter { height ->
                bundledCheckpointLeaves(context, network, height)?.let { leaves[height] = it } != null
            }
        if (candidates.isEmpty()) return VerusBirthdayRules.Start(activation, "sapling")

        var client: LightWalletClient? = null
        try {
            // null: not reached; false: another chain; true: this chain.
            val onChain: Boolean? = try {
                withTimeout(START_REQUEST_MS) {
                    val service = LightWalletClient.new(context, LightWalletEndpoint(host, port, true))
                    client = service
                    when (val info = service.getServerInfo()) {
                        is Response.Success -> info.result.chainName == chain
                        is Response.Failure -> null
                    }
                }
            } catch (t: Throwable) {
                Log.w(TAG, "VerusBirthday: no server info for the start check", t)
                null
            }
            val probe: suspend (Long) -> VerusBirthdayRules.Probe = probe@{ height ->
                val service = client
                if (onChain == null || service == null) return@probe VerusBirthdayRules.Probe.UNREACHABLE
                if (!onChain) return@probe VerusBirthdayRules.Probe.FAIL
                val next = BlockHeightUnsafe(height + 1)
                val response = try {
                    withTimeout(START_REQUEST_MS) { service.getBlockRange(next..next).firstOrNull() }
                } catch (t: Throwable) {
                    null
                }
                when (response) {
                    is Response.Success -> {
                        val block = response.result
                        val passes = block.height == height + 1 &&
                            VerusBirthdayRules.firstBlockPasses(
                                checkpointLeaves = leaves.getValue(height),
                                blockTreeSize = VerusBirthdayRules.compactBlockSaplingTreeSize(block.compactBlockBytes),
                                blockSaplingOutputs = block.saplingOutputsCount.toLong(),
                            )
                        if (passes) VerusBirthdayRules.Probe.PASS else VerusBirthdayRules.Probe.FAIL
                    }
                    else -> VerusBirthdayRules.Probe.UNREACHABLE
                }
            }
            return VerusBirthdayRules.chooseStart(
                chain = chain,
                birthday = birthday,
                saplingActivation = activation,
                candidates = candidates,
                verified = verifiedHeights(context, network),
                probe = probe,
            )
        } finally {
            try {
                client?.shutdown()
            } catch (t: Throwable) {
                // Nothing to do: the channel is not used again.
            }
        }
    }

    /**
     * R4. What lightwalletd says about its chain and tip, or null when it cannot be reached within
     * [TIP_DEADLINE_MS]. The second value is a tip of [chain] known from a partial answer (the cap of
     * a bundled fallback). A server on another chain is returned as it is, so the rule sees it.
     */
    suspend fun serverTip(
        context: Context,
        host: String,
        port: Int,
        chain: String?,
    ): Pair<VerusBirthdayRules.ServerTip?, Long?> {
        var client: LightWalletClient? = null
        var knownTip: Long? = null
        return try {
            withTimeout(TIP_DEADLINE_MS) {
                val service = LightWalletClient.new(context, LightWalletEndpoint(host, port, true))
                client = service
                val info = when (val response = service.getServerInfo()) {
                    is Response.Success -> response.result
                    is Response.Failure -> return@withTimeout Pair(null, null)
                }
                fun answer(tip: Long) = VerusBirthdayRules.ServerTip(
                    chainName = info.chainName,
                    saplingActivation = info.saplingActivationHeightUnsafe.value,
                    infoHeight = info.blockHeightUnsafe.value,
                    tip = tip,
                )
                if (info.chainName != chain) return@withTimeout Pair(answer(info.blockHeightUnsafe.value), null)
                knownTip = info.blockHeightUnsafe.value
                when (val response = service.getLatestBlockHeight()) {
                    is Response.Success -> Pair(answer(response.result.value), knownTip)
                    is Response.Failure -> Pair(null, knownTip)
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "VerusLightClient: no server tip for a new wallet birthday", t)
            Pair(null, knownTip)
        } finally {
            try {
                client?.shutdown()
            } catch (t: Throwable) {
                // Nothing to do: the channel is not used again.
            }
        }
    }
}
