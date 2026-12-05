/* mpv-canvas.c -- libmpv rendered into an Emacs canvas image.
 *
 * Runs libmpv inside Emacs and renders video with mpv's software
 * render API straight into the pixel buffer of an Emacs 32 canvas
 * image.  mpv keeps doing what it does well: demuxing, decoding
 * (with hardware decoding copied back), scaling, subtitles, the OSD
 * and the on-screen controller, audio output and A/V sync.  Emacs
 * only displays the frames and forwards input.
 *
 * Threads: mpv calls the render update callback and the event wakeup
 * callback from its own threads, where no Emacs function may be
 * called.  Both callbacks only write one byte to a pipe obtained with
 * `open_channel'; the byte reaches a Lisp pipe process whose filter
 * calls `mpv-canvas--poll' on the main thread, which renders the
 * frame and drains the events.  No polling, no timers.
 *
 * Requires: Emacs 32+ with canvas images, libmpv 2.x (mpv 0.35+).
 *
 * Build:  make -C native [EMACS_INCLUDE=/path/to/include]
 */

#include <emacs-module.h>
#include <mpv/client.h>
#include <mpv/render.h>

#include <errno.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int plugin_is_GPL_compatible;

#if !defined EMACS_MAJOR_VERSION || EMACS_MAJOR_VERSION < 32
# error "mpv-canvas needs the emacs-module.h of Emacs 32 or newer"
#endif

#define MPVC_MODULE_VERSION "0.1.0"
#define MPVC_MAX_DIMENSION 16384

/* Canvas pixels are native-endian 0xAARRGGBB words.  On Cairo builds
   the canvas surface is RGB24, so the byte mpv leaves as padding is
   ignored.  */
#if defined __BYTE_ORDER__ && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
# define MPVC_SW_FORMAT "0rgb"
#else
# define MPVC_SW_FORMAT "bgr0"
#endif

struct mpvc
{
  mpv_handle *mpv;
  mpv_render_context *rc;
  /* Write end of the channel to the Lisp pipe process, or -1.  */
  int fd;
  /* Non-zero while a wakeup byte is on its way to Lisp, so a burst of
     callbacks costs one byte, not one per callback.  */
  atomic_int pending;
};

/* ── Small helpers ───────────────────────────────────────────── */

static emacs_value
mpvc_intern (emacs_env *env, const char *name)
{
  return env->intern (env, name);
}

static emacs_value
mpvc_nil (emacs_env *env)
{
  return mpvc_intern (env, "nil");
}

static emacs_value
mpvc_t (emacs_env *env)
{
  return mpvc_intern (env, "t");
}

static int
mpvc_pending_exit (emacs_env *env)
{
  return env->non_local_exit_check (env) != emacs_funcall_exit_return;
}

static emacs_value
mpvc_string (emacs_env *env, const char *s)
{
  return env->make_string (env, s, (ptrdiff_t) strlen (s));
}

static emacs_value
mpvc_list (emacs_env *env, ptrdiff_t n, emacs_value *items)
{
  return env->funcall (env, mpvc_intern (env, "list"), n, items);
}

/* Signal an `error' whose message is PREFIX followed by mpv's text
   for error code CODE.  */
static void
mpvc_signal (emacs_env *env, const char *prefix, int code)
{
  emacs_value parts[2] = { mpvc_string (env, prefix),
                           mpvc_string (env, mpv_error_string (code)) };
  emacs_value msg = env->funcall (env, mpvc_intern (env, "concat"),
                                  2, parts);
  emacs_value data = mpvc_list (env, 1, &msg);
  env->non_local_exit_signal (env, mpvc_intern (env, "error"), data);
}

static void
mpvc_signal_text (emacs_env *env, const char *text)
{
  emacs_value msg = mpvc_string (env, text);
  env->non_local_exit_signal (env, mpvc_intern (env, "error"),
                              mpvc_list (env, 1, &msg));
}

