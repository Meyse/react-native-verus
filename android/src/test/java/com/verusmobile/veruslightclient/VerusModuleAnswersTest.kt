package com.verusmobile.veruslightclient

import android.content.Context
import android.os.SystemClock
import cash.z.ecc.android.sdk.SdkSynchronizer
import cash.z.ecc.android.sdk.block.processor.CompactBlockProcessor
import cash.z.ecc.android.sdk.model.BlockHeight
import cash.z.ecc.android.sdk.model.ZcashNetwork
import com.facebook.react.bridge.BridgeReactContext
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import org.junit.AfterClass
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.lang.reflect.Proxy
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The answers of the real module ([VerusLightClient]) to rescan and stopAndDeleteWallet: exactly one per
 * call, and no file removed after a rejection. The wallet is a real SdkSynchronizer and processor with a
 * stand-in backend; the android classes of src/test/java/android stand in for the device.
 */
class VerusModuleAnswersTest {
    private data class Answer(val kind: String, val value: Any?, val message: String)

    private class Answers {
        private val queue = LinkedBlockingQueue<Answer>()

        val promise: Promise = Proxy.newProxyInstance(
            Promise::class.java.classLoader, arrayOf(Promise::class.java)
        ) { _, method, args ->
            queue.add(Answer(method.name, args?.firstOrNull(), args?.joinToString() ?: ""))
            null
        } as Promise

        fun next(seconds: Long): Answer? = queue.poll(seconds, TimeUnit.SECONDS)

        /** The only answer of the call: one within [seconds], and no second one. */
        fun only(seconds: Long = 5): Answer {
            val answer = next(seconds) ?: throw AssertionError("no answer within $seconds s")
            assertNull("a second answer", queue.poll(200, TimeUnit.MILLISECONDS))
            return answer
        }

        fun noneWithin(millis: Long) = assertNull(queue.poll(millis, TimeUnit.MILLISECONDS))
    }

    /** The app folders of the wallet files, in a temporary folder. Allocated without its constructor. */
    private class FakeContext : BridgeReactContext(null) {
        override fun getApplicationContext(): Context = this
        override fun getNoBackupFilesDir(): File = File(root, "no_backup")
        override fun getDatabasePath(name: String): File = File(File(root, "databases"), name)
    }

    /** An open wallet; [scans] counts its rewinds (the first thing a rewind asks the backend). */
    private class Wallet(alias: String) {
        val scans = AtomicInteger()
        val processor: CompactBlockProcessor
        val synchronizer: SdkSynchronizer

        init {
            val backendType = Class.forName("cash.z.ecc.android.sdk.internal.TypesafeBackend")
            val backend = Proxy.newProxyInstance(backendType.classLoader, arrayOf(backendType)) { _, method, _ ->
                when (method.name) {
                    "getNetwork" -> network
                    "getMaxScannedHeight" -> {
                        scans.incrementAndGet()
                        null // nothing scanned yet: the rewind has nothing to do and returns
                    }
                    else -> throw UnsupportedOperationException(method.name)
                }
            }
            processor = CompactBlockProcessor::class.java.declaredConstructors
                .first { it.parameterCount == 4 && !it.isSynthetic }
                .let { constructor ->
                    constructor.isAccessible = true
                    val arguments = constructor.parameterTypes.map { type ->
                        when {
                            type == BlockHeight::class.java -> network.saplingActivationHeight
                            type == backendType -> backend
                            type.isInterface -> Proxy.newProxyInstance(type.classLoader, arrayOf(type)) { _, method, _ ->
                                throw UnsupportedOperationException(method.name)
                            }
                            else -> allocate(type)
                        }
                    }
                    constructor.newInstance(*arguments.toTypedArray()) as CompactBlockProcessor
                }
            val key = Class.forName("cash.z.ecc.android.sdk.SynchronizerKey").declaredConstructors
                .first { it.parameterCount == 2 }
                .apply { isAccessible = true }
                .newInstance(network, alias)
            synchronizer = SdkSynchronizer::class.java.declaredConstructors
                .first { it.parameterCount == 5 }
                .apply { isAccessible = true }
                .newInstance(key, null, null, processor, backend) as SdkSynchronizer
            synchronizer.coroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        }

        /** The mutex the processor holds during a scan. */
        val processingMutex: Mutex
            get() = CompactBlockProcessor::class.java.getDeclaredField("processingMutex")
                .apply { isAccessible = true }.get(processor) as Mutex
    }

