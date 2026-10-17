/*
 * inferise_storage.h — C interface to Zig Storage.
 *
 * Byte storage over scheme-routed backends (memory, file, container, bundle)
 * behind one interface, with a JSON format layer above it.
 *
 * Threading
 * ---------
 * The library is thread-safe once initialised. Operations are submitted and
 * complete on a worker thread, so a completion callback may run on any thread and
 * must be reentrancy-safe. When the runtime cannot spawn, an operation runs inline
 * and its callback fires *before* the submitting call returns — callers must
 * tolerate both orderings.
 *
 * Submissions are concurrent, not ordered: two calls made back to back may run in
 * either order. Anything order-dependent must be chained, by submitting the next
 * call from the previous one's completion. This matters most for a staged
 * replacement, where open, append, and save only mean what they say in sequence.
 *
 * Overlapping calls on one node are safe but unordered — the library serialises
 * them internally, so nothing is corrupted, but which lands first is undefined,
 * exactly as for two write(2)s to one descriptor. Getting the bytes in the order
 * you meant is the caller's job. The cost is that inferise_storage_close, which is
 * synchronous, waits for any operation still running on that node.
 *
 * Lifetimes
 * ---------
 * A node handle and the callback context must stay valid until that operation's
 * callback has run. Byte buffers passed to write/append need only be valid
 * for the duration of the submitting call — the library copies them — so a
 * scoped buffer is safe. Bytes delivered by a read callback are owned by the
 * caller and must be released with inferise_storage_free.
 *
 * This header is hand-written and kept in step with src/ffi.zig by a test that
 * compiles the two against each other.
 */

#ifndef INFERISE_STORAGE_H
#define INFERISE_STORAGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* Errors                                                                      */

/* Zero is success; every other value maps onto one storage error case. */
typedef enum {
    INFERISE_STORAGE_OK = 0,
    INFERISE_STORAGE_NOT_FOUND = 1,
    INFERISE_STORAGE_ALREADY_EXISTS = 2,
    INFERISE_STORAGE_INVALID_URL = 3,
    INFERISE_STORAGE_PERMISSION = 4,
    INFERISE_STORAGE_DIRECTORY_NOT_EMPTY = 5,
    INFERISE_STORAGE_NOT_A_DIRECTORY = 6,
    INFERISE_STORAGE_UNSUPPORTED = 7,
    INFERISE_STORAGE_TRANSIENT = 8,
    INFERISE_STORAGE_PERMANENT = 9,
    INFERISE_STORAGE_CANCELLED = 10,
    INFERISE_STORAGE_OUT_OF_MEMORY = 11,
    /* Not initialised, or a required argument was null. */
    INFERISE_STORAGE_INVALID_STATE = 12,
    /*
     * The contents could not be flushed to the storage medium. Committing a
     * staged replacement leaves the destination untouched, so a retry is safe.
     * Flushing in-place mutations means they have already landed and are visible;
     * only their durability is unknown, so retrying them would apply them twice.
     */
    INFERISE_STORAGE_NOT_DURABLE = 13,
    /*
     * A node in the operation has a session open. Only inferise_storage_move
     * reports this: every other operation waits for the session ahead of it, but a
     * session commit renames a staged file onto the very path being moved, so
     * waiting would commit onto an address the caller no longer means.
     */
    INFERISE_STORAGE_BUSY = 14
} inferise_storage_error;

/* -------------------------------------------------------------------------- */
/* Types                                                                       */

/* An address. Created with inferise_storage_node_create. */
typedef struct inferise_storage_node inferise_storage_node;

/* An open directory walk. Created with inferise_storage_enumerate_open. */
typedef struct inferise_storage_iterator inferise_storage_iterator;

/*
 * A raw file handle, opened with inferise_storage_open_file and owned by the
 * caller: a file descriptor on POSIX, closed with close(2); a HANDLE on Windows,
 * closed with CloseHandle.
 */
#ifdef _WIN32
typedef void *inferise_storage_file;
#else
typedef int inferise_storage_file;
#endif

/* What inferise_storage_open_file opens a file for. */
typedef enum {
    /* Read only, from the start. */
    INFERISE_STORAGE_OPEN_READ = 0,
    /* Write only, from the start, over what is there. */
    INFERISE_STORAGE_OPEN_WRITE = 1,
    /* Write only, from the end the file had when it was opened (not O_APPEND). */
    INFERISE_STORAGE_OPEN_APPEND = 2
} inferise_storage_open_mode;

/*
 * The outcome of one operation.
 *
 * `bytes`/`length` are populated by the operations that hand back bytes or an
 * address, and are owned by the caller from the moment the callback fires.
 * `present` carries a yes-or-no answer, and for available_space says whether
 * `value` is known. `value` is zero for every other operation.
 */
typedef struct {
    inferise_storage_error code;
    const uint8_t *bytes;
    size_t length;
    bool present;
    uint64_t value;
} inferise_storage_result;

/*
 * Delivers the outcome of one submitted operation.
 *
 * Invoked exactly once for every operation that was accepted, and never for one
 * that was not — a non-OK return from the submitting call means nothing will
 * arrive. May run on any thread, and may run before the submitting call returns
 * when the runtime cannot spawn, so an implementation must tolerate both
 * orderings. The result is borrowed for the duration of the call; the bytes it
 * carries are not, and must be released with inferise_storage_free.
 *
 * - `context`: The opaque context handed to the submitting call, untouched.
 * - `result`: The outcome, borrowed for the duration of this call.
 */
typedef void (*inferise_storage_completion)(void *context,
                                            const inferise_storage_result *result);

/*
 * The configuration one call runs under.
 *
 * Travels with the call rather than being stored globally, so two callers
 * configured differently never interfere. A call's options describe it in full: a
 * null field — or a null struct — takes the default supplied at init, so one call's
 * override never carries into the next. A session is unaffected by later calls
 * changing them, since it fixes its destination at open.
 */
