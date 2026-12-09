#ifndef PACK_MCP_HTTPS_H
#define PACK_MCP_HTTPS_H
#include <stddef.h>
#include <stdint.h>

typedef int (*pack_mcp_address_fn)(void *, const uint8_t *, size_t);
typedef int (*pack_mcp_chunk_fn)(void *, const uint8_t *, size_t, int);
typedef int (*pack_mcp_cancel_fn)(void *);

enum {
    PACK_MCP_HTTPS_OK = 0,
    PACK_MCP_HTTPS_ERROR = 1,
    PACK_MCP_HTTPS_TIMEOUT = 2,
    PACK_MCP_HTTPS_STOPPED = 3,
    PACK_MCP_HTTPS_ADDRESS_DENIED = 4
};

int pack_mcp_https_post(
    const char *url, const uint8_t *body, size_t body_size,
    const char *authorization, const char *version, const char *session_id,
    const char *fixture_resolve, const char *fixture_ca,
    void *context, pack_mcp_address_fn address, pack_mcp_chunk_fn chunk, pack_mcp_cancel_fn cancel);
#endif
