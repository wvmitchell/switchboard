// Switchboard.app's executable: `Switchboard <cmd> [args...]` starts <cmd> and waits for it.
// launchd running this file makes Switchboard.app the "responsible" program, so macOS credits
// Local Network permission to it, and the tmux server <cmd> starts keeps that grant.
// The grant follows this binary's bytes: it is FROZEN. Rebuild only deliberately, with
// packaging/launcher/build, because every new build asks every user again.
//
// Never exec: that would replace this executable, and with it the identity macOS credits.
// The stderr line on a failed spawn is a cross-version contract; don't reword it.
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static pid_t child;

static void forward(int sig) { kill(child, sig); }

int main(int argc, char **argv) {
  if (argc < 2) {
    fputs("usage: Switchboard <command> [args...]\n", stderr);
    return 2;
  }
  // An older release writes [launcher, -l, -c, ...]: those are zsh's flags.
  char **cmd = argv + 1;
  if (argv[1][0] == '-') {
    cmd = calloc((size_t)argc + 1, sizeof *cmd);
    if (!cmd) return 126;
    cmd[0] = "/bin/zsh";
    memcpy(cmd + 1, argv + 1, (size_t)argc * sizeof *cmd);
  }

  // Blocked until child is stored, so a TERM right after start still reaches the child.
  int fwd[] = {SIGTERM, SIGINT, SIGHUP};
  sigset_t block, none;
  sigemptyset(&block);
  sigemptyset(&none);
  for (int i = 0; i < 3; i++) sigaddset(&block, fwd[i]);
  sigprocmask(SIG_BLOCK, &block, NULL);

  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
  posix_spawnattr_setsigmask(&attr, &none);
  posix_spawnattr_setsigdefault(&attr, &block);
  int err = posix_spawnp(&child, cmd[0], NULL, &attr, cmd, environ);
  if (err) {
    const char *slash = strrchr(cmd[0], '/');
    fprintf(stderr, "[launcher-spawn-failed] couldn't start %s: %s; fix: run switchboard doctor\n",
            slash ? slash + 1 : cmd[0], strerror(err));
    return err == ENOENT ? 127 : 126;
  }

  struct sigaction sa = {.sa_handler = forward};
  sigemptyset(&sa.sa_mask);
  for (int i = 0; i < 3; i++) sigaction(fwd[i], &sa, NULL);
  sigprocmask(SIG_UNBLOCK, &block, NULL);

  int status;
  while (waitpid(child, &status, 0) < 0)
    if (errno != EINTR) return 126;
  if (WIFEXITED(status)) return WEXITSTATUS(status);

  // Die the way the child did, so launchd's last exit reads the same as without us.
  int sig = WTERMSIG(status);
  signal(sig, SIG_DFL);
  sigset_t one;
  sigemptyset(&one);
  sigaddset(&one, sig);
  sigprocmask(SIG_UNBLOCK, &one, NULL);
  raise(sig);
  return 128 + sig;
}
