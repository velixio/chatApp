package org.example.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.TextButton
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp

/** Shown instead of onboarding when the stored account could not be read (a busy secret store). */
@Composable
fun AccountUnavailableScreen(onTryAgain: () -> Unit, onEraseAndSignIn: (() -> Unit)? = null) {
    var confirming by remember { mutableStateOf(false) }
    Surface(Modifier.fillMaxSize()) {
        Column(
            Modifier.padding(24.dp).fillMaxSize(),
            verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Text(stringResource(R.string.account_unavailable_message), style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
            Button(onClick = onTryAgain) { Text(stringResource(R.string.account_unavailable_retry)) }
            // Offered only after the same failure survived an app restart; only the dialog's button erases anything.
            if (onEraseAndSignIn != null) TextButton(onClick = { confirming = true }) { Text(stringResource(R.string.account_unavailable_sign_in_again)) }
        }
    }
    if (confirming && onEraseAndSignIn != null) AlertDialog(
        onDismissRequest = { confirming = false },
        title = { Text(stringResource(R.string.account_unavailable_erase_title)) },
        text = { Text(stringResource(R.string.account_unavailable_erase_text)) },
        confirmButton = { TextButton(onClick = { confirming = false; onEraseAndSignIn() }) { Text(stringResource(R.string.account_unavailable_erase_confirm)) } },
        dismissButton = { TextButton(onClick = { confirming = false }) { Text(stringResource(R.string.cancel)) } },
    )
}
