# mpv-canvas.el

Watch video inside an Emacs buffer, played by mpv.

libmpv runs inside Emacs and draws each frame straight into an Emacs 32 canvas image. mpv still does everything it normally does: every codec, hardware decoding, subtitles, the on-screen controller, audio and A/V sync. Your mpv.conf and input.conf apply, and mpv's keys work in the video buffer.

## Requirements

- To play: a graphical Emacs with canvas images (Emacs 32; they landed in Emacs master in July 2026). The package installs on any Emacs 27.1 or newer; `mpv-canvas-available-p` says whether this Emacs can play, by checking for canvas images rather than a version number, so packages can fall back to an mpv window
- mpv with libmpv and its headers (the `mpv` package on Arch; `libmpv-dev` on Debian/Ubuntu)
- A C compiler, `make` and `pkg-config`
- Optional: [yt-dlp](https://github.com/yt-dlp/yt-dlp), to play videos from YouTube and the many other sites it supports

That is all. The first time you play something, mpv-canvas builds its small C module (`native/mpv-canvas.so`) by itself, and rebuilds it whenever the source changes after an update. There is nothing to run by hand.

> **Known good commit (December 2026):** current Emacs master has a regression on Cairo builds (we hit it on pgtk/Wayland) where canvas images stop updating: frames arrive, but the screen keeps showing a stale snapshot or noise. It came in with commit `c9f0656d475` ("Improve performance when working with large images in Cairo", November 21, 2026), which caches a copy of each image that canvas updates never refresh. Until it is fixed upstream, build master at the commit just before it, which is tested and works with mpv-canvas (and with [embr](https://github.com/emacs-os/embr.el)'s canvas backend):
>
> ```sh
> git checkout 0f36c102a857239f4d04364b64d48f800215bbbe
> ```
>
> Emacs 32 is still in development, and this is exactly the kind of bug that gets fixed long before a release, so expect canvas to work on plain master again well before Emacs 32 ships.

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

`M-x mpv-canvas-open` plays a file in a new buffer; in Dired it offers the file at point. The video fills the window and follows it when you resize or split.

`M-x mpv-canvas-open-url` plays a URL: a media file or stream, or a web page with a video on it, such as a YouTube link. It offers the URL at point, or the last one you killed or copied. For web pages mpv runs yt-dlp, when it is installed, so anything yt-dlp can play works here.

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
| `mpv-canvas-ytdl-format` | `"bestvideo[height<=?1080]+bestaudio/best"` | yt-dlp format for web videos; frames are drawn in software, so it stops at 1080p. Wins over `ytdl-format` in mpv.conf; `nil` uses mpv.conf's, or mpv's default |
| `mpv-canvas-ytdl-options` | `nil` | Options for yt-dlp as `(OPTION . VALUE)` strings, each passed as `--OPTION=VALUE` (or `--OPTION` when VALUE is `""`) |

For example, to use your browser's YouTube login and English subtitles:

```elisp
(setq mpv-canvas-ytdl-options '(("cookies-from-browser" . "firefox")
                                ("sub-langs" . "en.*")))
```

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
- **"could not play ..."**: mpv could not open it. For a web page, check that yt-dlp is installed and up to date (`yt-dlp -U`, or your package manager), and that `yt-dlp URL` works in a shell; sites change often and yt-dlp follows them.
- **"loaded module is version X, need Y; restart Emacs"**: Emacs cannot unload a module, so after an update that changed the module, restart Emacs once.
- **The picture freezes or shows noise on pgtk/Wayland**: this is the Emacs master canvas regression on Cairo builds; build Emacs at the known good commit under [Requirements](#requirements).

## How it works

mpv decodes and renders with its software render API, writing each frame straight into the canvas pixel buffer (about 1 ms per 1080p frame). mpv runs on its own threads and never calls into Emacs. When a frame or event is ready it writes one byte to a pipe; the pipe's process filter then renders the frame and handles the events on Emacs's main thread. There is no polling, and Emacs is never blocked waiting for a frame.

## License

GPL-3.0-or-later.