typedef struct {
    /* Container directory container:// resolves beneath, replacing it in full. */
    const char *container_root;
    /* Bundle directory used for bundle:// with an empty or localhost host. */
    const char *bundle_path;
    /*
     * How long one http:// or https:// request may take, in milliseconds, when
     * has_timeout_ms is set; 0 then means no bound. Per request, not per session:
     * an open and a save under a five-second timeout get five seconds each, not
     * five between them.
     *
     * Left at 0 an http:// operation can block indefinitely on a server that
     * accepts a connection and then stalls. Ignored by every other scheme.
     */
    uint64_t timeout_ms;
    /*
     * Whether timeout_ms applies to this call, rather than the default from init.
     * inferise_storage_init itself takes timeout_ms as the default either way.
     */
    bool has_timeout_ms;
    /*
     * Directory file:// is confined beneath: every address resolves under it, and
     * one that climbs out — by `..` or through a symbolic link — is INVALID_URL.
     */
    const char *file_root;
    /*
     * The most bytes an http:// or https:// response body may decode to, when
     * has_max_body_bytes is set; 0 then means no cap. Counted after decompression,
     * so it bounds a compressed body's expansion as well as a plain body. A body
     * past it is PERMANENT. Left uncapped, a hostile server can exhaust memory —
     * cheaply, since a whole-body read accepts gzip.
     */
    uint64_t max_body_bytes;
    /* Whether max_body_bytes applies to this call, rather than the default from init. */
    bool has_max_body_bytes;
} inferise_storage_options;

/*
 * A node's attributes.
 *
 * String fields borrow from the node and stay valid until it is freed or its
 * attributes are refetched. The has_* flags distinguish "unset" from zero.
 */
typedef struct {
    uint64_t size;
    bool has_size;
    int64_t created;
    bool has_created;
    int64_t modified;
    bool has_modified;
    const char *content_type;
    const char *etag;
    const char *owner;
} inferise_storage_attributes;

/* Parameters for read. has_length false means "to the end of the asset". */
typedef struct {
    uint64_t offset;
    uint64_t length;
    bool has_length;
    const inferise_storage_options *options;
} inferise_storage_read_request;

/* Parameters for open, write, and append. */
typedef struct {
    const uint8_t *bytes;
    size_t length;
    /* write only: must be within the asset — writing past the end fails. */
    uint64_t offset;
    /* write only: how many bytes of `bytes` to lay down. */
    uint64_t limit;
    /* false means "all of `bytes`". */
    bool has_limit;
    /* open only: content type to record, or null to infer it from the URL. */
    const char *content_type;
    const inferise_storage_options *options;
} inferise_storage_write_request;

/*
 * Receives one chunk of a streamed read.
 *
 * Called once per run of bytes as the transfer produces it, always on the thread
 * running the operation and always before that operation's completion fires. The
 * bytes are borrowed for the duration of the call and must be copied rather than
 * retained. There is no way to pause or refuse a chunk, so a consumer slower than
 * the backend has to absorb the difference itself.
 *
 * - `context`: The opaque context handed to inferise_storage_stream, untouched.
 * - `bytes`: The chunk, borrowed for the duration of this call.
 * - `length`: How many bytes the chunk holds.
 */
typedef void (*inferise_storage_chunk)(void *context, const uint8_t *bytes, size_t length);

/* Diagnostic severity, ordered least to most severe. */
typedef enum {
    INFERISE_STORAGE_LOG_DEBUG = 0,
    INFERISE_STORAGE_LOG_INFO = 1,
    INFERISE_STORAGE_LOG_WARN = 2,
    INFERISE_STORAGE_LOG_ERROR = 3
} inferise_storage_log_level;

/*
 * Receives one diagnostic record.
 *
 * Called for every record at or above the configured level, on whichever thread
 * produced it, so an implementation must be reentrancy-safe. `scope` and `message`
 * are borrowed for the duration of the call only and must be copied rather than
 * retained. An overlong message arrives truncated rather than split, because
 * logging must never fail or allocate.
 *
 * - `level`: Severity of the record.
 * - `scope`: The library scope it came from, borrowed for this call.
 * - `message`: The rendered text, borrowed for this call.
 */
typedef void (*inferise_storage_log_callback)(inferise_storage_log_level level,
                                              const char *scope,
                                              const char *message);

/* -------------------------------------------------------------------------- */
/* Lifecycle                                                                   */

/*
 * Initialises the library.
 *
 * Must be called before any operation is submitted. Idempotent: a second call
 * while the library is running reports OK without disturbing anything, so several
 * components of one process can each initialise defensively. The options become
 * process-wide defaults that every node created afterwards starts from, and a
 * per-call options struct overrides them for one operation.
 *
 * - `options`: Process-wide defaults, or null to take the built-in ones.
 * - Returns: OK on success or when already initialised, OUT_OF_MEMORY otherwise.
 */
inferise_storage_error inferise_storage_init(const inferise_storage_options *options);

/*
 * Waits for in-flight operations, then releases the library's state.
 *
 * Safe to call while other threads are calling in: a call that has already been
 * accepted completes, and one arriving afterwards reports
 * INFERISE_STORAGE_INVALID_STATE rather than touching released memory. The worker
 * pool is deliberately kept alive, because node and iterator handles may outlive
 * this call and releasing one runs through it. Cannot fail, and does nothing when
 * the library was never initialised.
 *
 * Must not be called from a completion or chunk callback: that callback's own
 * operation is one of those in flight, so the wait could never end. Such a call is
 * refused — logged and ignored — rather than deadlocking.
 */
void inferise_storage_deinit(void);

