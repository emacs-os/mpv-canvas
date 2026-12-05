;;; mpv-canvas.el --- Play video with mpv inside an Emacs buffer  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Schaefers

;; Author: Adam Schaefers
;; Version: 0.2.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: multimedia, video
;; URL: https://github.com/emacs-os/mpv-canvas

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; mpv, rendered inside an Emacs buffer.  libmpv runs inside Emacs
;; and draws each video frame straight into the pixel buffer of an
;; Emacs 32 canvas image, through a small C module that is built
;; automatically the first time it is needed (and rebuilt whenever
;; its source changes).  mpv still does everything else: codecs,
;; hardware decoding, subtitles, the OSD and on-screen controller,
;; audio and A/V sync.  Keys and the mouse in the video buffer go to
;; mpv, so its usual bindings work (SPC, arrows, j, #, q, ...).
;;
;;   M-x mpv-canvas-open    play a file or URL
;;
;; It installs on any Emacs but only plays where canvas images exist:
;; `mpv-canvas-available-p' tells, by feature rather than version, so a
;; package can fall back to an mpv window elsewhere.
;;
;; Programs use `mpv-canvas-play', which returns a player object, and
;; `mpv-canvas-command', `mpv-canvas-get-property' and
;; `mpv-canvas-quit' on it.  mpv options such as `input-ipc-server'
;; work as usual, so code that talks to mpv over its JSON IPC socket
;; keeps working unchanged.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup mpv-canvas nil
  "Play video with mpv inside an Emacs buffer."
  :group 'multimedia
  :prefix "mpv-canvas-")

(defcustom mpv-canvas-options '(("hwdec" . "auto-copy"))
  "Extra mpv options, an alist of (NAME . VALUE) strings.
They are set before mpv starts, like --NAME=VALUE on mpv's command
line, and override the defaults this package sets.  mpv also reads
your mpv.conf and input.conf."
  :type '(alist :key-type string :value-type string))

(defcustom mpv-canvas-kill-buffer-on-exit t
  "Non-nil means kill the video buffer when playback ends."
  :type 'boolean)

(defcustom mpv-canvas-mouse-bindings
  '(("MBTN_RIGHT" . "cycle pause")
    ("WHEEL_UP" . "add volume 2")
    ("WHEEL_DOWN" . "add volume -2"))
  "mpv bindings for mouse buttons, as (MPV-KEY . MPV-COMMAND) strings.
They replace mpv's defaults (a context menu on the right button, seeking
on the wheel) and any binding for the same key in your input.conf.  Set
to nil to leave all mouse keys to mpv and input.conf.  Double-clicking
the video toggles fullscreen regardless."
  :type '(alist :key-type string :value-type string))

(defcustom mpv-canvas-ytdl-format "bestvideo[height<=?1080]+bestaudio/best"
  "yt-dlp format for videos on web pages, or nil to leave it to mpv.
Frames are drawn in software, so the default stops at 1080p: 4K costs
four times as much for a picture shown in a window.  The value uses
yt-dlp's format syntax and wins over ytdl-format in mpv.conf; nil keeps
mpv.conf's, or mpv's own default (the best there is)."
  :type '(choice (string :tag "yt-dlp format")
                 (const :tag "mpv.conf or mpv's default" nil)))

