// KeyjamStudioApp.kt
// Native Jetpack Compose port of Keyjam (LetterOrchestra) for Android (minSdk 24).
// Licensed under the MIT License. See ../../LICENSE.
//
// Letters a-z play pentatonic synth notes, digits 0-9 trigger drum hits,
// "!" crash, "?" blip, "." click. Audio is synthesized in real time with AudioTrack.
// No asset files are required.
//
// Studio name: the header, the activity/window title, and the accessibility heading all
// follow the user's studio name, stored in SharedPreferences ("keyclack_prefs", key "studio_name").

package dev.keyjam.studio

import android.content.Context
import android.content.SharedPreferences
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.*
import kotlin.math.*

object KeyjamColors {
    val Charcoal = Color(0xFF1E1E24)
    val Panel = Color(0xFF2B2B33)
    val PadOff = Color(0xFF3D3D47)
    val NeonGreen = Color(0xFF38FF14)
    val NeonOrange = Color(0xFFFF9E1C)
    val NeonCyan = Color(0xFF00E6FF)
    val Text = Color(0xFFF2F2F7)
}

/** Studio display name: default branding plus SharedPreferences persistence. */
object StudioName {
    const val DEFAULT = "Keyclack Studio"
    const val MAX_LENGTH = 40
    private const val PREFS = "keyclack_prefs"
    private const val KEY = "studio_name"

    fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun load(context: Context): String =
        normalize(prefs(context).getString(KEY, DEFAULT) ?: DEFAULT)

    fun save(context: Context, name: String) {
        prefs(context).edit().putString(KEY, normalize(name)).apply()
    }

    /** Trims whitespace, caps length, and falls back to the default when blank. */
    fun normalize(raw: String): String {
        val trimmed = raw.trim()
        return if (trimmed.isEmpty()) DEFAULT else trimmed.take(MAX_LENGTH)
    }
}

private val PENTA = intArrayOf(0, 2, 4, 7, 9)

/** Same mapping as the web app: a-z spread across pentatonic steps, starting at MIDI 48. */
fun letterFrequency(ch: Char): Double? {
    val c = ch.lowercaseChar()
    if (c !in 'a'..'z') return null
    val i = c - 'a'
    val step = (i * 14.0 / 25.0).roundToInt()
    val midi = 48 + (step / 5) * 12 + PENTA[step % 5]
    return 440.0 * 2.0.pow((midi - 69) / 12.0)
}

fun isVowel(ch: Char): Boolean = ch.lowercaseChar() in "aeiou"

enum class Drum { KICK, SNARE, HAT, OPEN_HAT, CLAP, TOM_HIGH, TOM_LOW }

fun drumsFor(digit: Char): List<Drum> = when (digit) {
    '0' -> listOf(Drum.KICK, Drum.OPEN_HAT)
    '1' -> listOf(Drum.KICK)
    '2' -> listOf(Drum.SNARE)
    '3' -> listOf(Drum.HAT)
    '4' -> listOf(Drum.OPEN_HAT)
    '5' -> listOf(Drum.TOM_HIGH)
    '6' -> listOf(Drum.TOM_LOW)
    '7' -> listOf(Drum.KICK, Drum.SNARE)
    '8' -> listOf(Drum.KICK, Drum.HAT)
    '9' -> listOf(Drum.SNARE, Drum.OPEN_HAT)
    else -> emptyList()
}

/** Procedural audio: PCM is generated in code and played through a pool of static AudioTracks. */
object SynthEngine {
    private const val SR = 44100
    private val rnd = java.util.Random()
    private val cache = HashMap<String, ShortArray>()
    private val tracks = ArrayList<AudioTrack>()
    private var next = 0

    init {
        val minBuf = AudioTrack.getMinBufferSize(SR, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        repeat(12) {
            tracks.add(
                AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                            .build()
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(SR)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                            .build()
                    )
                    .setBufferSizeInBytes(maxOf(minBuf, SR * 2 * 2)) // 2 s of 16-bit mono
                    .setTransferMode(AudioTrack.MODE_STATIC)
                    .build()
            )
        }
    }

    private fun render(frames: Int, sample: (Double) -> Double): ShortArray {
        val out = ShortArray(frames)
        for (i in 0 until frames) {
            val v = sample(i.toDouble() / SR).coerceIn(-1.0, 1.0)
            out[i] = (v * Short.MAX_VALUE).toInt().toShort()
        }
        return out
    }

    private fun noise(frames: Int): DoubleArray = DoubleArray(frames) { rnd.nextDouble() * 2 - 1 }

    private fun cached(key: String, build: () -> ShortArray): ShortArray = cache.getOrPut(key, build)