/*
 * Reports the package version.
 *
 * A static string compiled into the library, so it needs no initialisation, cannot
 * fail, and must not be freed.
 *
 * - Returns: The version text, NUL-terminated and valid for the life of the
 *   process.
 */
const char *inferise_storage_version(void);

/*
 * Releases bytes a completion delivered.
 *
 * The only correct way to release them: they come from the library's allocator
 * rather than the host's, so free() on them is undefined. Every completion whose
 * result carries non-null `bytes` hands over a buffer the caller then owns — read,
 * the JSON loads, move, resolve and list among them. A null pointer is accepted
 * and does nothing, and the call works after inferise_storage_deinit.
 *
 * - `bytes`: The buffer a completion delivered, or null to do nothing.
 * - `length`: How many bytes it holds, exactly as the completion reported.
 */
void inferise_storage_free(const uint8_t *bytes, size_t length);

/* -------------------------------------------------------------------------- */
/* Diagnostics                                                                 */

/*
 * Installs a diagnostics sink, or restores stderr when passed null.
 *
 * How diagnostics reach a host's own logging rather than stderr, which for a
 * library embedded in an application is usually the only place they are visible at
 * all. Applies process wide and takes effect for records emitted after it returns;
 * one already being delivered is unaffected.
 *
 * - `callback`: The sink diagnostics are delivered to, or null for stderr.
 */
void inferise_storage_set_log_callback(inferise_storage_log_callback callback);

/*
 * Sets the minimum severity that is still delivered.
 *
 * Records below the level are dropped before they are formatted, so a suppressed
 * one costs nothing but the comparison. Defaults to debug in debug builds and warn
 * otherwise, and applies process wide.
 *
 * - `level`: The lowest severity that is still delivered.
 */
void inferise_storage_set_log_level(inferise_storage_log_level level);

/* -------------------------------------------------------------------------- */
/* Nodes                                                                       */

/*
 * Addresses `url`, handing back a node handle.
 *
 * The handle every operation starts from: it carries the canonicalised address and
 * the backend its scheme selected, and stays valid until it is freed. The address
 * is canonicalised rather than kept verbatim — escapes are decoded and re-encoded
 * by one rule, a text naming no routable scheme becomes a file:// address, and an
 * empty authority becomes localhost — so the string handed back by
 * inferise_storage_node_url may differ from the one passed in, and two spellings of
 * one address produce equal nodes.
 *
 * - `url`: The URL to address, NUL-terminated.
 * - Returns: A handle the caller must release with inferise_storage_node_free, or
 *   null when the URL cannot be represented, the library is not initialised, or
 *   memory ran out.
 */
inferise_storage_node *inferise_storage_node_create(const char *url);

/*
 * Addresses a filesystem path, handing back a file:// node handle.
 *
 * inferise_storage_node_create reads its argument as a URL, which is wrong for a
 * path: a `%` in a name is taken for an escape, and a relative path resolves from
 * the root. This resolves the path against the current directory and escapes each
 * segment, so the node names exactly the file the path does. A trailing separator
 * addresses a directory.
 *
 * - `path`: The filesystem path, absolute or relative, NUL-terminated.
 * - Returns: A handle the caller must release with inferise_storage_node_free, or
 *   null when the path is empty, the library is not initialised, or memory ran out.
 */
inferise_storage_node *inferise_storage_node_create_path(const char *path);

/*
 * Releases a node handle.
 *
 * Discards any session open on it rather than committing, since staged contents
 * were never promised to anyone, and invalidates every string previously borrowed
 * from the handle. A null pointer is accepted and does nothing, and the call works
 * after inferise_storage_deinit — a handle that outlives the library must still be
 * releasable, or it is stranded for the life of the process.
 *
 * - `node`: The handle to release, or null to do nothing.
 */
void inferise_storage_node_free(inferise_storage_node *node);

/*
 * Reports the node's canonical URL.
 *
 * The spelling to store or hand back to node_create, and not necessarily the one
 * passed in. The bytes are borrowed for the node's lifetime and are not
 * NUL-terminated, so a caller wanting a C string copies them.
 *
 * - `node`: The handle whose URL is wanted.
 * - `length`: Set to the URL's byte count, or null when the caller does not want
 *   it.
 * - Returns: The URL bytes, or null when `node` is null.
 */
const uint8_t *inferise_storage_node_url(inferise_storage_node *node, size_t *length);

/*
 * Reports the node's decoded address.
 *
 * For display only. Decoding is lossy for the characters that delimit a URL, so
 * this must not be handed back to node_create — use inferise_storage_node_url for
 * that. Borrowed for the node's lifetime and not NUL-terminated.
 *
 * - `node`: The handle whose address is wanted.
 * - `length`: Set to the byte count, or null when the caller does not want it.
 * - Returns: The decoded address, or null when `node` is null.
 */
const uint8_t *inferise_storage_node_absolute_string(inferise_storage_node *node, size_t *length);

/*
 * Reports the node's scheme.
 *
 * Never empty: an address naming no routable scheme is read as a file:// one, so
 * there is always a scheme to report. Borrowed for the node's lifetime and not
 * NUL-terminated.
 *
 * - `node`: The handle whose scheme is wanted.
 * - `length`: Set to the byte count, or null when the caller does not want it.
 * - Returns: The scheme text, or null when `node` is null.
 */
const uint8_t *inferise_storage_node_scheme(inferise_storage_node *node, size_t *length);

/*
 * Reports the node's authority.
 *
 * Never empty: an address carrying no authority, or an empty one, takes the default
 * of localhost. Borrowed for the node's lifetime and not NUL-terminated.
 *
 * - `node`: The handle whose host is wanted.
 * - `length`: Set to the byte count, or null when the caller does not want it.
 * - Returns: The host text, or null when `node` is null.
 */
