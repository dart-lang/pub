// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;
static atomic_int_fast64_t g_tcp_conns = 0;
static atomic_int_fast64_t g_tcp_c2s = 0;
static atomic_int_fast64_t g_tcp_s2c = 0;
static atomic_int_fast64_t g_udp_c2s = 0;
static atomic_int_fast64_t g_udp_s2c = 0;
static atomic_int_fast64_t g_cc_ok = 0;
static atomic_int_fast64_t g_cc_fail = 0;

static void on_signal(int sig) {
  (void)sig;
  g_stop = 1;
}

static int set_nonblock(int fd) {
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0) return -1;
  return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int set_tcp_opts(int fd, const char* cc_algo) {
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  if (setsockopt(fd, IPPROTO_TCP, TCP_CONGESTION, cc_algo,
                 (socklen_t)strlen(cc_algo)) == 0) {
    atomic_fetch_add(&g_cc_ok, 1);
    return 0;
  }
  perror("setsockopt TCP_CONGESTION");
  atomic_fetch_add(&g_cc_fail, 1);
  return -1;
}

static int probe_cc_algo(const char* cc_algo) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    perror("socket probe");
    return -1;
  }
  int rc = setsockopt(fd, IPPROTO_TCP, TCP_CONGESTION, cc_algo,
                      (socklen_t)strlen(cc_algo));
  if (rc < 0) {
    fprintf(stderr, "TCP_CONGESTION=%s unavailable: %s\n", cc_algo,
            strerror(errno));
  }
  close(fd);
  return rc;
}