/* Copy Lisp string VALUE into a fresh malloc'ed C string, or NULL
   with an error pending.  */
static char *
mpvc_copy_string (emacs_env *env, emacs_value value)
{
  ptrdiff_t len = 0;
  if (!env->copy_string_contents (env, value, NULL, &len))
    return NULL;
  char *buf = malloc ((size_t) len);
  if (!buf)
    {
      mpvc_signal_text (env, "mpv-canvas: out of memory");
      return NULL;
    }
  if (!env->copy_string_contents (env, value, buf, &len))
    {
      free (buf);
      return NULL;
    }
  return buf;
}

/* ── Handle lifetime ─────────────────────────────────────────── */

static void
mpvc_wakeup (void *data)
{
  struct mpvc *p = data;
  if (p->fd >= 0 && !atomic_exchange (&p->pending, 1))
    {
      ssize_t r;
      do
        r = write (p->fd, "w", 1);
      while (r < 0 && errno == EINTR);
    }
}

/* Tear down P's mpv instance.  Safe to call more than once.  */
static void
mpvc_close (struct mpvc *p)
{
  if (p->rc)
    {
      mpv_render_context_set_update_callback (p->rc, NULL, NULL);
      mpv_render_context_free (p->rc);
      p->rc = NULL;
    }
  if (p->mpv)
    {
      mpv_set_wakeup_callback (p->mpv, NULL, NULL);
      /* Joins mpv's threads, so no callback can run after this.  */
      mpv_terminate_destroy (p->mpv);
      p->mpv = NULL;
    }
  if (p->fd >= 0)
    {
      close (p->fd);
      p->fd = -1;
    }
}

static void
mpvc_finalize (void *ptr)
{
  struct mpvc *p = ptr;
  mpvc_close (p);
  free (p);
}

/* Return the live handle in VALUE, or NULL with an error pending.  */
static struct mpvc *
mpvc_get (emacs_env *env, emacs_value value)
{
  if (env->get_user_finalizer (env, value) != mpvc_finalize)
    {
      if (!mpvc_pending_exit (env))
        mpvc_signal_text (env, "mpv-canvas: not an mpv handle");
      return NULL;
    }
  struct mpvc *p = env->get_user_ptr (env, value);
  if (!p || !p->mpv)
    {
      mpvc_signal_text (env, "mpv-canvas: mpv handle already destroyed");
      return NULL;
    }
  return p;
}

/* ── mpv nodes and events as Lisp ────────────────────────────── */

static emacs_value mpvc_node_to_lisp (emacs_env *env, mpv_node *node);

/* Return the elements of NODE_ARRAY or NODE_MAP LIST as a Lisp list;
   a map becomes an alist with string keys.  */
static emacs_value
mpvc_node_list (emacs_env *env, mpv_node_list *list, int is_map)
{
  emacs_value result = mpvc_nil (env);
  emacs_value cons = mpvc_intern (env, "cons");
  for (int i = list->num - 1; i >= 0; i--)
    {
      emacs_value item = mpvc_node_to_lisp (env, &list->values[i]);
      if (is_map)
        {
          emacs_value kv[2] = { mpvc_string (env, list->keys[i]), item };
          item = env->funcall (env, cons, 2, kv);
        }
      emacs_value args[2] = { item, result };
      result = env->funcall (env, cons, 2, args);
    }
  return result;
}

static emacs_value
mpvc_node_to_lisp (emacs_env *env, mpv_node *node)
{
  switch (node->format)
    {
    case MPV_FORMAT_STRING:
    case MPV_FORMAT_OSD_STRING:
      return mpvc_string (env, node->u.string);
    case MPV_FORMAT_FLAG:
      return node->u.flag ? mpvc_t (env) : mpvc_nil (env);
    case MPV_FORMAT_INT64:
      return env->make_integer (env, node->u.int64);
    case MPV_FORMAT_DOUBLE:
      return env->make_float (env, node->u.double_);
    case MPV_FORMAT_NODE_ARRAY:
      return mpvc_node_list (env, node->u.list, 0);
    case MPV_FORMAT_NODE_MAP:
      return mpvc_node_list (env, node->u.list, 1);
    case MPV_FORMAT_BYTE_ARRAY:
      return env->make_unibyte_string (env, node->u.ba->data,
                                       (ptrdiff_t) node->u.ba->size);
    default:
      return mpvc_nil (env);
    }
}