const uint8_t *inferise_storage_node_host(inferise_storage_node *node, size_t *length);

/*
 * Reports the node's key within its container.
 *
 * Decoded and without a leading slash, which is the form a backend resolves
 * against. For container:// and bundle:// the key is relative to a root the address
 * never spells, so it is not the path the asset occupies on disk. Borrowed for the
 * node's lifetime and not NUL-terminated.
 *
 * - `node`: The handle whose path is wanted.
 * - `length`: Set to the byte count, or null when the caller does not want it.
 * - Returns: The path text, or null when `node` is null.
 */
const uint8_t *inferise_storage_node_path(inferise_storage_node *node, size_t *length);

/*
 * Reports the port the address named — never a scheme default, so https://h/a and
 * https://h:443/a are different addresses. Only the network schemes carry one.
 *
 * - `node`: The handle whose port is wanted.
 * - `port`: Set to the port when there is one; left alone otherwise.
 * - Returns: Whether the address named a port.
 */
bool inferise_storage_node_port(inferise_storage_node *node, uint16_t *port);

/*
 * Reports the query, without its leading `?`, exactly as written — never decoded.
 * Borrowed for the node's lifetime and not NUL-terminated.
 *
 * - `node`: The handle whose query is wanted.
 * - `length`: Set to the byte count, or null when the caller does not want it.
 * - Returns: The query text, or null when the address carries none.
 */
const uint8_t *inferise_storage_node_query(inferise_storage_node *node, size_t *length);

/*
 * Reports whether the address denotes a directory rather than an asset.
 *
 * Answered from the address alone — a trailing separator is the only marker — so no
 * backend is consulted and nothing is read. Binding on the four local backends,
 * which refuse the byte operations on such an address, and advisory on http://,
 * where a trailing slash is an ordinary URL.
 *
 * - `node`: The handle to inspect.
 * - Returns: Whether the address denotes a directory; false when `node` is null.
 */
bool inferise_storage_node_is_directory(inferise_storage_node *node);

/*
 * Reports the content type the address implies.
 *
 * Read from the path's extension alone, so it says nothing about what is actually
 * stored, and an unrecognised extension implies application/octet-stream rather
 * than nothing. Borrowed for the node's lifetime and not NUL-terminated.
 *
 * - `node`: The handle to inspect.
 * - `length`: Set to the byte count, or null when the caller does not want it.
 * - Returns: The inferred type, or null when `node` is null.
 */
const uint8_t *inferise_storage_node_inferred_content_type(inferise_storage_node *node, size_t *length);

/*
 * Reports whether two handles address the same asset.
 *
 * The comparison is the library's, not the caller's: two spellings of one address
 * are equal here even though their texts differ. Nothing else about either handle
 * is consulted — neither the backend nor the attributes each has read.
 *
 * - `left`: The first handle.
 * - `right`: The second handle.
 * - Returns: Whether both name the same asset; false when either is null.
 */
bool inferise_storage_node_equals(inferise_storage_node *left, inferise_storage_node *right);

/*
 * Hashes the node's address.
 *
 * Agrees with inferise_storage_node_equals, so a host keying a table on this never
 * sees one asset as two entries, and is stable for the handle's whole life. Not a
 * cryptographic hash, and not stable across builds.
 *
 * - `node`: The handle to hash.
 * - Returns: The hash, or zero when `node` is null.
 */
uint64_t inferise_storage_node_hash(inferise_storage_node *node);

/*
 * Discards every asset held by the process-wide memory:// store.
 *
 * For tests, so a suite can start from a known state; nothing in ordinary use needs
 * it. Destructive to every live memory:// node in the process, and it does not
 * touch sessions staged on them, so a node with one open will revive its key when
 * it commits — call this with no live nodes. Cannot fail, and works whether or not
 * the library is initialised.
 */
void inferise_storage_memory_reset(void);

/* -------------------------------------------------------------------------- */
/* JSON format layer                                                           */
/*                                                                             */
/* Documents rather than typed values: the Zig entries are generic over a Zig   */
/* type, which has no C spelling. A caller encodes its own values and this      */
/* surface owns every rule above that — sorted-key output, best-effort reads,   */
/* and set_key's refusal to write a document it could not read.                 */
/*                                                                             */
/* Best-effort, unlike every other entry point: a missing, corrupt, or          */
/* unreadable document completes OK with a null `bytes` pointer rather than an  */
/* error code.                                                                  */

