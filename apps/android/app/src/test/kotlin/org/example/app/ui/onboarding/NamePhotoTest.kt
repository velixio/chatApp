package org.example.app.ui.onboarding

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.example.app.core.account.SampleAccountService
import org.junit.After
import org.junit.Before

@OptIn(ExperimentalCoroutinesApi::class)
class NamePhotoTest {
    @Before fun setUp() = Dispatchers.setMain(UnconfinedTestDispatcher())
    @After fun tearDown() = Dispatchers.resetMain()

    private val small = byteArrayOf(1, 2, 3)
    private val full = byteArrayOf(4, 5, 6, 7)

    private fun vm(prepare: (ByteArray) -> SignUpPhoto? = { SignUpPhoto(small, full) }) =
        OnboardingViewModel(SampleAccountService(), debounceMs = 0, photoPreparer = prepare)

    /** The picture is made off the main thread: wait for it. */
    private fun OnboardingViewModel.pick(expectPhoto: Boolean = true) {
        photoPicked(byteArrayOf(9))
        val end = System.nanoTime() + 5_000_000_000
        while (System.nanoTime() < end && !(if (expectPhoto) state.value.draft.photo != null else state.value.photoRejected)) Thread.sleep(5)
    }

    @Test
    fun noPhotoByDefault() {
        assertNull(vm().state.value.draft.photo)
    }

    @Test
    fun choosingAPhotoPutsItInTheDraft() {
        val vm = vm()
        vm.pick()
        assertContentEquals(small, vm.state.value.draft.photo?.small)
        assertEquals(false, vm.state.value.photoRejected)
    }

    @Test
    fun aPictureThatCannotBeUsedShowsAnErrorAndKeepsNoPhoto() {
        val vm = vm { null }
        vm.pick(expectPhoto = false)
        assertNull(vm.state.value.draft.photo)
        assertTrue(vm.state.value.photoRejected)
    }

    @Test
    fun removingThePhotoClearsItAndTheError() {
        val vm = vm()
        vm.pick()
        vm.removePhoto()
        assertNull(vm.state.value.draft.photo)
        assertEquals(false, vm.state.value.photoRejected)
    }

    @Test
    fun aGoodPhotoClearsAnEarlierError() {
        var ok = false
        val vm = vm { if (ok) SignUpPhoto(small, full) else null }
        vm.pick(expectPhoto = false)
        ok = true
        vm.pick()
        assertNotNull(vm.state.value.draft.photo)
        assertEquals(false, vm.state.value.photoRejected)
    }

    @Test
    fun savingHandsBothCopiesOnceAndClearsTheDraft() = runTest {
        val vm = vm()
        vm.pick()
        val saved = mutableListOf<Pair<ByteArray, ByteArray?>>()
        vm.savePhoto { s, f -> saved += s to f }
        vm.savePhoto { s, f -> saved += s to f }
        assertEquals(1, saved.size)
        assertContentEquals(small, saved[0].first)
        assertContentEquals(full, saved[0].second)
        assertNull(vm.state.value.draft.photo)
    }

    @Test
    fun savingWithoutAPhotoDoesNothing() = runTest {
        var called = false
        vm().savePhoto { _, _ -> called = true }
        assertEquals(false, called)
    }

    @Test
    fun aFailedSaveDoesNotThrow() = runTest {
        val vm = vm()
        vm.pick()
        vm.savePhoto { _, _ -> throw java.io.IOException("offline") }
    }

    @Test
    fun backToWelcomeDropsThePhoto() {
        val vm = vm()
        vm.getStarted(); vm.submitInvite(SampleAccountService.SAMPLE_INVITE_CODE)
        vm.pick()
        vm.back(); vm.back()
        assertNull(vm.state.value.draft.photo)
    }
}
