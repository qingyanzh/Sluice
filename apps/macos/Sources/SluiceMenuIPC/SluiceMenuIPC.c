#include "SluiceMenuIPC.h"
#include <servers/bootstrap.h>
#include <stdlib.h>
#include <string.h>

#define MENU_ID 0x534c5549
#define MENU_LIMIT (2 * 1024 * 1024)
typedef struct {
    mach_msg_header_t header;
    uint32_t length;
    unsigned char bytes[];
} MenuMessage;

static size_t aligned(size_t size) { return (size + 3) & ~(size_t)3; }

bool sluice_menu_register(mach_port_t port, const char *name) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return bootstrap_register(bootstrap_port, (char *)name, port) == KERN_SUCCESS;
#pragma clang diagnostic pop
}

mach_port_t sluice_menu_lookup(const char *name) {
    mach_port_t port = MACH_PORT_NULL;
    if (bootstrap_look_up(bootstrap_port, (char *)name, &port) != KERN_SUCCESS) return MACH_PORT_NULL;
    return port;
}

bool sluice_menu_decode(void *message, size_t size, const void **bytes, size_t *length, audit_token_t *token) {
    MenuMessage *msg = message;
    if (size < sizeof(MenuMessage) || msg->header.msgh_size != size || size > MENU_LIMIT + sizeof(MenuMessage)
        || (msg->header.msgh_remote_port != MACH_PORT_NULL && MACH_MSGH_BITS_REMOTE(msg->header.msgh_bits) != MACH_MSG_TYPE_PORT_SEND_ONCE)
        || msg->header.msgh_id != MENU_ID || (msg->header.msgh_bits & MACH_MSGH_BITS_COMPLEX)
        || msg->length > MENU_LIMIT || aligned(sizeof(MenuMessage) + msg->length) != size) return false;
    // CFRunLoop requests MACH_RCV_TRAILER_AV for CFMachPort sources. Fail closed if
    // a future implementation omits it. Never accept a token from the payload.
    mach_msg_audit_trailer_t *trailer = (void *)((char *)message + aligned(size));
    if (trailer->msgh_trailer_type != MACH_MSG_TRAILER_FORMAT_0 || trailer->msgh_trailer_size < sizeof(*trailer)) return false;
    *bytes = msg->bytes;
    *length = msg->length;
    *token = trailer->msgh_audit;
    return true;
}

static MenuMessage *make(const void *bytes, size_t length) {
    if (length > MENU_LIMIT) return NULL;
    size_t size = aligned(sizeof(MenuMessage) + length);
    MenuMessage *msg = calloc(1, size);
    if (!msg) return NULL;
    msg->header.msgh_size = (mach_msg_size_t)size;
    msg->header.msgh_id = MENU_ID;
    msg->length = (uint32_t)length;
    if (length) memcpy(msg->bytes, bytes, length);
    return msg;
}

bool sluice_menu_send(const void *bytes, size_t length, mach_port_t remote, bool wait, uint32_t timeout_ms, void **reply) {
    *reply = NULL;
    MenuMessage *msg = make(bytes, length);
    if (!msg) return false;
    mach_port_t local = MACH_PORT_NULL;
    if (wait && mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &local) != KERN_SUCCESS) { free(msg); return false; }
    msg->header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, wait ? MACH_MSG_TYPE_MAKE_SEND_ONCE : 0);
    msg->header.msgh_remote_port = remote;
    msg->header.msgh_local_port = local;
    kern_return_t status = mach_msg(&msg->header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, msg->header.msgh_size, 0, MACH_PORT_NULL, timeout_ms, MACH_PORT_NULL);
    free(msg);
    if (status == KERN_SUCCESS && wait) {
        size_t capacity = MENU_LIMIT + sizeof(MenuMessage) + sizeof(mach_msg_max_trailer_t);
        MenuMessage *response = calloc(1, capacity);
        if (!response) status = KERN_RESOURCE_SHORTAGE;
        else {
            status = mach_msg(&response->header, MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) | MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT), 0, (mach_msg_size_t)capacity, local, timeout_ms, MACH_PORT_NULL);
            if (status == KERN_SUCCESS) *reply = response;
            else free(response);
        }
    }
    if (local != MACH_PORT_NULL) mach_port_mod_refs(mach_task_self(), local, MACH_PORT_RIGHT_RECEIVE, -1);
    return status == KERN_SUCCESS;
}

void sluice_menu_reply(void *request, const void *bytes, size_t length) {
    MenuMessage *req = request;
    if (req->header.msgh_remote_port == MACH_PORT_NULL) return;
    MenuMessage *reply = make(bytes, length);
    if (!reply) return;
    reply->header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    reply->header.msgh_remote_port = req->header.msgh_remote_port;
    // Transfer ownership from the request, including on a timed-out send.
    req->header.msgh_remote_port = MACH_PORT_NULL;
    if (mach_msg(&reply->header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, reply->header.msgh_size, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL) != KERN_SUCCESS) mach_msg_destroy(&reply->header);
    free(reply);
}

void sluice_menu_dispose(void *message) { mach_msg_destroy(message); }
void sluice_menu_free(void *message) { if (message) { sluice_menu_dispose(message); free(message); } }