(defcustom mpv-canvas-ytdl-options nil
  "Options for yt-dlp, an alist of (OPTION . VALUE) strings.
Whenever mpv runs yt-dlp for a web page, each is passed on as
--OPTION=VALUE, or as --OPTION when VALUE is empty.  For example:

  ((\"cookies-from-browser\" . \"firefox\")
   (\"sub-langs\" . \"en.*\"))

They are added to any ytdl-raw-options in mpv.conf."
  :type '(alist :key-type string :value-type string))

(defconst mpv-canvas--base-options
  '(("config" . "yes")                  ; read mpv.conf, input.conf, scripts
    ("input-default-bindings" . "yes")  ; mpv's usual keys
    ("osc" . "yes")                     ; on-screen controller
    ("idle" . "once")                   ; quit when the playlist ends
    ("audio-client-name" . "emacs"))
  "mpv options set for every player before `mpv-canvas-options'.")

(defconst mpv-canvas--module-version "0.1.0"
  "Version of the C module this file expects.")

(defvar mpv-canvas--directory
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory this file was loaded from.")

;;;; The C module

(declare-function mpv-canvas--create "mpv-canvas-module")
(declare-function mpv-canvas--attach "mpv-canvas-module")
(declare-function mpv-canvas--poll "mpv-canvas-module")
(declare-function mpv-canvas--command "mpv-canvas-module")
(declare-function mpv-canvas--get-property "mpv-canvas-module")
(declare-function mpv-canvas--set-property "mpv-canvas-module")
(declare-function mpv-canvas--observe "mpv-canvas-module")
(declare-function mpv-canvas--destroy "mpv-canvas-module")
(declare-function mpv-canvas--module-version "mpv-canvas-module")
(declare-function dired-get-filename "dired" (&optional localp no-error-if-not-filep))

(defun mpv-canvas--source-dir ()
  "Return the directory holding the module source.
Resolves symlinks, so this finds the source repository when a
package manager links this file into a build directory."
  (file-name-directory
   (file-truename (expand-file-name "mpv-canvas.el" mpv-canvas--directory))))

(defun mpv-canvas--include-dir ()
  "Return the directory holding the running Emacs's `emacs-module.h', or nil."
  (cl-some (lambda (dir)
             (and dir
                  (file-exists-p (expand-file-name "emacs-module.h" dir))
                  (directory-file-name dir)))
           (list (expand-file-name "../../../../include" data-directory)
                 (and (stringp source-directory)
                      (expand-file-name "src" source-directory)))))

(defun mpv-canvas--emacs-supported-p ()
  "Return t if this Emacs can show canvas images and load modules."
  (and module-file-suffix
       (display-graphic-p)
       (image-type-available-p 'canvas)
       (fboundp 'canvas-refresh)
       t))

(defun mpv-canvas--module-file ()
  "Return the file name of the built module."
  (expand-file-name (concat "native/mpv-canvas" (or module-file-suffix ".so"))
                    (mpv-canvas--source-dir)))

(defun mpv-canvas--module-current-p ()
  "Return t if the built module exists and is newer than its source."
  (let* ((so (mpv-canvas--module-file))
         (native-dir (file-name-directory so)))
    (and (file-exists-p so)
         (not (file-newer-than-file-p
               (expand-file-name "mpv-canvas.c" native-dir) so))
         (not (file-newer-than-file-p
               (expand-file-name "Makefile" native-dir) so)))))

(defun mpv-canvas--can-build-p ()
  "Return t if make and libmpv's development files are available."
  (and (executable-find "make")
       (executable-find "pkg-config")
       (eql 0 (call-process "pkg-config" nil nil nil "--exists" "mpv"))))

;;;###autoload
(defun mpv-canvas-available-p ()
  "Return t if video can play inside this Emacs.
Checks features, not versions: a graphical frame, canvas images (with
`canvas-refresh'), dynamic modules, and either a current built module
or the tools to build it (make, pkg-config and libmpv)."
  (and (mpv-canvas--emacs-supported-p)
       (or (featurep 'mpv-canvas-module)
           (mpv-canvas--module-current-p)
           (mpv-canvas--can-build-p))
       t))

(defun mpv-canvas--build (native-dir)
  "Build the module in NATIVE-DIR; return nil or a failure description."
  (cond
   ((not (executable-find "make"))
    "make not found; install a C compiler and make")
   ((not (eql 0 (call-process "pkg-config" nil nil nil "--exists" "mpv")))
    "libmpv not found by pkg-config; install mpv with its headers")
   (t
    (message "mpv-canvas: building the C module...")
    (let* ((buf (get-buffer-create "*mpv-canvas-build*"))
           (include (mpv-canvas--include-dir))
           (args (append (list "-C" native-dir)
                         (and include (list (concat "EMACS_INCLUDE=" include)))))
           (ret (progn
                  (with-current-buffer buf
                    (let ((inhibit-read-only t))
                      (erase-buffer)
                      (insert "make " (mapconcat #'identity args " ") "\n")))
                  (apply #'call-process "make" nil buf nil args))))
      (if (eql ret 0)
          (progn (message "mpv-canvas: building the C module...done") nil)
        (format "building the C module failed (exit %s); see buffer %s"
                ret (buffer-name buf)))))))

(defun mpv-canvas--ensure-module ()
  "Build the C module if needed and load it, or signal a clear error."
  (unless (featurep 'mpv-canvas-module)
    (unless (mpv-canvas--emacs-supported-p)
      (user-error "mpv-canvas needs a graphical Emacs 32 or newer with canvas images"))
    (let* ((so (mpv-canvas--module-file))
           (native-dir (file-name-directory so))
           (src (expand-file-name "mpv-canvas.c" native-dir)))
      (unless (file-exists-p src)
        (user-error "mpv-canvas: module source %s not found" src))
      ;; Emacs cannot unload a module, so rebuild before loading it.
      (unless (mpv-canvas--module-current-p)
        (when-let* ((failure (mpv-canvas--build native-dir)))
          (user-error "mpv-canvas: %s" failure)))
      (module-load so)))
  (unless (equal (mpv-canvas--module-version) mpv-canvas--module-version)
    (user-error "mpv-canvas: loaded module is version %s, need %s; restart Emacs"
                (mpv-canvas--module-version) mpv-canvas--module-version)))

;;;; Players

(cl-defstruct (mpv-canvas-player (:constructor mpv-canvas--make-player)
                                 (:copier nil))
  "One mpv instance shown in one buffer."
  handle buffer process canvas (canvas-count 0) on-exit title
  paused time duration exited
  ;; What was asked to play: a list of files, or a playlist file.
  source
  ;; While fullscreen: (WINDOW-CONFIGURATION . FRAME-FULLSCREEN-PARAMETER)
  ;; to restore afterwards.
  fullscreen)

(defvar-local mpv-canvas--player nil
  "The `mpv-canvas-player' shown in this buffer.")

(defun mpv-canvas--alive-p (player)
  "Return t if PLAYER's mpv is still running."
  (and (mpv-canvas-player-p player)
       (not (mpv-canvas-player-exited player))))

(defun mpv-canvas--check (player)
  "Signal an error unless PLAYER is running; return its handle."
  (unless (mpv-canvas--alive-p player)
    (error "mpv-canvas: player has exited"))
  (mpv-canvas-player-handle player))

(defun mpv-canvas-command (player &rest args)
  "Run the mpv command ARGS (strings) in PLAYER and return its result."
  (mpv-canvas--command (mpv-canvas--check player)
                       (mapcar (lambda (a) (if (stringp a) a (format "%s" a)))
                               args)))

(defun mpv-canvas-get-property (player name)
  "Return the mpv property NAME of PLAYER, or nil if it is unavailable."
  (mpv-canvas--get-property (mpv-canvas--check player) name))

(defun mpv-canvas-set-property (player name value)
  "Set the mpv property NAME of PLAYER to VALUE (a string or number)."
  (mpv-canvas--set-property (mpv-canvas--check player) name
                            (if (stringp value) value (format "%s" value))))

(defun mpv-canvas--window (player)
  "Return a visible window showing PLAYER's buffer, or nil."
  (let ((buf (mpv-canvas-player-buffer player)))
    (and (buffer-live-p buf) (get-buffer-window buf 'visible))))

(defun mpv-canvas--window-size (window)
  "Return the body size of WINDOW in pixels as (WIDTH . HEIGHT)."
  (cons (max 16 (window-body-width window t))
        (max 16 (window-body-height window t))))

(defun mpv-canvas--set-canvas (player width height)
  "Give PLAYER a new WIDTH x HEIGHT canvas and show it in its buffer.
Each canvas gets a fresh `:id', so Emacs allocates a new pixel buffer;
the old one is flushed from the image cache so it can be freed."
  (let ((old (mpv-canvas-player-canvas player))
        (canvas `(image :type canvas
                        :id ,(make-symbol
                              (format "mpv-canvas-%d"
                                      (cl-incf (mpv-canvas-player-canvas-count
                                                player))))
                        :data-width ,width
                        :data-height ,height)))
    (setf (mpv-canvas-player-canvas player) canvas)
    (with-current-buffer (mpv-canvas-player-buffer player)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize " " 'display canvas 'pointer 'arrow))
        (goto-char (point-min))))
    (when old
      (image-flush old t))))

(defun mpv-canvas--fit (player)
  "Resize PLAYER's canvas to its window and redraw; return t if resized."
  (when-let* ((window (mpv-canvas--window player)))
    (let* ((size (mpv-canvas--window-size window))
           (canvas (mpv-canvas-player-canvas player)))
      (unless (and canvas
                   (= (car size) (plist-get (cdr canvas) :data-width))
                   (= (cdr size) (plist-get (cdr canvas) :data-height)))
        (mpv-canvas--set-canvas player (car size) (cdr size))
        t))))

(defun mpv-canvas--handle-event (player event)
  "Update PLAYER from the mpv EVENT plist."
  (pcase (plist-get event :event)
    ("property-change"
     (let ((data (plist-get event :data)))
       (pcase (plist-get event :name)
         ("pause" (setf (mpv-canvas-player-paused player) data))
         ("playback-time" (setf (mpv-canvas-player-time player) data))
         ("duration" (setf (mpv-canvas-player-duration player) data))
         ("media-title"
          (setf (mpv-canvas-player-title player) (mpv-canvas--safe-title data))
          (mpv-canvas--update-buffer-name player))
         ("fullscreen" (mpv-canvas--set-fullscreen player data)))
       (force-mode-line-update)))
    ("end-file"
     ;; Without this a file or URL that fails to load just closes the
     ;; buffer, and the reason is lost.
     (when (equal (plist-get event :reason) "error")
       (message "mpv-canvas: could not play %s (%s)"
                (mpv-canvas--failed-name player)
                (plist-get event :error))))
    ("shutdown" (mpv-canvas--finish player))))

(defun mpv-canvas--failed-name (player)
  "Return a name for what PLAYER failed to play, for an error message.
A single file or URL names itself, without its query string, which may
hold a token; a playlist goes by its title."
  (let ((source (mpv-canvas-player-source player)))
    (cond ((stringp source) (abbreviate-file-name source))
          ((and (consp source) (null (cdr source)))
           (mpv-canvas--safe-title (car source)))
          (t (or (mpv-canvas-player-title player) "the playlist")))))

(defun mpv-canvas--wakeup (player &optional force)
  "Render PLAYER's pending frame and handle its events.
Called from the pipe process filter whenever mpv signals.  With FORCE
non-nil, redraw the current frame even when mpv has no new one."
  (when (mpv-canvas--alive-p player)
    (let* ((canvas (and (mpv-canvas--window player)
                        (mpv-canvas-player-canvas player)))
           (events (mpv-canvas--poll (mpv-canvas-player-handle player)
                                     canvas force)))
      (dolist (event events)
        (when (mpv-canvas--alive-p player)
          (mpv-canvas--handle-event player event))))))

(defun mpv-canvas--set-fullscreen (player on)
  "Show PLAYER's video fullscreen when ON is non-nil, else restore.
mpv's own `fullscreen' property drives this, so its f and ESC keys and
a double click all work the same way: the video window takes the whole
frame, the frame goes fullscreen and the mode line hides."
  (let ((buf (mpv-canvas-player-buffer player))
        (saved (mpv-canvas-player-fullscreen player)))
    (cond
     ((and on (not saved) (buffer-live-p buf))
      (let* ((window (or (get-buffer-window buf) (selected-window)))
             (frame (window-frame window)))
        (setf (mpv-canvas-player-fullscreen player)
              (cons (current-window-configuration frame)
                    (frame-parameter frame 'fullscreen)))
        (select-window window)
        (switch-to-buffer buf nil t)
        (delete-other-windows window)
        (with-current-buffer buf
          (setq mode-line-format nil))
        (set-frame-parameter frame 'fullscreen 'fullboth)))
     ((and (not on) saved)
      (setf (mpv-canvas-player-fullscreen player) nil)
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (kill-local-variable 'mode-line-format)))
      (let ((frame (window-configuration-frame (car saved))))
        (when (frame-live-p frame)
          (set-frame-parameter frame 'fullscreen (cdr saved))
          (set-window-configuration (car saved))))))))

(defun mpv-canvas-toggle-fullscreen ()
  "Toggle fullscreen video for the player in this buffer."
  (interactive)
  (when (mpv-canvas--alive-p mpv-canvas--player)
    (mpv-canvas-command mpv-canvas--player "cycle" "fullscreen")))

(defun mpv-canvas--finish (player &optional keep-buffer)
  "Stop PLAYER's mpv, free it, and run its exit function once.
With KEEP-BUFFER non-nil (the buffer is being killed already), leave
the buffer alone."
  (unless (mpv-canvas-player-exited player)
    (setf (mpv-canvas-player-exited player) t)
    (mpv-canvas--set-fullscreen player nil)
    (mpv-canvas--destroy (mpv-canvas-player-handle player))
    (let ((proc (mpv-canvas-player-process player))
          (buf (mpv-canvas-player-buffer player))
          (canvas (mpv-canvas-player-canvas player)))
      (when (process-live-p proc)
        (delete-process proc))
      (when canvas
        (image-flush canvas t))
      (when (and mpv-canvas-kill-buffer-on-exit (not keep-buffer)
                 (buffer-live-p buf))
        (with-current-buffer buf
          (setq mpv-canvas--player nil))
        (kill-buffer buf)))
    (when-let* ((fn (mpv-canvas-player-on-exit player)))
      (funcall fn player))))

(defun mpv-canvas-quit (player)
  "Stop PLAYER and close its buffer."
  (when (mpv-canvas--alive-p player)
    (mpv-canvas--finish player)))

(defun mpv-canvas--update-buffer-name (player)
  "Name PLAYER's buffer after its media title."
  (let ((buf (mpv-canvas-player-buffer player))
        (title (mpv-canvas-player-title player)))
    (when (and (buffer-live-p buf) (stringp title))
      (with-current-buffer buf
        (rename-buffer (format "*mpv: %s*" title) t)))))

(defun mpv-canvas--safe-title (title)
  "Return TITLE without a URL query string, or nil if TITLE is not a string.
When mpv has no real title it uses the end of the URL, and a query
string often carries an access token; it must not end up in buffer
and frame names."
  (when (stringp title)
    (replace-regexp-in-string "\\?[^?[:space:]]*=.*\\'" "" title)))

(defun mpv-canvas--format-time (secs)
  "Format SECS as H:MM:SS, or ?:??:?? when unknown."
  (if (numberp secs)
      (let ((s (floor secs)))
        (format "%d:%02d:%02d" (/ s 3600) (% (/ s 60) 60) (% s 60)))
    "?:??:??"))

(defun mpv-canvas--mode-line ()
  "Return the mode line state of this buffer's player."
  (let ((p mpv-canvas--player))
    (if (mpv-canvas--alive-p p)
        (format " %s %s/%s"
                (if (mpv-canvas-player-paused p) "paused" "playing")
                (mpv-canvas--format-time (mpv-canvas-player-time p))
                (mpv-canvas--format-time (mpv-canvas-player-duration p)))
      " exited")))

;;;###autoload
(cl-defun mpv-canvas-play (files &key options playlist on-exit
                                 (display-function #'pop-to-buffer-same-window))
  "Play FILES (a file name, URL or list of them) in a new Emacs buffer.
OPTIONS is an alist of (NAME . VALUE) mpv option strings, applied
after `mpv-canvas-options'.  PLAYLIST, if non-nil, is a playlist file
loaded instead of FILES.  ON-EXIT is called with the player when
playback ends.  DISPLAY-FUNCTION shows the new buffer.  Return the
`mpv-canvas-player'."
  (mpv-canvas--ensure-module)
  (let* ((files (if (listp files) files (list files)))
         (handle (mpv-canvas--create
                  (append mpv-canvas--base-options mpv-canvas-options options)))
         (buf (generate-new-buffer "*mpv*"))
         (player (mpv-canvas--make-player :handle handle :buffer buf
                                          :source (or playlist files)
                                          :on-exit on-exit)))
    (condition-case err
        (mpv-canvas--start player files playlist display-function)
      (error
       ;; Leave nothing behind: no mpv, no buffer, no exit callback.
       (setf (mpv-canvas-player-on-exit player) nil)
       (mpv-canvas--finish player)
       (signal (car err) (cdr err))))
    player))

(defun mpv-canvas--start (player files playlist display-function)
  "Show PLAYER's buffer with DISPLAY-FUNCTION and play FILES or PLAYLIST."
  (let ((handle (mpv-canvas-player-handle player))
        (buf (mpv-canvas-player-buffer player)))
    (with-current-buffer buf
      (mpv-canvas-mode)
      (setq mpv-canvas--player player))
    (funcall display-function buf)
    (unless (mpv-canvas--fit player)
      (mpv-canvas--set-canvas player 640 360))
    (setf (mpv-canvas-player-process player)
          (make-pipe-process :name "mpv-canvas" :buffer nil :noquery t
                             :coding 'binary
                             :filter (lambda (_proc _string)
                                       (mpv-canvas--wakeup player))))
    (dolist (prop '("pause" "playback-time" "duration" "media-title"
                    "fullscreen"))
      (mpv-canvas--observe handle 0 prop))
    (pcase-dolist (`(,key . ,command) mpv-canvas-mouse-bindings)
      (mpv-canvas-command player "keybind" key command))
    (mpv-canvas--attach handle (mpv-canvas-player-process player))
    (mpv-canvas--apply-ytdl player)
    (if playlist
        (mpv-canvas-command player "loadlist" (expand-file-name playlist))
      (dolist (file files)
        (mpv-canvas-command player "loadfile" file "append-play")))
    ;; mpv would sit idle on an empty playlist; the mpv program quits.
    (when (eql 0 (mpv-canvas-get-property player "playlist-count"))
      (user-error "mpv-canvas: nothing to play"))))

(defun mpv-canvas--apply-ytdl (player)
  "Hand `mpv-canvas-ytdl-format' and `mpv-canvas-ytdl-options' to PLAYER.
They are set once mpv has started, so they win over mpv.conf."
  (when mpv-canvas-ytdl-format
    (mpv-canvas-set-property player "ytdl-format" mpv-canvas-ytdl-format))
  (pcase-dolist (`(,option . ,value) mpv-canvas-ytdl-options)
    ;; One pair at a time, so a value may contain commas.
    (mpv-canvas-command player "change-list" "ytdl-raw-options" "append"
                        (concat option "=" value))))

(defun mpv-canvas--url-p (string)
  "Return t if STRING is a URL."
  (and (string-match-p "\\`[a-z][a-z0-9+.-]*://[^[:space:]]+\\'" string) t))

(defun mpv-canvas--default-url ()
  "Return a URL to offer: the one at point, else the last one killed."
  (let ((kill (ignore-errors (string-trim (current-kill 0 t)))))
    (or (thing-at-point 'url t)
        (and kill (mpv-canvas--url-p kill) kill))))

;;;###autoload
(defun mpv-canvas-open (file)
  "Play FILE in an Emacs buffer.
In Dired the file at point is the default.  For a URL, use
`mpv-canvas-open-url'."
  (interactive
   (list (read-file-name "Play file: " nil
                         (and (derived-mode-p 'dired-mode)
                              (dired-get-filename nil t))
                         t)))
  (mpv-canvas-play (if (mpv-canvas--url-p file) file (expand-file-name file))))

;;;###autoload
(defun mpv-canvas-open-url (url)
  "Play URL in an Emacs buffer.
URL is a media file or stream, or a web page with a video on it:
YouTube and the many other sites yt-dlp supports.  mpv runs yt-dlp for
those when it is installed, with `mpv-canvas-ytdl-format' and
`mpv-canvas-ytdl-options'.  The default is the URL at point, else the
last one killed or copied."
  (interactive
   (let ((default (mpv-canvas--default-url)))
     (list (read-string (if default
                            (format "Play URL (default %s): " default)
                          "Play URL: ")
                        nil nil default))))
  (let ((url (string-trim url)))
    (unless (mpv-canvas--url-p url)
      (user-error "Not a URL: %s" url))
    (unless (or (executable-find "yt-dlp") (executable-find "youtube-dl"))
      (message "mpv-canvas: yt-dlp is not installed, so only media URLs play"))
    (mpv-canvas-play url)))

;;;; Input

(defun mpv-canvas--key-name (event)
  "Return the mpv name of key EVENT, or nil if it has none."
  (let ((mods (event-modifiers event))
        (base (event-basic-type event)))
    (cond
     ;; Plain and shifted characters: mpv names them by themselves.
     ((and (characterp event) (not (memq 'control mods)) (not (memq 'meta mods)))
      (pcase event
        (?\s "SPACE") (?# "SHARP") (?\r "ENTER") (?\t "TAB") (?\d "BS")
        (_ (char-to-string event))))
     (t
      (let ((name (pcase base
                    ('left "LEFT") ('right "RIGHT") ('up "UP") ('down "DOWN")
                    ('return "ENTER") ('tab "TAB") ('backspace "BS")
                    ('delete "DEL") ('insert "INS") ('home "HOME") ('end "END")
                    ('prior "PGUP") ('next "PGDWN") ('escape "ESC")
                    ((pred characterp) (char-to-string base))
                    ((pred symbolp)
                     (and (string-match "\\`f\\([0-9]+\\)\\'" (symbol-name base))
                          (upcase (symbol-name base)))))))
        (when name
          (concat (if (memq 'control mods) "Ctrl+" "")
                  (if (memq 'meta mods) "Alt+" "")
                  (if (and (memq 'shift mods) (not (characterp base))) "Shift+" "")
                  name)))))))

(defun mpv-canvas-send-key ()
  "Send the key just typed to mpv."
  (interactive)
  (when-let* ((player mpv-canvas--player)
              ((mpv-canvas--alive-p player))
              (name (mpv-canvas--key-name last-input-event)))
    (mpv-canvas-command player "keypress" name)))

(defun mpv-canvas--mouse-move (event)
  "Tell mpv where the mouse is, from mouse EVENT."
  (when-let* ((player mpv-canvas--player)
              ((mpv-canvas--alive-p player))
              (posn (event-start event))
              (xy (posn-object-x-y posn)))
    (mpv-canvas-command player "mouse" (car xy) (cdr xy))))

(defun mpv-canvas-mouse-move (event)
  "Forward mouse motion EVENT to mpv (for the on-screen controller)."
  (interactive "e")
  (mpv-canvas--mouse-move event))

(defun mpv-canvas-mouse-down (event)
  "Forward the press of mouse button EVENT to mpv."
  (interactive "e")
  (mpv-canvas--mouse-move event)
  (mpv-canvas-command mpv-canvas--player "keydown" "MBTN_LEFT"))

(defun mpv-canvas-mouse-up (event)
  "Forward the release of mouse button EVENT to mpv."
  (interactive "e")
  (mpv-canvas--mouse-move event)
  (mpv-canvas-command mpv-canvas--player "keyup" "MBTN_LEFT"))

(defun mpv-canvas-mouse-key (event)
  "Forward the mouse button or wheel EVENT to mpv as a key press."
  (interactive "e")
  (mpv-canvas--mouse-move event)
  (when-let* ((name (pcase (event-basic-type event)
                      ('mouse-2 "MBTN_MID") ('mouse-3 "MBTN_RIGHT")
                      ('wheel-up "WHEEL_UP") ('wheel-down "WHEEL_DOWN")
                      ('wheel-left "WHEEL_LEFT") ('wheel-right "WHEEL_RIGHT"))))
    (mpv-canvas-command mpv-canvas--player "keypress" name)))

(defvar mpv-canvas-mode-map
  (let ((map (make-sparse-keymap)))
    ;; Printable characters go to mpv; C-x, M-x, C-g and C-h stay Emacs's.
    (dolist (c (number-sequence ?! ?~))
      (define-key map (vector c) #'mpv-canvas-send-key))
    (dolist (key '("SPC" [return] "RET" [tab] "TAB" [backspace] "DEL" [delete]
                   [insert] [home] [end] [prior] [next] [escape]
                   ;; mpv's playlist and track list; other F-keys stay Emacs's.
                   [f8] [f9]))
      (define-key map (if (stringp key) (kbd key) key) #'mpv-canvas-send-key))
    ;; F11 fullscreens the frame, as everywhere else in Emacs; the canvas
    ;; refits to the new window size by itself.
    (define-key map [f11] #'toggle-frame-fullscreen)
    (dolist (arrow '(left right up down))
      (dolist (mod '(nil shift control meta))
        (define-key map (vector (if mod (event-convert-list (list mod arrow)) arrow))
                    #'mpv-canvas-send-key)))
    (define-key map [mouse-movement] #'mpv-canvas-mouse-move)
    (define-key map [down-mouse-1] #'mpv-canvas-mouse-down)
    (define-key map [mouse-1] #'mpv-canvas-mouse-up)
    (define-key map [drag-mouse-1] #'mpv-canvas-mouse-up)
    ;; mpv must not see the second press, or it would also take it as
    ;; a double click; Emacs handles the double click itself.
    (define-key map [double-down-mouse-1] #'ignore)
    (define-key map [double-mouse-1] #'mpv-canvas-toggle-fullscreen)
    (dolist (ev '(mouse-2 mouse-3 wheel-up wheel-down wheel-left wheel-right))
      (define-key map (vector ev) #'mpv-canvas-mouse-key))
    map)
  "Keymap for `mpv-canvas-mode'.
Keys mpv knows are sent to mpv; its input.conf decides what they do.")

(defun mpv-canvas--on-window-size-change (window)
  "Refit the canvas of the player shown in WINDOW to its new size."
  (with-current-buffer (window-buffer window)
    (when-let* ((player mpv-canvas--player)
                ((mpv-canvas--alive-p player))
                ((mpv-canvas--fit player)))
      (mpv-canvas--wakeup player t))))

(defun mpv-canvas--kill-buffer ()
  "Stop the player when its buffer is killed."
  (when (mpv-canvas--alive-p mpv-canvas--player)
    (mpv-canvas--finish mpv-canvas--player t)))

(define-derived-mode mpv-canvas-mode special-mode "mpv"
  "Major mode for mpv video shown in an Emacs canvas.
Keys and the mouse go to mpv, so its own bindings apply: SPC pause,
LEFT/RIGHT seek 5 s, UP/DOWN seek 1 min, q quit, j subtitles, # audio
track, 9/0 volume, m mute, and the rest of mpv's input.conf.

\\{mpv-canvas-mode-map}"
  (setq-local cursor-type nil
              cursor-in-non-selected-windows nil
              truncate-lines t
              track-mouse t
              mode-line-process '(:eval (mpv-canvas--mode-line)))
  (add-hook 'window-size-change-functions #'mpv-canvas--on-window-size-change nil t)
  (add-hook 'kill-buffer-hook #'mpv-canvas--kill-buffer nil t))

(provide 'mpv-canvas)
;;; mpv-canvas.el ends here