static int send_fds(const char* sock_path, const char* bind_ip, int port) {
  int tcp_fd = socket(AF_INET, SOCK_STREAM, 0);
  if (tcp_fd < 0) {
    perror("socket tcp");
    return 1;
  }
  int one = 1;
  setsockopt(tcp_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons((uint16_t)port);
  if (inet_pton(AF_INET, bind_ip, &addr.sin_addr) != 1) {
    fprintf(stderr, "invalid bind_ip: %s\n", bind_ip);
    return 1;
  }
  if (bind(tcp_fd, (struct sockaddr*)&addr, sizeof(addr)) < 0) {
    perror("bind tcp");
    return 1;
  }
  if (listen(tcp_fd, 512) < 0) {
    perror("listen tcp");
    return 1;
  }

  int udp_fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (udp_fd < 0) {
    perror("socket udp");
    return 1;
  }
  setsockopt(udp_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  int buf_sz = 4 * 1024 * 1024;
  setsockopt(udp_fd, SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof(buf_sz));
  setsockopt(udp_fd, SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof(buf_sz));
  if (bind(udp_fd, (struct sockaddr*)&addr, sizeof(addr)) < 0) {
    perror("bind udp");
    return 1;
  }

  int ufd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (ufd < 0) {
    perror("socket unix");
    return 1;
  }
  struct sockaddr_un uaddr;
  memset(&uaddr, 0, sizeof(uaddr));
  uaddr.sun_family = AF_UNIX;
  strncpy(uaddr.sun_path, sock_path, sizeof(uaddr.sun_path) - 1);
  if (connect(ufd, (struct sockaddr*)&uaddr, sizeof(uaddr)) < 0) {
    perror("connect unix");
    return 1;
  }

  char dummy = 'F';
  struct iovec iov = {.iov_base = &dummy, .iov_len = 1};
  union {
    char buf[CMSG_SPACE(sizeof(int) * 2)];
    struct cmsghdr align;
  } cmsg_u;
  memset(&cmsg_u, 0, sizeof(cmsg_u));

  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = cmsg_u.buf;
  msg.msg_controllen = sizeof(cmsg_u.buf);

  struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
  cmsg->cmsg_level = SOL_SOCKET;
  cmsg->cmsg_type = SCM_RIGHTS;
  cmsg->cmsg_len = CMSG_LEN(sizeof(int) * 2);
  int fds[2] = {tcp_fd, udp_fd};
  memcpy(CMSG_DATA(cmsg), fds, sizeof(fds));

  if (sendmsg(ufd, &msg, 0) < 0) {
    perror("sendmsg");
    return 1;
  }
  char ack = 0;
  if (read(ufd, &ack, 1) != 1 || ack != 'K') {
    fprintf(stderr, "failed to get ack\n");
    return 1;
  }
  close(ufd);
  close(tcp_fd);
  close(udp_fd);
  printf("SENT_FDS\n");
  fflush(stdout);
  return 0;
}

static int recv_fds(const char* sock_path, int* out_tcp, int* out_udp) {
  unlink(sock_path);
  int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (lfd < 0) {
    perror("socket unix");
    return -1;
  }
  struct sockaddr_un uaddr;
  memset(&uaddr, 0, sizeof(uaddr));
  uaddr.sun_family = AF_UNIX;
  strncpy(uaddr.sun_path, sock_path, sizeof(uaddr.sun_path) - 1);
  if (bind(lfd, (struct sockaddr*)&uaddr, sizeof(uaddr)) < 0) {
    perror("bind unix");
    close(lfd);
    return -1;
  }
  if (listen(lfd, 4) < 0) {
    perror("listen unix");
    close(lfd);
    return -1;
  }

  printf("READY\n");
  fflush(stdout);

  int cfd = accept(lfd, NULL, NULL);
  if (cfd < 0) {
    perror("accept unix");
    close(lfd);
    unlink(sock_path);
    return -1;
  }

  char dummy = 0;
  struct iovec iov = {.iov_base = &dummy, .iov_len = 1};
  union {
    char buf[CMSG_SPACE(sizeof(int) * 2)];
    struct cmsghdr align;
  } cmsg_u;
  memset(&cmsg_u, 0, sizeof(cmsg_u));

  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = cmsg_u.buf;
  msg.msg_controllen = sizeof(cmsg_u.buf);

  if (recvmsg(cfd, &msg, 0) <= 0) {
    perror("recvmsg");
    close(cfd);
    close(lfd);
    unlink(sock_path);
    return -1;
  }
  struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
  if (!cmsg || cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS) {
    fprintf(stderr, "missing SCM_RIGHTS\n");
    close(cfd);
    close(lfd);
    unlink(sock_path);
    return -1;
  }
  int fds[2];
  memcpy(fds, CMSG_DATA(cmsg), sizeof(fds));
  *out_tcp = fds[0];
  *out_udp = fds[1];

  char ack = 'K';
  if (write(cfd, &ack, 1) != 1) {
    perror("write ack");
  }
  close(cfd);
  close(lfd);
  unlink(sock_path);
  return 0;
}

typedef struct {
  int client_fd;
  struct sockaddr_in upstream_addr;
  const char* cc_algo;
} TcpConnArg;

static void* tcp_conn_thread(void* arg) {
  TcpConnArg* a = (TcpConnArg*)arg;
  int cfd = a->client_fd;
  struct sockaddr_in uaddr = a->upstream_addr;
  const char* cc_algo = a->cc_algo;
  free(a);

  if (set_tcp_opts(cfd, cc_algo) < 0) {
    close(cfd);
    return NULL;
  }

  int ufd = socket(AF_INET, SOCK_STREAM, 0);
  if (ufd < 0) {
    close(cfd);
    return NULL;
  }
  int one = 1;
  setsockopt(ufd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  if (connect(ufd, (struct sockaddr*)&uaddr, sizeof(uaddr)) < 0) {
    close(ufd);
    close(cfd);
    return NULL;
  }

  set_nonblock(cfd);
  set_nonblock(ufd);

  enum { BUFSZ = 65536 };
  uint8_t* c2s_buf = (uint8_t*)malloc(BUFSZ);
  uint8_t* s2c_buf = (uint8_t*)malloc(BUFSZ);
  if (!c2s_buf || !s2c_buf) {
    free(c2s_buf);
    free(s2c_buf);
    close(ufd);
    close(cfd);
    return NULL;
  }

  size_t c2s_off = 0, c2s_len = 0;
  size_t s2c_off = 0, s2c_len = 0;
  int c2s_eof = 0, s2c_eof = 0;
  int c2s_shut = 0, s2c_shut = 0;

  while (!g_stop) {
    if (c2s_eof && c2s_len == 0 && !c2s_shut) {
      shutdown(ufd, SHUT_WR);
      c2s_shut = 1;
    }
    if (s2c_eof && s2c_len == 0 && !s2c_shut) {
      shutdown(cfd, SHUT_WR);
      s2c_shut = 1;
    }
    if (c2s_shut && s2c_shut) break;

    struct pollfd pfds[2];
    pfds[0].fd = cfd;
    pfds[0].events = 0;
    if (!c2s_eof && c2s_len == 0) pfds[0].events |= POLLIN;
    if (s2c_len > 0) pfds[0].events |= POLLOUT;
    if (pfds[0].events == 0) pfds[0].fd = -1;

    pfds[1].fd = ufd;
    pfds[1].events = 0;
    if (!s2c_eof && s2c_len == 0) pfds[1].events |= POLLIN;
    if (c2s_len > 0) pfds[1].events |= POLLOUT;
    if (pfds[1].events == 0) pfds[1].fd = -1;

    int rc = poll(pfds, 2, 1000);
    if (rc < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (rc == 0) continue;

    if ((pfds[0].revents & (POLLERR | POLLNVAL)) ||
        (pfds[1].revents & (POLLERR | POLLNVAL))) {
      break;
    }

    if ((pfds[0].revents & (POLLIN | POLLHUP)) && !c2s_eof && c2s_len == 0) {
      ssize_t n = recv(cfd, c2s_buf, BUFSZ, 0);
      if (n > 0) {
        c2s_off = 0;
        c2s_len = (size_t)n;
      } else if (n == 0) {
        c2s_eof = 1;
      } else if (errno != EAGAIN && errno != EWOULDBLOCK) {
        break;
      }
    }

    if ((pfds[1].revents & (POLLIN | POLLHUP)) && !s2c_eof && s2c_len == 0) {
      ssize_t n = recv(ufd, s2c_buf, BUFSZ, 0);
      if (n > 0) {
        s2c_off = 0;
        s2c_len = (size_t)n;
      } else if (n == 0) {
        s2c_eof = 1;
      } else if (errno != EAGAIN && errno != EWOULDBLOCK) {
        break;
      }
    }

    if (c2s_len > 0) {
      ssize_t n = send(ufd, c2s_buf + c2s_off, c2s_len, MSG_NOSIGNAL);
      if (n > 0) {
        c2s_off += (size_t)n;
        c2s_len -= (size_t)n;
        atomic_fetch_add(&g_tcp_c2s, n);
      } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
        break;
      }
    }

    if (s2c_len > 0) {
      ssize_t n = send(cfd, s2c_buf + s2c_off, s2c_len, MSG_NOSIGNAL);
      if (n > 0) {
        s2c_off += (size_t)n;
        s2c_len -= (size_t)n;
        atomic_fetch_add(&g_tcp_s2c, n);
      } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
        break;
      }
    }
  }

  free(c2s_buf);
  free(s2c_buf);
  close(ufd);
  close(cfd);
  return NULL;
}

typedef struct {
  int up_fd;
  struct sockaddr_in client_addr;
  int in_use;
} UdpSlot;

typedef struct {
  int udp_ns_fd;
  struct sockaddr_in upstream_addr;
} UdpArg;

static void* udp_relay_thread(void* arg) {
  UdpArg* a = (UdpArg*)arg;
  int ns_fd = a->udp_ns_fd;
  struct sockaddr_in uaddr = a->upstream_addr;
  free(a);

  set_nonblock(ns_fd);
  int ep = epoll_create1(0);
  if (ep < 0) return NULL;

  struct epoll_event ev;
  memset(&ev, 0, sizeof(ev));
  ev.events = EPOLLIN;
  ev.data.ptr = NULL;
  epoll_ctl(ep, EPOLL_CTL_ADD, ns_fd, &ev);

  enum { MAX_SLOTS = 128 };
  UdpSlot slots[MAX_SLOTS];
  memset(slots, 0, sizeof(slots));
  int next_evict = 0;

  uint8_t buf[65536];
  struct epoll_event events[64];

  while (!g_stop) {
    int nfds = epoll_wait(ep, events, 64, 250);
    if (nfds < 0) {
      if (errno == EINTR) continue;
      break;
    }
    for (int i = 0; i < nfds; i++) {
      if (events[i].data.ptr == NULL) {
        for (;;) {
          struct sockaddr_in caddr;
          socklen_t clen = sizeof(caddr);
          ssize_t n = recvfrom(ns_fd, buf, sizeof(buf), 0,
                               (struct sockaddr*)&caddr, &clen);
          if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            break;
          }
          UdpSlot* found = NULL;
          UdpSlot* empty = NULL;
          for (int s = 0; s < MAX_SLOTS; s++) {
            if (slots[s].in_use) {
              if (slots[s].client_addr.sin_addr.s_addr == caddr.sin_addr.s_addr &&
                  slots[s].client_addr.sin_port == caddr.sin_port) {
                found = &slots[s];
                break;
              }
            } else if (!empty) {
              empty = &slots[s];
            }
          }
          if (!found) {
            UdpSlot* target = empty;
            if (!target) {
              target = &slots[next_evict];
              next_evict = (next_evict + 1) % MAX_SLOTS;
              epoll_ctl(ep, EPOLL_CTL_DEL, target->up_fd, NULL);
              close(target->up_fd);
              target->in_use = 0;
            }
            int ufd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK, 0);
            if (ufd < 0) continue;
            int buf_sz = 4 * 1024 * 1024;
            setsockopt(ufd, SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof(buf_sz));
            setsockopt(ufd, SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof(buf_sz));
            if (connect(ufd, (struct sockaddr*)&uaddr, sizeof(uaddr)) < 0) {
              close(ufd);
              continue;
            }
            target->up_fd = ufd;
            target->client_addr = caddr;
            target->in_use = 1;
            struct epoll_event uev;
            memset(&uev, 0, sizeof(uev));
            uev.events = EPOLLIN;
            uev.data.ptr = target;
            epoll_ctl(ep, EPOLL_CTL_ADD, ufd, &uev);
            found = target;
          }
          if (send(found->up_fd, buf, (size_t)n, 0) > 0) {
            atomic_fetch_add(&g_udp_c2s, 1);
          }
        }
      } else {
        UdpSlot* slot = (UdpSlot*)events[i].data.ptr;
        for (;;) {
          ssize_t n = recv(slot->up_fd, buf, sizeof(buf), 0);
          if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            break;
          }
          if (sendto(ns_fd, buf, (size_t)n, 0,
                     (struct sockaddr*)&slot->client_addr,
                     sizeof(slot->client_addr)) > 0) {
            atomic_fetch_add(&g_udp_s2c, 1);
          }
        }
      }
    }
  }

  for (int s = 0; s < MAX_SLOTS; s++) {
    if (slots[s].in_use) close(slots[s].up_fd);
  }
  close(ep);
  close(ns_fd);
  return NULL;
}