    private fun tone(freq: Double, dur: Double, vowel: Boolean): ShortArray =
        cached("n:${freq.roundToInt()}:$vowel:$dur") {
            render((SR * dur).toInt()) { t ->
                val env = exp(-t * (if (vowel) 2.5 else 4.5)) * min(1.0, t * 200)
                (sin(2 * PI * freq * t) + 0.35 * sin(2 * PI * freq * 2 * t)) * env * 0.35
            }
        }

    private fun kick(): ShortArray = cached("kick") {
        render((SR * 0.35).toInt()) { t ->
            // Sweep from 150 Hz down to 40 Hz, integrated for phase.
            val phase = 2 * PI * (40 * t + 110 * (1 - exp(-t * 14)) / 14)
            sin(phase) * exp(-t * 9) * 0.9
        }
    }

    private fun snare(): ShortArray = cached("snare") {
        val frames = (SR * 0.18).toInt()
        val n = noise(frames)
        var prev = 0.0
        render(frames) { t ->
            val idx = min((t * SR).toInt(), frames - 1)
            val hp = n[idx] - prev
            prev = n[idx]
            (hp * 0.5 + sin(2 * PI * 190 * t) * 0.3) * exp(-t * 22) * 0.6
        }
    }

    private fun hat(open: Boolean): ShortArray = cached(if (open) "openhat" else "hat") {
        val frames = (SR * (if (open) 0.25 else 0.05)).toInt()
        val n = noise(frames)
        var prev = 0.0
        render(frames) { t ->
            val idx = min((t * SR).toInt(), frames - 1)
            val hp = n[idx] - prev
            prev = n[idx]
            hp * exp(-t * (if (open) 10.0 else 80.0)) * 0.35
        }
    }

    private fun clap(): ShortArray = cached("clap") {
        val frames = (SR * 0.2).toInt()
        val n = noise(frames)
        render(frames) { t ->
            val burst = if (t < 0.03 || (t in 0.035..0.065) || (t in 0.07..0.1)) 1.0 else 0.0
            n[min((t * SR).toInt(), frames - 1)] * (burst * 0.5 + exp(-t * 18) * 0.4) * 0.4
        }
    }

    private fun tom(f: Double): ShortArray = cached("tom:$f") {
        render((SR * 0.3).toInt()) { t ->
            val freq = f * (1 - 0.4 * min(1.0, t / 0.2))
            sin(2 * PI * freq * t) * exp(-t * 12) * 0.6
        }
    }

    private fun crash(): ShortArray = cached("crash") {
        val frames = (SR * 1.2).toInt()
        val n = noise(frames)
        render(frames) { t -> n[min((t * SR).toInt(), frames - 1)] * exp(-t * 3.5) * 0.3 }
    }

    private fun blip(): ShortArray = cached("blip") {
        render((SR * 0.25).toInt()) { t ->
            val f = 400 + (1600 - 400) * min(1.0, t / 0.18)
            (if (sin(2 * PI * f * t) > 0) 1.0 else -1.0) * exp(-t * 12) * 0.1
        }
    }

    @Synchronized
    private fun play(buf: ShortArray) {
        val t = tracks[next]
        next = (next + 1) % tracks.size
        t.pause()
        t.flush()
        t.write(buf, 0, buf.size)
        t.setPlaybackHeadPosition(0)
        t.play()
    }

    @Synchronized
    fun playDrum(d: Drum) = play(
        when (d) {
            Drum.KICK -> kick()
            Drum.SNARE -> snare()
            Drum.HAT -> hat(false)
            Drum.OPEN_HAT -> hat(true)
            Drum.CLAP -> clap()
            Drum.TOM_HIGH -> tom(220.0)
            Drum.TOM_LOW -> tom(140.0)
        }
    )

    @Synchronized
    fun playChar(ch: Char) {
        letterFrequency(ch)?.let { play(tone(it, 0.5, isVowel(ch))); return }
        if (ch.isDigit()) { drumsFor(ch).forEach { playDrum(it) }; return }
        when (ch) {
            '!' -> play(crash())
            '?' -> play(blip())
            '.' -> play(hat(false))
        }
    }

    @Synchronized
    fun release() {
        tracks.forEach { runCatching { it.release() } }
        tracks.clear()
    }
}

@Composable
fun KeyjamTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = darkColorScheme(
            background = KeyjamColors.Charcoal,
            surface = KeyjamColors.Panel,
            primary = KeyjamColors.NeonGreen,
            onPrimary = KeyjamColors.Charcoal,
            onBackground = KeyjamColors.Text,
            onSurface = KeyjamColors.Text,
        ),
        content = content,
    )
}

