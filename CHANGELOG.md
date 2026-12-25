# Changelog

## 1.0.14

- The equalizer starts flat. A preset is saved only after you choose one.

## 1.0.13

- Playback → Equalizer, and the EQ button, use Sonora's ten bands and presets. Gains run from −12 dB to +12 dB and are kept for the next launch.

## 1.0.12

- File → Get Info shows the current file: its size, codec, frame rate, data rate, and the rest of the playback details.

## 1.0.11

- A hardware picture advances. The screen was keeping the first frame because each new frame was drawn into the same image.

## 1.0.10

- High frame rate video keeps up with its audio. Frames closer than one screen refresh are skipped. A hardware picture is drawn from the decoder's own buffer instead of a full-size CPU copy.

## 1.0.9

- Cached FFmpeg libraries are rebuilt when the project moves. Their install names point at the directory where they were compiled. The app bundle still loads its own copies with relative paths.
- Choosing another audio track after a short soundtrack has finished returns playback to that track's clock.

## 1.0.8

- When the audio ends before the picture, playback follows the host clock. It no longer waits for the decoder to reach the end of the file.
- The FFmpeg location in the package manifest follows the project directory.
- The FFmpeg source archive and build tree are removed after the libraries are installed.

## 1.0.7

- H.264, HEVC, VP9, AV1, and the other codecs VideoToolbox accepts are decoded there. The software decoder is used when VideoToolbox refuses the stream.
- Playback → Audio, and the waveform button, choose another audio track.
- Opening a silent video releases the previous file's audio engine.
- A video whose audio ends early keeps only a few pictures in memory.
- A volume of zero is restored on the next launch. Muting does not save over it.
- The bundled FFmpeg is built for playback. Encoder libraries such as x264, x265, and SVT-AV1 are not included.

## 1.0.6

- Licensed under the GNU GPL, version 3 or later.
- A video opened after a song no longer keeps playing that song.
- The full-screen bar still hides on a later visit, and a click brings it back.
- A subtitle line that says "dialogue:" is still shown.
- Subtitle names stay distinct when a file and an embedded track share a language.
- A picture whose size does not fit in memory is skipped instead of crashing.
- The time slider stays in range when playback runs past the reported duration.

## 1.0.5

- A volume of zero is remembered.
- Embedded subtitles stay when a subtitle file is found as well.
- A file that cannot be opened does not keep the clock running.
- Arrow keys and the space bar stay with an open menu.
- Pictures that arrive out of time order are shown in time order.
- An upright display matrix is kept when a file also has a rotate tag.
- Artwork with partial transparency keeps its color.

## 1.0.4

- In full screen the controls hide after the pointer rests, and return when it moves.

## 1.0.3

- Embedded artwork fills the playback area. The whole picture stays visible, letterboxed the same way video is.

## 1.0.2

- Subtitles from a matching file beside the video, such as Name.en.vtt, and from a text track inside the file.
- S or the CC menu hides them. Open Subtitle File… loads a VTT, SRT, or ASS file.

## 1.0.1

- Opening a file no longer aborts when the mixer refuses an interleaved stereo connection.

## 1.0.0

- Direct FFmpeg decode of audio and video.
- Playback sends pictures to the window and samples to the speakers.
- Open, drop, playlist, seek, volume, and full screen.
