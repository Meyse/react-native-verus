package com.verusmobile.veruslightclient

import com.verusmobile.veruslightclient.VerusStopRules.StopAction
import org.junit.Assert.assertEquals
import org.junit.Test

// Review finding F01: a stop of an alias that native conclusively does not hold must succeed.
class VerusStopRulesTest {
    @Test
    fun absentAliasWithoutDrainingJobResolves() {
        // After a failed erase (files remain, wallet forgotten) or an init that failed before registration.
        assertEquals(StopAction.NOTHING_OPEN, VerusStopRules.stopAction(entryPresent = false, retainedJobDraining = false))
    }

    @Test
    fun drainingRetainedJobStillJoins() {
        assertEquals(StopAction.CLOSE_AND_JOIN, VerusStopRules.stopAction(entryPresent = false, retainedJobDraining = true))
        assertEquals(StopAction.CLOSE_AND_JOIN, VerusStopRules.stopAction(entryPresent = true, retainedJobDraining = true))
    }

    @Test
    fun openWalletTakesNormalStop() {
        assertEquals(StopAction.CLOSE_AND_JOIN, VerusStopRules.stopAction(entryPresent = true, retainedJobDraining = false))
    }

    @Test
    fun secondStopAfterSuccessfulStopResolves() {
        // F04: the first stop closes the wallet and removes its entry; the second finds nothing open.
        assertEquals(StopAction.CLOSE_AND_JOIN, VerusStopRules.stopAction(entryPresent = true, retainedJobDraining = false))
        assertEquals(StopAction.NOTHING_OPEN, VerusStopRules.stopAction(entryPresent = false, retainedJobDraining = false))
    }
}
