// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

#include <curl/curl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  char* data;
  size_t len;
  size_t cap;
} Buffer;

static void buf_init(Buffer* b) {
  b->data = NULL;
  b->len = 0;
  b->cap = 0;
}

static int buf_append(Buffer* b, const char* src, size_t n) {
  if (n == 0) return 1;
  if (b->len + n + 1 > b->cap) {
    size_t new_cap = b->cap ? b->cap * 2 : 4096;
    while (new_cap < b->len + n + 1) new_cap *= 2;
    char* p = (char*)realloc(b->data, new_cap);
    if (!p) return 0;
    b->data = p;
    b->cap = new_cap;
  }
  memcpy(b->data + b->len, src, n);
  b->len += n;
  b->data[b->len] = '\0';
  return 1;
}

typedef struct {
  int64_t request_id;
  int32_t curl_code;
  int32_t status_code;
  int32_t http_version;
  int32_t _pad;
  int64_t num_connects;
  int64_t wire_bytes;
  char* headers;
  int64_t headers_len;
  uint8_t* body;
  int64_t body_len;
  char* error_msg;
} CurlResponse;

typedef void (*ResponseCallback)(CurlResponse* resp);

typedef struct ActiveReq {
  int64_t request_id;
  CURL* easy;
  struct curl_slist* slist;
  Buffer headers;
  Buffer body;
  char errbuf[CURL_ERROR_SIZE];
  uint8_t* upload_body;
  size_t upload_len;
} ActiveReq;

typedef struct PendingReq {
  int64_t request_id;
  char* method;
  char* url;
  struct curl_slist* slist;
  uint8_t* upload_body;
  size_t upload_len;
  int follow_redirects;
  int max_redirects;
  struct PendingReq* next;
} PendingReq;

typedef struct {
  CURLM* multi;
  long http_version;
  int use_pipewait;
  ResponseCallback callback;
  pthread_t thread;
  pthread_mutex_t mu;
  PendingReq* pending_head;
  PendingReq* pending_tail;
  int closing;
  int active_count;
} CurlClient;

static size_t write_cb(char* ptr, size_t size, size_t nmemb, void* userdata) {
  ActiveReq* req = (ActiveReq*)userdata;
  size_t n = size * nmemb;
  if (!buf_append(&req->body, ptr, n)) return 0;
  return n;
}

static size_t header_cb(char* buffer, size_t size, size_t nitems, void* userdata) {
  ActiveReq* req = (ActiveReq*)userdata;
  size_t n = size * nitems;
  if (n >= 5 && strncmp(buffer, "HTTP/", 5) == 0) {
    // New response header block (initial or after redirect): keep only final headers/body.
    req->headers.len = 0;
    req->body.len = 0;
  }
  if (!buf_append(&req->headers, buffer, n)) return 0;
  return n;
}

