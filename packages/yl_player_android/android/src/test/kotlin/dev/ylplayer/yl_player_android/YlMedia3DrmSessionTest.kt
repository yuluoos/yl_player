package dev.ylplayer.yl_player_android

import android.os.Looper
import androidx.media3.common.*
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.drm.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.mockito.Mockito.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlMedia3DrmSessionTest {
    private class Driver : YlDrmCryptoDriver {
        lateinit var event: (YlDrmSystemEvent) -> Unit
        var closes = 0
        var installs = 0
        override var isRenewal = false
        var throwOnClose = false
        val initializations = mutableListOf<ByteArray?>()
        override fun open(callback: (YlDrmSystemEvent) -> Unit) { event = callback }
        override fun cryptoConfig() = FrameworkCryptoConfig(C.WIDEVINE_UUID, byteArrayOf(4, 2), false)
        override fun challenge(initData: ByteArray?, mime: String): ByteArray {
            initializations += initData?.copyOf()
            return byteArrayOf(8)
        }
        override fun install(response: ByteArray) { installs++ }
        override fun close() { closes++; if (throwOnClose) throw IllegalStateException("private-close-data") }
    }
    private class Fixture(scope: TestScope) {
        lateinit var playing: DrmSession
        lateinit var playingEvents: DrmSessionEventListener.EventDispatcher
        fun releasePlaying() = playing.release(playingEvents)
        val drivers = mutableListOf<Driver>()
        val requests = mutableListOf<YlDrmKeyRequest>()
        val replies = mutableListOf<CompletableDeferred<ByteArray>>()
        var ignoreCancellation = false
        val manager = YlMedia3DrmSessionManager(
            YlDrmSessionIdentity(1, 2, "candidate", 3), false, 1000,
            exchange = {
                requests += it
                val reply = CompletableDeferred<ByteArray>().also(replies::add)
                if (ignoreCancellation) withContext(NonCancellable) { reply.await() } else reply.await()
            }, ownerFactory = {
                YlMedia3DrmOwner(StandardTestDispatcher(scope.testScheduler), {},
                    { Driver().also(drivers::add) })
            })
        init { manager.setPlayer(mock(Looper::class.java), PlayerId.UNSET); manager.prepare() }
    }
    private fun format(data: ByteArray = byteArrayOf(1), type: String = "cenc", uuid: java.util.UUID = C.WIDEVINE_UUID) =
        Format.Builder().setSampleMimeType("video/avc").setDrmInitData(DrmInitData(type,
            DrmInitData.SchemeData(uuid, "https://ignored.invalid/private", "video/mp4", data))).build()

    @Test fun `Media3 cannot decode until system keys usable and pending revokes usability`() = runTest {
        val f = Fixture(this); val session = f.manager.acquireSession(null, format())!!
        assertEquals(DrmSession.STATE_OPENING, session.state)
        runCurrent()
        assertEquals(DrmSession.STATE_OPENED, session.state)
        val crypto = assertIs<FrameworkCryptoConfig>(session.cryptoConfig)
        assertFalse(crypto.forceAllowInsecureDecoderComponents)
        assertContentEquals(byteArrayOf(4, 2), crypto.sessionId)
        assertTrue(session.requiresSecureDecoder("video/avc"))
        assertFalse(session.playClearSamplesWithoutKeys())
        f.replies[0].complete(byteArrayOf(7)); runCurrent()
        assertEquals(DrmSession.STATE_OPENED, session.state)
        f.drivers[0].event(YlDrmSystemEvent.USABLE); runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, session.state)
        f.drivers[0].event(YlDrmSystemEvent.PENDING); runCurrent()
        assertEquals(DrmSession.STATE_OPENED, session.state)
        f.drivers[0].event(YlDrmSystemEvent.KEY_REQUIRED); runCurrent()
        assertEquals(2, f.requests.size)
        f.replies[1].complete(byteArrayOf(9)); runCurrent()
        f.drivers[0].event(YlDrmSystemEvent.USABLE); runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, session.state)
        session.release(null); f.manager.release(); runCurrent()
        assertEquals(DrmSession.STATE_RELEASED, session.state)
        assertNull(session.cryptoConfig); assertContentEquals(byteArrayOf(0, 0), crypto.sessionId)
        assertEquals(1, f.drivers[0].closes)
    }
    private fun TestScope.activeRenewal(explicit: Boolean = true): Pair<Fixture, DrmSession> {
        val f = Fixture(this)
        val session = f.manager.acquireSession(null, format())!!
        runCurrent()
        f.replies[0].complete(byteArrayOf(7))
        runCurrent()
        val driver = f.drivers.single()
        driver.event(YlDrmSystemEvent.USABLE)
        runCurrent()
        driver.isRenewal = explicit
        driver.event(YlDrmSystemEvent.KEY_REQUIRED)
        runCurrent()
        return f to session
    }

    @Test fun renewalWithoutStatusChangeKeepsActiveKeys() = runTest {
        val (f, session) = activeRenewal()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, session.state)
        f.replies[1].complete(byteArrayOf(8))
        runCurrent()
        advanceTimeBy(1100)
        runCurrent()
        assertEquals(2, f.drivers.single().installs)
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, session.state)
        session.release(null)
        f.manager.release()
    }

    @Test fun renewalPendingOrNewChallengeRequiresFreshUsableStatus() = runTest {
        for (explicit in listOf(true, false)) {
            val (f, session) = activeRenewal(explicit)
            val driver = f.drivers.single()
            if (explicit) driver.event(YlDrmSystemEvent.PENDING)
            runCurrent()
            assertEquals(DrmSession.STATE_OPENED, session.state)
            f.replies[1].complete(byteArrayOf(8))
            runCurrent()
            assertEquals(DrmSession.STATE_OPENED, session.state)
            driver.event(YlDrmSystemEvent.USABLE)
            runCurrent()
            assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, session.state)
            session.release(null)
            f.manager.release()
        }
    }

    @Test fun renewalRevocationAndTimeoutRejectLateInstallation() = runTest {
        for ((event, expected) in listOf(
            YlDrmSystemEvent.EXPIRED to YlFailureKind.DRM_LICENSE_EXPIRED,
            YlDrmSystemEvent.OUTPUT_RESTRICTED to YlFailureKind.DRM_PROTECTION_INSUFFICIENT,
            null to YlFailureKind.DRM_LICENSE_TIMEOUT,
        )) {
            val (f, session) = activeRenewal()
            if (event == null) advanceTimeBy(1100) else f.drivers.single().event(event)
            runCurrent()
            f.replies[1].complete(byteArrayOf(8))
            runCurrent()
            assertEquals(1, f.drivers.single().installs)
            assertEquals(DrmSession.STATE_ERROR, session.state)
            assertEquals(expected, (session.error!!.cause as YlBoundaryException).kind)
            session.release(null)
            f.manager.release()
        }
    }

    private fun period(uid: String, sequence: Long = 4) =
        DrmSessionEventListener.EventDispatcher().withParameters(
            0, androidx.media3.exoplayer.source.MediaSource.MediaPeriodId(uid, sequence),
        )

    private fun TestScope.playingPeriod(): Fixture {
        val f = Fixture(this)
        f.playingEvents = period("first")
        f.playing = f.manager.acquireSession(f.playingEvents, format())!!
        runCurrent()
        f.replies.single().complete(byteArrayOf(7))
        runCurrent()
        f.drivers.single().event(YlDrmSystemEvent.USABLE)
        runCurrent()
        return f
    }

    @Test fun aheadTransfersReadySessionOnlyAtMatchingBoundary() = runTest {
        val f = playingPeriod()
        val next = period("second")
        val queue = f.manager.preacquireSession(next, format())
        val duplicate = f.manager.preacquireSession(next, format())
        runCurrent()
        assertEquals(1, f.requests.size)
        repeat(2) { f.manager.prepareNextPeriod("second") }
        runCurrent()
        assertEquals(2, f.requests.size)
        f.manager.awaitUsableKeys() // In-flight preparation cannot delay the playing Period.
        f.replies.last().complete(byteArrayOf(8))
        runCurrent()
        f.drivers.last().event(YlDrmSystemEvent.USABLE)
        runCurrent()
        val acquired = f.manager.acquireSession(next, format())!!
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, acquired.state)
        queue.release()
        duplicate.release()
        runCurrent()
        assertEquals(2, f.requests.size)
        assertEquals(0, f.drivers.last().closes)
        acquired.release(next)
        assertEquals(1, f.drivers.last().closes)
        f.releasePlaying()
        f.manager.release()
    }

    @Test fun aheadDenialWaitsForActualUseWithoutReplayingRequest() = runTest {
        val f = playingPeriod()
        val next = period("second")
        val queue = f.manager.preacquireSession(next, format())
        f.manager.prepareNextPeriod("second")
        runCurrent()
        assertEquals(2, f.requests.size)
        f.replies.last().completeExceptionally(YlBoundaryException(YlFailureKind.DRM_LICENSE_DENIED))
        runCurrent()
        f.manager.cancelLookahead()
        runCurrent()
        f.manager.awaitUsableKeys()
        val acquired = f.manager.acquireSession(next, format())!!
        assertEquals(YlFailureKind.DRM_LICENSE_DENIED, (acquired.error!!.cause as YlBoundaryException).kind)
        runCurrent()
        assertEquals(2, f.requests.size)
        acquired.release(next)
        queue.release()
        f.releasePlaying()
        f.manager.release()
    }

    @Test fun aheadSkipsReleasedForeignOrChangedSamplesAndCancelsPendingWork() = runTest {
        val f = playingPeriod()
        val next = period("second")
        f.manager.preacquireSession(next, format()).release()
        f.manager.preacquireSession(period("second", 5), format())
        f.manager.preacquireSession(period("third"), format())
        f.manager.preacquireSession(next, format(byteArrayOf(2)))
        f.manager.prepareNextPeriod("second")
        runCurrent()
        assertEquals(1, f.requests.size)
        val queue = f.manager.preacquireSession(next, format())
        f.manager.prepareNextPeriod("second")
        runCurrent()
        assertEquals(2, f.requests.size)
        queue.release()
        runCurrent()
        assertEquals(1, f.drivers.last().closes)
        assertContentEquals(byteArrayOf(0), f.requests.last().bytes)
        f.releasePlaying()
        f.manager.release()
    }

    @Test fun aheadYieldsCapacityToRenderersAndReleasesOnManagerShutdown() = runTest {
        val f = playingPeriod()
        val queue = f.manager.preacquireSession(period("next"), format())
        f.manager.prepareNextPeriod("next")
        runCurrent()
        assertEquals(2, f.requests.size)
        val renderers = (2..4).map { f.manager.acquireSession(null, format(byteArrayOf(it.toByte())))!! }
        runCurrent()
        assertEquals(1, f.drivers[1].closes)
        assertEquals(4, f.drivers.count { it.closes == 0 })
        renderers.forEach { it.release(null) }
        f.manager.prepareNextPeriod("next")
        runCurrent()
        f.manager.release()
        assertEquals(1, f.drivers.last().closes)
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, f.playing.state)
        queue.release()
        f.releasePlaying()
        assertTrue(f.drivers.all { it.closes == 1 })
    }

    @Test fun aheadPauseDiscardsOnlyUnclaimedKeys() = runTest {
        val f = playingPeriod()
        val queue = f.manager.preacquireSession(period("next"), format())
        f.manager.prepareNextPeriod("next")
        runCurrent()
        f.manager.cancelLookahead()
        runCurrent()
        assertEquals(listOf(0, 1), f.drivers.map { it.closes })
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, f.playing.state)
        queue.release()
        f.releasePlaying()
        f.manager.release()
    }

    @Test fun overlappingPeriodsKeepIndependentLicensesAndReleaseOldKeys() = runTest {
        val f = Fixture(this)
        val factory = DrmSessionEventListener.EventDispatcher()
        fun dispatch(uid: String) = factory.withParameters(
            0, androidx.media3.exoplayer.source.MediaSource.MediaPeriodId(uid, 4L),
        )
        val first = dispatch("first")
        val samePeriod = dispatch("first")
        val second = dispatch("second")
        val a = f.manager.acquireSession(first, format())!!
        assertSame(a, f.manager.acquireSession(samePeriod, format()))
        val b = f.manager.acquireSession(second, format())!!
        assertNotSame(a, b)
        runCurrent()
        assertEquals(2, f.requests.size)
        assertNotEquals(f.requests.first().exchangeId, f.requests.last().exchangeId)
        f.replies.forEach { it.complete(byteArrayOf(7)) }
        runCurrent()
        f.drivers.first().event(YlDrmSystemEvent.USABLE)
        runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, a.state)
        assertEquals(DrmSession.STATE_OPENED, b.state)
        f.drivers.last().event(YlDrmSystemEvent.USABLE)
        runCurrent()
        a.release(first)
        assertEquals(0, f.drivers.first().closes)
        a.release(samePeriod)
        assertEquals(1, f.drivers.first().closes)
        f.drivers.first().event(YlDrmSystemEvent.EXPIRED)
        runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, b.state)
        b.release(second)
        f.manager.release()
        runCurrent()
        assertEquals(1, f.drivers.last().closes)
    }

    @Test fun `reference counts retain decoder borrowed keys through manager release and system failure`() = runTest {
        val f = Fixture(this)
        val session = f.manager.acquireSession(null, format())!!
        val same = f.manager.acquireSession(null, format())!!
        assertSame(session, same); session.acquire(null); runCurrent()
        f.drivers[0].event(YlDrmSystemEvent.OUTPUT_RESTRICTED); runCurrent()
        assertEquals(DrmSession.STATE_ERROR, session.state)
        assertEquals(YlFailureKind.DRM_PROTECTION_INSUFFICIENT,
            (session.error!!.cause as YlBoundaryException).kind)
        assertEquals(0, f.drivers[0].closes)
        f.manager.release(); session.release(null); session.release(null); runCurrent()
        assertEquals(0, f.drivers[0].closes)
        session.release(null); runCurrent()
        assertEquals(1, f.drivers[0].closes)
        assertEquals(DrmSession.STATE_RELEASED, session.state)
        assertFailsWith<YlBoundaryException> { session.acquire(null) }
    }
    @Test fun `last release closes CDM and clears challenge before playback looper can quit`() = runTest {
        val f = Fixture(this)
        val session = f.manager.acquireSession(null, format())!!; runCurrent()
        val crypto = assertIs<FrameworkCryptoConfig>(session.cryptoConfig)
        session.release(null)
        assertEquals(1, f.drivers.single().closes)
        assertContentEquals(byteArrayOf(0, 0), crypto.sessionId)
        assertContentEquals(byteArrayOf(0), f.requests.single().bytes)
        f.manager.release(); runCurrent()
    }
    @Test fun `last release cancels license and discards late response and callback`() = runTest {
        val f = Fixture(this); f.ignoreCancellation = true
        val old = f.manager.acquireSession(null, format())!!; runCurrent()
        old.release(null); f.manager.release(); f.manager.prepare()
        val next = f.manager.acquireSession(null, format())!!; runCurrent()
        assertNotSame(old, next)
        f.replies[0].complete(byteArrayOf(7)); f.drivers[0].event(YlDrmSystemEvent.USABLE); runCurrent()
        assertEquals(0, f.drivers[0].installs); assertEquals(DrmSession.STATE_OPENED, next.state)
        f.replies[1].complete(byteArrayOf(7)); runCurrent(); f.drivers[1].event(YlDrmSystemEvent.USABLE); runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, next.state)
        next.release(null); f.manager.release(); runCurrent()
        assertEquals(listOf(1, 1), f.drivers.map { it.closes })
        assertNotEquals(f.requests[0].exchangeId, f.requests[1].exchangeId)
    }
    @Test fun `changed Period initialization has independent session and bounded concurrency`() = runTest {
        val f = Fixture(this)
        val sessions = (1..4).map { f.manager.acquireSession(null, format(byteArrayOf(it.toByte())))!! }
        runCurrent(); assertEquals(4, f.drivers.size)
        val excess = f.manager.acquireSession(null, format(byteArrayOf(5)))!!
        assertEquals(DrmSession.STATE_ERROR, excess.state)
        assertEquals(YlFailureKind.RESOURCE_EXHAUSTED, (excess.error!!.cause as YlBoundaryException).kind)
        f.replies[0].completeExceptionally(YlBoundaryException(YlFailureKind.DRM_LICENSE_DENIED)); runCurrent()
        assertEquals(DrmSession.STATE_ERROR, sessions[0].state)
        assertEquals(DrmSession.STATE_OPENED, sessions[1].state)
        sessions.forEach { it.release(null) }; f.manager.release(); runCurrent()
        assertEquals(listOf(1, 1, 1, 1), f.drivers.map { it.closes })
    }
    @Test fun `clear and incompatible encryption do not open driver or send license`() = runTest {
        val f = Fixture(this)
        val clear = Format.Builder().setSampleMimeType("video/avc").build()
        assertNull(f.manager.acquireSession(null, clear)); assertEquals(C.CRYPTO_TYPE_NONE, f.manager.getCryptoType(clear))
        for (bad in listOf(format(type = "cbcs"), format(type = "cens"), format(uuid = C.PLAYREADY_UUID), format(byteArrayOf()))) {
            assertEquals(C.CRYPTO_TYPE_UNSUPPORTED, f.manager.getCryptoType(bad))
            assertEquals(DrmSession.STATE_ERROR, f.manager.acquireSession(null, bad)!!.state)
        }
        runCurrent(); assertTrue(f.drivers.isEmpty()); assertTrue(f.requests.isEmpty()); f.manager.release()
    }
    @Test fun `bounded key wait maps timeout and never claims expired`() = runTest {
        val f = Fixture(this); val session = f.manager.acquireSession(null, format())!!; runCurrent()
        f.replies[0].complete(byteArrayOf(7)); runCurrent(); advanceTimeBy(1000); runCurrent()
        assertEquals(DrmSession.STATE_ERROR, session.state)
        assertEquals(YlFailureKind.DRM_LICENSE_TIMEOUT, (session.error!!.cause as YlBoundaryException).kind)
        session.release(null); f.manager.release(); runCurrent()
    }
    @Test fun `event subscriptions balance duplicate acquires and late subscriber receives current state`() = runTest {
        val f = Fixture(this)
        val events = mock(DrmSessionEventListener.EventDispatcher::class.java)
        val session = f.manager.acquireSession(events, format())!!
        session.acquire(events); runCurrent()
        verify(events, times(1)).drmSessionAcquired(DrmSession.STATE_OPENED)
        f.replies[0].complete(byteArrayOf(7)); runCurrent()
        verify(events, never()).drmKeysLoaded(any())
        f.drivers[0].event(YlDrmSystemEvent.USABLE); runCurrent()
        verify(events, times(1)).drmKeysLoaded(any())
        val later = mock(DrmSessionEventListener.EventDispatcher::class.java)
        session.acquire(later)
        verify(later).drmSessionAcquired(DrmSession.STATE_OPENED_WITH_KEYS)
        verify(later).drmKeysLoaded(any())
        session.release(events); verify(events, never()).drmSessionReleased()
        session.release(events); verify(events).drmSessionReleased()
        clearInvocations(events)
        f.drivers[0].event(YlDrmSystemEvent.EXPIRED); runCurrent()
        verifyNoInteractions(events)
        verify(later).drmSessionManagerError(any())
        assertEquals(YlFailureKind.DRM_LICENSE_EXPIRED, (session.error!!.cause as YlBoundaryException).kind)
        session.release(later); f.manager.release(); runCurrent()
        verify(later).drmSessionReleased()
    }
    @Test fun `dispose before scheduled start allocates nothing and bad close cannot escape coroutine`() = runTest {
        val f = Fixture(this)
        val skipped = f.manager.acquireSession(null, format())!!
        skipped.release(null); runCurrent()
        assertTrue(f.drivers.isEmpty())
        val live = f.manager.acquireSession(null, format())!!; runCurrent()
        val crypto = assertIs<FrameworkCryptoConfig>(live.cryptoConfig)
        f.drivers[0].throwOnClose = true
        live.release(null); f.manager.release(); runCurrent()
        assertNull(live.cryptoConfig); assertContentEquals(byteArrayOf(0, 0), crypto.sessionId)
        assertEquals(1, f.drivers[0].closes)
    }
    private fun box(value: Int, size: Int = 1, uuid: java.util.UUID = C.WIDEVINE_UUID) =
        androidx.media3.extractor.mp4.PsshAtomUtil.buildPsshAtom(uuid, ByteArray(size) { value.toByte() })

    private fun pair(first: ByteArray, second: ByteArray, mime: String = "video/mp4", url: String? = null) =
        Format.Builder().setSampleMimeType("video/avc").setDrmInitData(DrmInitData("cenc",
            DrmInitData.SchemeData(C.WIDEVINE_UUID, "video/mp4", first),
            DrmInitData.SchemeData(C.WIDEVINE_UUID, url, mime, second))).build()

    @Test fun entitlementRotationPreservesOrderAndRequiresFreshUsableStatus() = runTest {
        val f = Fixture(this)
        val first = box(1)
        val second = box(2)
        val initial = f.manager.acquireSession(null, pair(first, second))!!
        first.fill(0); second.fill(0); runCurrent()
        assertEquals(DrmSession.STATE_OPENED, initial.state)
        assertContentEquals(box(1) + box(2), f.drivers.single().initializations.single())
        f.replies.single().complete(byteArrayOf(7)); runCurrent()
        f.drivers.single().event(YlDrmSystemEvent.USABLE); runCurrent()
        val next = f.manager.acquireSession(null, pair(box(1), box(3)))!!
        runCurrent()
        assertContentEquals(box(1) + box(3), f.drivers[1].initializations.single())
        f.replies[1].complete(byteArrayOf(8)); runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, initial.state)
        assertEquals(DrmSession.STATE_OPENED, next.state)
        initial.release(null); runCurrent()
        f.drivers[1].event(YlDrmSystemEvent.USABLE); runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, next.state)
        next.release(null); f.manager.release(); runCurrent()
    }

    @Test fun entitlementRejectsMismatchedOrMalformedBoxesBeforeRequest() = runTest {
        val f = Fixture(this)
        for (bad in listOf(
            pair(box(1), box(2), "audio/mp4"),
            pair(box(1), box(2), url = "https://ignored.invalid"),
            pair(box(1), box(2, uuid = C.PLAYREADY_UUID)),
            pair(box(1).copyOf(31), box(2)),
            pair(box(1), box(2).apply { this[8] = 1 }),
            pair(box(1), box(2, 1024 * 1024 - 64)),
        )) {
            assertEquals(C.CRYPTO_TYPE_UNSUPPORTED, f.manager.getCryptoType(bad))
            assertEquals(DrmSession.STATE_ERROR, f.manager.acquireSession(null, bad)!!.state)
        }
        runCurrent()
        assertTrue(f.drivers.isEmpty()); assertTrue(f.requests.isEmpty())
        f.manager.release()
    }

    @Test fun rotationBoxVersionOneValidatesKeyCountAndAggregateBoundary() = runTest {
        val f = Fixture(this)
        val v1 = androidx.media3.extractor.mp4.PsshAtomUtil.buildPsshAtom(
            C.WIDEVINE_UUID, arrayOf(java.util.UUID(0, 1)), byteArrayOf(1))
        val rest = box(2, 1024 * 1024 - v1.size - 32)
        assertEquals(C.CRYPTO_TYPE_FRAMEWORK, f.manager.getCryptoType(pair(v1, rest)))
        for (index in listOf(3, 4, 8, 11, 24, 27, 28, 31, 48, 51)) {
            val malformed = v1.copyOf().apply { this[index] = 127 }
            assertEquals(DrmSession.STATE_ERROR, f.manager.acquireSession(null, pair(malformed, rest))!!.state, "offset $index of ${v1.size}")
        }
        val oversized = f.manager.acquireSession(null, pair(v1, rest.copyOf(rest.size + 1)))!!
        assertEquals(YlFailureKind.DRM_PAYLOAD_TOO_LARGE, (oversized.error!!.cause as YlBoundaryException).kind)
        runCurrent()
        assertTrue(f.drivers.isEmpty())
        f.manager.release()
    }

    private fun rotation(value: Int, track: String = "v") =
        pair(box(1), box(value)).buildUpon().setId(track).build()

    private fun Fixture.loaded(events: DrmSessionEventListener.EventDispatcher, sample: Format, start: Long) {
        manager.onLoadCompleted(0, events.mediaPeriodId,
            mock(androidx.media3.exoplayer.source.LoadEventInfo::class.java),
            androidx.media3.exoplayer.source.MediaLoadData(C.DATA_TYPE_MEDIA, C.TRACK_TYPE_VIDEO,
                sample, C.SELECTION_REASON_INITIAL, null, start, start + 3000))
    }

    private fun TestScope.playingRotation(): Fixture {
        val f = Fixture(this)
        f.playingEvents = period("p")
        f.playing = f.manager.acquireSession(f.playingEvents, rotation(2))!!
        runCurrent()
        f.replies.single().complete(byteArrayOf(7)); runCurrent()
        f.drivers.single().event(YlDrmSystemEvent.USABLE); runCurrent()
        return f
    }

    @Test fun rotationWindowUsesMediaTimeAndOnlyPreparesNextMatchingVideo() = runTest {
        val f = playingRotation()
        val events = f.playingEvents
        val other = period("p", 5)
        for ((target, sample) in listOf(other to rotation(3), events to rotation(4, "other"))) {
            f.manager.preacquireSession(target, sample); runCurrent()
            f.loaded(target, sample, 1000)
        }
        val next = rotation(5)
        f.manager.preacquireSession(events, next); runCurrent()
        f.manager.prepareNextRotation("p", 0, 1f); runCurrent()
        assertEquals(1, f.requests.size)
        f.loaded(events, next, 8000)
        f.manager.preacquireSession(events, rotation(6)); runCurrent()
        f.loaded(events, rotation(6), 9000)
        f.manager.prepareNextRotation("p", 3999, 1f)
        f.manager.prepareNextRotation("different", 4000, 1f)
        runCurrent()
        assertEquals(1, f.requests.size)
        repeat(2) { f.manager.prepareNextRotation("p", 5000, 1f) }
        runCurrent()
        assertEquals(2, f.requests.size)
        assertContentEquals(box(1) + box(5), f.drivers.last().initializations.single())
        f.manager.awaitUsableKeys()
        f.replies.last().complete(byteArrayOf(8)); runCurrent()
        f.drivers.last().event(YlDrmSystemEvent.USABLE); runCurrent()
        val acquired = f.manager.acquireSession(events, next)!!
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, acquired.state)
        assertEquals(2, f.requests.size)
        acquired.release(events); f.releasePlaying(); f.manager.release()
    }

    @Test fun rotationWindowCancellationAndRefusalDoNotBreakCurrentVideo() = runTest {
        val f = playingRotation()
        val events = f.playingEvents
        val next = rotation(3)
        f.manager.preacquireSession(events, next); runCurrent()
        f.loaded(events, next, 6000)
        f.manager.prepareNextRotation("p", 0, 2f); runCurrent()
        assertEquals(2, f.requests.size)
        f.manager.cancelLookahead(); runCurrent()
        assertEquals(1, f.drivers.last().closes)
        f.manager.prepareNextRotation("p", 3000, 1f); runCurrent()
        f.replies.last().completeExceptionally(YlBoundaryException(YlFailureKind.DRM_LICENSE_DENIED))
        runCurrent()
        f.manager.awaitUsableKeys()
        val refused = f.manager.acquireSession(events, next)!!
        assertEquals(YlFailureKind.DRM_LICENSE_DENIED, (refused.error!!.cause as YlBoundaryException).kind)
        assertEquals(3, f.requests.size)
        refused.release(events); f.releasePlaying(); f.manager.release()
    }

    @Test fun maskedSinglePeriodRotationRequiresOneVideoAndExactQueueIdentity() = runTest {
        val f = playingRotation()
        assertTrue(f.manager.hasRotationVideo)
        val events = f.playingEvents
        val other = period("p", 5)
        val next = rotation(3)
        f.manager.preacquireSession(other, next); runCurrent()
        f.loaded(other, next, 3000)
        f.manager.prepareNextRotation(null, 0, 1f); runCurrent()
        assertEquals(1, f.requests.size)
        val extra = f.manager.acquireSession(other, rotation(4))!!
        f.manager.preacquireSession(events, next); runCurrent()
        f.loaded(events, next, 3000)
        f.manager.prepareNextRotation(null, 0, 1f); runCurrent()
        assertEquals(2, f.requests.size)
        extra.release(other)
        f.manager.prepareNextRotation(null, 0, 1f); runCurrent()
        assertEquals(3, f.requests.size)
        val pending = f.manager.acquireSession(events, next)!!
        runCurrent()
        assertEquals(3, f.requests.size)
        f.replies.last().complete(byteArrayOf(8)); runCurrent()
        f.drivers.last().event(YlDrmSystemEvent.USABLE); runCurrent()
        assertEquals(DrmSession.STATE_OPENED_WITH_KEYS, pending.state)
        pending.release(events); f.releasePlaying(); f.manager.release()
    }

    @Test fun slowRotationLooksPastOnlyOneReadySuccessorWithinFourSeconds() = runTest {
        val f = playingRotation()
        val events = f.playingEvents
        for ((id, start) in listOf(3 to 3000L, 4 to 6000L, 5 to 6500L)) {
            f.manager.preacquireSession(events, rotation(id)); runCurrent()
            f.loaded(events, rotation(id), start)
        }
        fun tick(positionMs: Long) {
            f.manager.prepareNextRotation(null, positionMs, 1f)
            runCurrent()
        }
        tick(0)
        tick(2000)
        assertEquals(2, f.requests.size)
        f.replies.last().complete(byteArrayOf(8)); runCurrent()
        tick(2000)
        assertEquals(2, f.requests.size)
        f.drivers.last().event(YlDrmSystemEvent.USABLE); runCurrent()
        tick(1999)
        assertEquals(2, f.requests.size)
        tick(2000)
        assertEquals(3, f.requests.size)
        assertContentEquals(box(1) + box(4), f.drivers.last().initializations.single())
        f.replies.last().complete(byteArrayOf(9)); runCurrent()
        f.drivers.last().event(YlDrmSystemEvent.USABLE); runCurrent()
        tick(2500)
        assertEquals(3, f.requests.size)
        f.manager.cancelLookahead(); runCurrent()
        assertEquals(listOf(0, 1, 1), f.drivers.map { it.closes })
        f.manager.awaitUsableKeys()
        f.releasePlaying(); f.manager.release()
    }

    @Test fun `format bytes copied and ambiguous or oversized init never creates session`() = runTest {
        val f = Fixture(this)
        val bytes = byteArrayOf(1, 2)
        val session = f.manager.acquireSession(null, format(bytes))!!
        bytes.fill(99); runCurrent()
        assertContentEquals(byteArrayOf(1, 2), f.drivers[0].initializations.single())
        val ambiguous = Format.Builder().setDrmInitData(DrmInitData("cenc",
            DrmInitData.SchemeData(C.WIDEVINE_UUID, "video/mp4", byteArrayOf(1)),
            DrmInitData.SchemeData(C.WIDEVINE_UUID, "video/mp4", byteArrayOf(2)))).build()
        for (bad in listOf(ambiguous, format(ByteArray(1024 * 1024 + 1)))) {
            assertEquals(DrmSession.STATE_ERROR, f.manager.acquireSession(null, bad)!!.state)
        }
        assertEquals(1, f.drivers.size)
        session.release(null); f.manager.release(); runCurrent()
    }

    @Test fun `DASH capability probe accepts missing manifest PSSH but acquisition still requires init bytes`() = runTest {
        val f = Fixture(this)
        val manifestFormat = Format.Builder().setSampleMimeType("video/avc")
            .setDrmInitData(DrmInitData("cenc", DrmInitData.SchemeData(C.WIDEVINE_UUID, "video/mp4", null))).build()
        assertEquals(C.CRYPTO_TYPE_FRAMEWORK, f.manager.getCryptoType(manifestFormat))
        assertEquals(DrmSession.STATE_ERROR, f.manager.acquireSession(null, manifestFormat)!!.state)
        runCurrent(); assertTrue(f.drivers.isEmpty()); assertTrue(f.requests.isEmpty())
        val sampleFormat = format(byteArrayOf(1, 2, 3))
        val session = f.manager.acquireSession(null, sampleFormat)!!; runCurrent()
        assertContentEquals(byteArrayOf(1, 2, 3), f.drivers[0].initializations.single())
        session.release(null); f.manager.release(); runCurrent()
    }

    @Test fun `candidate waits for usable system keys and failure ends readiness wait`() = runTest {
        val f = Fixture(this); val session = f.manager.acquireSession(null, format())!!
        val ready = async { f.manager.awaitUsableKeys() }; runCurrent()
        f.replies[0].complete(byteArrayOf(7)); runCurrent(); assertFalse(ready.isCompleted)
        f.drivers[0].event(YlDrmSystemEvent.USABLE); runCurrent(); ready.await()
        f.drivers[0].event(YlDrmSystemEvent.PENDING); runCurrent()
        val next = async { runCatching { f.manager.awaitUsableKeys() } }; runCurrent()
        assertFalse(next.isCompleted)
        f.drivers[0].event(YlDrmSystemEvent.EXPIRED); runCurrent()
        assertEquals(YlFailureKind.DRM_LICENSE_EXPIRED, (next.await().exceptionOrNull() as YlBoundaryException).kind)
        session.release(null); f.manager.release(); runCurrent()
    }

}