static const char *
mpvc_end_reason (mpv_end_file_reason reason)
{
  switch (reason)
    {
    case MPV_END_FILE_REASON_EOF: return "eof";
    case MPV_END_FILE_REASON_STOP: return "stop";
    case MPV_END_FILE_REASON_QUIT: return "quit";
    case MPV_END_FILE_REASON_ERROR: return "error";
    case MPV_END_FILE_REASON_REDIRECT: return "redirect";
    default: return "unknown";
    }
}

/* Return event EV as a plist (:event NAME ...), or nil for events
   Lisp does not need.  */
static emacs_value
mpvc_event_to_lisp (emacs_env *env, mpv_event *ev)
{
  emacs_value v[8];
  int n = 0;
  v[n++] = mpvc_intern (env, ":event");
  v[n++] = mpvc_string (env, mpv_event_name (ev->event_id));
  switch (ev->event_id)
    {
    case MPV_EVENT_PROPERTY_CHANGE:
      {
        mpv_event_property *prop = ev->data;
        v[n++] = mpvc_intern (env, ":id");
        v[n++] = env->make_integer (env, (intmax_t) ev->reply_userdata);
        v[n++] = mpvc_intern (env, ":name");
        v[n++] = mpvc_string (env, prop->name);
        v[n++] = mpvc_intern (env, ":data");
        v[n++] = (prop->format == MPV_FORMAT_NODE
                  ? mpvc_node_to_lisp (env, prop->data)
                  : mpvc_nil (env));
        break;
      }
    case MPV_EVENT_END_FILE:
      {
        mpv_event_end_file *ef = ev->data;
        v[n++] = mpvc_intern (env, ":reason");
        v[n++] = mpvc_string (env, mpvc_end_reason (ef->reason));
        v[n++] = mpvc_intern (env, ":error");
        v[n++] = (ef->error < 0 ? mpvc_string (env, mpv_error_string (ef->error))
                  : mpvc_nil (env));
        break;
      }
    case MPV_EVENT_CLIENT_MESSAGE:
      {
        mpv_event_client_message *cm = ev->data;
        emacs_value args = mpvc_nil (env);
        emacs_value cons = mpvc_intern (env, "cons");
        for (int i = cm->num_args - 1; i >= 0; i--)
          {
            emacs_value a[2] = { mpvc_string (env, cm->args[i]), args };
            args = env->funcall (env, cons, 2, a);
          }
        v[n++] = mpvc_intern (env, ":args");
        v[n++] = args;
        break;
      }
    case MPV_EVENT_SHUTDOWN:
    case MPV_EVENT_FILE_LOADED:
    case MPV_EVENT_START_FILE:
    case MPV_EVENT_VIDEO_RECONFIG:
    case MPV_EVENT_SEEK:
    case MPV_EVENT_PLAYBACK_RESTART:
      break;
    default:
      return mpvc_nil (env);
    }
  return mpvc_list (env, n, v);
}

/* ── Rendering ───────────────────────────────────────────────── */

/* Store the :data-width and :data-height of canvas spec CANVAS in *W
   and *H.  Return 0 if they are missing or out of range.  Taking the
   size from the spec Emacs sized the buffer by means a mismatch
   cannot write past the end of the buffer.  */