/*
 * Reads the whole document.
 *
 * Best-effort, unlike the byte operations: an absent, corrupt, or unreadable
 * document completes OK with a null `bytes` pointer rather than an error, so a
 * caller substitutes its own default instead of branching on failure. Nothing is
 * written, so collapsing a read failure into a miss costs nothing.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `bytes` is null when there is no usable
 *   document, and must otherwise be released with inferise_storage_free.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_json_load(inferise_storage_node *node,
                                                  const inferise_storage_options *options,
                                                  void *context,
                                                  inferise_storage_completion completion);

/*
 * Stores `json` as the whole document, atomically.
 *
 * Replaces the document outright, so any key it previously held is gone —
 * inferise_storage_json_set_key is what preserves siblings. The text is normalised
 * before it lands, with sorted keys, so a document written here is byte-identical to
 * one the Zig entries wrote, whatever encoder produced it. Committed through a
 * session and flushed, because configuration is precisely what must not be
 * half-written after a crash.
 *
 * - `node`: The handle the operation runs against.
 * - `json`: The document to store; needs only to survive this call.
 * - `length`: Byte count of `json`.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `present` reports whether it was stored.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_json_save(inferise_storage_node *node,
                                                  const uint8_t *json,
                                                  size_t length,
                                                  const inferise_storage_options *options,
                                                  void *context,
                                                  inferise_storage_completion completion);

/*
 * Reads one top-level key's value.
 *
 * The read half of letting several stores share one document, each owning one
 * top-level key, so a caller never parses the siblings. Best-effort like
 * inferise_storage_json_load: an absent asset, a document that is not an object, and
 * an absent key all complete OK with a null `bytes` pointer.
 *
 * - `node`: The handle the operation runs against.
 * - `key`: The top-level key to read; needs only to survive this call.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `bytes` is null when the key is absent, and
 *   must otherwise be released with inferise_storage_free.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_json_get_key(inferise_storage_node *node,
                                                      const char *key,
                                                      const inferise_storage_options *options,
                                                      void *context,
                                                      inferise_storage_completion completion);

/*
 * Merges `json` in under `key`, leaving every sibling key untouched.
 *
 * What lets several stores share one document. Refuses to write when the document
 * could not be read: an absent or non-object asset resets, while a permission or
 * resource failure reports `present` false and leaves the asset alone — collapsing
 * the two would drop every sibling key on a failure that says nothing about them.
 * Last-write-wins, and there is no locking here, so two callers merging into one
 * document concurrently is the caller's problem to order.
 *
 * - `node`: The handle the operation runs against.
 * - `key`: The top-level key to write; needs only to survive this call.
 * - `json`: The key's new value; needs only to survive this call.
 * - `length`: Byte count of `json`.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `present` reports whether it was written.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_json_set_key(inferise_storage_node *node,
                                                        const char *key,
                                                        const uint8_t *json,
                                                        size_t length,
                                                        const inferise_storage_options *options,
                                                        void *context,
                                                        inferise_storage_completion completion);

/*
 * Copies the node's currently-known attributes into `out`.
 *
 * Synchronous and reads nothing: it reports the snapshot the last
 * inferise_storage_fetch_attributes or walk left on the node, so a caller wanting
 * current values fetches first. Anything the node does not know is reported through
 * the matching has_ flag rather than a sentinel, and a string field is null when
 * unset. The strings borrow from the node and stay valid until it is freed or its
 * attributes are refetched.
 *
 * - `node`: The handle whose attributes are wanted.
 * - `out`: Where the attributes are written, overwritten in full.
 * - Returns: OK, or INVALID_STATE when either argument is null.
 */
inferise_storage_error inferise_storage_node_attributes(inferise_storage_node *node,
                                                        inferise_storage_attributes *out);

/* -------------------------------------------------------------------------- */
/* Operations                                                                  */
/*                                                                             */
/* Each submits and returns immediately. A non-OK return means nothing was      */
/* submitted and the callback will NOT run; OK means it will run exactly once.  */

/*
 * Reads an asset, delivering its bytes to the completion.
 *
 * The bytes arrive as one buffer the caller then owns and must release with
 * inferise_storage_free; use inferise_storage_stream when the asset should never be
 * held whole. A range running past the end delivers what is there, and one starting
 * at or past it delivers no bytes rather than failing. Reports NOT_FOUND when
 * nothing is stored, which keeps absent distinguishable from empty. While a session
 * is open on the node this still reads the previously committed contents.
 *
 * - `node`: The handle the operation runs against.
 * - `request`: The byte range to read, and any per-call overrides.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_read(inferise_storage_node *node,
                                             const inferise_storage_read_request *request,
                                             void *context,
                                             inferise_storage_completion completion);

/*
 * Streams a read into `chunk` rather than materialising it.
 *
 * The read for an asset larger than memory: no call ever sees the whole body. The
 * backend holds its lock or file handle for the whole transfer, so the result can
 * never straddle a session commit — it is the contents from before the commit or the
 * ones from after it. On disk that does not exclude the in-place mutations, which
 * write through their own descriptor and can land partway through a transfer. The
 * chunk callback cannot pause the transfer, so a consumer slower than the backend
 * absorbs the difference itself.
 *
 * - `node`: The handle the operation runs against.
 * - `request`: The byte range to stream, and any per-call overrides.
 * - `chunk`: Invoked for each run of bytes as it is produced.
 * - `context`: Passed to both the chunk callback and the completion, untouched.
 * - `completion`: Invoked exactly once when the transfer finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_stream(inferise_storage_node *node,
                                               const inferise_storage_read_request *request,
                                               inferise_storage_chunk chunk,
                                               void *context,
                                               inferise_storage_completion completion);

/*
 * Begins replacing a node's contents, staged until inferise_storage_save.
 *
 * The staged contents start empty — this is a replacement rather than an edit of
 * what is there, and the asset need not exist. Build them with inferise_storage_write
 * and inferise_storage_append, then commit with inferise_storage_save, which swaps
 * them in atomically so a reader sees the previous contents or the new ones and never
 * a partial asset. inferise_storage_close discards the session, as does freeing the
 * node. The three calls only mean what they say in sequence, so each must be
 * submitted from the previous one's completion. Opening a second session on one node
 * fails rather than discarding the first. Only the request's content_type and options
 * are read; the byte fields are ignored, because this call writes nothing.
 *
 * - `node`: The handle the operation runs against.
 * - `request`: The content type to record, and any per-call overrides.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_open(inferise_storage_node *node,
                                             const inferise_storage_write_request *request,
                                             void *context,
                                             inferise_storage_completion completion);

/*
 * Ends a write session without committing it, leaving the node untouched.
 *
 * The counterpart to inferise_storage_save, and not an error path: abandoning a
 * replacement a caller decided not to keep is ordinary. Whatever was staged is
 * discarded, and nothing here can overwrite the asset. Synchronous, and safe to call
 * with no session open. Blocks until any operation still running on this node
 * finishes, so that it cannot discard the staged contents from under one — which
 * makes it as slow as whatever it waits for.
 *
 * - `node`: The handle whose session is ended.
 * - Returns: OK, or INVALID_STATE when the library is not initialised or `node` is
 *   null.
 */
