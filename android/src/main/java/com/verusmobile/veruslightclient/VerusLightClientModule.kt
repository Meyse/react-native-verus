package com.verusmobile.veruslightclient

import cash.z.ecc.android.sdk.SdkSynchronizer
import cash.z.ecc.android.sdk.Synchronizer
import cash.z.ecc.android.sdk.WalletInitMode
import cash.z.ecc.android.sdk.exception.LightWalletException
import cash.z.ecc.android.sdk.block.processor.CompactBlockProcessor
import cash.z.ecc.android.sdk.ext.*
import cash.z.ecc.android.sdk.internal.*
import cash.z.ecc.android.sdk.model.*
import cash.z.ecc.android.sdk.tool.DerivationTool
import cash.z.ecc.android.sdk.type.*
import co.electriccoin.lightwallet.client.LightWalletClient
import co.electriccoin.lightwallet.client.model.LightWalletEndpoint
import co.electriccoin.lightwallet.client.model.Response
import co.electriccoin.lightwallet.client.new
import com.facebook.react.bridge.*
import com.facebook.react.modules.core.DeviceEventManagerModule.RCTDeviceEventEmitter
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Job
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.math.roundToInt
import kotlin.math.min


import android.os.SystemClock
import android.util.Log
import java.lang.Error


private val initializationJobs = ConcurrentHashMap<String, CompletableDeferred<Unit>>()

private class WalletClosedException(val alias: String) : IllegalStateException("Wallet closed or never initialized for alias: $alias")

private suspend fun awaitWalletReady(alias: String) {
    val job = initializationJobs[alias] ?: throw WalletClosedException(alias)
    job.await()
}

private val collectorScopes = ConcurrentHashMap<String, CoroutineScope>()

// Valu: one lock per wallet alias. initialize, stop and stopAndDeleteWallet take it before any cache or
// database access, so a late stop (JS gave up waiting for initialize) runs after that initialize and
// stops what it opened, and a new initialize never wipes the cache of a wallet that is still running.
private val walletLocks = ConcurrentHashMap<String, Mutex>()

private fun walletLock(alias: String): Mutex = walletLocks.computeIfAbsent(alias) { Mutex() }

/** How long stop and delete wait for the synchronizer's processing (a running scan) to end. */
private const val PROCESSING_JOIN_MS = 10_000L

/** How long a rescan waits for the running scan and its rewind, while it holds the wallet lock. */
private const val RESCAN_LIMIT_MS = 10_000L

/**
 * Time from the delete call to the start of the wipe. Verus Mobile makes the call only with at least
 * 11 s left of its own limit (DLIGHT_ERASE_MARGIN_MS); the stop takes up to [PROCESSING_JOIN_MS].
 */
private const val DELETE_START_LIMIT_MS = 11_000L

// Uncomment the OptIn below if you want to use 'byteArray.toHexString()' outside of deterministicSeedBytes function
// i.e. in logging. This function was not promoted to stable in Kotlin Standard until Kotlin 2.2. Alternatively, you can
// OptIn on a per-function basis