static int
mpvc_canvas_size (emacs_env *env, emacs_value canvas, int *w, int *h)
{
  static const char *const keys[2] = { ":data-width", ":data-height" };
  int *const out[2] = { w, h };
  emacs_value plist = env->funcall (env, mpvc_intern (env, "cdr"),
                                    1, &canvas);
  if (mpvc_pending_exit (env))
    return 0;
  for (int i = 0; i < 2; i++)
    {
      emacs_value args[2] = { plist, mpvc_intern (env, keys[i]) };
      emacs_value val = env->funcall (env, mpvc_intern (env, "plist-get"),
                                      2, args);
      if (mpvc_pending_exit (env) || !env->is_not_nil (env, val))
        return 0;
      intmax_t raw = env->extract_integer (env, val);
      if (mpvc_pending_exit (env) || raw <= 0 || raw > MPVC_MAX_DIMENSION)
        return 0;
      *out[i] = (int) raw;
    }
  return 1;
}

/* Render the current video frame into CANVAS and refresh it.  Return
   1 if a frame was drawn.  */
static int
mpvc_render (emacs_env *env, struct mpvc *p, emacs_value canvas)
{
  int w = 0, h = 0;
  if (!mpvc_canvas_size (env, canvas, &w, &h))
    return 0;
  uint32_t *pixels = env->canvas_data (env, canvas);
  if (!pixels || mpvc_pending_exit (env))
    return 0;

  int size[2] = { w, h };
  size_t stride = (size_t) w * 4;
  /* Never wait for the frame's display time: that would block Emacs
     for up to a frame period.  mpv's own clock keeps A/V sync.  */
  int block = 0;
  mpv_render_param params[] = {
    { MPV_RENDER_PARAM_SW_SIZE, size },
    { MPV_RENDER_PARAM_SW_FORMAT, (void *) MPVC_SW_FORMAT },
    { MPV_RENDER_PARAM_SW_STRIDE, &stride },
    { MPV_RENDER_PARAM_SW_POINTER, pixels },
    { MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block },
    { MPV_RENDER_PARAM_INVALID, NULL },
  };
  if (mpv_render_context_render (p->rc, params) < 0)
    return 0;

  emacs_value args[2] = { canvas, mpvc_nil (env) };
  env->funcall (env, mpvc_intern (env, "canvas-refresh"), 2, args);
  return !mpvc_pending_exit (env);
}

/* ── Lisp functions ──────────────────────────────────────────── */

/* (mpv-canvas--create OPTIONS): OPTIONS is an alist of
   (NAME . VALUE) strings set before mpv initializes.  */
static emacs_value
Fmpvc_create (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
              void *data)
{
  (void) nargs; (void) data;
  struct mpvc *p = calloc (1, sizeof *p);
  if (!p)
    {
      mpvc_signal_text (env, "mpv-canvas: out of memory");
      return mpvc_nil (env);
    }
  p->fd = -1;
  p->mpv = mpv_create ();
  if (!p->mpv)
    {
      free (p);
      mpvc_signal_text (env, "mpv-canvas: mpv_create failed");
      return mpvc_nil (env);
    }
  /* From here on the user pointer owns P, so every exit path below
     frees it through the finalizer.  */
  emacs_value handle = env->make_user_ptr (env, mpvc_finalize, p);
  if (mpvc_pending_exit (env))
    {
      mpvc_finalize (p);
      return mpvc_nil (env);
    }

  mpv_set_option_string (p->mpv, "vo", "libmpv");

  emacs_value car = mpvc_intern (env, "car");
  emacs_value cdr = mpvc_intern (env, "cdr");
  emacs_value tail = args[0];
  while (env->is_not_nil (env, tail))
    {
      emacs_value pair = env->funcall (env, car, 1, &tail);
      emacs_value key = env->funcall (env, car, 1, &pair);
      emacs_value val = env->funcall (env, cdr, 1, &pair);
      if (mpvc_pending_exit (env))
        return mpvc_nil (env);
      char *k = mpvc_copy_string (env, key);
      char *v = k ? mpvc_copy_string (env, val) : NULL;
      if (!v)
        {
          free (k);
          return mpvc_nil (env);
        }
      int err = mpv_set_option_string (p->mpv, k, v);
      free (k);
      free (v);
      if (err < 0)
        {
          mpvc_signal (env, "mpv-canvas: bad option: ", err);
          return mpvc_nil (env);
        }
      tail = env->funcall (env, cdr, 1, &tail);
    }

  int err = mpv_initialize (p->mpv);
  if (err < 0)
    {
      mpvc_signal (env, "mpv-canvas: mpv_initialize: ", err);
      return mpvc_nil (env);
    }
  /* A config file read during initialization may name another VO.  */
  mpv_set_property_string (p->mpv, "vo", "libmpv");

  mpv_render_param params[] = {
    { MPV_RENDER_PARAM_API_TYPE, (void *) MPV_RENDER_API_TYPE_SW },
    { MPV_RENDER_PARAM_INVALID, NULL },
  };
  err = mpv_render_context_create (&p->rc, p->mpv, params);
  if (err < 0)
    {
      p->rc = NULL;
      mpvc_signal (env, "mpv-canvas: render context: ", err);
      return mpvc_nil (env);
    }
  return handle;
}