@Composable
fun StudioSettingsDialog(
    currentName: String,
    onSave: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    var draft by remember { mutableStateOf(currentName) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Studio settings", modifier = Modifier.semantics { heading() }) },
        text = {
            Column {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it.take(StudioName.MAX_LENGTH) },
                    label = { Text("Studio name") },
                    singleLine = true,
                    supportingText = { Text("Shown in the header and announced as the heading. Blank resets to ${StudioName.DEFAULT}.") },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Studio name" },
                )
                TextButton(
                    onClick = { draft = StudioName.DEFAULT },
                    modifier = Modifier.semantics { contentDescription = "Reset studio name to ${StudioName.DEFAULT}" },
                ) { Text("Reset to ${StudioName.DEFAULT}") }
            }
        },
        confirmButton = {
            TextButton(onClick = { onSave(StudioName.normalize(draft)) }) { Text("Save") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@Composable
fun KeyjamStudioScreen(studioName: String, onStudioNameChange: (String) -> Unit) {
    val rows = remember { listOf(Drum.KICK, Drum.SNARE, Drum.HAT, Drum.CLAP) }
    val grid = remember { List(rows.size) { mutableStateListOf(*Array(16) { false }) } }
    var bpm by remember { mutableIntStateOf(120) }
    var playing by remember { mutableStateOf(false) }
    var currentStep by remember { mutableIntStateOf(-1) }
    var text by remember { mutableStateOf("") }
    var showSettings by remember { mutableStateOf(false) }
    val pins = remember { mutableStateListOf("hello world!", "boots and cats 1234", "la la la. la la la?", "bonk 1 bonk 2 bonk 3!") }
    val scope = rememberCoroutineScope()
    val focus = LocalFocusManager.current

    // Sequencer loop: sixteenth notes at the current BPM.
    LaunchedEffect(playing) {
        if (!playing) { currentStep = -1; return@LaunchedEffect }
        var step = 0
        while (isActive && playing) {
            currentStep = step
            rows.forEachIndexed { r, drum -> if (grid[r][step]) SynthEngine.playDrum(drum) }
            delay((60_000L / bpm) / 4)
            step = (step + 1) % 16
        }
    }

    // Each character is one eighth-note step, as in the web app.
    fun playPhrase(phrase: String) {
        scope.launch(Dispatchers.Default) {
            val stepMs = 60_000L / bpm / 2
            phrase.forEach { SynthEngine.playChar(it); delay(stepMs) }
        }
    }

    if (showSettings) {
        StudioSettingsDialog(
            currentName = studioName,
            onSave = { name ->
                onStudioNameChange(name)
                showSettings = false
            },
            onDismiss = { showSettings = false },
        )
    }

    Column(
        Modifier
            .fillMaxSize()
            .background(KeyjamColors.Charcoal)
            .padding(12.dp)
            .verticalScroll(rememberScrollState())
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                studioName,
                color = KeyjamColors.NeonGreen,
                fontWeight = FontWeight.ExtraBold,
                fontSize = 22.sp,
                modifier = Modifier
                    .weight(1f)
                    .semantics {
                        heading()
                        contentDescription = studioName
                    }
            )
            TextButton(
                onClick = { showSettings = true },
                modifier = Modifier.semantics { contentDescription = "Studio settings. Change the studio name." }
            ) { Text("Settings", color = KeyjamColors.NeonCyan) }
        }
        Text("Letters: notes  |  Digits: drums", color = KeyjamColors.NeonCyan, fontSize = 12.sp)
        Spacer(Modifier.height(12.dp))

        OutlinedTextField(
            value = text,
            onValueChange = { new ->
                if (new.length > text.length) SynthEngine.playChar(new.last())
                text = new
            },
            modifier = Modifier
                .fillMaxWidth()
                .semantics { contentDescription = "Beat text. Each letter plays a note, each digit a drum hit." }
                .onPreviewKeyEvent { ev ->
                    // Hardware or Bluetooth keyboard: Ctrl+Enter plays the phrase, Ctrl+Space toggles the sequencer.
                    when {
                        ev.type == KeyEventType.KeyDown && ev.key == Key.Enter && ev.isCtrlPressed -> { playPhrase(text); true }
                        ev.type == KeyEventType.KeyDown && ev.key == Key.Spacebar && ev.isCtrlPressed -> { playing = !playing; true }
                        else -> false
                    }
                },
            minLines = 3,
            textStyle = TextStyle(fontFamily = FontFamily.Monospace, color = KeyjamColors.Text),
            label = { Text("Type to play") },
        )
        Spacer(Modifier.height(12.dp))

        Row(verticalAlignment = Alignment.CenterVertically) {
            Button(
                onClick = { playing = !playing },
                colors = ButtonDefaults.buttonColors(
                    containerColor = if (playing) KeyjamColors.NeonOrange else KeyjamColors.NeonGreen,
                    contentColor = KeyjamColors.Charcoal,
                ),
                modifier = Modifier.semantics {
                    contentDescription = if (playing) "Stop sequencer" else "Play sequencer"
                    role = Role.Button
                }
            ) { Text(if (playing) "Stop" else "Play") }
            Spacer(Modifier.width(12.dp))
            OutlinedButton(onClick = { playPhrase(text) }) { Text("Play phrase") }
        }

        Spacer(Modifier.height(8.dp))
        Text("Tempo: $bpm BPM", color = KeyjamColors.Text)
        Slider(
            value = bpm.toFloat(),
            onValueChange = { bpm = it.roundToInt() },
            valueRange = 60f..200f,
            modifier = Modifier.semantics {
                contentDescription = "Tempo"
                stateDescription = "$bpm beats per minute"
                setProgress { target ->
                    bpm = target.coerceIn(60f, 200f).roundToInt()
                    true
                }
            }
        )

        Spacer(Modifier.height(12.dp))
        Text(
            "16-step sequencer",
            color = KeyjamColors.NeonCyan,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.semantics { heading() }
        )
        rows.forEachIndexed { r, drum ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(drum.name.lowercase().replace('_', ' '), color = KeyjamColors.Text, fontSize = 11.sp, modifier = Modifier.width(78.dp))
                for (s in 0 until 16) {
                    val on = grid[r][s]
                    val now = currentStep == s
                    Box(
                        Modifier
                            .size(20.dp)
                            .padding(1.dp)
                            .background(if (on) KeyjamColors.NeonGreen else KeyjamColors.PadOff, RoundedCornerShape(3.dp))
                            .border(2.dp, if (now) KeyjamColors.NeonCyan else Color.Transparent, RoundedCornerShape(3.dp))
                            .clickable(role = Role.Checkbox) { grid[r][s] = !grid[r][s] }
                            .semantics {
                                contentDescription = "${drum.name.lowercase()} step ${s + 1}"
                                stateDescription = if (on) "on" else "off"
                            }
                    )
                }
            }
        }

        Spacer(Modifier.height(12.dp))
        Text(
            "Pinned phrases",
            color = KeyjamColors.NeonOrange,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.semantics { heading() }
        )
        pins.toList().forEach { pin ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                TextButton(
                    onClick = { text = pin; playPhrase(pin) },
                    modifier = Modifier.semantics { contentDescription = "Play pinned phrase $pin" }
                ) { Text(pin, color = KeyjamColors.Text) }
                TextButton(onClick = { pins.remove(pin) }) { Text("Unpin") }
            }
        }
        TextButton(
            onClick = { if (text.isNotBlank() && text !in pins) pins.add(text) },
            enabled = text.isNotBlank()
        ) { Text("Pin current text") }

        Spacer(Modifier.height(12.dp))
        Text(
            "Sound pads",
            color = KeyjamColors.NeonCyan,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.semantics { heading() }
        )
        val pads = listOf("a", "e", "i", "o", "u", "k", "m", "s") + (0..9).map { it.toString() }
        LazyVerticalGrid(
            columns = GridCells.Adaptive(64.dp),
            modifier = Modifier.height(260.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            items(pads) { p ->
                val isDigit = p[0].isDigit()
                Button(
                    onClick = { SynthEngine.playChar(p[0]) },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = KeyjamColors.PadOff,
                        contentColor = if (isDigit) KeyjamColors.NeonOrange else KeyjamColors.NeonGreen,
                    ),
                    modifier = Modifier.semantics {
                        contentDescription = if (isDigit) "Drum pad $p" else "Note pad ${p.uppercase()}"
                        stateDescription = if (isDigit) "drum hit" else "pentatonic note"
                        role = Role.Button
                    }
                ) { Text(p.uppercase(), fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold) }
            }
        }
    }
}

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            KeyjamTheme {
                val context = LocalContext.current
                var studioName by remember { mutableStateOf(StudioName.load(context)) }
                // Keep the window/task title in step with the studio name.
                LaunchedEffect(studioName) { title = studioName }
                KeyjamStudioScreen(
                    studioName = studioName,
                    onStudioNameChange = { new ->
                        StudioName.save(context, new)
                        studioName = StudioName.normalize(new)
                    },
                )
            }
        }
    }

    override fun onDestroy() {
        SynthEngine.release()
        super.onDestroy()
    }
}
