#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <stdbool.h>
// Decodes only our simple, bounded messages. Token is the kernel receive trailer.
bool sluice_menu_decode(void *message, size_t size, const void **bytes, size_t *length, audit_token_t *token);
bool sluice_menu_register(mach_port_t port, const char *name);
mach_port_t sluice_menu_lookup(const char *name);
bool sluice_menu_send(const void *bytes, size_t length, mach_port_t remote, bool wait, uint32_t timeout_ms, void **reply);
void sluice_menu_reply(void *request, const void *bytes, size_t length);
void sluice_menu_dispose(void *message);
void sluice_menu_free(void *message);