    companion object {
        private val network = ZcashNetwork.Testnet
        private val root: File = File.createTempFile("verus-module", "").apply { delete(); mkdirs() }

        // One for all tests: the SDK keeps the first application context.
        private val context by lazy { allocate(FakeContext::class.java) as ReactApplicationContext }

        private fun allocate(type: Class<*>): Any {
            val unsafe = Class.forName("sun.misc.Unsafe").getDeclaredField("theUnsafe")
                .apply { isAccessible = true }.get(null)
            return unsafe.javaClass.getMethod("allocateInstance", Class::class.java).invoke(unsafe, type)!!
        }

        private fun lockOf(alias: String): Mutex =
            Class.forName("com.verusmobile.veruslightclient.VerusLightClientModuleKt")
                .getDeclaredMethod("walletLock", String::class.java)
                .apply { isAccessible = true }.invoke(null, alias) as Mutex

        @JvmStatic
        @AfterClass
        fun removeFiles() {
            root.deleteRecursively()
        }
    }

    private lateinit var module: VerusLightClient

    @Before
    fun setUp() {
        module = VerusLightClient(context)
        SystemClock.firstReader = null
    }

    private fun open(alias: String): Wallet = Wallet(alias).also {
        @Suppress("UNCHECKED_CAST")
        val map = VerusLightClient::class.java.getDeclaredField("synchronizerMap")
            .apply { isAccessible = true }.get(module) as MutableMap<String, SdkSynchronizer>
        map[alias] = it.synchronizer
    }

    private fun databaseOf(alias: String): File = File(
        File(root, "no_backup/co.electricoin.zcash"),
        VerusBirthdayRules.dataDbFileName(alias, network.networkName)
    ).apply { parentFile!!.mkdirs(); writeText("wallet") }

    // rescan

    @Test
    fun rescanOfAMissingWalletRejects() {
        val answers = Answers()
        module.rescan("rescanMissing", answers.promise)
        assertEquals("reject", answers.only().kind)
    }

    @Test
    fun rescanOfAClosedWalletRejects() {
        // A stop that timed out keeps its wallet entry, with a cancelled scope.
        val wallet = open("rescanClosed")
        wallet.synchronizer.coroutineScope.cancel()
        val answers = Answers()
        module.rescan("rescanClosed", answers.promise)
        assertEquals("reject", answers.only().kind)
        assertEquals("nothing rewound", 0, wallet.scans.get())
    }

    @Test
    fun rescanRunsInTheWalletLock() = runBlocking<Unit> {
        val wallet = open("rescanLock")
        val answers = Answers()
        val lock = lockOf("rescanLock")
        lock.lock()
        module.rescan("rescanLock", answers.promise)
        answers.noneWithin(300)
        assertEquals("rewound while another operation held the wallet", 0, wallet.scans.get())
        lock.unlock()
        val answer = answers.only()
        assertEquals("resolve", answer.kind)
        assertNull(answer.value)
        assertEquals(1, wallet.scans.get())
    }

    @Test
    fun rescanDuringALongScanRejectsAndAStopStillEnds() = runBlocking<Unit> {
        // The SDK's rewind waits for the running scan (minutes on a first sync). Without a limit the rescan
        // would hold the wallet lock for that time and no stop or delete could run.
        val wallet = open("rescanBusy")
        wallet.processingMutex.lock()
        val rescan = Answers()
        val stop = Answers()
        module.rescan("rescanBusy", rescan.promise)
        rescan.noneWithin(300)
        module.stop("rescanBusy", stop.promise)
        assertEquals("reject", rescan.only(15).kind)
        assertEquals("resolve", stop.only().kind)
        wallet.processingMutex.unlock()
        assertEquals("rewound after the rejection", 0, wallet.scans.get())
    }

    // stopAndDeleteWallet

    @Test
    fun deleteAtTheStartLimitRemovesTheWallet() = runBlocking<Unit> {
        open("deleteInTime")
        val database = databaseOf("deleteInTime")
        val answers = Answers()
        val lock = lockOf("deleteInTime")
        lock.lock()
        module.stopAndDeleteWallet("deleteInTime", answers.promise)
        SystemClock.now += 11_000
        lock.unlock()
        val answer = answers.only()
        assertEquals(answer.message, "resolve", answer.kind)
        assertEquals(true, answer.value)
        assertFalse(database.exists())
        assertSame("the time is taken before the launch", Thread.currentThread(), SystemClock.firstReader)
    }

    @Test
    fun deleteAfterTheStartLimitRemovesNothing() = runBlocking<Unit> {
        open("deleteLate")
        val database = databaseOf("deleteLate")
        val late = Answers()
        val lock = lockOf("deleteLate")
        lock.lock()
        module.stopAndDeleteWallet("deleteLate", late.promise)
        SystemClock.now += 11_001
        lock.unlock()
        assertEquals("reject", late.only().kind)
        assertTrue("removed after the caller gave up", database.exists())

        // The wallet entry stays, so a new delete works.
        val again = Answers()
        module.stopAndDeleteWallet("deleteLate", again.promise)
        val answer = again.only()
        assertEquals(answer.message, "resolve", answer.kind)
        assertFalse(database.exists())
    }
}
