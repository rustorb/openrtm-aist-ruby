/*
 * openrtm_ext: the native part of the openrtm-aist gem, over librtmc (the
 * ORB-independent C API of OpenRTM-aist, rustorb/openrtm-aist-c). It wraps
 * the librtmc handles for lib/openrtm, which does the Ruby side.
 *
 * Threads. Ruby code runs only on Ruby threads holding the GVL. librtmc
 * calls back on OpenRTM's own threads (the execution contexts, ORB upcalls,
 * the manager's threads), which cannot take the GVL: they hand the call to
 * a pool of Ruby dispatcher threads (OpenRTM::Native.dispatcher_loop) and
 * wait for it. The pool grows by one whenever a dispatcher takes the last
 * idle one, so a callback that is slow (one on_execute) or that waits for
 * another callback (activate, then on_activated on the EC thread) never
 * holds up the others. Calls into librtmc that may block or wait for
 * another thread release the GVL; a callback that comes back on that same
 * thread takes it back with rb_thread_call_with_gvl.
 *
 * Licensed under MIT OR Apache-2.0.
 */

#include <ruby.h>
#include <ruby/thread.h>
#include <ruby/vm.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <rtmc/rtmc.h>

/* The ABI this extension is built for (checked at load). */
#define EXT_ABI_MAJOR 0
#define EXT_ABI_MINOR 3

static VALUE mOpenRTM, mNative, cHandle, eError;
static ID id_spawn_dispatcher, id_cb_create, id_cb_destroy, id_cb_lifecycle, id_cb_config,
    id_cb_module_init, id_cb_dispatch, id_cb_release, id_call;

/* --- errors ------------------------------------------------------------------ */

static const char* status_name(rtmc_status st) {
  switch (st) {
    case RTMC_OK: return "OK";
    case RTMC_BAD_PARAMETER: return "BAD_PARAMETER";
    case RTMC_BAD_STATE: return "BAD_STATE";
    case RTMC_NOT_FOUND: return "NOT_FOUND";
    case RTMC_NO_RESOURCE: return "NO_RESOURCE";
    case RTMC_RTC_ERROR: return "RTC_ERROR";
    case RTMC_CORBA_EXCEPTION: return "CORBA_EXCEPTION";
    case RTMC_INTERNAL_ERROR: return "INTERNAL_ERROR";
  }
  return "UNKNOWN";
}

/* Raises OpenRTM::Error for st with the message (rtmc_last_error taken on the
   thread that made the call). */
static void raise_status(rtmc_status st, const char* msg) {
  VALUE e = rb_exc_new_str(eError, rb_sprintf("%s (%s)", (msg && *msg) ? msg : "librtmc call failed",
                                             status_name(st)));
  rb_ivar_set(e, rb_intern("@status"), INT2FIX(st));
  rb_exc_raise(e);
}

static void check(rtmc_status st) {
  if (st != RTMC_OK) raise_status(st, rtmc_last_error());
}

/* --- the GVL ----------------------------------------------------------------- */

/* Whether this thread is a Ruby thread that released the GVL with
   without_gvl below (then callbacks use rb_thread_call_with_gvl). */
static __thread int tls_released;

typedef void* (*gvl_fn)(void*);

struct gvl_call {
  gvl_fn fn;
  void* arg;
};

static void* nogvl_trampoline(void* p) {
  struct gvl_call* c = p;
  void* r;
  int saved = tls_released;
  tls_released = 1;
  r = c->fn(c->arg);
  tls_released = saved;
  return r;
}

/* Runs fn(arg) without the GVL; ubf (may be NULL) is how Ruby interrupts it. */
static void* without_gvl(gvl_fn fn, void* arg, rb_unblock_function_t* ubf, void* ubf_arg) {
  struct gvl_call c;
  c.fn = fn;
  c.arg = arg;
  return rb_thread_call_without_gvl(nogvl_trampoline, &c, ubf, ubf_arg);
}

typedef struct job {
  gvl_fn fn;
  void* arg;
  void* result;
  int done;
  pthread_cond_t cond;
  struct job* next;
} job;

static pthread_mutex_t queue_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t queue_cond = PTHREAD_COND_INITIALIZER;
static job *queue_head, *queue_tail;
static int idle_dispatchers, dispatchers, shutting_down;

static void* with_gvl_trampoline(void* p) {
  struct gvl_call* c = p;
  void* r;
  tls_released = 0;
  r = c->fn(c->arg);
  tls_released = 1;
  return r;
}

/* Runs fn(arg) with the GVL, from any thread: on a Ruby thread that released
   it, by taking it back; on another thread, on a dispatcher thread. Sets
   *ran to 0 (and returns NULL) when that cannot be done: the VM is going
   away or no dispatcher runs. */
static void* with_gvl(gvl_fn fn, void* arg, int* ran) {
  job j;
  *ran = 1;
  if (tls_released) {
    struct gvl_call c;
    c.fn = fn;
    c.arg = arg;
    return rb_thread_call_with_gvl(with_gvl_trampoline, &c);
  }
  if (!shutting_down && ruby_native_thread_p()) return fn(arg); /* holds the GVL */
  memset(&j, 0, sizeof j);
  j.fn = fn;
  j.arg = arg;
  pthread_cond_init(&j.cond, NULL);
  pthread_mutex_lock(&queue_lock);
  if (shutting_down || dispatchers == 0) {
    pthread_mutex_unlock(&queue_lock);
    pthread_cond_destroy(&j.cond);
    *ran = 0;
    return NULL;
  }
  if (queue_tail)
    queue_tail->next = &j;
  else
    queue_head = &j;
  queue_tail = &j;
  pthread_cond_signal(&queue_cond);
  while (!j.done) pthread_cond_wait(&j.cond, &queue_lock);
  pthread_mutex_unlock(&queue_lock);
  pthread_cond_destroy(&j.cond);
  if (j.done == 2) *ran = 0;
  return j.result;
}

/* Waits for a job, or until the dispatcher's own interrupt flag is set. */
static void* wait_job(void* p) {
  int* interrupted = p;
  job* j = NULL;
  pthread_mutex_lock(&queue_lock);
  ++idle_dispatchers;
  while (!queue_head && !*interrupted && !shutting_down) pthread_cond_wait(&queue_cond, &queue_lock);
  if (queue_head) {
    j = queue_head;
    queue_head = j->next;
    if (!queue_head) queue_tail = NULL;
  }
  *interrupted = 0;
  --idle_dispatchers;
  pthread_mutex_unlock(&queue_lock);
  return j;
}

static void wake_dispatcher(void* p) {
  pthread_mutex_lock(&queue_lock);
  *(int*)p = 1;
  pthread_cond_broadcast(&queue_cond);
  pthread_mutex_unlock(&queue_lock);
}

/* Fails the queued jobs, which nobody will run. Called with queue_lock held. */
static void fail_queued_jobs(void) {
  job* j;
  for (j = queue_head; j; j = j->next) {
    j->result = NULL;
    j->done = 2;
    pthread_cond_signal(&j->cond);
  }
  queue_head = queue_tail = NULL;
}

typedef struct {
  job* current;
  int interrupted;
} dispatcher_state;