inferise_storage_error inferise_storage_close(inferise_storage_node *node);

/*
 * Reports whether a replacement is staged and awaiting a commit.
 *
 * Synchronous and advisory: another call may commit or discard the session the
 * instant this returns, so it answers "did I open one" rather than gating anything.
 *
 * - `node`: The handle to test.
 * - Returns: Whether a session is open; false when `node` is null or the library is
 *   not initialised, which is indistinguishable from there being no session.
 */
bool inferise_storage_is_open(inferise_storage_node *node);

/*
 * Overwrites part of an asset that must already exist.
 *
 * Edits in place rather than staging a replacement, so it is neither atomic nor
 * durable on its own: another reader can observe it part-way, and
 * inferise_storage_save is what makes it survive a crash. Inside a session the same
 * call builds the staged contents instead. Reports NOT_FOUND when the asset does not
 * exist, since a write never creates, and fails rather than leaving a sparse hole at
 * an offset past the end. The payload is copied, so it need only survive this call.
 *
 * - `node`: The handle the operation runs against.
 * - `request`: The bytes to lay down, where to start, how much of them to use, and
 *   any per-call overrides.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_write(inferise_storage_node *node,
                                              const inferise_storage_write_request *request,
                                              void *context,
                                              inferise_storage_completion completion);

/*
 * Appends to an asset that must already exist.
 *
 * Extends without reading what is already stored, and inside a session it is how a
 * body is built a piece at a time — which is what lets an asset larger than memory be
 * stored across this surface. Reports NOT_FOUND when the asset does not exist.
 * Neither atomic nor durable on its own, and the payload is copied, so it need only
 * survive this call. Two appends submitted back to back may run in either order, so a
 * caller building a body chains each from the previous one's completion.
 *
 * - `node`: The handle the operation runs against.
 * - `request`: The bytes to append, and any per-call overrides. The offset and limit
 *   fields are ignored.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_append(inferise_storage_node *node,
                                               const inferise_storage_write_request *request,
                                               void *context,
                                               inferise_storage_completion completion);

/*
 * Shrinks an asset to at most `length` bytes.
 *
 * Truncation is shrink-only: a length at or past the current size is a no-op rather
 * than a zero-extension, so a caller capping an asset it has not measured cannot
 * accidentally grow it. Reports NOT_FOUND when the asset does not exist, and
 * UNSUPPORTED on bundle://, which is read-only, and on http:// for any non-zero
 * length — HTTP has no verb for shrinking an object to a chosen size.
 *
 * - `node`: The handle the operation runs against.
 * - `length`: The size to shrink to.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_truncate(inferise_storage_node *node,
                                                 uint64_t length,
                                                 const inferise_storage_options *options,
                                                 void *context,
                                                 inferise_storage_completion completion);

/*
 * Commits a staged replacement, or flushes the asset when none is staged.
 *
 * With a session open this is the commit point: the staged contents are made durable
 * and swapped in as one step, so a reader sees the previous contents or the new ones
 * and never a partial asset, and the session ends whether it succeeds or fails. With
 * no session open it writes nothing and only makes writes that already landed
 * durable, which is the one way write, append, and truncate survive a crash —
 * batching several under one call pays a single device round trip. memory:// and
 * bundle:// succeed without acting, since neither can hold a pending write. A failure
 * to flush reports NOT_DURABLE, which says the write may have landed and must not
 * simply be repeated.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_save(inferise_storage_node *node,
                                             const inferise_storage_options *options,
                                             void *context,
                                             inferise_storage_completion completion);

/*
 * Deletes an asset, failing if it is not there.
 *
 * Reports NOT_FOUND rather than succeeding quietly, so a caller deleting something it
 * believed existed learns that it did not. Not durable: making an unlink survive a
 * crash needs a directory sync this library does not perform. bundle:// reports
 * UNSUPPORTED, being read-only.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_remove(inferise_storage_node *node,
                                               const inferise_storage_options *options,
                                               void *context,
                                               inferise_storage_completion completion);

/*
 * Moves an asset to another address, reporting where it landed.
 *
 * mv's rule: a destination that already exists *as a directory* takes the asset
 * inside it, and anything else is a rename onto the destination itself. Which of
 * the two happens is decided from the destination's state at the moment of the
 * call, so two addresses alone do not determine it.
 *
 * The address it landed at arrives in the result's `bytes`/`length` and must be
 * released with inferise_storage_free. A caller wanting a handle for it passes that
 * text to inferise_storage_node_create.
 *
 * Both handles must stay valid until the completion fires, and both must name the
 * same scheme — moving between two of them is a copy the caller writes. `node` is
 * finished on success: an address is the identity and cannot follow the asset, so
 * operations on it report NOT_FOUND afterwards.
 *
 * Atomic wherever the medium allows: one rename(2) on file:// and container://, one
 * hold of the store lock on memory://. Across a mount boundary rename cannot work
 * at all, and the copy that replaces it is not atomic with the delete that follows;
 * a directory has no such fallback and reports UNSUPPORTED. http:// is a PUT and
 * then a DELETE, so it is never atomic there — when the PUT lands and the DELETE
 * does not, the DELETE's error is reported even though the destination now holds
 * the bytes, and only removing the source is safe to repeat. bundle:// reports
 * UNSUPPORTED, being read-only.
 *
 * Reports BUSY when either node has a session open. Every other operation waits for
 * the session ahead of it; this one cannot, because a session commits by renaming
 * onto the very path being moved.
 *
 * The modification time is touched on success, so a move registers as a mutation —
 * deliberately unlike mv, which preserves it. Never durable, for the same reason
 * remove is not.
 *
 * The one `options` given governs the whole move rather than one of its requests.
 *
 * - `node`: The handle the operation runs against.
 * - `destination`: Where to move the asset; a directory address takes it inside.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_move(inferise_storage_node *node,
                                             inferise_storage_node *destination,
                                             const inferise_storage_options *options,
                                             void *context,
                                             inferise_storage_completion completion);

/*
 * Resolves the address through every symbolic link.
 *
 * Reports the canonical address in the result's bytes, as inferise_storage_move
 * reports where an asset landed: the text to hand to inferise_storage_node_create
 * for a handle at it. The address keeps the node's scheme, so a container:// node
 * answers a container:// address, and one whose links lead out of the container
 * reports INVALID_URL. NOT_FOUND when nothing is there, a dangling link included;
 * memory://, bundle:// and http:// report UNSUPPORTED.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `bytes`/`length` carry the address.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_resolve(inferise_storage_node *node,
                                                const inferise_storage_options *options,
                                                void *context,
                                                inferise_storage_completion completion);

/*
 * Reports whether anything exists at the address.
 *
 * Answers presence without moving bytes. A zero-length asset exists, so a caller
 * deciding whether there is anything worth reading wants inferise_storage_is_empty
 * instead. A directory address answers true on the local backends, which is what
 * makes it usable before a walk.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `present` carries the answer.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_exists(inferise_storage_node *node,
                                               const inferise_storage_options *options,
                                               void *context,
                                               inferise_storage_completion completion);

/*
 * Reports the bytes free to this user on the volume holding the address.
 *
 * file:// and container:// measure the filesystem on Darwin, using the nearest
 * existing ancestor when the address does not exist yet, so a caller can ask
 * before creating a directory; a path that exists but cannot be reached reports
 * PERMISSION. Every other scheme, and every other platform, answers with
 * `present` false, for unknown.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `value` carries the bytes when `present`.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_available_space(inferise_storage_node *node,
                                                        const inferise_storage_options *options,
                                                        void *context,
                                                        inferise_storage_completion completion);

/*
 * Reports whether the asset is present but holds no bytes.
 *
 * The question exists cannot answer, since a zero-length asset exists. Reports
 * NOT_FOUND when nothing is there, keeping "absent" and "empty" distinct instead of
 * collapsing both to true. Populates the node's attributes on the way, since the size
 * is what answers the question, so any attribute string previously borrowed from the
 * node is invalidated.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `present` carries the answer.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_is_empty(inferise_storage_node *node,
                                                 const inferise_storage_options *options,
                                                 void *context,
                                                 inferise_storage_completion completion);

/*
 * Populates the node's attributes in place.
 *
 * Size, type, and timestamps without moving the body, which is the whole reason to
 * ask rather than read; the values are then read back with
 * inferise_storage_node_attributes. Reports NOT_FOUND when nothing is there, so
 * absent attributes are never reported as zeroes. `created` is always absent for
 * file:// and http://, neither of which carries a creation time. Invalidates any
 * attribute string previously borrowed from the node.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_fetch_attributes(inferise_storage_node *node,
                                                         const inferise_storage_options *options,
                                                         void *context,
                                                         inferise_storage_completion completion);

/*
 * Creates the directory the node addresses, and every missing parent above it.
 *
 * Succeeds when the directory is already there. With `has_mode` set, `mode` is
 * applied to the leaf exactly — after creation, so the umask cannot narrow it —
 * and to an existing leaf too; only its permission bits (07777) are used, and
 * Windows ignores it. The parents take the platform default. Reports
 * NOT_A_DIRECTORY when an asset occupies the address or one of its parents.
 * memory:// stores nothing for a directory — they are implicit prefixes there — so
 * it only checks that nothing is in the way, and the directory becomes observable
 * once something is stored beneath it. bundle:// and http:// report UNSUPPORTED.
 *
 * - `node`: The handle the operation runs against.
 * - `mode`: The POSIX mode for the leaf; read only when `has_mode` is true.
 * - `has_mode`: Whether `mode` is given.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_create_directory(inferise_storage_node *node,
                                                         uint32_t mode,
                                                         bool has_mode,
                                                         const inferise_storage_options *options,
                                                         void *context,
                                                         inferise_storage_completion completion);

/*
 * Removes the directory the node addresses and everything beneath it.
 *
 * The recursive counterpart to inferise_storage_remove, which stays asset-only.
 * Reports NOT_FOUND when nothing is there and NOT_A_DIRECTORY when the address names
 * an asset or a symbolic link, which is never followed; a link inside the tree is
 * unlinked rather than descended, so nothing outside the directory is touched. An
 * empty path names a root — the filesystem, a home, a container, or the whole
 * memory:// store — and is refused with INVALID_URL. Not atomic on disk, and not
 * durable. memory:// removes every key beneath the prefix in one step and reports
 * NOT_FOUND when there is none; bundle:// and http:// report UNSUPPORTED.
 *
 * - `node`: The handle the operation runs against.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_remove_tree(inferise_storage_node *node,
                                                    const inferise_storage_options *options,
                                                    void *context,
                                                    inferise_storage_completion completion);

/*
 * Sets the POSIX mode of the asset or directory the node addresses.
 *
 * Only the permission bits (07777) are used. Reports NOT_FOUND when nothing is
 * there. Windows and memory://, which keep no mode, succeed without acting once the
 * address is known to exist. bundle:// and http:// report UNSUPPORTED.
 *
 * - `node`: The handle the operation runs against.
 * - `mode`: The POSIX mode to apply.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once when the operation finishes.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_set_permissions(inferise_storage_node *node,
                                                        uint32_t mode,
                                                        const inferise_storage_options *options,
                                                        void *context,
                                                        inferise_storage_completion completion);

/* -------------------------------------------------------------------------- */
/* Enumeration                                                                 */
/*                                                                             */
/* Pull-based: the consumer decides when to advance. `next` performs I/O on     */
/* disk-backed walks, so drive it from a task rather than a latency-sensitive   */
/* thread.                                                                     */

