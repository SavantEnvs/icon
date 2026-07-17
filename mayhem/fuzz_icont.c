// libFuzzer harness for the Icon translator (icont). Replaces the file-input CLI target
// so Mayhem collects coverage via libFuzzer (the CLI path stayed at 0 edges in cloud).
#include "../src/h/gsupport.h"
#include "../src/icont/tproto.h"
#include "../src/icont/tglobals.h"

#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* tunix.o defines report() alongside main(); provide it here instead. */
void report(char *s) {
   char *c = (strchr(s, '\n') ? "" : ":\n");
   if (!silent)
      fprintf(stderr, "%s%s", s, c);
}

static void set_ext(char *path, const char *ext) {
   char *dot = strrchr(path, '.');
   if (dot != NULL)
      strcpy(dot, ext);
   else
      strcat(path, ext);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
   static int inited;

   if (size == 0 || size > 256 * 1024)
      return 0;

   if (!inited) {
      initglob();
      silent = 1;
      verbose = 0;
      lpath = salloc("");
      ipath = salloc("");
      inited = 1;
   }

   int nullfd = open("/dev/null", O_RDONLY);
   if (nullfd >= 0) {
      dup2(nullfd, STDIN_FILENO);
      close(nullfd);
   }

   char icnpath[MaxPath];
   strcpy(icnpath, "/tmp/iconfuzzXXXXXX.icn");
   int fd = mkstemps(icnpath, 4);
   if (fd < 0)
      return 0;
   if (write(fd, data, size) != (ssize_t)size) {
      close(fd);
      unlink(icnpath);
      return 0;
   }
   close(fd);

   char u1path[MaxPath], u2path[MaxPath];
   strcpy(u1path, icnpath);
   strcpy(u2path, icnpath);
   set_ext(u1path, ".u1");
   set_ext(u2path, ".u2");

   char *files[] = { icnpath, NULL };
   (void)trans(files, TargetDir);

   unlink(icnpath);
   unlink(u1path);
   unlink(u2path);
   return 0;
}