//@OptIn(kotlin.ExperimentalStdlibApi::class)
class VerusLightClient(private val reactContext: ReactApplicationContext) :
    ReactContextBaseJavaModule(reactContext) {
    /**
     * Scope for anything that out-lives the synchronizer, meaning anything that can be used before
     * the synchronizer starts or after it stops. Everything else falls within the scope of the
     * synchronizer and should use `synchronizer.coroutineScope` whenever a scope is needed.
     */
    private var moduleScope: CoroutineScope = CoroutineScope(Dispatchers.IO)
    private var synchronizerMap = mutableMapOf<String, SdkSynchronizer>()

    private val networks = mapOf("VRSC" to ZcashNetwork.Mainnet, "VRSCTEST" to ZcashNetwork.Testnet)

    override fun getName() = "VerusLightClient"

    // Valu: JS stores a recent birthday for a new wallet only when this is >= 1 (app `birthday.js`).
    override fun getConstants(): Map<String, Any>? =
        mapOf("recentBirthdaySupport" to VerusBirthdayRules.RECENT_BIRTHDAY_SUPPORT)

    @ReactMethod
    fun initialize(
        seed: String,
        wif: String,
        extsk: String,
        birthdayHeight: Int,
        alias: String,
        networkName: String = "VRSC",
        defaultHost: String = "lightwallet.verus.services",
        defaultPort: Int = 8120,
        newWallet: Boolean,
        promise: Promise,
    ) {
        // Return Unit, not the Job from launch: React Native's interop layer rejects the whole module
        // when a @ReactMethod returns a non-void type.
        moduleScope.launch { initializeWallet(seed, wif, extsk, birthdayHeight, alias, networkName, defaultHost, defaultPort, newWallet, promise) }
    }

    private suspend fun initializeWallet(
        seed: String,
        wif: String,
        extsk: String,
        birthdayHeight: Int,
        alias: String,
        networkName: String,
        defaultHost: String,
        defaultPort: Int,
        newWallet: Boolean,
        promise: Promise,
    ) {
        val ready = CompletableDeferred<Unit>()
        try {
            val network = networks.getOrDefault(networkName, ZcashNetwork.Mainnet)
            val endpoint = LightWalletEndpoint(defaultHost, defaultPort, true)
            var sdkBirthday = 0L
            lateinit var collectorScope: CoroutineScope

            val sync = walletLock(alias).withLock {
                // Valu: a wallet of this alias that is still open (or whose stop could not finish) keeps
                // its files: opening another one would wipe the cache it uses. Stop it first.
                synchronizerMap[alias]?.let { open ->
                    check(open.coroutineScope.coroutineContext[Job]?.isCompleted == true) {
                        "Wallet $alias is still open; stop it first"
                    }
                    forgetWallet(alias, open, null)
                }
                initializationJobs[alias]?.cancel() // cancel stale latch if any
                initializationJobs[alias] = ready

                var seedPhrase = byteArrayOf()
                var extendedSecretKey = byteArrayOf()
                var transparentKey = byteArrayOf()
                try {
                    // check presence of data, for each key import method/type
                    // pass through empty array if data is not present

                    if (!seed.isNullOrEmpty()) {
                        seedPhrase = SeedPhrase.new(seed).toByteArray()
                        require(seedPhrase.size == 32 || seedPhrase.size == 64) {
                            "Seed does not match expected size of 32 or 64 bytes! Actual size = ${seedPhrase.size}"
                        }
                    }
                    if (!extsk.isNullOrEmpty()) {
                        extendedSecretKey = SeedPhrase.new(extsk).toByteArray()
                    }
                    if (!wif.isNullOrEmpty()) {
                        val decodedWif = wif.decodeBase58WithChecksum()
                        try {
                            transparentKey = decodedWif.copyOfRange(1, decodedWif.size)
                        } finally {
                            decodedWif.fill(0)
                        }
                    }

                    val initMode = if (newWallet) WalletInitMode.NewWallet else WalletInitMode.ExistingWallet

                    // Valu: the birthday this wallet uses: the one JS passes, never below the Sapling activation.
                    val birthday = VerusBirthdayRules.effectiveBirthday(
                        VerusBirthdayRules.chainName(network.networkName),
                        birthdayHeight.toLong(),
                        network.saplingActivationHeight.value,
                    )
                    // Valu: R1, R3, rule e. The wallet database is kept only when it belongs to this seed or
                    // spending key and does not start later than the birthday; else the SDK's erase removes it.
                    // Throws (nothing is opened) when it cannot be read or removed.
                    val guard = VerusBirthday.guardWalletDatabase(
                        reactApplicationContext, network, alias, birthday, transparentKey, extendedSecretKey, seedPhrase
                    )
                    // Valu: R2. A new account starts at a checkpoint whose next block passes the first-block
                    // rule (or at the activation); the SDK loads exactly that file. A kept database gets its
                    // account birthday minus one (the checkpoint it was created at), so the processor's
                    // rewind floor and progress use the real start.
                    sdkBirthday =
                        if (guard.createsAccount) {
                            val start = VerusBirthday.chooseStart(reactApplicationContext, network, birthday, defaultHost, defaultPort)
                            Log.i("ReactNative", "VerusLightClient: birthday $birthday, new account starts at ${start.height} (${start.source})")
                            start.height
                        } else {
                            guard.keptDatabaseBirthday
                                ?.let { maxOf(it - 1, network.saplingActivationHeight.value) }
                                ?: birthday
                        }

                    val created = Synchronizer.new(
                        reactApplicationContext,
                        network,
                        alias,
                        endpoint,
                        seedPhrase,
                        BlockHeight.new(network, sdkBirthday),
                        initMode,
                        transparentKey,
                        extendedSecretKey
                    ) as SdkSynchronizer

                    synchronizerMap[alias] = created
                    collectorScopes.remove(alias)?.cancel()
                    collectorScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
                    collectorScopes[alias] = collectorScope
                    created
                } finally {
                    // zero our intermediate variables, also when anything above failed
                    seedPhrase.fill(0)
                    extendedSecretKey.fill(0)
                    transparentKey.fill(0)
                }
            }

            val syncScope = sync.coroutineScope

            syncScope.launch {
                sync.status
                    .filter {
                        it == Synchronizer.Status.DISCONNECTED ||
                        it == Synchronizer.Status.INITIALIZING ||
                        it == Synchronizer.Status.SYNCING ||
                        it == Synchronizer.Status.SYNCED
                    }
                    .first()
                if (!ready.isCompleted) ready.complete(Unit)
                Log.i("ReactNative", "Synchronizer $alias initialized and ready.")
            }

            ready.await()
            promise.resolve(true)

            val wallet = sync

            collectorScope.launch {
                combine(wallet.progress, wallet.networkHeight) { progress, networkHeight ->
                    mapOf("progress" to progress, "networkHeight" to networkHeight)
                }.collect { map ->
                    val progress = map["progress"] as PercentDecimal
                    val networkBlockHeight = (map["networkHeight"] as? BlockHeight)
                        ?: BlockHeight.new(wallet.network, sdkBirthday)

                    sendEvent("UpdateEvent") { args ->
                        args.putString("alias", alias)
                        args.putInt("scanProgress", progress.toPercentage())
                        args.putInt("networkBlockHeight", networkBlockHeight.value.toInt())
                    }
                }
            }

            collectorScope.launch {
                wallet.status.collect { status ->
                    sendEvent("StatusEvent") { args ->
                        args.putString("alias", alias)
                        args.putString("name", status.toString())
                    }
                }
            }

            collectorScope.launch {
                wallet.transactions.collect { txList ->
                    val parsedMaps = txList
                        .filter { tx -> tx.transactionState != TransactionState.Expired }
                        .map { tx ->
                            async {
                                parseTx(wallet, tx)
                            }
                        }
                        .awaitAll()
                    val nativeArray = Arguments.createArray()
                    parsedMaps.forEach { map ->
                        nativeArray.pushMap(map)
                    }

                    sendEvent("TransactionEvent") { args ->
                        args.putString("alias", alias)
                        args.putArray("transactions", nativeArray)
                    }
                }
            }

            collectorScope.launch {
                combine(wallet.transparentBalance, wallet.saplingBalances) { transparent, sapling ->
                    Balances(transparentBalance = transparent, saplingBalances = sapling)
                }.collect { balances ->
                    val tAvail = balances.transparentBalance ?: Zatoshi(0L)
                    val sAvail = balances.saplingBalances?.available ?: Zatoshi(0L)
                    val sTotal = balances.saplingBalances?.total ?: Zatoshi(0L)

                    sendEvent("BalanceEvent") { args ->
                        args.putString("alias", alias)
                        args.putString("transparentAvailableZatoshi", tAvail.value.toString())
                        args.putString("saplingAvailableZatoshi", sAvail.value.toString())
                        args.putString("saplingTotalZatoshi", sTotal.value.toString())
                    }
                }
            }

        } catch (t: Throwable) {
            Log.e("ReactNative", "Error initializing wallet $alias", t)
            if (initializationJobs.remove(alias, ready)) ready.completeExceptionally(t)
            promise.reject("INIT_ERROR", t.localizedMessage, t)
        }
    }

    /**
     * Valu: closes [wallet] and waits until its processing (a running scan included) has ended, at most
     * [PROCESSING_JOIN_MS]. Returns false when it is still running then; nothing may touch its files.
     */
    private suspend fun closeAndJoin(wallet: SdkSynchronizer): Boolean =
        VerusStopRules.closeAndJoin(
            close = { wallet.closeFlow().firstOrNull() },
            processing = wallet.coroutineScope.coroutineContext[Job],
            timeoutMs = PROCESSING_JOIN_MS,
        )

    /** Valu: removes this wallet's map entry, collectors and readiness latch (never a newer wallet's). */
    private fun forgetWallet(alias: String, wallet: SdkSynchronizer, latch: CompletableDeferred<Unit>?) {
        synchronizerMap.remove(alias, wallet)
        collectorScopes.remove(alias)?.cancel()
        if (latch != null && initializationJobs.remove(alias, latch)) {
            latch.completeExceptionally(Exception("Wallet closed"))
        }
    }

    @ReactMethod
    fun getInfo(alias: String, promise: Promise) {
        moduleScope.launch {
            try {
                if (!synchronizerMap.containsKey(alias)) {
                    promise.reject("WALLET_CLOSED", "Wallet not initialized for alias: $alias")
                    return@launch
                }
                awaitWalletReady(alias) // throws WalletClosedException if closed

                val wallet = getWallet(alias)
                val birthdayHeight = wallet.latestBirthdayHeight;
                val latestHeight: BlockHeight = wallet.latestHeight ?: BlockHeight.new(wallet.network, birthdayHeight.value)

                val map = combine(
                    wallet.processorInfo,
                    //wallet.progress,
                    //wallet.networkHeight,
                    wallet.status
                ) { processorInfo, /*progress, networkHeight,*/ status ->
                    mapOf(
                        "processorInfo" to processorInfo,
                        //"progress" to progress,
                        //"networkHeight" to (networkHeight ?: BlockHeight.new(wallet.network, birthdayHeight.value)),
                        "status" to status
                    )
                }.first()

                val processorInfo = map["processorInfo"] as CompactBlockProcessor.ProcessorInfo
                val processorNetworkHeight = processorInfo.networkBlockHeight?: BlockHeight.new(wallet.network, birthdayHeight.value)
                val processorScannedHeight = processorInfo.lastScannedHeight?: BlockHeight.new(wallet.network, birthdayHeight.value)
                //val progress = map["progress"] as PercentDecimal
                //val networkBlockHeight = map["networkHeight"] as BlockHeight
                val status = map["status"]

                //Log.d("ReactNative", "processorInfo: networkHeight(${processorNetworkHeight.value})")
                //Log.d("ReactNative", "processorInfo: overallSyncRange(${processorInfo.overallSyncRange})")
                //Log.d("ReactNative", "processorInfo: lastScannedHeight(${processorScannedHeight.value})")
                //Log.d("ReactNative", "processorInfo: firstUnenhancedHeight(${firstUnenhancedHeight.value})")
                //Log.d("ReactNative", "progress.toPercentage(): ${progress.toPercentage()}")
                //Log.d("ReactNative", "networkBlockHeight: ${networkBlockHeight.value.toInt()}")
                //Log.d("ReactNative", "latestBlockHeight: ${latestHeight.value.toInt()}")
                //Log.d("ReactNative", "wallet status: ${status.toString().lowercase()}")

                val walletBirthday = birthdayHeight.value.toLong()
                val scannedHeight = processorScannedHeight.value.toLong()
                val networkHeight = processorNetworkHeight.value.toLong()

                val progressDouble: Double =
                    if (scannedHeight <= walletBirthday || networkHeight <= walletBirthday) {
                        0.0
                    } else {
                        val ratio =
                            (scannedHeight).toDouble() /
                                    (networkHeight).toDouble()
                        val pct = (ratio * 10000.0).roundToInt() / 100.0
                        // clamp to 100.00
                        min(pct, 100.00)
                    }

                //Log.d("ReactNative", "progressDouble: ${progressDouble}")

                val resultMap = Arguments.createMap().apply {
                    putDouble("percent", progressDouble)
                    putString("longestchain", networkHeight.toString())
                    putString("status", status.toString().lowercase())
                    putString("blocks", scannedHeight.toString())
                }

                promise.resolve(resultMap)
            } catch (e: WalletClosedException) {
                 promise.reject("WALLET_CLOSED", e.message, e)
            } catch (e: Exception) {
                Log.e("ReactNative", "getInfo failed", e)
                promise.reject("GET_INFO_FAILED", e.message, e)
            }
        }
    }

    @ReactMethod
    fun getPrivateBalance(alias: String, promise: Promise) {
        moduleScope.launch {
            try {
                if (!synchronizerMap.containsKey(alias)) {
                    promise.reject("WALLET_CLOSED", "Wallet not initialized for alias: $alias")
                    return@launch
                }

                awaitWalletReady(alias)

                val wallet = getWallet(alias)

                val saplingBalances = wallet.saplingBalances.firstOrNull()
                val saplingAvailableZatoshi = saplingBalances?.available ?: Zatoshi(0L)
                val saplingTotalZatoshi = saplingBalances?.total ?: Zatoshi(0L)

                //Log.w("ReactNative", "saplingBalanceAvailable: ${saplingBalances!!.available.value}")
                //Log.w("ReactNative", "saplingBalanceAvailable(Zatoshi): ${saplingAvailableZatoshi}")
                //Log.w("ReactNative", "saplingBalanceTotal: ${saplingBalances!!.total.value}")
                //Log.w("ReactNative", "saplingBalanceTotal(Zatoshi): ${saplingTotalZatoshi}")
                //Log.w("ReactNative", "saplingBalanceChangePending: ${saplingBalances!!.changePending}")
                //Log.w("ReactNative", "saplingBalanceValuePending: ${saplingBalances!!.valuePending}")

                val map = Arguments.createMap().apply {
                    putString("confirmed", saplingAvailableZatoshi.value.toString())
                    putString("total", saplingTotalZatoshi.value.toString())
                    putString("pending", saplingTotalZatoshi.minus(saplingAvailableZatoshi).value.toString())
                }

                promise.resolve(map)

            } catch (e: WalletClosedException) {
                 promise.reject("WALLET_CLOSED", e.message, e)
            } catch (e: Exception) {
                Log.e("ReactNative", "getPrivateBalance failed", e)
                promise.reject("GET_PRIVATE_BALANCE_FAILED", e.message, e)
            }
        }
    }

    @ReactMethod
    fun getPrivateTransactions(alias: String, promise: Promise) {
        moduleScope.launch {
            try {
                if (!synchronizerMap.containsKey(alias)) {
                    promise.reject("WALLET_CLOSED", "Wallet not initialized for alias: $alias")
                    return@launch
                }

                awaitWalletReady(alias)

                val wallet = getWallet(alias)

                val txList = wallet.transactions.first()
                val nativeArray = Arguments.createArray()

                for (tx in txList) {
                    if (tx.transactionState != TransactionState.Expired) {
                        try {
                            val parsedTx = parseTx(wallet, tx)
                            nativeArray.pushMap(parsedTx)
                        } catch (t: Throwable) {
                            Log.w("ReactNative", "Could not parse TX: ${t.localizedMessage}")
                        }
                    }
                }
                val result = Arguments.createMap().apply {
                    putArray("transactions", nativeArray)
                }
                promise.resolve(result)
            } catch (e: WalletClosedException) {
                 promise.reject("WALLET_CLOSED", e.message, e)
            } catch (e: Exception) {
                Log.e("ReactNative", "getPrivateTransactions failed", e)
                promise.reject("GET_PRIVATE_TRANSACTIONS_FAILED", e.message, e)
            }
        }
    }

    @ReactMethod
    fun stop(
        alias: String,
        promise: Promise,
    ) {
        moduleScope.launch(Dispatchers.IO) {
            try {
                // Valu: after any initialize of this alias that is running (a late stop from JS stops
                // what that initialize opened). Resolves only after the wallet's processing has ended.
                val stopped = walletLock(alias).withLock {
                    // Valu (F01): no entry means nothing of this alias is open or still draining (a stop
                    // that timed out keeps its entry), e.g. after a failed erase or an init that failed
                    // before registration. That stop succeeds and changes nothing.
                    val entry = synchronizerMap[alias]
                    val draining = entry?.coroutineScope?.coroutineContext?.get(Job)?.isCompleted == false
                    if (VerusStopRules.stopAction(entry != null, draining) == VerusStopRules.StopAction.NOTHING_OPEN) {
                        return@withLock false
                    }
                    val wallet = getWallet(alias)
                    val latch = initializationJobs[alias]
                    collectorScopes.remove(alias)?.cancel()

                    check(closeAndJoin(wallet)) {
                        "Synchronizer $alias still processing after ${PROCESSING_JOIN_MS / 1000} s; not stopped"
                    }
                    forgetWallet(alias, wallet, latch)
                    true
                }

                Log.i("ReactNative", if (stopped) "Synchronizer $alias stopped and cleaned up." else "Synchronizer $alias not open; nothing to stop.")
                promise.resolve("STOPPED")
            } catch (t: Throwable) {
                Log.e("ReactNative", "Error stopping synchronizer $alias", t)
                promise.reject("STOP_ERROR", t.localizedMessage, t)
            }
        }
    }
    
    //TODO: consider adding boolean argument to conditionally include rawTxData
    private suspend fun parseTx(
        wallet: SdkSynchronizer,
        tx: TransactionOverview,
    ): WritableMap {
        val map = Arguments.createMap()
        try {
            map.putString("amount", tx.netValue.value.toString())

            tx.feePaid?.let {
                map.putString("fee", it.value.toString())
            }

            map.putInt("height", tx.minedHeight?.value?.toInt() ?: 0)

            map.putString(
                "status",
                if (tx.transactionState == TransactionState.Confirmed) "confirmed" else "pending"
            )

            map.putInt("time", tx.blockTimeEpochSeconds?.toInt() ?: 0)
            map.putString("txid", tx.rawId.byteArray.toHexReversed())

            /*tx.raw?.let {
                map.putString("raw", it.byteArray.toHex())
            }*/

            //TODO: investigate why the above was causing partial data return...
            // commenting it out solved the issue where (amount, txid, statu, time, height) was being returned for only one transfer
            // latter tx only had category, empty memos, and rawTxData

            if (tx.isSentTransaction) {
                map.putString("category", "sent")
                try {
                    val recipient = wallet.getRecipients(tx).firstOrNull()
                    if (recipient is TransactionRecipient.Address) {
                        map.putString("address", recipient.addressValue)
                    }
                } catch (t: Throwable) {
                    Log.w("ReactNative", "Could not get recipient: ${t.localizedMessage}")
                }
            } else {
                map.putString("category", "received")
                map.putString("address", wallet.getSaplingAddress(Account(0)))
                //TODO: this needs changed if we have additional account indices at some point
            }

            if (tx.memoCount > 0) {
                try {
                    val memos = wallet.getMemos(tx).take(tx.memoCount).toList()
                    map.putArray("memos", Arguments.fromList(memos))
                } catch (t: Throwable) {
                    Log.w("ReactNative", "Could not get memos: ${t.localizedMessage}")
                    map.putArray("memos", Arguments.createArray())
                }
            } else {
                map.putArray("memos", Arguments.createArray())
            }

        } catch (e: Exception) {
            Log.w("ReactNative", "Exception while parsing tx: ${e.localizedMessage}")
        }

        return map
    }

    @ReactMethod
    fun rescan(
        alias: String,
        promise: Promise,
    ) {
        // Valu: in the module scope and the wallet lock, so every call gets one answer (a closed wallet
        // too) and no stop, delete or initialize of this alias runs during the rewind.
        moduleScope.launch {
            promise.wrap {
                walletLock(alias).withLock {
                    val wallet = getWallet(alias)
                    check(wallet.coroutineScope.isActive) { "Wallet $alias is closed" }
                    // The SDK's rewind waits for the running scan, on a first sync for many minutes. Without
                    // this limit a stop or delete would wait for the lock that long.
                    withTimeoutOrNull(RESCAN_LIMIT_MS) {
                        wallet.rewindToNearestHeight(wallet.latestBirthdayHeight)
                        true
                    } ?: throw IllegalStateException(
                        "Wallet $alias still scanning after ${RESCAN_LIMIT_MS / 1000} s; not rescanned"
                    )
                }
                return@wrap null
            }
        }
    }

    @ReactMethod
    fun deriveViewingKey(
        extsk: String,
        seed: String,
        network: String = "VRSC",
        promise: Promise,
    ) {
        moduleScope.launch {
            promise.wrap {
                var seedPhrase = byteArrayOf()
                var extendedSecretKey = byteArrayOf()
                if (!seed.isNullOrEmpty()) {
                    seedPhrase = SeedPhrase.new(seed).toByteArray()
                }
                if (!extsk.isNullOrEmpty()) {
                    extendedSecretKey = SeedPhrase.new(extsk).toByteArray()
                }
                val spendingKey =
                    DerivationTool.getInstance().deriveUnifiedSpendingKey(
                        byteArrayOf(),
                        extendedSecretKey,
                        seedPhrase,
                        networks.getOrDefault(network, ZcashNetwork.Mainnet),
                        Account.DEFAULT,
                    )

                // zero our intermediate variables
                seedPhrase.fill(0)
                extendedSecretKey.fill(0)

                val keys =
                    DerivationTool.getInstance().deriveUnifiedFullViewingKey(
                        spendingKey,
                        networks.getOrDefault(network, ZcashNetwork.Mainnet),
                    )
                return@wrap keys.encoding
            }
        }
    }


    @OptIn(kotlin.ExperimentalStdlibApi::class)
    @ReactMethod
    fun deriveSaplingSpendingKey(
        seed: String,
        network: String,
        promise: Promise,
    ) {
        moduleScope.launch {
            promise.wrap {
                val key =
                    DerivationTool.getInstance().deriveSaplingSpendingKey(
                        SeedPhrase.new(seed).toByteArray(),
                        networks.getOrDefault(network, ZcashNetwork.Mainnet),
                        Account.DEFAULT,
                    )

                val result = Arguments.createMap().apply {
                    putInt("account", key.account.value)
                    putString("extsk", key.copyBytes().toHexString())
                }
                return@wrap result
            }
        }
    }

    //
    // Properties
    //

    @ReactMethod
    fun getLatestNetworkHeight(
        alias: String,
        promise: Promise,
    ) {
        promise.wrap {
            val wallet = getWallet(alias)
            return@wrap wallet.latestHeight
        }
    }

    @ReactMethod
    fun getBirthdayHeight(
        host: String,
        port: Int,
        promise: Promise,
    ) {
        moduleScope.launch {
            promise.wrap {
                val endpoint = LightWalletEndpoint(host, port, true)
                val lightwalletService = LightWalletClient.new(reactApplicationContext, endpoint)
                return@wrap when (val response = lightwalletService.getLatestBlockHeight()) {
                    is Response.Success -> {
                        response.result.value.toInt()
                    }

                    is Response.Failure -> {
                        throw LightWalletException.DownloadBlockException(
                            response.code,
                            response.description,
                            response.toThrowable(),
                        )
                    }
                }
            }
        }
    }

    /**
     * Valu: the birthday for a wallet whose seed the app has just made (`createWallet.js`). Never the
     * device clock. VRSC and VRSCTEST: the server tip minus a reorg margin when the server is on that
     * chain and its answers agree; when it cannot be reached, the newest verified bundled checkpoint
     * (never above a known tip); else the Sapling activation. Resolves `{height, source}`.
     */
    @ReactMethod
    fun getNewWalletBirthday(
        host: String,
        port: Int,
        networkName: String,
        promise: Promise,
    ) {
        moduleScope.launch {
            try {
                val network = networks[networkName]
                    ?: throw IllegalArgumentException("No recent birthday for network $networkName")
                val chain = VerusBirthdayRules.chainName(network.networkName)
                val activation = network.saplingActivationHeight.value
                val (server, knownTip) =
                    if (VerusBirthdayRules.allowsRecentStart(chain)) {
                        VerusBirthday.serverTip(reactApplicationContext, host, port, chain)
                    } else {
                        Pair(null, null)
                    }
                val result = VerusBirthdayRules.newWalletBirthday(
                    chain = chain,
                    saplingActivation = activation,
                    server = server,
                    newestVerifiedBundled =
                        if (server == null) VerusBirthday.newestVerifiedBundledHeight(reactApplicationContext, network) else null,
                    knownTip = knownTip,
                )
                Log.i(
                    "ReactNative",
                    "VerusLightClient: new wallet birthday ${result.height} from ${result.source} " +
                        "(server ${server?.chainName ?: "none"}, tip ${server?.tip ?: knownTip ?: "none"})"
                )
                val map = Arguments.createMap()
                map.putInt("height", result.height.toInt())
                map.putString("source", result.source)
                promise.resolve(map)
            } catch (t: Throwable) {
                Log.e("ReactNative", "Error choosing a new wallet birthday", t)
                promise.reject("BIRTHDAY_ERROR", t.localizedMessage, t)
            }
        }
    }

    @ReactMethod
    fun proposeTransfer(
        alias: String,
        zatoshi: String,
        toAddress: String,
        memo: String = "",
        promise: Promise,
    ) {
        val wallet = getWallet(alias)
        wallet.coroutineScope.launch {
            try {
                val proposal =
                    wallet.proposeTransfer(
                        Account.DEFAULT,
                        toAddress,
                        Zatoshi(zatoshi.toLong()),
                        memo,
                    )
                val map = Arguments.createMap()
                map.putInt("transactionCount", proposal.transactionCount())
                map.putString("totalFee", proposal.totalFeeRequired().value.toString())
                promise.resolve(map)
            } catch (t: Throwable) {
                promise.reject("Err", t)
            }
        }
    }

    @ReactMethod
    fun sendToAddress(
        alias: String,
        zatoshi: String,
        toAddress: String,
        memo: String = "",
        extsk: String,
        seed: String,
        promise: Promise,
    ) {
        val wallet = getWallet(alias)
        wallet.coroutineScope.launch {
            try {
                var extendedSecretKey = byteArrayOf()
                var seedPhrase = byteArrayOf()
                var transparentKey = byteArrayOf()

                if (!seed.isNullOrEmpty()) {
                    seedPhrase = SeedPhrase.new(seed).toByteArray()
                }
                if (!extsk.isNullOrEmpty()) {
                    extendedSecretKey = SeedPhrase.new(extsk).toByteArray()
                }
                /*if (!wif.isNullOrEmpty()) {
                    val decodedWif = wif.decodeBase58WithChecksum()
                    transparentKey = decodedWif.copyOfRange(1, decodedWif.size)
                }*/

                val usk = DerivationTool.getInstance().deriveUnifiedSpendingKey(transparentKey, extendedSecretKey, seedPhrase, wallet.network, Account(0))

                // zero our intermediate variables
                seedPhrase.fill(0)
                extendedSecretKey.fill(0)
                transparentKey.fill(0)

                val internalId =
                    wallet.sendToAddress(
                        usk,
                        Zatoshi(zatoshi.toLong()),
                        toAddress,
                        memo,
                    )
                val tx = wallet.coroutineScope.async { wallet.transactions.first().first() }.await()
                val map = Arguments.createMap()
                map.putString("txid", tx.rawId.byteArray.toHexReversed())
                if (tx.raw != null) map.putString("raw", tx.raw?.byteArray?.toHex())
                promise.resolve(map)
            } catch (t: Throwable) {
                promise.reject("Err", t)
            }
        }
    }

    @ReactMethod
    fun shieldFunds(
        alias: String,
        seed: String,
        wif: String,
        memo: String,
        threshold: String,
        promise: Promise,
    ) {
        val wallet = getWallet(alias)
        wallet.coroutineScope.launch {
            try {
                val transparentKey: ByteArray
                val extsk = byteArrayOf()
                if (!wif.isNullOrEmpty()) {
                    val decodedWif = wif.decodeBase58WithChecksum()
                    transparentKey = decodedWif.copyOfRange(1, decodedWif.size)
                } else {
                    transparentKey = byteArrayOf()
                }
                val seedPhrase = SeedPhrase.new(seed)
                val usk = DerivationTool.getInstance().deriveUnifiedSpendingKey(transparentKey, extsk, seedPhrase.toByteArray(), wallet.network, Account.DEFAULT)
                val internalId =
                    wallet.shieldFunds(
                        usk,
                        memo,
                    )

                //TODO: if we use this function eventually, we should zeroize our intermediate variables here too

                val tx = wallet.coroutineScope.async { wallet.transactions.first().first() }.await()
                val parsedTx = parseTx(wallet, tx)

                // Hack: Memos aren't ready to be queried right after broadcast
                val memos = Arguments.createArray()
                memos.pushString(memo)
                parsedTx.putArray("memos", memos)
                promise.resolve(parsedTx)
            } catch (t: Throwable) {
                promise.reject("Err", t)
            }
        }
    }

    @ReactMethod
    fun stopAndDeleteWallet(
        alias: String,
        promise: Promise
    ) {
        // Valu: taken before the launch, so the wait for a thread and for the wallet lock counts.
        val calledMs = SystemClock.elapsedRealtime()
        moduleScope.launch {
            try {
                walletLock(alias).withLock {
                    val wallet = getWallet(alias)
                    val latch = initializationJobs[alias]
                    collectorScopes.remove(alias)?.cancel()
                    // Valu: nothing is removed while the wallet's processing still runs.
                    check(closeAndJoin(wallet)) {
                        "Synchronizer $alias still processing after ${PROCESSING_JOIN_MS / 1000} s; nothing deleted"
                    }
                    // Valu: later the caller may have given up, so nothing is removed. The wallet is closed
                    // but keeps its entry: a new delete, a stop or an initialize works.
                    val waitedMs = SystemClock.elapsedRealtime() - calledMs
                    check(waitedMs <= DELETE_START_LIMIT_MS) {
                        "Wallet $alias was busy for $waitedMs ms; nothing deleted"
                    }
                    try {
                        // Valu: erase the files of this wallet's own network (before: always VRSC, so a
                        // VRSCTEST wallet database stayed on disk). Resolves only when they are all gone.
                        val erased = Synchronizer.erase(reactApplicationContext, wallet.network, alias)
                        val remaining = VerusBirthday.remainingWalletFiles(reactApplicationContext, wallet.network, alias)
                        check(erased && remaining.isEmpty()) {
                            "Wallet $alias not completely deleted (erase reported $erased, " +
                                "remaining: ${remaining.joinToString { it.name }})"
                        }
                    } finally {
                        forgetWallet(alias, wallet, latch)
                    }
                }
                promise.resolve(true)
            } catch (e: Throwable) {
                Log.e("ReactNative", "Error deleting wallet $alias", e)
                promise.reject("CLEAR_ERROR", "Failed to clear Rust backend: ${e.localizedMessage}", e)
            }
        }
    }

    //
    // AddressTool
    //

    @OptIn(kotlin.ExperimentalStdlibApi::class)
    @ReactMethod
    fun bech32Decode(
        bech32Key: String,
        promise: Promise,
    ) {
        moduleScope.launch {
            try {
                val keyBytes = decodeSaplingSpendKey(bech32Key)
                val result = keyBytes.toHexString()
                promise.resolve(result)
            } catch (e: Exception) {
                promise.reject("DECODE_ERROR","Failed to decode bech32 spendkey", e)
            }
        }
    }

    //
    // AddressTool
    //

    @OptIn(kotlin.ExperimentalStdlibApi::class)
    @ReactMethod
    fun deterministicSeedBytes(
        seed: String,
        promise: Promise,
    ) {
        moduleScope.launch {
            try {
                val keyBytes = SeedPhrase.new(seed).toByteArray()
                val result = keyBytes.toHexString()
                promise.resolve(result)
            } catch (e: Exception) {
                promise.reject("SEED_ERROR","Failed to convert mnemonicSeed to bytes", e)
            }
        }
    }

    //
    // AddressTool
    // State-based, fetches Unified address from synchronizer instance
    //

    @ReactMethod
    fun getUnifiedAddress(
        alias: String,
        promise: Promise,
    ) {
        val wallet = getWallet(alias)
        wallet.coroutineScope.launch {
            promise.wrap {
                val unifiedAddress = wallet.getUnifiedAddress(Account(0))
                val saplingAddress = wallet.getSaplingAddress(Account(0))
                val transparentAddress = wallet.getTransparentAddress(Account(0))

                val map = Arguments.createMap()
                map.putString("unifiedAddress", unifiedAddress)
                map.putString("saplingAddress", saplingAddress)
                map.putString("transparentAddress", transparentAddress)
                return@wrap map
            }
        }
    }

    //
    // AddressTool
    // State-based, fetches Unified address from synchronizer instance
    //

    @ReactMethod
    fun getSaplingAddress(
        alias: String,
        promise: Promise,
    ) {
        val wallet = getWallet(alias)
        wallet.coroutineScope.launch {
            promise.wrap {
                val saplingAddress = wallet.getSaplingAddress(Account(0))

                return@wrap saplingAddress
            }
        }
    }

    //
    // AddressTool
    // Stateless, derives Address from viewing key
    //

    @ReactMethod
    fun deriveShieldedAddress(
        extsk: String,
        seed: String,
        network: String = "VRSC",
        promise: Promise,
    ) {
        moduleScope.launch {
            promise.wrap {
                var seedPhrase = byteArrayOf()
                var extendedSecretKey = byteArrayOf()
                if (!seed.isNullOrEmpty()){
                    seedPhrase = SeedPhrase.new(seed).toByteArray()
                }
                if (!extsk.isNullOrEmpty()){
                    extendedSecretKey = SeedPhrase.new(extsk).toByteArray()
                }
                val spendingKey =
                    DerivationTool.getInstance().deriveUnifiedSpendingKey(
                        byteArrayOf(),
                        extendedSecretKey,
                        seedPhrase,
                        networks.getOrDefault(network, ZcashNetwork.Mainnet),
                        Account.DEFAULT,
                    )

                // zero our intermediate variables
                seedPhrase.fill(0)
                extendedSecretKey.fill(0)

                val viewingKey =
                    DerivationTool.getInstance().deriveUnifiedFullViewingKey(
                        spendingKey,
                        networks.getOrDefault(network, ZcashNetwork.Mainnet),
                    )
                val shieldedAddress =
                    DerivationTool.getInstance().deriveShieldedAddress(
                        viewingKey.encoding,
                        networks.getOrDefault(network, ZcashNetwork.Mainnet)
                    )
                //Log.w("ReactNative", "spendingKey = " + spendingKey.copyBytes().toHexString())
                //Log.w("ReactNative", "viewingKey: " + viewingKey.encoding);
                //Log.w("ReactNative", "shieldedAddress: " + shieldedAddress);
                return@wrap shieldedAddress
            }
        }
    }

    //
    // AddressTool
    //

    @ReactMethod
    fun zGetEncryptionAddress(
        seed: String?,         // The seed from JS will be a hex string
        spendingKey: String?,  // also hex only supported for now, we decode Bech32 prior to calling
        fromId: String?,
        toId: String?,
        hdIndex: Int,
        encryptionIndex: Int,
        returnSecret: Boolean,
        promise: Promise
    ) {
        moduleScope.launch {
            try {
                // We handle all secret values' byte conversion using SeedPhrase.new()
                val seedBytes = seed?.let{ SeedPhrase.new(seed).toByteArray() }
                val spendingKeyBytes = spendingKey?.let{ SeedPhrase.new(spendingKey).toByteArray() }

                // use Hex.decode for non-secret values
                val fromIdBytes = fromId?.let{ Hex.decode(it) }
                val toIdBytes = toId?.let{ Hex.decode(it) }

                val channelKeys = DerivationTool.getInstance().getVerusEncryptionAddress(
                    seed = seedBytes,
                    spendingKey = spendingKeyBytes,
                    fromId = fromIdBytes,
                    toId = toIdBytes,
                    hdIndex = hdIndex,
                    encryptionIndex = encryptionIndex,
                    returnSecret = returnSecret
                )
                // We must convert the result to a WritableMap for JavaScript
                promise.resolve(channelKeys.toWritableMap())
            } catch (e: Throwable) {
                promise.reject("GET_ENCRYPTION_ADDRESS_FAILED", e.message ?: "Failed to get encryption address", e)
            }
        }
    }

    @ReactMethod
    fun encryptVerusData(
        address: String,
        dataToEncrypt: String,
        returnSsk: Boolean,
        promise: Promise
    ) {
        moduleScope.launch {
            try {
                val payload = DerivationTool.getInstance().encryptVerusData(decodeSaplingAddress(address), Hex.decode(dataToEncrypt), returnSsk)
                promise.resolve(payload.toWritableMap())
            } catch (e: Throwable) {
                promise.reject("ENCRYPT_DATA_FAILED", e.message ?: "Failed to encrypt message", e)
            }
        }
    }

    @ReactMethod
    fun decryptVerusData(
        ivkHex: String?,
        epkHex: String?,
        dataToDecrypt: String,
        sskHex: String?,
        promise: Promise
    ) {
        moduleScope.launch {
            val ivkBytes = ivkHex?.let{ Hex.decode(ivkHex) }
            val epkBytes = epkHex?.let{ Hex.decode(epkHex) }
            val sskBytes = sskHex?.let{ Hex.decode(sskHex) }

            try {
                val decryptedData = DerivationTool.getInstance().decryptVerusData(ivkBytes, epkBytes, Hex.decode(dataToDecrypt), sskBytes)
                promise.resolve(Hex.encode(decryptedData.copyDecryptedDataBytes()))
            } catch (e: Throwable) {
                promise.reject("DECRYPT_DATA_FAILED", e.message ?: "Failed to decrypt data", e)
            }
        }
    }

    //
    // AddressTool
    //

    @ReactMethod
    fun isValidAddress(
        address: String,
        network: String,
        promise: Promise,
    ) {
        moduleScope.launch {
            promise.wrap {
                val isValid = DerivationTool.getInstance().isValidShieldedAddress(
                    address,
                    networks.getOrDefault(network, ZcashNetwork.Mainnet),
                )
                return@wrap isValid
            }
        }
    }

    //
    // Utilities
    //

    /**
     * Retrieve wallet object from synchronizer map
     */
    private fun getWallet(alias: String): SdkSynchronizer {
        return synchronizerMap[alias] ?: throw Exception("Wallet not found")
    }

    /**
     * Wrap the given block of logic in a promise, rejecting for any error.
     */
    private inline fun <T> Promise.wrap(block: () -> T) {
        try {
            resolve(block())
        } catch (t: Throwable) {
            reject("Err", t)
        }
    }

    private fun sendEvent(
        eventName: String,
        putArgs: (WritableMap) -> Unit,
    ) {
        val args = Arguments.createMap()
        putArgs(args)
        reactApplicationContext
            .getJSModule(RCTDeviceEventEmitter::class.java)
            .emit(eventName, args)
    }

    private fun ByteArray.toHexReversed(): String {
        val sb = StringBuilder(size * 2)
        var i = size - 1
        while (i >= 0)
            sb.append(String.format("%02x", this[i--]))
        return sb.toString()
    }

    data class Balances(
        val transparentBalance: Zatoshi?,
        val saplingBalances: WalletBalance?,
        /*val orchardBalances: WalletBalance?,*/
    )

    private fun decodeSaplingSpendKey(bech32Key: String): ByteArray {
        val (hrp, data, encoding) = Bech32.decode(bech32Key)

        require(hrp == "secret-extended-key-main"/* || hrp == "secret-extended-key-test"*/) {
            throw Exception("Invalid HRP: $hrp")
        }

        val bytes = Bech32.five2eight(data, offset = 0)

        require(bytes.size == 169) {
            throw Exception("Unexpected decoded key length: ${bytes.size} bytes")
        }

       return bytes
    }

    private fun encodeSaplingSpendingKey(data: ByteArray): String {
        val hrp = "secret-extended-key-main"

        require(data.size == 169) {
            throw Exception("Unexpected key byte length: ${data.size} bytes, expected 169")
        }

       val spendingKey = Bech32.encodeBytes(hrp, data, Bech32.Encoding.Bech32)
       return spendingKey
    }

    private fun encodeSaplingExtendedFvk(data: ByteArray): String {
        val hrp = "zxviews"

        require(data.size == 169) {
            throw Exception("Unexpected key byte length: ${data.size} bytes, expected 169")
        }

       val dfvk = Bech32.encodeBytes(hrp, data, Bech32.Encoding.Bech32)
       return dfvk
    }

    private fun decodeSaplingAddress(bech32Address: String): ByteArray {
        val (hrp, data, encoding) = Bech32.decode(bech32Address)
        require(hrp == "zs"/* || hrp == "secret-extended-key-test"*/) {
            throw Exception("Invalid HRP: $hrp")
        }
        val bytes = Bech32.five2eight(data, offset = 0)
        require(bytes.size == 43) {
            throw Exception("Unexpected decoded key length: ${bytes.size} bytes")
        }
        return bytes
    }

    private fun encodeSaplingAddress(data: ByteArray): String {
        val hrp = "zs"

        require(data.size == 43) {
            throw Exception("Unexpected key byte length: ${data.size} bytes, expected 169")
        }

        val address = Bech32.encodeBytes(hrp, data, Bech32.Encoding.Bech32)
        return address
    }



    /**
    * Converts a ChannelKeys data class into a WritableMap for React Native.
    */
    private fun ChannelKeys.toWritableMap(): WritableMap {
        val map = Arguments.createMap()
        map.putString("address", this.copyAddress())
        map.putString("extfvk", encodeSaplingExtendedFvk(this.copyExtendedFullViewingKeyBytes()))
        map.putString("ivk", Hex.encode(this.copyInternalViewingKeyBytes()))
        this.copySpendingKeyBytes()?.let { map.putString("spendingKey", encodeSaplingSpendingKey(it)) }
        return map
    }

    /**
    * Converts an EncryptedPayload data class into a WritableMap for React Native.
    */
    private fun EncryptedPayload.toWritableMap(): WritableMap {
        val map = Arguments.createMap()
        map.putString("ephemeralPublicKey", Hex.encode(this.copyEphemeralPublicKeyBytes()))
        map.putString("encryptedData", Hex.encode(this.copyEncryptedDataBytes()))
        this.copySymmetricKeyBytes()?.let { map.putString("symmetricKey", Hex.encode(it)) }
        return map
    }

    private object Hex {
        fun decode(hex: String): ByteArray {
            check(hex.length % 2 == 0) { "Must have an even length" }
            return hex.chunked(2)
                .map { it.toInt(16).toByte() }
                .toByteArray()
        }
        fun encode(bytes: ByteArray): String {
            return bytes.joinToString(separator = "") { byte ->
                "%02x".format(byte)
            }
        }
    }
}
