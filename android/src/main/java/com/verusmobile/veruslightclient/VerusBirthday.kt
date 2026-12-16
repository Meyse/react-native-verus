package com.verusmobile.veruslightclient

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.util.Log
import cash.z.ecc.android.sdk.Synchronizer
import cash.z.ecc.android.sdk.model.ZcashNetwork
import org.json.JSONObject
import java.io.File

/**
 * Valu: birthday, checkpoint and wallet-database rules for Verus dlight wallets (VRSC and VRSCTEST)
 * on Android. The pure rules are in [VerusBirthdayRules].
 *
 * Fund safety:
 * - The SDK starts a new account from the newest bundled checkpoint at or below the birthday
 *   (`CheckpointTool.loadNearest`), in the folder of the Verus network (`vrsc` or `vrsctest`). The
 *   Zcash folders (`mainnet`, `testnet`) are never listed for a Verus network.
 * - A wallet database with a later birthday than the one JS passes is removed before the SDK opens it.
 */
internal object VerusBirthday {
    private const val TAG = "ReactNative"

    // `Files.NO_BACKUP_SUBDIRECTORY` of the SDK (its spelling).
    private const val SDK_NO_BACKUP_SUBDIRECTORY = "co.electricoin.zcash"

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

    /** Loads one bundled checkpoint and checks its network name, height and tree. */
    fun isValidBundledCheckpoint(context: Context, network: ZcashNetwork, height: Long): Boolean {
        val chain = VerusBirthdayRules.chainName(network.networkName) ?: return false
        return try {
            val path = "${VerusBirthdayRules.checkpointDirectory(network.networkName)}/$height.json"
            val text = context.assets.open(path).bufferedReader().use { it.readText() }
            val json = JSONObject(text)
            VerusBirthdayRules.isValidCheckpoint(
                network = json.optString("network", ""),
                height = json.opt("height")?.toString()?.toLongOrNull(),
                tree = json.optString("tree", ""),
                expectedChain = chain,
                fileHeight = height,
            )
        } catch (t: Throwable) {
            false
        }
    }

    /** The newest bundled checkpoint height that passes its checks, or null. */
    fun newestValidBundledHeight(context: Context, network: ZcashNetwork): Long? {
        val activation = network.saplingActivationHeight.value
        for (height in bundledHeights(context, network).asReversed()) {
            if (height < activation) break
            if (isValidBundledCheckpoint(context, network, height)) return height
            Log.w(TAG, "VerusBirthday: bundled checkpoint $height failed its check, trying an older one")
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

    /** The lowest account birthday in the wallet database, or null when it has none or cannot be read. */
    private fun accountBirthday(dataDb: File): Long? =
        try {
            SQLiteDatabase.openDatabase(dataDb.path, null, SQLiteDatabase.OPEN_READONLY).use { db ->
                db.rawQuery("SELECT MIN(birthday_height) FROM accounts", null).use { cursor ->
                    if (cursor.moveToFirst() && !cursor.isNull(0)) cursor.getLong(0) else null
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "VerusBirthday: cannot read the birthday of ${dataDb.name}", t)
            null
        }

    /**
     * Rule e. Call before `Synchronizer.new`. When the wallet database on disk has a later birthday
     * than [birthday], removes it and its block cache with the SDK's own `Synchronizer.erase` (the SDK's
     * real file names), so the wallet scans again from [birthday]. Throws when the database is still
     * there afterwards: opening it would start the scan too late.
     */
    suspend fun guardWalletDatabase(context: Context, network: ZcashNetwork, alias: String, birthday: Long) {
        // An unsafe alias never reaches a file name; `Synchronizer.new` rejects it after this.
        if (!VerusBirthdayRules.isSafeAlias(alias)) return

        val dataDb = dataDbFiles(context, network, alias).firstOrNull { it.exists() }
        val databaseBirthday = dataDb?.let { accountBirthday(it) }
        val start = VerusBirthdayRules.sdkCheckpointHeight(bundledHeights(context, network), birthday)
        Log.i(
            TAG,
            "VerusLightClient: birthday $birthday starts from bundled checkpoint ${start ?: "none"}, " +
                "wallet database birthday ${databaseBirthday ?: "none"}"
        )

        if (!VerusBirthdayRules.shouldRemoveWalletDb(databaseBirthday, birthday)) return

        Log.w(TAG, "VerusLightClient: wallet database birthday $databaseBirthday is later than $birthday, removing it")
        Synchronizer.erase(context.applicationContext, network, alias)
        check(dataDbFiles(context, network, alias).none { it.exists() }) {
            "The wallet database with birthday $databaseBirthday could not be removed"
        }
    }
}
