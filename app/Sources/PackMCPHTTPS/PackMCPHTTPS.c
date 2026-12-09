#include "PackMCPHTTPS.h"
#include <curl/curl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <sys/socket.h>

struct transfer {
    void *context;
    pack_mcp_address_fn address;
    pack_mcp_chunk_fn chunk;
    pack_mcp_cancel_fn cancel;
    int denied;
};

static pthread_once_t curl_once = PTHREAD_ONCE_INIT;
static CURLcode curl_result = CURLE_FAILED_INIT;
static void initialize_curl(void) { curl_result = curl_global_init(CURL_GLOBAL_DEFAULT); }

// Check the exact binary address libcurl is about to use, before opening any socket.
static curl_socket_t open_public_socket(void *user, curlsocktype purpose, struct curl_sockaddr *target) {
    struct transfer *t = user;
    if (purpose != CURLSOCKTYPE_IPCXN || t->cancel(t->context)) return CURL_SOCKET_BAD;
    const uint8_t *address = NULL;
    size_t count = 0;
    if (target->family == AF_INET && target->addrlen >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)&target->addr;
        address = (const uint8_t *)&a->sin_addr;
        count = 4;
    } else if (target->family == AF_INET6 && target->addrlen >= sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)&target->addr;
        if (a->sin6_scope_id == 0) {
            address = (const uint8_t *)&a->sin6_addr;
            count = 16;
        }
    }
    if (!address || !t->address(t->context, address, count)) {
        t->denied = 1;
        return CURL_SOCKET_BAD;
    }
    return socket(target->family, target->socktype, target->protocol);
}

static size_t forward_headers(char *bytes, size_t width, size_t count, void *user) {
    struct transfer *t = user;
    return t->chunk(t->context, (const uint8_t *)bytes, width * count, 1) ? width * count : 0;
}

static size_t forward_body(char *bytes, size_t width, size_t count, void *user) {
    struct transfer *t = user;
    return t->chunk(t->context, (const uint8_t *)bytes, width * count, 0) ? width * count : 0;
}

static int transfer_progress(void *user, curl_off_t total_down, curl_off_t down,
                             curl_off_t total_up, curl_off_t up) {
    (void)total_down; (void)down; (void)total_up; (void)up;
    struct transfer *t = user;
    return t->cancel(t->context);
}

static int push_header(struct curl_slist **list, const char *name, const char *value) {
    char line[2112];
    int n = snprintf(line, sizeof line, "%s: %s", name, value);
    if (n < 0 || (size_t)n >= sizeof line) return 0;
    struct curl_slist *next = curl_slist_append(*list, line);
    if (!next) return 0;
    *list = next;
    return 1;
}

int pack_mcp_https_post(
    const char *url, const uint8_t *body, size_t body_size,
    const char *authorization, const char *version, const char *session_id,
    const char *fixture_resolve, const char *fixture_ca,
    void *context, pack_mcp_address_fn address, pack_mcp_chunk_fn chunk, pack_mcp_cancel_fn cancel) {
    pthread_once(&curl_once, initialize_curl);
    if (curl_result != CURLE_OK) return PACK_MCP_HTTPS_ERROR;
    CURL *curl = curl_easy_init();
    if (!curl) return PACK_MCP_HTTPS_ERROR;
    struct transfer t = {context, address, chunk, cancel, 0};
    struct curl_slist *headers = NULL;
    struct curl_slist *resolve = NULL;
    int result = PACK_MCP_HTTPS_ERROR;
    if (!push_header(&headers, "Content-Type", "application/json") ||
        !push_header(&headers, "Accept", "application/json, text/event-stream") ||
        !push_header(&headers, "Expect", "") ||
        (*authorization && !push_header(&headers, "Authorization", authorization)) ||
        (*version && !push_header(&headers, "MCP-Protocol-Version", version)) ||
        (*session_id && !push_header(&headers, "Mcp-Session-Id", session_id))) goto cleanup;

#define PACK_OPT(key, value) if (curl_easy_setopt(curl, key, value) != CURLE_OK) goto cleanup
    PACK_OPT(CURLOPT_URL, url);
    // Keep the original HTTPS hostname for SNI and certificate verification.
    PACK_OPT(CURLOPT_PROTOCOLS, (long)CURLPROTO_HTTPS);
    PACK_OPT(CURLOPT_FOLLOWLOCATION, 0L);
    PACK_OPT(CURLOPT_PROXY, "");
    PACK_OPT(CURLOPT_NETRC, (long)CURL_NETRC_IGNORED);
    PACK_OPT(CURLOPT_SSL_VERIFYPEER, 1L);
    PACK_OPT(CURLOPT_SSL_VERIFYHOST, 2L);
    PACK_OPT(CURLOPT_NOSIGNAL, 1L);
    PACK_OPT(CURLOPT_CONNECTTIMEOUT_MS, 12000L);
    PACK_OPT(CURLOPT_TIMEOUT_MS, 30000L);
    PACK_OPT(CURLOPT_OPENSOCKETFUNCTION, open_public_socket);
    PACK_OPT(CURLOPT_OPENSOCKETDATA, &t);
    PACK_OPT(CURLOPT_XFERINFOFUNCTION, transfer_progress);
    PACK_OPT(CURLOPT_XFERINFODATA, &t);
    PACK_OPT(CURLOPT_NOPROGRESS, 0L);
    PACK_OPT(CURLOPT_HEADERFUNCTION, forward_headers);
    PACK_OPT(CURLOPT_HEADERDATA, &t);
    PACK_OPT(CURLOPT_WRITEFUNCTION, forward_body);
    PACK_OPT(CURLOPT_WRITEDATA, &t);
    PACK_OPT(CURLOPT_POST, 1L);
    PACK_OPT(CURLOPT_POSTFIELDS, body);
    PACK_OPT(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_size);
    PACK_OPT(CURLOPT_HTTPHEADER, headers);
    // Production never supplies these values. Only the in-process TLS fixture
    // supplies a synthetic hostname mapping and a temporary test CA.
    if (*fixture_resolve) {
        resolve = curl_slist_append(NULL, fixture_resolve);
        if (!resolve) goto cleanup;
        PACK_OPT(CURLOPT_RESOLVE, resolve);
    }
    if (*fixture_ca) { PACK_OPT(CURLOPT_CAINFO, fixture_ca); }
#undef PACK_OPT

    CURLcode code = curl_easy_perform(curl);
    if (code == CURLE_OK) result = PACK_MCP_HTTPS_OK;
    else if (code == CURLE_OPERATION_TIMEDOUT) result = PACK_MCP_HTTPS_TIMEOUT;
    else if (code == CURLE_ABORTED_BY_CALLBACK || code == CURLE_WRITE_ERROR) result = PACK_MCP_HTTPS_STOPPED;
    else if (t.denied && code == CURLE_COULDNT_CONNECT) result = PACK_MCP_HTTPS_ADDRESS_DENIED;

cleanup:
    curl_easy_cleanup(curl);
    curl_slist_free_all(resolve);
    curl_slist_free_all(headers);
    return result;
}
