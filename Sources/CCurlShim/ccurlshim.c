#include "ccurlshim.h"

CURLcode rc_setopt_long(CURL *handle, CURLoption option, long value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode rc_setopt_str(CURL *handle, CURLoption option, const char *value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode rc_setopt_ptr(CURL *handle, CURLoption option, const void *value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode rc_setopt_off(CURL *handle, CURLoption option, curl_off_t value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode rc_setopt_writefn(CURL *handle, rc_write_cb cb) {
    return curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, cb);
}

CURLcode rc_setopt_readfn(CURL *handle, rc_read_cb cb) {
    return curl_easy_setopt(handle, CURLOPT_READFUNCTION, cb);
}

CURLcode rc_setopt_xferfn(CURL *handle, rc_xfer_cb cb) {
    return curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, cb);
}

CURLcode rc_getinfo_off(CURL *handle, CURLINFO info, curl_off_t *value) {
    return curl_easy_getinfo(handle, info, value);
}
