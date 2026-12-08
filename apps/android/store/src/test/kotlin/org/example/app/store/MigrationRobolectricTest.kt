package org.example.app.store

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The 1 to 2 upgrade on the JVM against the stock SQLite that Robolectric bundles (no FTS5 there). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class MigrationRobolectricTest : MigrationContract() {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val name = "migration-test.db"

    override val hasFts = false

    override fun v1Helper(callback: SupportSQLiteOpenHelper.Callback): SupportSQLiteOpenHelper =
        FrameworkSQLiteOpenHelperFactory().create(SupportSQLiteOpenHelper.Configuration.builder(context).name(name).callback(callback).build())

    override fun openCurrent(): AppDatabase =
        Room.databaseBuilder(context, AppDatabase::class.java, name)
            .addMigrations(*AppDatabase.loggedMigrations())
            .addCallback(AppDatabase.callback(allowNoFts = true))
            .allowMainThreadQueries()
            .build()

    @org.junit.Test fun theLoggedMigrationsRunAndLogEachStep() {
        val lines = mutableListOf<String>()
        val old = org.example.app.core.log.AppLog.sink
        org.example.app.core.log.AppLog.sink = org.example.app.core.log.LogSink { _, tag, line -> lines += "$tag $line" }
        try {
            populatedVersion1OpensAtCurrentVersionWithEveryRowIntact()
        } finally {
            org.example.app.core.log.AppLog.sink = old
        }
        org.junit.Assert.assertTrue(lines.toString(), lines.any { it.startsWith("Yapp.db db.migration ok from=1 to=2 ms=") })
        org.junit.Assert.assertTrue(lines.toString(), lines.any { it.startsWith("Yapp.db db.migration ok from=7 to=8 ms=") })
    }

    override fun deleteFile() { context.deleteDatabase(name) }
}