static void* worker_main(void* arg) {
  CurlClient* client = (CurlClient*)arg;
  for (;;) {
    // Drain newly submitted requests.
    pthread_mutex_lock(&client->mu);
    PendingReq* batch = client->pending_head;
    client->pending_head = NULL;
    client->pending_tail = NULL;
    int closing = client->closing;
    pthread_mutex_unlock(&client->mu);

    while (batch) {
      PendingReq* p = batch;
      batch = p->next;

      CURL* easy = curl_easy_init();
      ActiveReq* req = (ActiveReq*)calloc(1, sizeof(ActiveReq));
      req->request_id = p->request_id;
      req->easy = easy;
      req->slist = p->slist;
      req->upload_body = p->upload_body;
      req->upload_len = p->upload_len;
      buf_init(&req->headers);
      buf_init(&req->body);

      curl_easy_setopt(easy, CURLOPT_URL, p->url);
      if (p->method && strcmp(p->method, "GET") != 0) {
        if (strcmp(p->method, "HEAD") == 0) {
          curl_easy_setopt(easy, CURLOPT_NOBODY, 1L);
        } else {
          curl_easy_setopt(easy, CURLOPT_CUSTOMREQUEST, p->method);
        }
      }
      if (req->upload_body && req->upload_len > 0) {
        curl_easy_setopt(easy, CURLOPT_POSTFIELDS, req->upload_body);
        curl_easy_setopt(easy, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)req->upload_len);
      }
      if (req->slist) {
        curl_easy_setopt(easy, CURLOPT_HTTPHEADER, req->slist);
      }
      curl_easy_setopt(easy, CURLOPT_ACCEPT_ENCODING, "gzip");
      curl_easy_setopt(easy, CURLOPT_FOLLOWLOCATION, p->follow_redirects ? 1L : 0L);
      curl_easy_setopt(easy, CURLOPT_MAXREDIRS, (long)p->max_redirects);
      curl_easy_setopt(easy, CURLOPT_NOSIGNAL, 1L);
      curl_easy_setopt(easy, CURLOPT_HTTP_VERSION, client->http_version);
      if (client->use_pipewait) {
        curl_easy_setopt(easy, CURLOPT_PIPEWAIT, 1L);
      }
      curl_easy_setopt(easy, CURLOPT_PRIVATE, req);
      curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, write_cb);
      curl_easy_setopt(easy, CURLOPT_WRITEDATA, req);
      curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, header_cb);
      curl_easy_setopt(easy, CURLOPT_HEADERDATA, req);
      curl_easy_setopt(easy, CURLOPT_ERRORBUFFER, req->errbuf);

      free(p->method);
      free(p->url);
      free(p);

      curl_multi_add_handle(client->multi, easy);
      client->active_count++;
    }

    int still_running = 0;
    curl_multi_perform(client->multi, &still_running);

    int msgs_left = 0;
    CURLMsg* msg;
    while ((msg = curl_multi_info_read(client->multi, &msgs_left)) != NULL) {
      if (msg->msg == CURLMSG_DONE) {
        CURL* easy = msg->easy_handle;
        ActiveReq* req = NULL;
        curl_easy_getinfo(easy, CURLINFO_PRIVATE, &req);

        long status_code = 0;
        long http_ver = 0;
        long num_connects = 0;
        curl_off_t wire_bytes = 0;
        curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &status_code);
        curl_easy_getinfo(easy, CURLINFO_HTTP_VERSION, &http_ver);
        curl_easy_getinfo(easy, CURLINFO_NUM_CONNECTS, &num_connects);
        curl_easy_getinfo(easy, CURLINFO_SIZE_DOWNLOAD_T, &wire_bytes);

        CurlResponse* resp = (CurlResponse*)calloc(1, sizeof(CurlResponse));
        resp->request_id = req->request_id;
        resp->curl_code = (int32_t)msg->data.result;
        resp->status_code = (int32_t)status_code;
        resp->http_version = (int32_t)http_ver;
        resp->num_connects = (int64_t)num_connects;
        resp->wire_bytes = (int64_t)wire_bytes;
        resp->headers = req->headers.data;
        resp->headers_len = (int64_t)req->headers.len;
        resp->body = (uint8_t*)req->body.data;
        resp->body_len = (int64_t)req->body.len;
        if (msg->data.result != CURLE_OK) {
          const char* emsg = req->errbuf[0] ? req->errbuf : curl_easy_strerror(msg->data.result);
          resp->error_msg = strdup(emsg);
        }

        curl_multi_remove_handle(client->multi, easy);
        curl_easy_cleanup(easy);
        if (req->slist) curl_slist_free_all(req->slist);
        free(req->upload_body);
        free(req);
        client->active_count--;

        client->callback(resp);
      }
    }

    if (closing && client->active_count == 0) {
      pthread_mutex_lock(&client->mu);
      int empty = (client->pending_head == NULL);
      pthread_mutex_unlock(&client->mu);
      if (empty) break;
    }

    curl_multi_poll(client->multi, NULL, 0, 50, NULL);
  }
  return NULL;
}

static pthread_once_t g_curl_init_once = PTHREAD_ONCE_INIT;
static void do_curl_global_init(void) {
  curl_global_init(CURL_GLOBAL_ALL);
}