/* (mpv-canvas--attach HANDLE PROCESS): route mpv's wakeups to the
   pipe process PROCESS.  */
static emacs_value
Fmpvc_attach (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
              void *data)
{
  (void) nargs; (void) data;
  struct mpvc *p = mpvc_get (env, args[0]);
  if (!p)
    return mpvc_nil (env);
  if (p->fd >= 0)
    {
      mpvc_signal_text (env, "mpv-canvas: handle already attached");
      return mpvc_nil (env);
    }
  int fd = env->open_channel (env, args[1]);
  if (fd < 0 || mpvc_pending_exit (env))
    return mpvc_nil (env);
  p->fd = fd;
  mpv_set_wakeup_callback (p->mpv, mpvc_wakeup, p);
  mpv_render_context_set_update_callback (p->rc, mpvc_wakeup, p);
  /* Catch up on anything that happened before the callbacks were set.  */
  mpvc_wakeup (p);
  return mpvc_t (env);
}

/* (mpv-canvas--poll HANDLE CANVAS FORCE): render a pending frame into
   CANVAS (when non-nil), or the current frame again when FORCE is
   non-nil (after a resize), and return the list of pending events.  */
static emacs_value
Fmpvc_poll (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
            void *data)
{
  (void) nargs; (void) data;
  struct mpvc *p = mpvc_get (env, args[0]);
  if (!p)
    return mpvc_nil (env);
  atomic_store (&p->pending, 0);

  uint64_t flags = mpv_render_context_update (p->rc);
  if (((flags & MPV_RENDER_UPDATE_FRAME) || env->is_not_nil (env, args[2]))
      && env->is_not_nil (env, args[1]))
    {
      mpvc_render (env, p, args[1]);
      if (mpvc_pending_exit (env))
        return mpvc_nil (env);
    }

  emacs_value events = mpvc_nil (env);
  emacs_value cons = mpvc_intern (env, "cons");
  for (;;)
    {
      mpv_event *ev = mpv_wait_event (p->mpv, 0);
      if (ev->event_id == MPV_EVENT_NONE)
        break;
      emacs_value e = mpvc_event_to_lisp (env, ev);
      if (env->is_not_nil (env, e))
        {
          emacs_value a[2] = { e, events };
          events = env->funcall (env, cons, 2, a);
        }
      if (ev->event_id == MPV_EVENT_SHUTDOWN)
        break;
    }
  return env->funcall (env, mpvc_intern (env, "nreverse"), 1, &events);
}

/* (mpv-canvas--command HANDLE ARGS): run mpv command ARGS, a list of
   strings, and return its result.  */