static VALUE dispatcher_run(VALUE p) {
  dispatcher_state* st = (dispatcher_state*)p;
  for (;;) {
    job* j = rb_thread_call_without_gvl(wait_job, &st->interrupted, wake_dispatcher, &st->interrupted);
    int spawn;
    if (!j) {
      rb_thread_check_ints();
      pthread_mutex_lock(&queue_lock);
      if (shutting_down) {
        pthread_mutex_unlock(&queue_lock);
        return Qnil;
      }
      pthread_mutex_unlock(&queue_lock);
      continue;
    }
    st->current = j;
    pthread_mutex_lock(&queue_lock);
    spawn = idle_dispatchers == 0;
    pthread_mutex_unlock(&queue_lock);
    if (spawn) rb_funcall(mNative, id_spawn_dispatcher, 0);
    j->result = j->fn(j->arg);
    pthread_mutex_lock(&queue_lock);
    j->done = 1;
    st->current = NULL;
    pthread_cond_signal(&j->cond);
    pthread_mutex_unlock(&queue_lock);
  }
  return Qnil;
}

/* However the dispatcher ends, its job is answered, and when it was the
   last one the queued jobs fail rather than wait for nobody. */
static VALUE dispatcher_end(VALUE p) {
  dispatcher_state* st = (dispatcher_state*)p;
  pthread_mutex_lock(&queue_lock);
  --dispatchers;
  if (st->current && !st->current->done) {
    st->current->result = NULL;
    st->current->done = 2;
    pthread_cond_signal(&st->current->cond);
  }
  st->current = NULL;
  if (dispatchers == 0) fail_queued_jobs();
  pthread_mutex_unlock(&queue_lock);
  return Qnil;
}

/* OpenRTM::Native.dispatcher_loop: runs callbacks until the process ends. */
static VALUE native_dispatcher_loop(VALUE self) {
  dispatcher_state st;
  (void)self;
  st.current = NULL;
  st.interrupted = 0;
  pthread_mutex_lock(&queue_lock);
  ++dispatchers;
  pthread_mutex_unlock(&queue_lock);
  return rb_ensure(dispatcher_run, (VALUE)&st, dispatcher_end, (VALUE)&st);
}

static VALUE native_dispatcher_count(VALUE self) {
  int n;
  (void)self;
  pthread_mutex_lock(&queue_lock);
  n = dispatchers;
  pthread_mutex_unlock(&queue_lock);
  return INT2FIX(n);
}

/* When the VM goes away no callback can run any more: they return their
   defaults. */
static void at_exit_dispatchers(ruby_vm_t* vm) {
  (void)vm;
  pthread_mutex_lock(&queue_lock);
  shutting_down = 1;
  fail_queued_jobs();
  pthread_cond_broadcast(&queue_cond);
  pthread_mutex_unlock(&queue_lock);
}

/* Calls recv.mid(*argv) under rb_protect (callbacks must never unwind
   through the C++ frames of OpenRTM). The Ruby side rescues and reports its
   own errors; what still escapes (a Thread#kill, an Interrupt) is dropped
   and *failed is set. */
struct pcall {
  VALUE recv;
  ID mid;
  int argc;
  const VALUE* argv;
};

static VALUE pcall_body(VALUE p) {
  struct pcall* c = (struct pcall*)p;
  return rb_funcallv(c->recv, c->mid, c->argc, c->argv);
}

static VALUE protected_call(VALUE recv, ID mid, int argc, const VALUE* argv, int* failed) {
  struct pcall c;
  int state = 0;
  VALUE r;
  c.recv = recv;
  c.mid = mid;
  c.argc = argc;
  c.argv = argv;
  r = rb_protect(pcall_body, (VALUE)&c, &state);
  if (state) {
    rb_set_errinfo(Qnil);
    *failed = 1;
    return Qnil;
  }
  *failed = 0;
  return r;
}

/* --- handles ----------------------------------------------------------------- */

enum {
  K_MANAGER = 1,
  K_COMPONENT,
  K_INPORT,
  K_OUTPORT,
  K_CORBAPORT,
  K_CONSUMER,
  K_INTERFACE,
  K_REPLY
};

static const char* kind_name(int k) {
  static const char* names[] = {"?", "manager", "component", "inport", "outport",
                                "corbaport", "consumer", "interface", "reply"};
  return (k >= 1 && k <= K_REPLY) ? names[k] : "?";
}

typedef struct handle {
  void* p;
  int kind;
} handle;

static void handle_free(void* ptr) {
  handle* h = ptr;
  if (h->p && h->kind == K_INTERFACE) rtmc_interface_release(h->p);
  xfree(h);
}

static size_t handle_size(const void* ptr) {
  (void)ptr;
  return sizeof(handle);
}