// http_version_mode: 1 = HTTP/1.1, 2 = HTTP/2 (TLS), 3 = HTTP/3 only, 30 = HTTP/3 (with fallback)
void* curl_client_create(int32_t http_version_mode, int32_t max_host_conns, ResponseCallback callback) {
  pthread_once(&g_curl_init_once, do_curl_global_init);

  CurlClient* client = (CurlClient*)calloc(1, sizeof(CurlClient));
  client->multi = curl_multi_init();
  client->callback = callback;
  pthread_mutex_init(&client->mu, NULL);

  switch (http_version_mode) {
    case 1:
      client->http_version = CURL_HTTP_VERSION_1_1;
      client->use_pipewait = 0;
      break;
    case 2:
      client->http_version = CURL_HTTP_VERSION_2TLS;
      client->use_pipewait = 1;
      curl_multi_setopt(client->multi, CURLMOPT_PIPELINING, CURLPIPE_MULTIPLEX);
      break;
    case 3:
#ifdef CURL_HTTP_VERSION_3ONLY
      client->http_version = CURL_HTTP_VERSION_3ONLY;
#elif defined(CURL_HTTP_VERSION_3)
      client->http_version = CURL_HTTP_VERSION_3;
#else
      fprintf(stderr, "pub_curl: libcurl built without HTTP/3 support\n");
      curl_multi_cleanup(client->multi);
      pthread_mutex_destroy(&client->mu);
      free(client);
      return NULL;
#endif
      client->use_pipewait = 1;
      curl_multi_setopt(client->multi, CURLMOPT_PIPELINING, CURLPIPE_MULTIPLEX);
      break;
    default:
#ifdef CURL_HTTP_VERSION_3
      client->http_version = CURL_HTTP_VERSION_3;
#else
      client->http_version = CURL_HTTP_VERSION_2TLS;
#endif
      client->use_pipewait = 1;
      curl_multi_setopt(client->multi, CURLMOPT_PIPELINING, CURLPIPE_MULTIPLEX);
      break;
  }

  if (max_host_conns > 0) {
    curl_multi_setopt(client->multi, CURLMOPT_MAX_HOST_CONNECTIONS, (long)max_host_conns);
  }
  curl_multi_setopt(client->multi, CURLMOPT_MAXCONNECTS, 128L);

  pthread_create(&client->thread, NULL, worker_main, client);
  return client;
}

void curl_client_submit(
    void* handle,
    int64_t request_id,
    const char* method,
    const char* url,
    const char* nul_sep_headers,
    int32_t header_count,
    const uint8_t* req_body,
    int64_t req_body_len,
    int32_t follow_redirects,
    int32_t max_redirects) {
  CurlClient* client = (CurlClient*)handle;
  PendingReq* p = (PendingReq*)calloc(1, sizeof(PendingReq));
  p->request_id = request_id;
  p->method = strdup(method);
  p->url = strdup(url);
  p->follow_redirects = follow_redirects;
  p->max_redirects = max_redirects;

  if (nul_sep_headers && header_count > 0) {
    const char* cur = nul_sep_headers;
    for (int i = 0; i < header_count; i++) {
      p->slist = curl_slist_append(p->slist, cur);
      cur += strlen(cur) + 1;
    }
  }
  if (req_body && req_body_len > 0) {
    p->upload_body = (uint8_t*)malloc((size_t)req_body_len);
    memcpy(p->upload_body, req_body, (size_t)req_body_len);
    p->upload_len = (size_t)req_body_len;
  }

  pthread_mutex_lock(&client->mu);
  if (client->pending_tail) {
    client->pending_tail->next = p;
    client->pending_tail = p;
  } else {
    client->pending_head = client->pending_tail = p;
  }
  pthread_mutex_unlock(&client->mu);

  curl_multi_wakeup(client->multi);
}

void* pub_curl_alloc(int64_t size) {
  return malloc((size_t)size);
}

void pub_curl_free(void* ptr) {
  free(ptr);
}

void curl_response_free(CurlResponse* resp) {
  if (!resp) return;
  free(resp->headers);
  free(resp->body);
  free(resp->error_msg);
  free(resp);
}

void curl_client_destroy(void* handle) {
  if (!handle) return;
  CurlClient* client = (CurlClient*)handle;
  pthread_mutex_lock(&client->mu);
  client->closing = 1;
  pthread_mutex_unlock(&client->mu);

  curl_multi_wakeup(client->multi);
  pthread_join(client->thread, NULL);

  curl_multi_cleanup(client->multi);
  pthread_mutex_destroy(&client->mu);
  free(client);
}