static emacs_value
Fmpvc_command (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
               void *data)
{
  (void) nargs; (void) data;
  struct mpvc *p = mpvc_get (env, args[0]);
  if (!p)
    return mpvc_nil (env);
  emacs_value lenv = env->funcall (env, mpvc_intern (env, "length"),
                                   1, &args[1]);
  if (mpvc_pending_exit (env))
    return mpvc_nil (env);
  intmax_t n = env->extract_integer (env, lenv);
  if (n <= 0 || n > 64)
    {
      mpvc_signal_text (env, "mpv-canvas: command needs 1 to 64 strings");
      return mpvc_nil (env);
    }

  mpv_node items[64];
  mpv_node_list list = { .num = (int) n, .values = items, .keys = NULL };
  emacs_value tail = args[1];
  emacs_value car = mpvc_intern (env, "car");
  emacs_value cdr = mpvc_intern (env, "cdr");
  int filled = 0;
  emacs_value result = mpvc_nil (env);
  for (; filled < n; filled++)
    {
      emacs_value s = env->funcall (env, car, 1, &tail);
      char *c = mpvc_pending_exit (env) ? NULL : mpvc_copy_string (env, s);
      if (!c)
        goto done;
      items[filled].format = MPV_FORMAT_STRING;
      items[filled].u.string = c;
      tail = env->funcall (env, cdr, 1, &tail);
    }
  {
    mpv_node cmd = { .format = MPV_FORMAT_NODE_ARRAY, .u.list = &list };
    mpv_node res;
    int err = mpv_command_node (p->mpv, &cmd, &res);
    if (err < 0)
      mpvc_signal (env, "mpv-canvas: command failed: ", err);
    else
      {
        result = (res.format == MPV_FORMAT_NONE ? mpvc_t (env)
                  : mpvc_node_to_lisp (env, &res));
        mpv_free_node_contents (&res);
      }
  }
 done:
  for (int i = 0; i < filled; i++)
    free (items[i].u.string);
  return result;
}

/* (mpv-canvas--get-property HANDLE NAME): return property NAME, or
   nil if it is unavailable.  */
static emacs_value
Fmpvc_get_property (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                    void *data)
{
  (void) nargs; (void) data;
  struct mpvc *p = mpvc_get (env, args[0]);
  if (!p)
    return mpvc_nil (env);
  char *name = mpvc_copy_string (env, args[1]);
  if (!name)
    return mpvc_nil (env);
  mpv_node node;
  int err = mpv_get_property (p->mpv, name, MPV_FORMAT_NODE, &node);
  free (name);
  if (err < 0)
    return mpvc_nil (env);
  emacs_value value = mpvc_node_to_lisp (env, &node);
  mpv_free_node_contents (&node);
  return value;
}

/* (mpv-canvas--set-property HANDLE NAME VALUE): set property NAME to
   the string VALUE.  */
static emacs_value
Fmpvc_set_property (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                    void *data)
{
  (void) nargs; (void) data;
  struct mpvc *p = mpvc_get (env, args[0]);
  if (!p)
    return mpvc_nil (env);
  char *name = mpvc_copy_string (env, args[1]);
  char *value = name ? mpvc_copy_string (env, args[2]) : NULL;
  int err = value ? mpv_set_property_string (p->mpv, name, value) : 0;
  free (name);
  free (value);
  if (err < 0)
    mpvc_signal (env, "mpv-canvas: set property: ", err);
  return mpvc_pending_exit (env) ? mpvc_nil (env) : mpvc_t (env);
}

/* (mpv-canvas--observe HANDLE ID NAME): report changes of property
   NAME as property-change events carrying ID.  */
static emacs_value
Fmpvc_observe (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
               void *data)
{
  (void) nargs; (void) data;
  struct mpvc *p = mpvc_get (env, args[0]);
  if (!p)
    return mpvc_nil (env);
  intmax_t id = env->extract_integer (env, args[1]);
  char *name = mpvc_pending_exit (env) ? NULL
               : mpvc_copy_string (env, args[2]);
  if (!name)
    return mpvc_nil (env);
  int err = mpv_observe_property (p->mpv, (uint64_t) id, name,
                                  MPV_FORMAT_NODE);
  free (name);
  if (err < 0)
    mpvc_signal (env, "mpv-canvas: observe: ", err);
  return mpvc_pending_exit (env) ? mpvc_nil (env) : mpvc_t (env);
}

