package com.verusmobile.veruslightclient

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.launch
import kotlinx.coroutines.newSingleThreadContext
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Defect D1: a stop that lands while the SDK's onScanComplete waits in the UTXO retry delay never ended.
 *
 * [FakeSynchronizer] copies what SdkSynchronizer (SDK 2.1.2) does there: closeFlow launches the shutdown
 * job in the synchronizer scope (Dispatchers.Main); its completion handler cancels that scope, sets the
 * status to STOPPED and emits. The status collector of onReady is inside onScanComplete -> refreshUtxos ->
 * retryUpToAndThrow's delay(500); refreshUtxos and getWalletSummary catch the cancellation, so the
 * collector's onEach still writes SYNCED, after STOPPED. When the bridge's IO thread looks at the status
 * after that write, a wait for STOPPED never ends.
 */
@OptIn(ExperimentalCoroutinesApi::class, kotlinx.coroutines.DelicateCoroutinesApi::class)
class VerusStopJoinTest {
    private enum class Status { SYNCED, STOPPED }

    private val main = newSingleThreadContext("fake-main")

    @After
    fun tearDown() = main.close()

    private inner class FakeSynchronizer(lateWriteAfterStop: Boolean) {
        val coroutineScope = CoroutineScope(SupervisorJob() + main)
        val status = MutableStateFlow(Status.SYNCED)
        private val lateWriteDone = CompletableDeferred<Unit>()

        init {
            if (lateWriteAfterStop) {
                // onEach { Synced -> onScanComplete(); SYNCED } with onScanComplete in the UTXO retry delay.
                coroutineScope.launch {
                    @Suppress("TooGenericExceptionCaught")
                    try {
                        delay(500_000) // retryUpToAndThrow's delay; cancelled by close
                    } catch (e: Throwable) {
                        // refreshUtxos: "Warning: Fetching UTXOs is repeatedly failing!" (cancellation swallowed)
                    }
                    status.value = Status.SYNCED // _status.value = synchronizerStatus
                    lateWriteDone.complete(Unit)
                }
            } else {
                lateWriteDone.complete(Unit)
            }
        }

        /** SdkSynchronizer.closeFlow().firstOrNull(), with the bridge's thread resuming after the late write. */
        suspend fun closeFlowFirst() {
            callbackFlow {
                val shutdownJob = coroutineScope.launch { /* processor.stop() */ }
                shutdownJob.invokeOnCompletion {
                    coroutineScope.cancel()
                    status.value = Status.STOPPED
                    trySend(Unit)
                }
                awaitClose { }
            }.firstOrNull()
            lateWriteDone.await() // the losing interleaving of D1 (main thread wrote SYNCED first)
        }
    }

    private suspend fun closeAndJoin(wallet: FakeSynchronizer, timeoutMs: Long = 10_000L): Boolean =
        VerusStopRules.closeAndJoin(
            close = { wallet.closeFlowFirst() },
            status = wallet.status,
            stopped = Status.STOPPED,
            processing = wallet.coroutineScope.coroutineContext[Job],
            timeoutMs = timeoutMs,
        )

    @Test
    fun stopEndsWhenStatusIsWrittenAfterStopped() = runBlocking<Unit> {
        val wallet = FakeSynchronizer(lateWriteAfterStop = true)
        val stopped = withTimeout(5_000L) { closeAndJoin(wallet) }
        assertTrue(stopped)
        assertTrue(wallet.coroutineScope.coroutineContext[Job]!!.isCompleted)
    }

    @Test
    fun plainStopEnds() = runBlocking<Unit> {
        val wallet = FakeSynchronizer(lateWriteAfterStop = false)
        assertTrue(withTimeout(5_000L) { closeAndJoin(wallet) })
    }

    @Test
    fun stopOfProcessingThatDoesNotEndReturnsFalseInTime() = runBlocking<Unit> {
        val wallet = FakeSynchronizer(lateWriteAfterStop = false)
        // A child that ignores cancellation keeps the scope's job from completing (rule: STOP_ERROR, entry kept).
        val stuck = CompletableDeferred<Unit>()
        wallet.coroutineScope.launch {
            try {
                awaitCancellation()
            } finally {
                withContext(NonCancellable) { stuck.await() }
            }
        }
        assertFalse(withTimeout(5_000L) { closeAndJoin(wallet, timeoutMs = 200L) })
        stuck.complete(Unit)
    }

    @Test
    fun closeThatNeverReturnsReturnsFalseInTime() = runBlocking<Unit> {
        val wallet = FakeSynchronizer(lateWriteAfterStop = false)
        val result = withTimeout(5_000L) {
            VerusStopRules.closeAndJoin(
                close = { awaitCancellation() },
                status = wallet.status,
                stopped = Status.STOPPED,
                processing = wallet.coroutineScope.coroutineContext[Job],
                timeoutMs = 200L,
            )
        }
        assertFalse(result)
    }
}
