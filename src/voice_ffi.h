#pragma once

#include <errno.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <sherpa-onnx/c-api/c-api.h>

static inline int zime_exec_pw_record(const char *path, const char *max_seconds) {
  execlp("timeout",
         "timeout",
         "-s",
         "INT",
         max_seconds,
         "pw-record",
         "--rate",
         "16000",
         "--channels",
         "1",
         "--format",
         "s16",
         path,
         (char *)0);
  return -1;
}