static const rb_data_type_t handle_type = {
    .wrap_struct_name = "OpenRTM::Native::Handle",
    .function = {.dmark = NULL, .dfree = handle_free, .dsize = handle_size},
    .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static VALUE wrap(int kind, void* p) {
  handle* h;
  VALUE v = TypedData_Make_Struct(cHandle, handle, &handle_type, h);
  h->p = p;
  h->kind = kind;
  return v;
}

/* The pointer of a live handle of that kind. */
static void* unwrap(VALUE v, int kind) {
  handle* h;
  TypedData_Get_Struct(v, handle, &handle_type, h);
  if (h->kind != kind) rb_raise(rb_eTypeError, "a %s handle expected, got a %s one", kind_name(kind), kind_name(h->kind));
  if (!h->p) rb_raise(eError, "the %s is gone", kind_name(kind));
  return h->p;
}

/* Handle#invalidate: the object behind it is gone (a destroyed component,
   a finished reply). An interface handle keeps its reference. */
static VALUE handle_invalidate(VALUE self) {
  handle* h;
  TypedData_Get_Struct(self, handle, &handle_type, h);
  if (h->kind != K_INTERFACE) h->p = NULL;
  return Qnil;
}

static VALUE handle_alive(VALUE self) {
  handle* h;
  TypedData_Get_Struct(self, handle, &handle_type, h);
  return h->p ? Qtrue : Qfalse;
}

static VALUE handle_kind(VALUE self) {
  handle* h;
  TypedData_Get_Struct(self, handle, &handle_type, h);
  return ID2SYM(rb_intern(kind_name(h->kind)));
}

static VALUE handle_equal(VALUE self, VALUE other) {
  handle *a, *b;
  if (!rb_typeddata_is_kind_of(other, &handle_type)) return Qfalse;
  TypedData_Get_Struct(self, handle, &handle_type, a);
  TypedData_Get_Struct(other, handle, &handle_type, b);
  return (a->p == b->p && a->kind == b->kind) ? Qtrue : Qfalse;
}

/* Takes a librtmc string (freed here). */
static VALUE take_string(char* s) {
  VALUE v = rb_utf8_str_new_cstr(s ? s : "");
  rtmc_free(s);
  return v;
}

static char* xstrdup_value(VALUE s) {
  long n;
  char* r;
  StringValue(s);
  n = RSTRING_LEN(s);
  r = malloc((size_t)n + 1);
  if (!r) rb_raise(rb_eNoMemError, "out of memory");
  memcpy(r, RSTRING_PTR(s), (size_t)n);
  r[n] = 0;
  return r;
}

/* --- callbacks from librtmc -------------------------------------------------- */

/* What librtmc keeps as the user pointer of a component or a provider. The
   Ruby object is a registered address (marked and pinned, so GC compaction
   never moves it) until destroy / release. */
typedef struct {
  VALUE obj;
} ruby_user;

/* With the GVL. */
static ruby_user* new_ruby_user(VALUE obj) {
  ruby_user* u = malloc(sizeof *u);
  if (!u) return NULL;
  u->obj = obj;
  rb_gc_register_address(&u->obj);
  return u;
}

/* With the GVL. */
static void free_ruby_user(ruby_user* u) {
  rb_gc_unregister_address(&u->obj);
  free(u);
}

/* create(factory_user, comp) */
struct create_args {
  intptr_t factory;
  rtmc_component* comp;
  ruby_user* user;
};

static void* create_job(void* p) {
  struct create_args* a = p;
  VALUE argv[2], obj;
  int failed;
  argv[0] = LONG2NUM((long)a->factory);
  argv[1] = wrap(K_COMPONENT, a->comp);
  obj = protected_call(mOpenRTM, id_cb_create, 2, argv, &failed);
  a->user = (failed || NIL_P(obj)) ? NULL : new_ruby_user(obj);
  return NULL;
}

static void* cb_create(void* factory_user, rtmc_component* comp) {
  struct create_args a;
  int ran;
  a.factory = (intptr_t)factory_user;
  a.comp = comp;
  a.user = NULL;
  with_gvl(create_job, &a, &ran);
  return ran ? a.user : NULL;
}

static void* destroy_job(void* p) {
  ruby_user* u = p;
  int failed;
  protected_call(mOpenRTM, id_cb_destroy, 1, &u->obj, &failed);
  free_ruby_user(u);
  return NULL;
}

/* Without the VM (process exit) the user struct is left as it is. */
static void cb_destroy(void* user) {
  int ran;
  if (!user) return;
  with_gvl(destroy_job, user, &ran);
}

/* Lifecycle actions: slot is the position in OpenRTM::RTObject::LIFECYCLE. */
struct lifecycle_args {
  ruby_user* u;
  int slot;
  int32_t ec_id;
  int32_t ret;
};

static void* lifecycle_job(void* p) {
  struct lifecycle_args* a = p;
  VALUE argv[2], r;
  int failed;
  argv[0] = INT2FIX(a->slot);
  argv[1] = INT2FIX(a->ec_id);
  r = protected_call(a->u->obj, id_cb_lifecycle, 2, argv, &failed);
  a->ret = (failed || !FIXNUM_P(r)) ? RTMC_RTC_ERROR_CODE : FIX2INT(r);
  return NULL;
}

static int32_t lifecycle(void* user, int slot, int32_t ec_id) {
  struct lifecycle_args a;
  int ran;
  a.u = user;
  a.slot = slot;
  a.ec_id = ec_id;
  a.ret = RTMC_RTC_OK;
  with_gvl(lifecycle_job, &a, &ran);
  /* Without a VM there is nothing to run: let OpenRTM go on. */
  return ran ? a.ret : RTMC_RTC_OK;
}

static int32_t cb_on_initialize(void* u) { return lifecycle(u, 0, 0); }
static int32_t cb_on_finalize(void* u) { return lifecycle(u, 1, 0); }
#define EC_CB(name, slot) \
  static int32_t cb_##name(void* u, int32_t ec) { return lifecycle(u, slot, ec); }
EC_CB(on_startup, 2)
EC_CB(on_shutdown, 3)
EC_CB(on_activated, 4)
EC_CB(on_deactivated, 5)
EC_CB(on_execute, 6)
EC_CB(on_aborting, 7)
EC_CB(on_error, 8)
EC_CB(on_reset, 9)
EC_CB(on_state_update, 10)
EC_CB(on_rate_changed, 11)

struct config_args {
  ruby_user* u;
  const char* name;
  const char* value;
};

static void* config_job(void* p) {
  struct config_args* a = p;
  VALUE argv[2];
  int failed;
  argv[0] = rb_utf8_str_new_cstr(a->name ? a->name : "");
  argv[1] = rb_utf8_str_new_cstr(a->value ? a->value : "");
  protected_call(a->u->obj, id_cb_config, 2, argv, &failed);
  return NULL;
}

static void cb_on_config_update(void* user, const char* name, const char* value) {
  struct config_args a;
  int ran;
  a.u = user;
  a.name = name;
  a.value = value;
  with_gvl(config_job, &a, &ran);
}

static void* module_init_job(void* p) {
  VALUE arg = wrap(K_MANAGER, p);
  int failed;
  protected_call(mOpenRTM, id_cb_module_init, 1, &arg, &failed);
  return NULL;
}

static void cb_module_init(void* ctx, rtmc_manager* m) {
  int ran;
  (void)ctx;
  with_gvl(module_init_job, m, &ran);
}

/* Data port writes: the bytes come encoded in one byte order; the other
   one, when a connector asks for it, is encoded by the Ruby proc. */
struct encode_ctx {
  const char* bytes;
  size_t len;
  int little_endian;
  VALUE proc;
  int32_t ret;
  int le_asked;
  rtmc_sink* sink;
};

static void* encode_job(void* p) {
  struct encode_ctx* c = p;
  VALUE arg = c->le_asked ? Qtrue : Qfalse, r;
  int failed;
  r = protected_call(c->proc, id_call, 1, &arg, &failed);
  if (failed || !RB_TYPE_P(r, T_STRING)) {
    c->ret = 1;
    return NULL;
  }
  c->ret = rtmc_sink_write(c->sink, RSTRING_PTR(r), (size_t)RSTRING_LEN(r)) == RTMC_OK ? 0 : 1;
  return NULL;
}

static int32_t cb_encode(void* ctx, int little_endian, rtmc_sink* sink) {
  struct encode_ctx* c = ctx;
  int ran;
  if ((little_endian != 0) == (c->little_endian != 0))
    return rtmc_sink_write(sink, c->bytes, c->len) == RTMC_OK ? 0 : 1;
  c->le_asked = little_endian != 0;
  c->sink = sink;
  c->ret = 1;
  with_gvl(encode_job, c, &ran);
  return ran ? c->ret : 1;
}

/* Provided interfaces. */
struct dispatch_args {
  ruby_user* u;
  uint32_t op_index;
  const rtmc_bytes* args;
  uint32_t arg_count;
  int little_endian;
  rtmc_reply* reply;
  int32_t ret;
};

static void* dispatch_job(void* p) {
  struct dispatch_args* a = p;
  VALUE argv[4], list, r;
  uint32_t i;
  int failed;
  list = rb_ary_new_capa(a->arg_count);
  for (i = 0; i < a->arg_count; ++i) {
    const rtmc_bytes* b = &a->args[i];
    rb_ary_push(list, b->data ? rb_str_new((const char*)b->data, (long)b->len) : Qnil);
  }
  argv[0] = UINT2NUM(a->op_index);
  argv[1] = list;
  argv[2] = a->little_endian ? Qtrue : Qfalse;
  argv[3] = wrap(K_REPLY, a->reply);
  r = protected_call(a->u->obj, id_cb_dispatch, 4, argv, &failed);
  handle_invalidate(argv[3]);
  a->ret = (failed || !FIXNUM_P(r)) ? 1 : FIX2INT(r);
  return NULL;
}

static int32_t cb_dispatch(void* user, uint32_t op_index, const rtmc_bytes* args, uint32_t arg_count,
                           int little_endian, rtmc_reply* reply) {
  struct dispatch_args a;
  int ran;
  a.u = user;
  a.op_index = op_index;
  a.args = args;
  a.arg_count = arg_count;
  a.little_endian = little_endian;
  a.reply = reply;
  a.ret = 1;
  with_gvl(dispatch_job, &a, &ran);
  if (!ran) {
    rtmc_reply_set_system_exception(reply, "TRANSIENT", 0, RTMC_COMPLETED_NO);
    return 1;
  }
  return a.ret;
}

static void* release_job(void* p) {
  ruby_user* u = p;
  int failed;
  protected_call(mOpenRTM, id_cb_release, 1, &u->obj, &failed);
  free_ruby_user(u);
  return NULL;
}

static void cb_release(void* user) {
  int ran;
  if (!user) return;
  with_gvl(release_job, user, &ran);
}

/* --- library ----------------------------------------------------------------- */

static VALUE native_abi_version(VALUE self) {
  uint32_t v = rtmc_abi_version();
  (void)self;
  return rb_ary_new_from_args(2, UINT2NUM(v >> 16), UINT2NUM(v & 0xffff));
}

static VALUE native_openrtm_version(VALUE self) {
  (void)self;
  return rb_utf8_str_new_cstr(rtmc_openrtm_version());
}

static VALUE native_orb_name(VALUE self) {
  (void)self;
  return rb_utf8_str_new_cstr(rtmc_orb_name());
}

/* --- manager ----------------------------------------------------------------- */

struct status_call {
  rtmc_status st;
  char* err;
};

static void keep_error(struct status_call* c) {
  c->err = (c->st != RTMC_OK) ? strdup(rtmc_last_error()) : NULL;
}

static void check_call(struct status_call* c) {
  if (c->st != RTMC_OK) {
    char buf[512];
    snprintf(buf, sizeof buf, "%s", c->err ? c->err : "");
    free(c->err);
    raise_status(c->st, buf);
  }
}

struct init_args {
  struct status_call s;
  int argc;
  char** argv;
  rtmc_manager* out;
};

static void* init_nogvl(void* p) {
  struct init_args* a = p;
  a->s.st = rtmc_manager_init(a->argc, (const char* const*)a->argv, RTMC_INIT_KEEP_HOST_SIGNALS, &a->out);
  keep_error(&a->s);
  return NULL;
}

static VALUE native_manager_init(VALUE self, VALUE args) {
  struct init_args a;
  long i, n;
  (void)self;
  Check_Type(args, T_ARRAY);
  n = RARRAY_LEN(args);
  memset(&a, 0, sizeof a);
  a.argc = (int)n;
  a.argv = calloc((size_t)n + 1, sizeof(char*));
  for (i = 0; i < n; ++i) a.argv[i] = xstrdup_value(rb_ary_entry(args, i));
  without_gvl(init_nogvl, &a, NULL, NULL);
  for (i = 0; i < n; ++i) free(a.argv[i]);
  free(a.argv);
  check_call(&a.s);
  return wrap(K_MANAGER, a.out);
}

static VALUE native_manager_set_module_init(VALUE self, VALUE m) {
  (void)self;
  check(rtmc_manager_set_module_init(unwrap(m, K_MANAGER), cb_module_init, NULL));
  return Qnil;
}

struct mgr_args {
  struct status_call s;
  rtmc_manager* m;
  int block;
};

static void* activate_nogvl(void* p) {
  struct mgr_args* a = p;
  a->s.st = rtmc_manager_activate(a->m);
  keep_error(&a->s);
  return NULL;
}

static VALUE native_manager_activate(VALUE self, VALUE m) {
  struct mgr_args a;
  (void)self;
  memset(&a, 0, sizeof a);
  a.m = unwrap(m, K_MANAGER);
  without_gvl(activate_nogvl, &a, NULL, NULL);
  check_call(&a.s);
  return Qnil;
}

static void* run_nogvl(void* p) {
  struct mgr_args* a = p;
  a->s.st = rtmc_manager_run(a->m, a->block);
  keep_error(&a->s);
  return NULL;
}

/* Ruby interrupts a blocking run or join (Ctrl-C, Thread#raise, exit) by
   asking the manager to stop; the call returns once it has. */
static void ubf_terminate(void* p) {
  (void)p;
  rtmc_manager_terminate();
}

static VALUE native_manager_run(VALUE self, VALUE m, VALUE block) {
  struct mgr_args a;
  (void)self;
  memset(&a, 0, sizeof a);
  a.m = unwrap(m, K_MANAGER);
  a.block = RTEST(block);
  without_gvl(run_nogvl, &a, a.block ? ubf_terminate : NULL, NULL);
  if (a.block) handle_invalidate(m);
  check_call(&a.s);
  return Qnil;
}

static void* join_nogvl(void* p) {
  struct mgr_args* a = p;
  a->s.st = rtmc_manager_join(a->m);
  keep_error(&a->s);
  return NULL;
}

static VALUE native_manager_join(VALUE self, VALUE m) {
  struct mgr_args a;
  (void)self;
  memset(&a, 0, sizeof a);
  a.m = unwrap(m, K_MANAGER);
  without_gvl(join_nogvl, &a, ubf_terminate, NULL);
  handle_invalidate(m);
  check_call(&a.s);
  return Qnil;
}

static VALUE native_manager_terminate(VALUE self) {
  (void)self;
  rtmc_manager_terminate();
  return Qnil;
}

static VALUE native_manager_get_config(VALUE self, VALUE m, VALUE key) {
  char* out = NULL;
  (void)self;
  check(rtmc_manager_get_config(unwrap(m, K_MANAGER), StringValueCStr(key), &out));
  return take_string(out);
}

/* register_factory(m, ["k", "v", ...], factory_index, lifecycle_mask) */
static VALUE native_manager_register_factory(VALUE self, VALUE m, VALUE profile, VALUE index, VALUE mask) {
  rtmc_component_vtable vt;
  const char** prof;
  long i, n;
  unsigned long bits = NUM2ULONG(mask);
  rtmc_status st;
  (void)self;
  Check_Type(profile, T_ARRAY);
  n = RARRAY_LEN(profile);
  prof = ALLOCA_N(const char*, n + 1);
  for (i = 0; i < n; ++i) {
    VALUE s = rb_ary_entry(profile, i);
    prof[i] = StringValueCStr(s);
  }
  prof[n] = NULL;
  memset(&vt, 0, sizeof vt);
  vt.size = sizeof vt;
  vt.create = cb_create;
  vt.destroy = cb_destroy;
#define SLOT(bit, field) \
  if (bits & (1ul << (bit))) vt.field = cb_##field;
  SLOT(0, on_initialize)
  SLOT(1, on_finalize)
  SLOT(2, on_startup)
  SLOT(3, on_shutdown)
  SLOT(4, on_activated)
  SLOT(5, on_deactivated)
  SLOT(6, on_execute)
  SLOT(7, on_aborting)
  SLOT(8, on_error)
  SLOT(9, on_reset)
  SLOT(10, on_state_update)
  SLOT(11, on_rate_changed)
#undef SLOT
  vt.on_config_update = cb_on_config_update;
  st = rtmc_manager_register_factory(unwrap(m, K_MANAGER), prof, &vt, (void*)(intptr_t)NUM2LONG(index));
  RB_GC_GUARD(profile);
  check(st);
  return Qnil;
}

static VALUE native_free_factory_slots(VALUE self) {
  (void)self;
  return UINT2NUM(rtmc_manager_free_factory_slots());
}

struct comp_args {
  struct status_call s;
  rtmc_manager* m;
  rtmc_component* c;
  char* str;
  int32_t ec_id;
  double hz;
  rtmc_component* out;
};

static VALUE component_object(rtmc_component* c) {
  ruby_user* u;
  if (!c) return Qnil;
  u = rtmc_component_user(c);
  return u ? u->obj : Qnil;
}

static void* create_component_nogvl(void* p) {
  struct comp_args* a = p;
  a->s.st = rtmc_manager_create_component(a->m, a->str, &a->out);
  keep_error(&a->s);
  return NULL;
}

/* The Ruby component, or nil for a component that is not a Ruby one. */
static VALUE native_manager_create_component(VALUE self, VALUE m, VALUE args) {
  struct comp_args a;
  (void)self;
  memset(&a, 0, sizeof a);
  a.m = unwrap(m, K_MANAGER);
  a.str = xstrdup_value(args);
  without_gvl(create_component_nogvl, &a, NULL, NULL);
  free(a.str);
  check_call(&a.s);
  return component_object(a.out);
}

static void* delete_component_nogvl(void* p) {
  struct comp_args* a = p;
  a->s.st = rtmc_manager_delete_component(a->m, a->str);
  keep_error(&a->s);
  return NULL;
}

static VALUE native_manager_delete_component(VALUE self, VALUE m, VALUE name) {
  struct comp_args a;
  (void)self;
  memset(&a, 0, sizeof a);
  a.m = unwrap(m, K_MANAGER);
  a.str = xstrdup_value(name);
  without_gvl(delete_component_nogvl, &a, NULL, NULL);
  free(a.str);
  check_call(&a.s);
  return Qnil;
}

static VALUE native_manager_get_component(VALUE self, VALUE m, VALUE name) {
  rtmc_component* c = NULL;
  rtmc_status st;
  (void)self;
  st = rtmc_manager_get_component(unwrap(m, K_MANAGER), StringValueCStr(name), &c);
  if (st == RTMC_NOT_FOUND) return Qnil;
  check(st);
  return component_object(c);
}

/* --- component --------------------------------------------------------------- */

static VALUE native_component_instance_name(VALUE self, VALUE c) {
  char* out = NULL;
  (void)self;
  check(rtmc_component_instance_name(unwrap(c, K_COMPONENT), &out));
  return take_string(out);
}

static VALUE native_component_ior(VALUE self, VALUE c) {
  char* out = NULL;
  (void)self;
  check(rtmc_component_ior(unwrap(c, K_COMPONENT), &out));
  return take_string(out);
}

static void* exit_nogvl(void* p) {
  struct comp_args* a = p;
  a->s.st = rtmc_component_exit(a->c);
  keep_error(&a->s);
  return NULL;
}

static VALUE native_component_exit(VALUE self, VALUE c) {
  struct comp_args a;
  (void)self;
  memset(&a, 0, sizeof a);
  a.c = unwrap(c, K_COMPONENT);
  without_gvl(exit_nogvl, &a, NULL, NULL);
  check_call(&a.s);
  return Qnil;
}

static void* activate_comp_nogvl(void* p) {
  struct comp_args* a = p;
  a->s.st = rtmc_component_activate(a->c, a->ec_id);
  keep_error(&a->s);
  return NULL;
}

static void* deactivate_comp_nogvl(void* p) {
  struct comp_args* a = p;
  a->s.st = rtmc_component_deactivate(a->c, a->ec_id);
  keep_error(&a->s);
  return NULL;
}

static void* set_rate_nogvl(void* p) {
  struct comp_args* a = p;
  a->s.st = rtmc_component_set_rate(a->c, a->ec_id, a->hz);
  keep_error(&a->s);
  return NULL;
}

static void* activate_config_set_nogvl(void* p) {
  struct comp_args* a = p;
  a->s.st = rtmc_component_activate_config_set(a->c, a->str);
  keep_error(&a->s);
  return NULL;
}

static VALUE comp_call(gvl_fn fn, VALUE c, VALUE ec, double hz, VALUE str) {
  struct comp_args a;
  memset(&a, 0, sizeof a);
  a.c = unwrap(c, K_COMPONENT);
  a.ec_id = NIL_P(ec) ? 0 : NUM2INT(ec);
  a.hz = hz;
  if (!NIL_P(str)) a.str = xstrdup_value(str);
  without_gvl(fn, &a, NULL, NULL);
  free(a.str);
  check_call(&a.s);
  return Qnil;
}

static VALUE native_component_activate(VALUE self, VALUE c, VALUE ec) {
  (void)self;
  return comp_call(activate_comp_nogvl, c, ec, 0, Qnil);
}

static VALUE native_component_deactivate(VALUE self, VALUE c, VALUE ec) {
  (void)self;
  return comp_call(deactivate_comp_nogvl, c, ec, 0, Qnil);
}

static VALUE native_component_set_rate(VALUE self, VALUE c, VALUE ec, VALUE hz) {
  (void)self;
  return comp_call(set_rate_nogvl, c, ec, NUM2DBL(hz), Qnil);
}

static VALUE native_component_activate_config_set(VALUE self, VALUE c, VALUE id) {
  (void)self;
  return comp_call(activate_config_set_nogvl, c, Qnil, 0, id);
}

static VALUE native_component_state(VALUE self, VALUE c, VALUE ec) {
  int32_t out = 0;
  (void)self;
  check(rtmc_component_state(unwrap(c, K_COMPONENT), NUM2INT(ec), &out));
  return INT2FIX(out);
}

static VALUE native_component_get_rate(VALUE self, VALUE c, VALUE ec) {
  double out = 0;
  (void)self;
  check(rtmc_component_get_rate(unwrap(c, K_COMPONENT), NUM2INT(ec), &out));
  return DBL2NUM(out);
}

static VALUE native_component_log(VALUE self, VALUE c, VALUE level, VALUE msg) {
  (void)self;
  check(rtmc_component_log(unwrap(c, K_COMPONENT), NUM2INT(level), StringValueCStr(msg)));
  return Qnil;
}

static VALUE native_component_log_enabled(VALUE self, VALUE c, VALUE level) {
  (void)self;
  return rtmc_component_log_enabled(unwrap(c, K_COMPONENT), NUM2INT(level)) ? Qtrue : Qfalse;
}

/* bind_parameter fires on_config_update on this thread (with the GVL). */
static VALUE native_component_bind_parameter(VALUE self, VALUE c, VALUE name, VALUE def) {
  (void)self;
  check(rtmc_component_bind_parameter(unwrap(c, K_COMPONENT), StringValueCStr(name), StringValueCStr(def)));
  return Qnil;
}

static VALUE native_component_get_parameter(VALUE self, VALUE c, VALUE name) {
  char* out = NULL;
  (void)self;
  check(rtmc_component_get_parameter(unwrap(c, K_COMPONENT), StringValueCStr(name), &out));
  return take_string(out);
}

/* --- data ports -------------------------------------------------------------- */

static VALUE native_component_add_inport(VALUE self, VALUE c, VALUE name, VALUE type) {
  rtmc_inport* p = NULL;
  (void)self;
  check(rtmc_component_add_inport(unwrap(c, K_COMPONENT), StringValueCStr(name), StringValueCStr(type), &p));
  return wrap(K_INPORT, p);
}

static VALUE native_component_add_outport(VALUE self, VALUE c, VALUE name, VALUE type) {
  rtmc_outport* p = NULL;
  (void)self;
  check(rtmc_component_add_outport(unwrap(c, K_COMPONENT), StringValueCStr(name), StringValueCStr(type), &p));
  return wrap(K_OUTPORT, p);
}

static VALUE native_inport_connector_count(VALUE self, VALUE p) {
  (void)self;
  return UINT2NUM(rtmc_inport_connector_count(unwrap(p, K_INPORT)));
}

static VALUE native_outport_connector_count(VALUE self, VALUE p) {
  (void)self;
  return UINT2NUM(rtmc_outport_connector_count(unwrap(p, K_OUTPORT)));
}

static VALUE native_inport_is_new(VALUE self, VALUE p) {
  (void)self;
  return rtmc_inport_is_new(unwrap(p, K_INPORT)) ? Qtrue : Qfalse;
}

static VALUE native_inport_is_empty(VALUE self, VALUE p) {
  (void)self;
  return rtmc_inport_is_empty(unwrap(p, K_INPORT)) ? Qtrue : Qfalse;
}

struct read_args {
  struct status_call s;
  rtmc_inport* p;
  char* connector;
  const uint8_t* data;
  size_t len;
  int le;
  int read;
};

static void* read_nogvl(void* p) {
  struct read_args* a = p;
  a->s.st = rtmc_inport_read(a->p, a->connector, &a->data, &a->len, &a->le, &a->read);
  keep_error(&a->s);
  return NULL;
}

/* [bytes, little_endian] or nil when there was no sample. */
static VALUE native_inport_read(VALUE self, VALUE p, VALUE connector) {
  struct read_args a;
  (void)self;
  memset(&a, 0, sizeof a);
  a.p = unwrap(p, K_INPORT);
  if (!NIL_P(connector)) a.connector = xstrdup_value(connector);
  without_gvl(read_nogvl, &a, NULL, NULL);
  free(a.connector);
  check_call(&a.s);
  if (!a.read) return Qnil;
  return rb_ary_new_from_args(2, rb_str_new((const char*)a.data, (long)a.len), a.le ? Qtrue : Qfalse);
}

struct write_args {
  struct status_call s;
  rtmc_outport* p;
  struct encode_ctx ctx;
  int ok;
};

static void* write_nogvl(void* p) {
  struct write_args* a = p;
  a->s.st = rtmc_outport_write(a->p, cb_encode, &a->ctx, &a->ok);
  keep_error(&a->s);
  return NULL;
}

/* outport_write(port, bytes, little_endian, proc(little_endian) -> bytes) */
static VALUE native_outport_write(VALUE self, VALUE p, VALUE bytes, VALUE le, VALUE proc) {
  struct write_args a;
  char* copy;
  (void)self;
  StringValue(bytes);
  memset(&a, 0, sizeof a);
  a.p = unwrap(p, K_OUTPORT);
  /* A copy: GC compaction may move an embedded string while the GVL is out. */
  copy = malloc((size_t)RSTRING_LEN(bytes) + 1);
  if (!copy) rb_raise(rb_eNoMemError, "out of memory");
  memcpy(copy, RSTRING_PTR(bytes), (size_t)RSTRING_LEN(bytes));
  a.ctx.bytes = copy;
  a.ctx.len = (size_t)RSTRING_LEN(bytes);
  a.ctx.little_endian = RTEST(le);
  a.ctx.proc = proc;
  without_gvl(write_nogvl, &a, NULL, NULL);
  free(copy);
  RB_GC_GUARD(proc);
  check_call(&a.s);
  return a.ok ? Qtrue : Qfalse;
}

/* --- service ports ----------------------------------------------------------- */

static rtmc_bytes bytes_of(VALUE s) {
  rtmc_bytes b;
  if (NIL_P(s)) {
    b.data = NULL;
    b.len = 0;
    return b;
  }
  StringValue(s);
  b.data = (const uint8_t*)RSTRING_PTR(s);
  b.len = (size_t)RSTRING_LEN(s);
  return b;
}

/* interface_create(repo_id, [base ids], [[name, oneway, result_tc|nil,
   [[pname, mode, tc]...], [exc_tc...]]...], little_endian). Keeps the GVL
   (librtmc copies everything and calls nobody), so the Ruby strings stay
   where they are. */
static VALUE native_interface_create(VALUE self, VALUE repo_id, VALUE bases, VALUE ops, VALUE le) {
  long nb, no, i, k;
  const char** base_ids;
  rtmc_operation_desc* descs;
  rtmc_interface* out = NULL;
  rtmc_status st;
  (void)self;
  Check_Type(bases, T_ARRAY);
  Check_Type(ops, T_ARRAY);
  nb = RARRAY_LEN(bases);
  no = RARRAY_LEN(ops);
  base_ids = ALLOCA_N(const char*, nb + 1);
  for (i = 0; i < nb; ++i) {
    VALUE s = rb_ary_entry(bases, i);
    base_ids[i] = StringValueCStr(s);
  }
  base_ids[nb] = NULL;
  descs = ALLOCA_N(rtmc_operation_desc, no > 0 ? no : 1);
  memset(descs, 0, sizeof(rtmc_operation_desc) * (size_t)(no > 0 ? no : 1));
  /* The param / exception arrays are freed below; a raise in between (a bad
     description) leaks them, which only a programming error does. */
  for (i = 0; i < no; ++i) {
    VALUE op = rb_ary_entry(ops, i), name, params, excs;
    long np, ne;
    rtmc_param_desc* pd;
    rtmc_bytes* ed;
    Check_Type(op, T_ARRAY);
    name = rb_ary_entry(op, 0);
    params = rb_ary_entry(op, 3);
    excs = rb_ary_entry(op, 4);
    Check_Type(params, T_ARRAY);
    Check_Type(excs, T_ARRAY);
    np = RARRAY_LEN(params);
    ne = RARRAY_LEN(excs);
    descs[i].name = StringValueCStr(name);
    descs[i].oneway = RTEST(rb_ary_entry(op, 1));
    descs[i].result_type = bytes_of(rb_ary_entry(op, 2));
    pd = ALLOC_N(rtmc_param_desc, np > 0 ? np : 1);
    for (k = 0; k < np; ++k) {
      VALUE p = rb_ary_entry(params, k), pn;
      Check_Type(p, T_ARRAY);
      pn = rb_ary_entry(p, 0);
      pd[k].name = StringValueCStr(pn);
      pd[k].mode = NUM2INT(rb_ary_entry(p, 1));
      pd[k].type = bytes_of(rb_ary_entry(p, 2));
    }
    ed = ALLOC_N(rtmc_bytes, ne > 0 ? ne : 1);
    for (k = 0; k < ne; ++k) ed[k] = bytes_of(rb_ary_entry(excs, k));
    descs[i].params = pd;
    descs[i].param_count = (uint32_t)np;
    descs[i].exceptions = ed;
    descs[i].exception_count = (uint32_t)ne;
  }
  st = rtmc_interface_create(StringValueCStr(repo_id), nb ? base_ids : NULL, descs, (uint32_t)no, RTEST(le), &out);
  for (i = 0; i < no; ++i) {
    xfree((void*)descs[i].params);
    xfree((void*)descs[i].exceptions);
  }
  RB_GC_GUARD(bases);
  RB_GC_GUARD(ops);
  check(st);
  return wrap(K_INTERFACE, out);
}

static VALUE native_interface_find_operation(VALUE self, VALUE iface, VALUE name) {
  uint32_t idx = 0;
  rtmc_status st;
  (void)self;
  st = rtmc_interface_find_operation(unwrap(iface, K_INTERFACE), StringValueCStr(name), &idx);
  if (st == RTMC_NOT_FOUND) return Qnil;
  check(st);
  return UINT2NUM(idx);
}

static VALUE native_component_add_corbaport(VALUE self, VALUE c, VALUE name) {
  rtmc_corbaport* p = NULL;
  (void)self;
  check(rtmc_component_add_corbaport(unwrap(c, K_COMPONENT), StringValueCStr(name), &p));
  return wrap(K_CORBAPORT, p);
}

/* register_provider(port, instance_name, type_name, iface, obj): obj gets
   _rtmc_dispatch(op_index, args, little_endian, reply) on a dispatcher, and
   OpenRTM._rtmc_release(obj) once the servant is gone. The caller keeps obj
   reachable until then. */
static VALUE native_corbaport_register_provider(VALUE self, VALUE port, VALUE inst, VALUE type, VALUE iface,
                                                VALUE obj) {
  ruby_user* u;
  rtmc_status st;
  (void)self;
  u = new_ruby_user(obj);
  if (!u) rb_raise(rb_eNoMemError, "out of memory");
  st = rtmc_corbaport_register_provider(unwrap(port, K_CORBAPORT), StringValueCStr(inst), StringValueCStr(type),
                                        unwrap(iface, K_INTERFACE), cb_dispatch, cb_release, u);
  /* On failure librtmc has destroyed the servant (release ran) or still
     holds it: u is its business either way. */
  check(st);
  return Qnil;
}

static VALUE native_corbaport_register_consumer(VALUE self, VALUE port, VALUE inst, VALUE type, VALUE iface) {
  rtmc_consumer* c = NULL;
  (void)self;
  check(rtmc_corbaport_register_consumer(unwrap(port, K_CORBAPORT), StringValueCStr(inst), StringValueCStr(type),
                                         unwrap(iface, K_INTERFACE), &c));
  return wrap(K_CONSUMER, c);
}

static VALUE native_consumer_is_connected(VALUE self, VALUE c) {
  (void)self;
  return rtmc_consumer_is_connected(unwrap(c, K_CONSUMER)) ? Qtrue : Qfalse;
}

static VALUE native_reply_set_result(VALUE self, VALUE r, VALUE any, VALUE le) {
  (void)self;
  StringValue(any);
  check(rtmc_reply_set_result(unwrap(r, K_REPLY), (const uint8_t*)RSTRING_PTR(any), (size_t)RSTRING_LEN(any),
                              RTEST(le)));
  return Qnil;
}

static VALUE native_reply_set_out(VALUE self, VALUE r, VALUE index, VALUE any, VALUE le) {
  (void)self;
  StringValue(any);
  check(rtmc_reply_set_out(unwrap(r, K_REPLY), NUM2UINT(index), (const uint8_t*)RSTRING_PTR(any),
                           (size_t)RSTRING_LEN(any), RTEST(le)));
  return Qnil;
}

static VALUE native_reply_set_user_exception(VALUE self, VALUE r, VALUE any, VALUE le) {
  (void)self;
  StringValue(any);
  check(rtmc_reply_set_user_exception(unwrap(r, K_REPLY), (const uint8_t*)RSTRING_PTR(any),
                                      (size_t)RSTRING_LEN(any), RTEST(le)));
  return Qnil;
}

static VALUE native_reply_set_system_exception(VALUE self, VALUE r, VALUE name, VALUE minor, VALUE completed) {
  (void)self;
  check(rtmc_reply_set_system_exception(unwrap(r, K_REPLY), StringValueCStr(name), NUM2UINT(minor),
                                        NUM2INT(completed)));
  return Qnil;
}

struct invoke_args {
  struct status_call s;
  rtmc_consumer* c;
  uint32_t op_index;
  rtmc_bytes* args;
  uint32_t n;
  int le;
  rtmc_call* out;
};

static void* invoke_nogvl(void* p) {
  struct invoke_args* a = p;
  a->s.st = rtmc_consumer_invoke(a->c, a->op_index, a->args, a->n, a->le, &a->out);
  keep_error(&a->s);
  return NULL;
}

static VALUE bytes_value(const rtmc_call* call, rtmc_status (*get)(const rtmc_call*, rtmc_bytes*)) {
  rtmc_bytes b;
  if (get(call, &b) != RTMC_OK || !b.data) return Qnil;
  return rb_str_new((const char*)b.data, (long)b.len);
}

/* consumer_invoke(consumer, op_index, [any bytes | nil...], little_endian)
   -> [:ok, result | nil, [out | nil...]] | [:user_exception, bytes]
    | [:system_exception, repo_id, minor, completed] | nil (not connected) */
static VALUE native_consumer_invoke(VALUE self, VALUE consumer, VALUE index, VALUE args, VALUE le) {
  struct invoke_args a;
  long i, n;
  int32_t outcome;
  VALUE r;
  (void)self;
  Check_Type(args, T_ARRAY);
  n = RARRAY_LEN(args);
  memset(&a, 0, sizeof a);
  a.c = unwrap(consumer, K_CONSUMER);
  a.op_index = NUM2UINT(index);
  a.le = RTEST(le);
  a.n = (uint32_t)n;
  a.args = calloc((size_t)(n > 0 ? n : 1), sizeof(rtmc_bytes));
  for (i = 0; i < n; ++i) {
    VALUE s = rb_ary_entry(args, i);
    if (NIL_P(s)) continue;
    StringValue(s);
    uint8_t* copy = malloc((size_t)RSTRING_LEN(s) + 1);
    memcpy(copy, RSTRING_PTR(s), (size_t)RSTRING_LEN(s));
    a.args[i].data = copy;
    a.args[i].len = (size_t)RSTRING_LEN(s);
  }
  without_gvl(invoke_nogvl, &a, NULL, NULL);
  for (i = 0; i < n; ++i) free((void*)a.args[i].data);
  free(a.args);
  if (a.s.st == RTMC_BAD_STATE) {
    free(a.s.err);
    return Qnil;
  }
  check_call(&a.s);
  outcome = rtmc_call_outcome(a.out);
  if (outcome == RTMC_CALL_OK) {
    VALUE outs = rb_ary_new_capa(n);
    for (i = 0; i < n; ++i) {
      rtmc_bytes b;
      if (rtmc_call_out(a.out, (uint32_t)i, &b) == RTMC_OK && b.data)
        rb_ary_push(outs, rb_str_new((const char*)b.data, (long)b.len));
      else
        rb_ary_push(outs, Qnil);
    }
    r = rb_ary_new_from_args(3, ID2SYM(rb_intern("ok")), bytes_value(a.out, rtmc_call_result), outs);
  } else if (outcome == RTMC_CALL_USER_EXCEPTION) {
    r = rb_ary_new_from_args(2, ID2SYM(rb_intern("user_exception")), bytes_value(a.out, rtmc_call_user_exception));
  } else {
    const char* id = NULL;
    uint32_t minor = 0;
    int32_t completed = RTMC_COMPLETED_MAYBE;
    rtmc_call_system_exception(a.out, &id, &minor, &completed);
    r = rb_ary_new_from_args(4, ID2SYM(rb_intern("system_exception")),
                             rb_utf8_str_new_cstr(id ? id : "IDL:omg.org/CORBA/UNKNOWN:1.0"), UINT2NUM(minor),
                             INT2FIX(completed));
  }
  rtmc_call_free(a.out);
  return r;
}

/* --- init -------------------------------------------------------------------- */

void Init_openrtm_ext(void) {
  uint32_t v = rtmc_abi_version();
  mOpenRTM = rb_define_module("OpenRTM");
  mNative = rb_define_module_under(mOpenRTM, "Native");
  eError = rb_define_class_under(mOpenRTM, "Error", rb_eStandardError);
  cHandle = rb_define_class_under(mNative, "Handle", rb_cObject);
  rb_undef_alloc_func(cHandle);
  rb_define_method(cHandle, "invalidate", handle_invalidate, 0);
  rb_define_method(cHandle, "alive?", handle_alive, 0);
  rb_define_method(cHandle, "kind", handle_kind, 0);
  rb_define_method(cHandle, "==", handle_equal, 1);

  if ((v >> 16) != EXT_ABI_MAJOR || (v & 0xffff) < EXT_ABI_MINOR)
    rb_raise(rb_eLoadError, "librtmc ABI %u.%u does not fit this openrtm-aist gem (needs %d.%d or a later %d.x)",
             v >> 16, v & 0xffff, EXT_ABI_MAJOR, EXT_ABI_MINOR, EXT_ABI_MAJOR);
  rb_define_const(mNative, "ABI", rb_ary_new_from_args(2, INT2FIX(EXT_ABI_MAJOR), INT2FIX(EXT_ABI_MINOR)));

  id_spawn_dispatcher = rb_intern("spawn_dispatcher");
  id_cb_create = rb_intern("_rtmc_create");
  id_cb_destroy = rb_intern("_rtmc_destroy");
  id_cb_lifecycle = rb_intern("_rtmc_lifecycle");
  id_cb_config = rb_intern("_rtmc_config_update");
  id_cb_module_init = rb_intern("_rtmc_module_init");
  id_cb_dispatch = rb_intern("_rtmc_dispatch");
  id_cb_release = rb_intern("_rtmc_release");
  id_call = rb_intern("call");

#define DEF(name, fn, argc) rb_define_module_function(mNative, name, fn, argc)
  DEF("dispatcher_loop", native_dispatcher_loop, 0);
  DEF("dispatcher_count", native_dispatcher_count, 0);
  DEF("abi_version", native_abi_version, 0);
  DEF("openrtm_version", native_openrtm_version, 0);
  DEF("orb_name", native_orb_name, 0);

  DEF("manager_init", native_manager_init, 1);
  DEF("manager_set_module_init", native_manager_set_module_init, 1);
  DEF("manager_activate", native_manager_activate, 1);
  DEF("manager_run", native_manager_run, 2);
  DEF("manager_join", native_manager_join, 1);
  DEF("manager_terminate", native_manager_terminate, 0);
  DEF("manager_get_config", native_manager_get_config, 2);
  DEF("manager_register_factory", native_manager_register_factory, 4);
  DEF("free_factory_slots", native_free_factory_slots, 0);
  DEF("manager_create_component", native_manager_create_component, 2);
  DEF("manager_delete_component", native_manager_delete_component, 2);
  DEF("manager_get_component", native_manager_get_component, 2);

  DEF("component_instance_name", native_component_instance_name, 1);
  DEF("component_ior", native_component_ior, 1);
  DEF("component_exit", native_component_exit, 1);
  DEF("component_activate", native_component_activate, 2);
  DEF("component_deactivate", native_component_deactivate, 2);
  DEF("component_state", native_component_state, 2);
  DEF("component_get_rate", native_component_get_rate, 2);
  DEF("component_set_rate", native_component_set_rate, 3);
  DEF("component_log", native_component_log, 3);
  DEF("component_log_enabled", native_component_log_enabled, 2);
  DEF("component_bind_parameter", native_component_bind_parameter, 3);
  DEF("component_get_parameter", native_component_get_parameter, 2);
  DEF("component_activate_config_set", native_component_activate_config_set, 2);

  DEF("component_add_inport", native_component_add_inport, 3);
  DEF("component_add_outport", native_component_add_outport, 3);
  DEF("inport_connector_count", native_inport_connector_count, 1);
  DEF("outport_connector_count", native_outport_connector_count, 1);
  DEF("inport_is_new", native_inport_is_new, 1);
  DEF("inport_is_empty", native_inport_is_empty, 1);
  DEF("inport_read", native_inport_read, 2);
  DEF("outport_write", native_outport_write, 4);

  DEF("interface_create", native_interface_create, 4);
  DEF("interface_find_operation", native_interface_find_operation, 2);
  DEF("component_add_corbaport", native_component_add_corbaport, 2);
  DEF("corbaport_register_provider", native_corbaport_register_provider, 5);
  DEF("corbaport_register_consumer", native_corbaport_register_consumer, 4);
  DEF("consumer_is_connected", native_consumer_is_connected, 1);
  DEF("consumer_invoke", native_consumer_invoke, 4);
  DEF("reply_set_result", native_reply_set_result, 3);
  DEF("reply_set_out", native_reply_set_out, 4);
  DEF("reply_set_user_exception", native_reply_set_user_exception, 3);
  DEF("reply_set_system_exception", native_reply_set_system_exception, 4);
#undef DEF

  ruby_vm_at_exit(at_exit_dispatchers);
}
