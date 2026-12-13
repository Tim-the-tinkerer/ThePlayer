# The Player

A Mac app that plays audio and video. FFmpeg demuxes the file and decodes each stream. Pictures are drawn at their own size. Samples are played at the file's sample rate. The Player does not encode, and it does not write a new file.

Stereo float is what Core Audio receives. A mono file is played in both speakers, and a surround file is mixed down for a stereo device. That mix is not saved. The window converts each picture to the display's pixel layout. That conversion is not saved.

Build with Xcode. The first build compiles a decode-only FFmpeg into `ThirdParty/ffmpeg` and links that. The downloaded source and its build tree are removed once those libraries are installed. Moving the project builds them again, because the cached libraries remember the directory where they were compiled. Encoders such as x264, x265, and SVT-AV1 are left out. Decoders, VideoToolbox, and the resampler stay.

```
./build-app.sh
```

`./build-app.sh --no-launch` builds `ThePlayer.app` without opening it. The app bundles the libraries it was linked against, so it does not need Homebrew on the PATH to play a file.

```
ThePlayer --probe FILE
ThePlayer --decode FILE --seconds 5
ThePlayer --self-test
```

Space plays and pauses. Left and right seek five seconds, or thirty with Shift. Up and down change the volume. M mutes. S hides subtitles. F fills the screen. In full screen the controls hide after the pointer rests, and come back when it moves. L shows the playlist. Click the picture to play or pause. Double-click it for full screen.

A subtitle file with the same name is used on its own. `Movie.webm` picks up `Movie.en.vtt`, `Movie.srt`, or `Movie.ass`. Drop a subtitle file onto the window, or choose Playback → Subtitles → Open Subtitle File…, to load a different one. Text tracks inside the file are read the same way. The words are drawn on the picture. Nothing is written back.

The decoder set is whatever this FFmpeg build includes. H.264, HEVC, and the other codecs VideoToolbox accepts are decoded there first. A codec it refuses is decoded in software. The picture on screen is still the file's own frame, converted for the display and not saved. Picture-based subtitles, such as DVD or PGS bitmaps, are not drawn.

A file with more than one audio track shows them under Playback → Audio, and on the waveform button beside the volume slider. The chosen track is decoded. Nothing is written back.

The Player is free software under the GNU General Public License, version 3 or later. See [LICENSE](LICENSE). The bundled FFmpeg libraries keep their own licenses.
