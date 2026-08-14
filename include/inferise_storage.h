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
    INFERISE_STORAGE_NOT_DURABLE = 13
} inferise_storage_error;

/* -------------------------------------------------------------------------- */
/* Types                                                                       */

/* An address. Created with inferise_storage_node_create. */
typedef struct inferise_storage_node inferise_storage_node;

/* An open directory walk. Created with inferise_storage_enumerate_open. */
typedef struct inferise_storage_iterator inferise_storage_iterator;

/*
 * The outcome of one operation.
 *
 * `bytes`/`length` are populated only by read, and are owned by the caller from
 * the moment the callback fires. `present` carries the answer from exists.
 */
typedef struct {
    inferise_storage_error code;
    const uint8_t *bytes;
    size_t length;
    bool present;
} inferise_storage_result;

/* Invoked exactly once per submitted operation. See Threading above. */
typedef void (*inferise_storage_completion)(void *context,
                                            const inferise_storage_result *result);

/*
 * Per-call configuration.
 *
 * Overrides travel with the call rather than being stored globally, so two
 * callers configured differently never interfere. Null fields fall back to the
 * defaults supplied at init.
 */
typedef struct {
    /* Container directory container:// resolves beneath, replacing it in full. */
    const char *container_root;
    /* Bundle directory used for bundle:// with an empty or localhost host. */
    const char *bundle_path;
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
 * Bytes are borrowed for the duration of the call and must be copied, never
 * retained. Called on the thread running the operation, before that operation's
 * completion fires.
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
 * Diagnostics sink. `scope` and `message` are borrowed for the duration of the
 * call only and must be copied, never retained.
 */
typedef void (*inferise_storage_log_callback)(inferise_storage_log_level level,
                                              const char *scope,
                                              const char *message);

/* -------------------------------------------------------------------------- */
/* Lifecycle                                                                   */

/* Initialise the library. Idempotent. `options` may be null. */
inferise_storage_error inferise_storage_init(const inferise_storage_options *options);

/*
 * Wait for in-flight operations, then release the library's state.
 *
 * Safe to call while other threads are calling in: a call that has already been
 * accepted completes, and one arriving afterwards reports
 * INFERISE_STORAGE_INVALID_STATE rather than touching released memory. The worker
 * pool is deliberately kept alive, because node and iterator handles may outlive
 * this call and releasing one runs through it.
 */
void inferise_storage_deinit(void);

/* The package version, a static NUL-terminated string. */
const char *inferise_storage_version(void);

/* Release bytes delivered by a read callback. */
void inferise_storage_free(const uint8_t *bytes, size_t length);

/* -------------------------------------------------------------------------- */
/* Diagnostics                                                                 */

/* Install a diagnostics sink, or pass null to return to stderr. */
void inferise_storage_set_log_callback(inferise_storage_log_callback callback);

/* Drop diagnostics below `level`. Defaults to debug in debug builds. */
void inferise_storage_set_log_level(inferise_storage_log_level level);

/* -------------------------------------------------------------------------- */
/* Nodes                                                                       */

/*
 * Address `url`. Returns null only when the URL carries a malformed percent
 * escape.
 *
 * The address is canonicalised rather than kept verbatim: escapes are decoded and
 * re-encoded by one rule, a text naming no routable scheme becomes a file://
 * address, and an empty authority becomes localhost. So the string handed back by
 * inferise_storage_node_url may differ from the one passed in, and two spellings
 * of one address produce equal nodes.
 */
inferise_storage_node *inferise_storage_node_create(const char *url);

void inferise_storage_node_free(inferise_storage_node *node);

/*
 * The node's canonical URL, borrowed for the node's lifetime. `length` may be
 * null. This is the spelling to store or hand back to node_create.
 */
const uint8_t *inferise_storage_node_url(inferise_storage_node *node, size_t *length);

/*
 * The node's decoded address, borrowed for the node's lifetime. For display only:
 * decoding is lossy for the characters that delimit a URL, so this must not be
 * handed back to node_create.
 */
const uint8_t *inferise_storage_node_absolute_string(inferise_storage_node *node, size_t *length);

/* The node's scheme, borrowed for the node's lifetime. Never empty. */
const uint8_t *inferise_storage_node_scheme(inferise_storage_node *node, size_t *length);

/* The node's authority, borrowed for the node's lifetime. Never empty. */
const uint8_t *inferise_storage_node_host(inferise_storage_node *node, size_t *length);

/* The node's key within its container, decoded and without a leading slash. */
const uint8_t *inferise_storage_node_path(inferise_storage_node *node, size_t *length);

/* Whether the address denotes a directory rather than an asset. */
bool inferise_storage_node_is_directory(inferise_storage_node *node);

/* The content type the address implies, borrowed for the node's lifetime. */
const uint8_t *inferise_storage_node_inferred_content_type(inferise_storage_node *node, size_t *length);

/*
 * Whether two handles address the same asset. Two spellings of one address are
 * equal here even though their texts differ.
 */
bool inferise_storage_node_equals(inferise_storage_node *left, inferise_storage_node *right);

/* A hash of the address, agreeing with inferise_storage_node_equals. */
uint64_t inferise_storage_node_hash(inferise_storage_node *node);

/*
 * Discard every asset held by the process-wide memory:// store.
 *
 * For tests, so a suite can start from a known state. Does not touch sessions
 * staged on live nodes, so a node with one open will revive its key when it
 * commits — call this with no live nodes.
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
 * Read the whole document. On completion `bytes` is null when there is no
 * usable document; release it with inferise_storage_free.
 */
inferise_storage_error inferise_storage_json_load(inferise_storage_node *node,
                                                  const inferise_storage_options *options,
                                                  void *context,
                                                  inferise_storage_completion completion);

/*
 * Store `json` as the whole document, atomically. The text is normalised before
 * it lands, so the bytes match what the Zig entries would have written. On
 * completion `present` reports whether it was stored.
 */
inferise_storage_error inferise_storage_json_save(inferise_storage_node *node,
                                                  const uint8_t *json,
                                                  size_t length,
                                                  const inferise_storage_options *options,
                                                  void *context,
                                                  inferise_storage_completion completion);

/*
 * Read one top-level key's value. On completion `bytes` is null when the key is
 * absent; release it with inferise_storage_free.
 */
inferise_storage_error inferise_storage_json_get_key(inferise_storage_node *node,
                                                      const char *key,
                                                      const inferise_storage_options *options,
                                                      void *context,
                                                      inferise_storage_completion completion);

/*
 * Merge `json` in under `key`, leaving every sibling key untouched. Refuses to
 * write when the document could not be read: an absent or non-object asset
 * resets, while a permission or resource failure reports `present` false and
 * leaves the asset alone. On completion `present` reports whether it was written.
 */
inferise_storage_error inferise_storage_json_set_key(inferise_storage_node *node,
                                                        const char *key,
                                                        const uint8_t *json,
                                                        size_t length,
                                                        const inferise_storage_options *options,
                                                        void *context,
                                                        inferise_storage_completion completion);

/* Copy the node's currently-known attributes into `out`. */
inferise_storage_error inferise_storage_node_attributes(inferise_storage_node *node,
                                                        inferise_storage_attributes *out);

/* -------------------------------------------------------------------------- */
/* Operations                                                                  */
/*                                                                             */
/* Each submits and returns immediately. A non-OK return means nothing was      */
/* submitted and the callback will NOT run; OK means it will run exactly once.  */

inferise_storage_error inferise_storage_read(inferise_storage_node *node,
                                             const inferise_storage_read_request *request,
                                             void *context,
                                             inferise_storage_completion completion);

/*
 * Stream a read into `chunk` rather than materialising it.
 *
 * Unlike read, the backend holds its lock or file handle for the whole transfer,
 * so the result can never straddle a session commit: it is the contents from
 * before the commit or the ones from after it. On disk that does not exclude the
 * in-place mutations, which write through their own descriptor and can land
 * partway through a transfer. `context` is passed to both the chunk callback and
 * the completion.
 */
inferise_storage_error inferise_storage_stream(inferise_storage_node *node,
                                               const inferise_storage_read_request *request,
                                               inferise_storage_chunk chunk,
                                               void *context,
                                               inferise_storage_completion completion);

/*
 * Begin replacing a node's contents, staged until inferise_storage_save.
 *
 * The staged contents start empty. Build them with inferise_storage_write and
 * inferise_storage_append, then commit with inferise_storage_save — which swaps
 * them in atomically, so a reader sees the previous contents or the new ones and
 * never a partial asset. inferise_storage_close discards the session, as does
 * freeing the node. Only the request's content_type and options are read; the byte
 * fields are ignored, because this call writes nothing.
 */
inferise_storage_error inferise_storage_open(inferise_storage_node *node,
                                             const inferise_storage_write_request *request,
                                             void *context,
                                             inferise_storage_completion completion);

/*
 * End a write session without committing it, leaving the node untouched. The
 * counterpart to inferise_storage_save, not an error path. Synchronous, and safe
 * to call with no session open.
 *
 * Blocks until any operation still running on this node finishes, so that it
 * cannot discard the staged contents from under one — which makes it as slow as
 * whatever it waits for.
 */
inferise_storage_error inferise_storage_close(inferise_storage_node *node);

/* Whether a replacement is staged and awaiting a commit. */
bool inferise_storage_is_open(inferise_storage_node *node);

inferise_storage_error inferise_storage_write(inferise_storage_node *node,
                                              const inferise_storage_write_request *request,
                                              void *context,
                                              inferise_storage_completion completion);

inferise_storage_error inferise_storage_append(inferise_storage_node *node,
                                               const inferise_storage_write_request *request,
                                               void *context,
                                               inferise_storage_completion completion);

inferise_storage_error inferise_storage_truncate(inferise_storage_node *node,
                                                 uint64_t length,
                                                 const inferise_storage_options *options,
                                                 void *context,
                                                 inferise_storage_completion completion);

/*
 * Flush an asset's contents to the storage medium. Writes nothing; makes writes
 * that already landed durable. memory:// and bundle:// succeed without acting.
 */
inferise_storage_error inferise_storage_save(inferise_storage_node *node,
                                             const inferise_storage_options *options,
                                             void *context,
                                             inferise_storage_completion completion);

inferise_storage_error inferise_storage_remove(inferise_storage_node *node,
                                               const inferise_storage_options *options,
                                               void *context,
                                               inferise_storage_completion completion);

inferise_storage_error inferise_storage_exists(inferise_storage_node *node,
                                               const inferise_storage_options *options,
                                               void *context,
                                               inferise_storage_completion completion);

/*
 * Whether the asset is present but holds no bytes — the question exists cannot
 * answer, since a zero-length asset exists. Reports NOT_FOUND when nothing is
 * there, keeping "absent" and "empty" distinct. Populates the node's attributes
 * on the way. On completion `present` carries the answer.
 */
inferise_storage_error inferise_storage_is_empty(inferise_storage_node *node,
                                                 const inferise_storage_options *options,
                                                 void *context,
                                                 inferise_storage_completion completion);

inferise_storage_error inferise_storage_fetch_attributes(inferise_storage_node *node,
                                                         const inferise_storage_options *options,
                                                         void *context,
                                                         inferise_storage_completion completion);

/* -------------------------------------------------------------------------- */
/* Enumeration                                                                 */
/*                                                                             */
/* Pull-based: the consumer decides when to advance. `next` performs I/O on     */
/* disk-backed walks, so drive it from a task rather than a latency-sensitive   */
/* thread.                                                                     */

inferise_storage_error inferise_storage_enumerate_open(inferise_storage_node *node,
                                                       const inferise_storage_options *options,
                                                       inferise_storage_iterator **out);

/*
 * Advance the walk. Sets *url to null and *length to 0 when exhausted.
 * The URL is borrowed until the next call to next or close.
 */
inferise_storage_error inferise_storage_enumerate_next(inferise_storage_iterator *iterator,
                                                       const uint8_t **url,
                                                       size_t *length);

/* Release the walk. Required even when abandoned: a disk walk holds a handle. */
void inferise_storage_enumerate_close(inferise_storage_iterator *iterator);

#ifdef __cplusplus
}
#endif

#endif /* INFERISE_STORAGE_H */