/*
 * Opens a walk over every asset beneath the address.
 *
 * Pull-based rather than completion-based, because a disk walk recurses and one page
 * of results can be arbitrarily large: the consumer decides when to advance. The walk
 * is recursive, yields only assets and never the directories between them, and must be
 * released with inferise_storage_enumerate_close even when abandoned part-way. A
 * memory:// walk reflects the store as it stood when it opened, while a disk walk is
 * live, so an entry created or removed mid-walk may or may not appear. http:// reports
 * UNSUPPORTED, having no listing verb at all.
 *
 * - `node`: The directory whose contents are walked.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `out`: Where the open walk is written; untouched on failure.
 * - Returns: OK, or the code for why the walk could not be opened.
 */
inferise_storage_error inferise_storage_enumerate_open(inferise_storage_node *node,
                                                       const inferise_storage_options *options,
                                                       inferise_storage_iterator **out);

/*
 * Lists the immediate children of the directory the node addresses, off the
 * caller's thread.
 *
 * inferise_storage_list_open with the work on the library's pool: the children
 * arrive in the completion's `bytes` as their canonical addresses, one per line and
 * separated by '\n' — no canonical address can hold one — owned by the caller and
 * released with inferise_storage_free. An empty directory delivers no bytes. Fails as
 * inferise_storage_list_open does.
 *
 * - `node`: The directory whose children are listed.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `context`: The caller's opaque context, passed back untouched.
 * - `completion`: Invoked exactly once; `bytes`/`length` carry the addresses.
 * - Returns: OK once the operation is submitted, or the code for why it was not.
 */