int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  signal(SIGTERM, on_signal);
  signal(SIGINT, on_signal);

  if (argc >= 5 && strcmp(argv[1], "sendfds") == 0) {
    return send_fds(argv[2], argv[3], atoi(argv[4]));
  }
  if (argc >= 6 && strcmp(argv[1], "server") == 0) {
    const char* sock_path = argv[2];
    const char* up_ip = argv[3];
    int up_port = atoi(argv[4]);
    const char* cc_algo = argv[5];
    if (strcmp(cc_algo, "bbr") != 0 && strcmp(cc_algo, "cubic") != 0) {
      fprintf(stderr, "invalid cc_algo '%s' (expected 'bbr' or 'cubic')\n",
              cc_algo);
      return 2;
    }
    if (probe_cc_algo(cc_algo) < 0) {
      return 1;
    }

    struct sockaddr_in uaddr;
    memset(&uaddr, 0, sizeof(uaddr));
    uaddr.sin_family = AF_INET;
    uaddr.sin_port = htons((uint16_t)up_port);
    if (inet_pton(AF_INET, up_ip, &uaddr.sin_addr) != 1) {
      fprintf(stderr, "invalid upstream ip: %s\n", up_ip);
      return 1;
    }

    int tcp_fd = -1, udp_fd = -1;
    if (recv_fds(sock_path, &tcp_fd, &udp_fd) < 0) return 1;

    set_nonblock(tcp_fd);

    UdpArg* ua = (UdpArg*)malloc(sizeof(UdpArg));
    ua->udp_ns_fd = udp_fd;
    ua->upstream_addr = uaddr;
    pthread_t udp_tid;
    pthread_create(&udp_tid, NULL, udp_relay_thread, ua);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 256 * 1024);

    printf("RELAY_RUNNING\n");
    fflush(stdout);

    while (!g_stop) {
      struct pollfd pfd = {.fd = tcp_fd, .events = POLLIN};
      int rc = poll(&pfd, 1, 200);
      if (rc <= 0) continue;
      for (;;) {
        int cfd = accept(tcp_fd, NULL, NULL);
        if (cfd < 0) {
          if (errno == EAGAIN || errno == EWOULDBLOCK) break;
          break;
        }
        atomic_fetch_add(&g_tcp_conns, 1);
        TcpConnArg* ca = (TcpConnArg*)malloc(sizeof(TcpConnArg));
        ca->client_fd = cfd;
        ca->upstream_addr = uaddr;
        ca->cc_algo = cc_algo;
        pthread_t tid;
        if (pthread_create(&tid, &attr, tcp_conn_thread, ca) != 0) {
          close(cfd);
          free(ca);
        }
      }
    }

    pthread_join(udp_tid, NULL);
    pthread_attr_destroy(&attr);
    close(tcp_fd);

    long cc_fail = (long)atomic_load(&g_cc_fail);
    fprintf(stderr,
            "RELAY_STATS tcp_conns=%ld tcp_c2s=%ld tcp_s2c=%ld udp_c2s=%ld udp_s2c=%ld cc_algo=%s cc_ok=%ld cc_fail=%ld\n",
            (long)atomic_load(&g_tcp_conns),
            (long)atomic_load(&g_tcp_c2s),
            (long)atomic_load(&g_tcp_s2c),
            (long)atomic_load(&g_udp_c2s),
            (long)atomic_load(&g_udp_s2c),
            cc_algo,
            (long)atomic_load(&g_cc_ok),
            cc_fail);
    return cc_fail > 0 ? 1 : 0;
  }

  fprintf(stderr,
          "Usage:\n  %s server <unix_sock> <up_ip> <up_port> <bbr|cubic>\n"
          "  %s sendfds <unix_sock> <bind_ip> <bind_port>\n",
          argv[0], argv[0]);
  return 2;
}
