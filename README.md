# mpv-canvas.el

Watch video inside an Emacs buffer, played by mpv.

libmpv runs inside Emacs and draws each frame straight into an Emacs 32 canvas image. mpv still does everything it normally does: every codec, hardware decoding, subtitles, the on-screen controller, audio and A/V sync. Your mpv.conf and input.conf apply, and mpv's keys work in the video buffer.

## Requirements

- To play: a graphical Emacs with canvas images (Emacs 32; they landed in Emacs master in July 2026). The package installs on any Emacs 27.1 or newer; `mpv-canvas-available-p` says whether this Emacs can play, by checking for canvas images rather than a version number, so packages can fall back to an mpv window
- mpv with libmpv and its headers (the `mpv` package on Arch; `libmpv-dev` on Debian/Ubuntu)
- A C compiler, `make` and `pkg-config`

That is all. The first time you play something, mpv-canvas builds its small C module (`native/mpv-canvas.so`) by itself, and rebuilds it whenever the source changes after an update. There is nothing to run by hand.

## Installation

**Elpaca**

```elisp
(use-package mpv-canvas
  :ensure (:host github :repo "emacs-os/mpv-canvas"
           :files ("*.el" "native/*.c" "native/Makefile"))
  :defer t)
```

**straight.el**

```elisp
(use-package mpv-canvas
  :straight (:host github :repo "emacs-os/mpv-canvas"
             :files ("*.el" "native/*.c" "native/Makefile"))
  :defer t)
```

The `:files` list matters: the module is built from `native/`.

## Usage

`M-x mpv-canvas-open` plays a file or URL in a new buffer. The video fills the window and follows it when you resize or split.

In the video buffer, keys and the mouse go to mpv, so its default bindings apply:

| Key | Action |
|-----|--------|
| `SPC` | Pause / play |
| `LEFT` / `RIGHT` | Seek 5 seconds |
| `UP` / `DOWN` | Seek 1 minute |
| `<` / `>` | Previous / next in the playlist |
| `9` / `0`, `m` | Volume down / up, mute |
| `j`, `#` | Next subtitle, next audio track |
| `[` / `]` | Slower / faster |
| `f`, double-click | Fullscreen (the video takes the whole frame) |
| `ESC` | Leave fullscreen |
| `q` | Quit (the buffer closes) |
| right-click | Pause / play |
| mouse wheel | Volume |
| mouse | On-screen controller (move the mouse over the video) |
| `F8` / `F9` | Show the playlist / the audio and subtitle tracks |

`C-x`, `M-x`, `C-g`, `C-h` and the other function keys stay with Emacs; `F11` fullscreens the frame as usual, and the video follows. The mode line shows playing/paused and the time. Killing the buffer stops playback.

### With jellyfin-emms-mpv

[jellyfin-emms-mpv](https://github.com/emacs-os/jellyfin-emms-mpv.el) plays movies and shows in Emacs instead of a separate mpv window:

```elisp
(setq jellyfin-video-player 'canvas)   ; or 'auto (default) or 'external
```

That is the default (`'auto`) wherever mpv-canvas can play, and jellyfin-emms-mpv falls back to the mpv window elsewhere. Resume positions, progress reports and Continue Watching work exactly as with the mpv window.

## Options

| Variable | Default | Description |
|----------|---------|-------------|
| `mpv-canvas-options` | `(("hwdec" . "auto-copy"))` | Extra mpv options as `(NAME . VALUE)` strings, like `--NAME=VALUE` on mpv's command line |
| `mpv-canvas-mouse-bindings` | right-click pause, wheel volume | mpv commands for mouse keys, as `(MPV-KEY . MPV-COMMAND)`; `nil` leaves the mouse to mpv's defaults and your input.conf |
| `mpv-canvas-kill-buffer-on-exit` | `t` | Close the video buffer when playback ends |

## For programs

```elisp
(let ((player (mpv-canvas-play '("a.mkv" "b.mkv")
                               :options '(("start" . "90"))
                               :on-exit (lambda (_p) (message "done")))))
  (mpv-canvas-command player "seek" "60" "relative")
  (mpv-canvas-get-property player "playback-time")
  (mpv-canvas-quit player))
```

mpv options such as `input-ipc-server` work as usual, so code that already talks to mpv over its JSON IPC socket keeps working.

## Troubleshooting

- **"needs a graphical Emacs 32 or newer with canvas images"**: run a graphical Emacs built from master (for example `emacs-git` on Arch).
- **"libmpv not found by pkg-config"**: install mpv's development files.
- **The build failed**: the `*mpv-canvas-build*` buffer has the compiler output.
- **"loaded module is version X, need Y; restart Emacs"**: Emacs cannot unload a module, so after an update that changed the module, restart Emacs once.
- **The picture freezes or shows noise on pgtk/Wayland**: this is the Emacs master canvas regression on Cairo builds described in [embr's README](https://github.com/emacs-os/embr.el#native-canvas-rendering-emacs-32). Build Emacs from the known good commit listed there.

## How it works

mpv decodes and renders with its software render API, writing each frame straight into the canvas pixel buffer (about 1 ms per 1080p frame). mpv runs on its own threads and never calls into Emacs. When a frame or event is ready it writes one byte to a pipe; the pipe's process filter then renders the frame and handles the events on Emacs's main thread. There is no polling, and Emacs is never blocked waiting for a frame.

## License

GPL-3.0-or-later.
