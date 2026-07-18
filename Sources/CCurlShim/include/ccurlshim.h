// Thin C shim over libcurl's variadic curl_easy_setopt / curl_easy_getinfo,
// which Swift cannot call directly. Each wrapper fixes the argument type.
#ifndef CCURLSHIM_H
#define CCURLSHIM_H

#include <curl/curl.h>

typedef size_t (*rc_write_cb)(char *ptr, size_t size, size_t nmemb, void *userdata);
typedef size_t (*rc_read_cb)(char *buffer, size_t size, size_t nitems, void *userdata);
typedef int (*rc_xfer_cb)(void *clientp,
                          curl_off_t dltotal, curl_off_t dlnow,
                          curl_off_t ultotal, curl_off_t ulnow);

CURLcode rc_setopt_long(CURL *handle, CURLoption option, long value);
CURLcode rc_setopt_str(CURL *handle, CURLoption option, const char *value);
CURLcode rc_setopt_ptr(CURL *handle, CURLoption option, const void *value);
CURLcode rc_setopt_off(CURL *handle, CURLoption option, curl_off_t value);

CURLcode rc_setopt_writefn(CURL *handle, rc_write_cb cb);
CURLcode rc_setopt_readfn(CURL *handle, rc_read_cb cb);
CURLcode rc_setopt_xferfn(CURL *handle, rc_xfer_cb cb);

CURLcode rc_getinfo_off(CURL *handle, CURLINFO info, curl_off_t *value);

#endif /* CCURLSHIM_H */