/* (mpv-canvas--destroy HANDLE): stop mpv and free its resources.  */
static emacs_value
Fmpvc_destroy (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
               void *data)
{
  (void) nargs; (void) data;
  if (env->get_user_finalizer (env, args[0]) != mpvc_finalize)
    return mpvc_nil (env);
  struct mpvc *p = env->get_user_ptr (env, args[0]);
  if (p)
    mpvc_close (p);
  return mpvc_t (env);
}

static emacs_value
Fmpvc_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
               void *data)
{
  (void) nargs; (void) args; (void) data;
  return mpvc_string (env, MPVC_MODULE_VERSION);
}

/* ── Module init ─────────────────────────────────────────────── */

static void
mpvc_defun (emacs_env *env, const char *name, ptrdiff_t arity,
            emacs_value (*fn) (emacs_env *, ptrdiff_t, emacs_value *,
                               void *),
            const char *doc)
{
  emacs_value args[2] = {
    mpvc_intern (env, name),
    env->make_function (env, arity, arity, fn, doc, NULL)
  };
  env->funcall (env, mpvc_intern (env, "defalias"), 2, args);
}

int
emacs_module_init (struct emacs_runtime *ert)
{
  if (ert->size < (ptrdiff_t) sizeof (*ert))
    return 1;
  emacs_env *env = ert->get_environment (ert);
  /* canvas_data is the newest function used here.  */
  if (env->size <= (ptrdiff_t) offsetof (emacs_env, canvas_data))
    return 2;

  mpvc_defun (env, "mpv-canvas--create", 1, Fmpvc_create,
              "Create an mpv instance with option alist OPTIONS.\n\n"
              "\\(fn OPTIONS)");
  mpvc_defun (env, "mpv-canvas--attach", 2, Fmpvc_attach,
              "Send wakeups of mpv HANDLE to pipe process PROCESS.\n\n"
              "\\(fn HANDLE PROCESS)");
  mpvc_defun (env, "mpv-canvas--poll", 3, Fmpvc_poll,
              "Render a pending frame into CANVAS; return pending events.\n"
              "With FORCE non-nil, render the current frame even if unchanged.\n\n"
              "\\(fn HANDLE CANVAS FORCE)");
  mpvc_defun (env, "mpv-canvas--command", 2, Fmpvc_command,
              "Run mpv command ARGS, a list of strings, in HANDLE.\n\n"
              "\\(fn HANDLE ARGS)");
  mpvc_defun (env, "mpv-canvas--get-property", 2, Fmpvc_get_property,
              "Return mpv property NAME of HANDLE, or nil.\n\n"
              "\\(fn HANDLE NAME)");
  mpvc_defun (env, "mpv-canvas--set-property", 3, Fmpvc_set_property,
              "Set mpv property NAME of HANDLE to string VALUE.\n\n"
              "\\(fn HANDLE NAME VALUE)");
  mpvc_defun (env, "mpv-canvas--observe", 3, Fmpvc_observe,
              "Report changes of property NAME of HANDLE with ID.\n\n"
              "\\(fn HANDLE ID NAME)");
  mpvc_defun (env, "mpv-canvas--destroy", 1, Fmpvc_destroy,
              "Stop mpv HANDLE and free its resources.\n\n"
              "\\(fn HANDLE)");
  emacs_value args[2] = {
    mpvc_intern (env, "mpv-canvas--module-version"),
    env->make_function (env, 0, 0, Fmpvc_version,
                        "Return the version of the mpv-canvas module.",
                        NULL)
  };
  env->funcall (env, mpvc_intern (env, "defalias"), 2, args);
  emacs_value feature = mpvc_intern (env, "mpv-canvas-module");
  env->funcall (env, mpvc_intern (env, "provide"), 1, &feature);
  return 0;
}
