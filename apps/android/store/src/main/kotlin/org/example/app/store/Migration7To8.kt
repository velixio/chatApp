package org.example.app.store

import androidx.room.migration.Migration
import androidx.sqlite.db.SupportSQLiteDatabase

/** Version 7 to 8: adds `hidden_messages`, the tombstones of messages deleted for me. Nothing existing changes. */
object Migration7To8 : Migration(7, 8) {
    override fun migrate(db: SupportSQLiteDatabase) {
        db.execSQL(
            "CREATE TABLE IF NOT EXISTS `hidden_messages` (`id` TEXT NOT NULL, `chat_id` TEXT NOT NULL, PRIMARY KEY(`id`), " +
                "FOREIGN KEY(`chat_id`) REFERENCES `chats`(`id`) ON UPDATE NO ACTION ON DELETE CASCADE )",
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS `hidden_messages_chat` ON `hidden_messages` (`chat_id`)")
    }
}
