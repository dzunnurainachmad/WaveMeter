# WaveMeter — macOS Audio Meter & Waveform

Aplikasi native macOS (Swift + SwiftUI + Metal GPU + CoreAudio) untuk memantau **Audio Level Meter**, **LUFS (ITU-R BS.1770-4)**, dan **Real-Time Waveform** secara presisi dan hemat CPU pada 60 FPS VSync.

![WaveMeter Screenshot](assets/screenshot.png)

## Fitur Utama

- **System Audio Capture (macOS 14.2+)** via CoreAudio Process Tap — langsung menangkap audio dari Mac secara *bit-exact* (tanpa BlackHole). Pada audio interface multi-channel (> 2 output, mis. Audient iD14 6ch), otomatis melakukan native device-stream tap di **0.0 dB unity** tanpa atenuasi downmix `-6 dB` dan dilengkapi pemilih routing pasangan channel (`All`, `1–2`, `3–4`, dst.).
- **Hardware & Virtual Input Support** — mendukung mikrofon internal, USB audio interface, maupun perangkat virtual (seperti BlackHole).
- **Demo Test Signal** — generator sinyal stereo bawaan untuk uji visualisasi & kalibrasi kapan saja.
- **Metal GPU Renderer (60 FPS VSync + 4× MSAA)**:
  - **Waveform** (`⌘1`): Scrolling waveform dengan gradien warna dBFS di GPU, kurva halus (*Chaikin smoothing*), inti RMS, dan penanda clip.
  - **Stereo L/R** (`⌘2`): Tampilan terpisah channel Left dan Right.
  - **Oscilloscope** (`⌘3`): Tampilan gelombang real-time dengan rising-edge zero-crossing trigger.
  - Menggunakan **SPSC Audio Ring Buffer** (zero dropped buffers), **Adaptive Jitter Buffer** (`22–120 ms` otomatis menyesuaikan burst perangkat), dan **on-chip `.memoryless` 4× MSAA** di Apple Silicon.
- **Pro Stereo Level Meter & Loudness (LUFS)**:
  - **LUFS M** (`400 ms`), **LUFS S** (`3.0 s`), dan **LUFS I** (*Integrated* gated `-70 LUFS` / `-10 LU`) sesuai standar **ITU-R BS.1770-4 / EBU R128**.
  - Bar vertikal **L / R** berbasis GPU `CALayer` (0% CPU bitmap redraw) menampilkan **Peak**, **RMS**, dan **Peak Hold** (`2s` atau `∞`).
  - Deteksi **CLIP** standar DAW (`> +0.01 dBFS` float overload atau `≥ 3` sample berturut-turut di `0.0 dBFS`), **Phase Correlation Meter** (`-1` s.d. `+1`), dan **Crest Factor**.
- **Kontrol Studio & Efisiensi Daya**:
  - **Freeze / Resume** (`Space`), **Reset Peak/Clip/LUFS I** (`R`), **Clear History** (`⌘K`), dan **Always on Top** (`⌘T`).
  - Time Window (`2s`, `5s`, `10s`, `30s`), Vertical Gain (`1x`, `2x`, `4x`), dan 3 tema warna (**Emerald**, **Cyan**, **Amber**).
  - Otomatis *idle* saat hening dan *pause* render saat jendela tersembunyi/minimize.

## Build & Jalankan

```bash
# Jalankan 13 unit test DSP
swift test

# Build macOS .app bundle
./build_app.sh

# Buka aplikasi
open build/WaveMeter.app
```
