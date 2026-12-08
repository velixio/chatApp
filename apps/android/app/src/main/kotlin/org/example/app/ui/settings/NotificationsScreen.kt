package org.example.app.ui.settings

import android.content.ActivityNotFoundException
import android.content.Intent
import android.provider.Settings
import androidx.compose.foundation.clickable
import androidx.compose.material3.Icon
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.material3.ListItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import org.example.app.R
import org.example.app.push.PushTransport
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import org.example.app.core.notify.NotificationPreview

internal fun NotificationPreview.titleRes(): Int = when (this) {
    NotificationPreview.Full -> R.string.notif_preview_full
    NotificationPreview.NameOnly -> R.string.notif_preview_name_only
    NotificationPreview.None -> R.string.notif_preview_none
}

/**
 * [transport] is how push reaches this phone now: read only, it follows what the phone has, not a choice made here.
 * [canUseFullScreenIntent] is `NotificationManager.canUseFullScreenIntent()` on Android 14 and later, true before.
 */
@Composable
fun NotificationsScreen(
    settings: SettingsStore,
    transport: PushTransport,
    canUseFullScreenIntent: Boolean,
    onOpenFullScreenSettings: () -> Unit,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    SettingsPage(stringResource(R.string.settings_notifications), onBack, modifier) {
        item { SectionHeader(stringResource(R.string.notif_alerts)) }
        cardItem {
            row {
                val context = LocalContext.current
                SettingsItem(
                    stringResource(R.string.notif_manage),
                    Modifier.clickable(role = Role.Button) {
                        val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                        try { context.startActivity(intent) } catch (_: ActivityNotFoundException) { }
                    },
                    icon = R.drawable.ic_bell, chevron = true,
                )
            }
        }
        item { SectionHeader(stringResource(R.string.notif_preview)) }
        cardItem {
            for (choice in NotificationPreview.entries) row {
                val current by settings.notificationPreview.collectAsStateWithLifecycle()
                RadioRow(stringResource(choice.titleRes()), null, current == choice) { settings.setNotificationPreview(choice) }
            }
        }
        item { FooterText(stringResource(R.string.notif_preview_footer)) }
        item { SectionHeader(stringResource(R.string.notif_delivery)) }
        cardItem {
          row {
            val name = stringResource(
                when (transport) {
                    PushTransport.Fcm -> R.string.notif_google
                    PushTransport.UnifiedPush -> R.string.notif_unifiedpush
                    PushTransport.None -> R.string.notif_none
                },
            )
            SettingsItem(stringResource(R.string.notif_delivered_through), value = name)
          }
        }
        if (!canUseFullScreenIntent) {
            cardItem {
                row {
                    SettingsItem(
                        stringResource(R.string.notif_full_screen),
                        Modifier.clickable(role = Role.Button, onClick = onOpenFullScreenSettings),
                        subtitle = stringResource(R.string.notif_full_screen_subtitle),
                        icon = R.drawable.ic_call, chevron = true,
                    )
                }
            }
        }
    }
}
