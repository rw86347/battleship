/*
 * shortmessage.h — reusable shortMessage client library (C).
 *
 * Same wire protocol, encryption and contact-QR payload as cli/smg.py and the
 * Python library in lib/python. Plain C API, callable from Swift and
 * Objective-C (see lib/README.md for linking on iOS / macOS).
 *
 *   identity   RSA-4096; md5 = MD5(SPKI DER); identity.json
 *              {"name","md5","pub","priv_pem"} with priv_pem = PKCS#8 PEM
 *   blob       {"v":1,"ek":b64(RSA-OAEP-SHA256(aesKey)),"iv":b64(nonce12),
 *               "ct":b64(AES-256-GCM ciphertext + tag)}
 *   relay      POST /d/<x>/<y>.bin (multipart to=<md5>, file=<blob>),
 *              GET <mailbox>?wait=<s> (long poll), GET / DELETE blob
 *   QR         {"share":"contact","v":1,"contact":{"name","md5","pub"}}
 *
 * Thread safety: one sm_client may be used from several threads (calls are
 * serialised internally). A long poll blocks the calling thread, so run the
 * receive loop on a background thread/queue.
 *
 * Return values: 0 (SM_OK) on success, negative SM_ERR_* on failure.
 * sm_last_error() describes the last failure on that client.
 */
#ifndef SHORTMESSAGE_H
#define SHORTMESSAGE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SM_VERSION "0.1.0"
#define SM_DEFAULT_RELAY "http://74.208.198.201"
#define SM_DEFAULT_WAIT 25.0
/* Live relay on 2026-12-19: LONGPOLL_DEFAULT 25 s, LONGPOLL_MAX 1200 s. */
#define SM_RELAY_MAX_WAIT 1200.0

enum {
    SM_OK = 0,
    SM_ERR_ARG = -1,       /* bad argument */
    SM_ERR_IO = -2,        /* file read/write failure */
    SM_ERR_IDENTITY = -3,  /* missing or unreadable identity */
    SM_ERR_EXISTS = -4,    /* identity exists and reuse was 0 */
    SM_ERR_CRYPTO = -5,
    SM_ERR_NETWORK = -6,   /* relay unreachable, timeout, bad reply */
    SM_ERR_CONTACT = -7,   /* unknown contact or key/md5 mismatch */
    SM_ERR_NOMEM = -8,
    SM_ERR_QR = -9
};

typedef struct sm_client sm_client;

typedef struct {
    char *sender;       /* sender md5 ("from") */
    char *sender_name;
    char *text;         /* "" if none */
    char *kind;         /* NULL for a normal chat message */
    char *mid;
    char *gid;          /* NULL unless a group message */
    char *gname;
    char *path;         /* relay blob path */
    double ts;
    int is_control;     /* avatar / contact-request / recall ... */
    char *raw_json;     /* full decrypted payload JSON */
} sm_message;

typedef struct {
    char *md5;
    char *name;
    char *pub;
} sm_contact;

/* Register: create a new RSA-4096 identity in identity_dir.
 * If identity_dir already has identity.json and reuse != 0, that identity is
 * loaded unchanged (an app can call this on every start). reuse == 0 makes an
 * existing identity an error (SM_ERR_EXISTS). *created (optional) is set to 1
 * if a new key was generated, 0 if an existing one was loaded. */
int sm_register(const char *identity_dir, const char *name, int reuse,
                sm_client **out, int *created);

/* Use an existing identity. path is an identity folder (holding identity.json,
 * e.g. ~/.smgcli) or an identity.json file. The file is only read. */
int sm_load(const char *path, sm_client **out);

/* Load if an identity exists at path, otherwise register a new one named name. */
int sm_open(const char *path, const char *name, sm_client **out, int *created);

void sm_close(sm_client *c);

/* Use another relay base URL (default SM_DEFAULT_RELAY). */
int sm_set_relay(sm_client *c, const char *base_url);

const char *sm_name(const sm_client *c);
const char *sm_md5(const sm_client *c);
const char *sm_pub(const sm_client *c);
const char *sm_identity_dir(const sm_client *c);
const char *sm_last_error(const sm_client *c);

/* Contact QR. *out is malloc'd; release with sm_string_free. */
int sm_qr_payload(sm_client *c, char **out);
/* PNG bytes of the contact QR (quiet zone 2 modules, ECC L, like smg.py). */
int sm_qr_png_bytes(sm_client *c, unsigned char **out, size_t *len);
/* Write the PNG. path NULL means <identity_dir>/contact_qr.png. */
int sm_qr_png_file(sm_client *c, const char *path);

/* Contacts (stored in <identity_dir>/state.json, same layout as smg.py). */
int sm_add_contact(sm_client *c, const char *md5, const char *name, const char *pub);
/* Learn a contact from a scanned contact-QR payload string. */
int sm_add_contact_qr(sm_client *c, const char *qr_payload);
/* Known contacts, including senders learned from received messages.
 * Free with sm_contacts_free. */
int sm_contacts(sm_client *c, sm_contact **out, size_t *count);
void sm_contacts_free(sm_contact *list, size_t count);

/* Send a 1:1 text to a known contact md5. mid_out (optional) gets the message id. */
int sm_send_text(sm_client *c, const char *to_md5, const char *text, char **mid_out);

/* Receive once. wait_seconds > 0 long-polls (relay holds up to that long,
 * capped at 1200 s, and answers as soon as mail arrives); 0 checks now.
 * *count may be 0 when the hold expired empty. Collected blobs are deleted
 * from the relay. Free with sm_messages_free. */
int sm_poll(sm_client *c, double wait_seconds, sm_message **out, size_t *count);
void sm_messages_free(sm_message *list, size_t count);

/* Receive loop: long-polls with wait_seconds and calls cb for each message
 * (return non-zero from cb to stop). Empty holds reconnect immediately;
 * relay errors call on_error (may be NULL) and retry after retry_delay s.
 * Returns when cb asks to stop. */
typedef int (*sm_message_cb)(const sm_message *msg, void *user);
typedef void (*sm_error_cb)(int err, const char *message, void *user);
int sm_listen(sm_client *c, double wait_seconds, sm_message_cb cb,
              sm_error_cb on_error, double retry_delay, void *user);

void sm_string_free(char *s);
void sm_bytes_free(unsigned char *p);

#ifdef __cplusplus
}
#endif

#endif /* SHORTMESSAGE_H */