inferise_storage_error inferise_storage_list(inferise_storage_node *node,
                                             const inferise_storage_options *options,
                                             void *context,
                                             inferise_storage_completion completion);

/*
 * Opens a listing of the immediate children of the directory the node addresses.
 *
 * One level, unlike inferise_storage_enumerate_open, and directories are included:
 * a child directory's URL ends in a separator, so a handle built from it reports
 * inferise_storage_node_is_directory true. Each URL is built from the node's own
 * address, so it stays in the node's scheme and beneath its root. The children are
 * collected here, in no guaranteed order, so advancing does no I/O. Read them with
 * inferise_storage_enumerate_next and release the listing with
 * inferise_storage_enumerate_close, exactly as a walk. Reports NOT_FOUND when the
 * directory does not exist — on memory://, when nothing is stored beneath it — and
 * NOT_A_DIRECTORY when an asset occupies the address. bundle:// and http:// report
 * UNSUPPORTED.
 *
 * - `node`: The directory whose children are listed.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `out`: Where the open listing is written; untouched on failure.
 * - Returns: OK, or the code for why the listing could not be opened.
 */
inferise_storage_error inferise_storage_list_open(inferise_storage_node *node,
                                                  const inferise_storage_options *options,
                                                  inferise_storage_iterator **out);

/*
 * Opens the file behind the address as a raw handle, which the caller then owns.
 *
 * Synchronous, like opening a listing: a handle is a resource, not a result. READ
 * reads from the start; WRITE writes from the start, emptied first with `truncate`;
 * APPEND writes from the end the file had when it was opened. With `create` a
 * missing file, and any missing parent, is made; without it a missing file is
 * NOT_FOUND. Writes go in place, outside sessions, so WRITE and APPEND report BUSY
 * while the node has a session open. file:// and container:// open a file; the
 * other schemes report UNSUPPORTED.
 *
 * - `node`: The handle whose file is opened.
 * - `mode`: What the handle is for.
 * - `create`: Make the file when it is missing.
 * - `truncate`: Empty the file first; WRITE mode only.
 * - `options`: Per-call overrides, or null for the process defaults.
 * - `out`: Where the handle is written; untouched on failure. Close it with close(2)
 *   on POSIX, CloseHandle on Windows.
 * - Returns: OK, or the code for why the file could not be opened.
 */
inferise_storage_error inferise_storage_open_file(inferise_storage_node *node,
                                                  inferise_storage_open_mode mode,
                                                  bool create,
                                                  bool truncate,
                                                  const inferise_storage_options *options,
                                                  inferise_storage_file *out);

/*
 * Advances the walk by one asset, or the listing by one child.
 *
 * Exhaustion is reported as success with a null *url and a *length of 0 rather than as
 * an error, so a caller loops until one of them says stop. The URL is borrowed until
 * the following call or the close, so a caller keeping it must copy it. Performs I/O on
 * disk-backed walks, so it belongs on a task rather than a latency-sensitive thread.
 *
 * - `iterator`: The walk to advance.
 * - `url`: Where the next URL's bytes are written, or null once exhausted.
 * - `length`: Where that URL's byte count is written, or 0 once exhausted.
 * - Returns: OK, or the code for why the walk could not advance.
 */
inferise_storage_error inferise_storage_enumerate_next(inferise_storage_iterator *iterator,
                                                       const uint8_t **url,
                                                       size_t *length);

/*
 * Releases the walk and everything it holds.
 *
 * Required even on a walk abandoned part-way, because a disk walk holds an open
 * directory handle that nothing else will close. Every URL previously yielded is
 * invalid afterwards. A null pointer is accepted and does nothing, and the call works
 * after inferise_storage_deinit.
 *
 * - `iterator`: The walk to release, or null to do nothing.
 */
void inferise_storage_enumerate_close(inferise_storage_iterator *iterator);

#ifdef __cplusplus
}
#endif

#endif /* INFERISE_STORAGE_H */
