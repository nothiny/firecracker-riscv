// Verify both an allowed syscall and an unlisted syscall under each real filter.
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <signal.h>
#include <stdio.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2)
        return 2;
    FILE *file = fopen(argv[1], "rb");
    if (!file) {
        perror(argv[1]);
        return 1;
    }
    struct sock_filter buf[BPF_MAXINSNS];
    size_t n = fread(buf, 1, sizeof buf, file);
    if (!n || n % sizeof *buf || fgetc(file) != EOF || ferror(file)) {
        fprintf(stderr, "Invalid filter %s\n", argv[1]);
        return 1;
    }
    fclose(file);
    struct sock_fprog prog = {.len = n / sizeof *buf, .filter = buf};

    // The parent must see the success marker before SIGSYS. A failed install
    // or an unexpectedly blocked gettid/write must fail the test.
    int pipefd[2];
    if (pipe(pipefd) == -1) {
        perror("pipe");
        return 1;
    }
    pid_t child = fork();
    if (child == -1) {
        perror("fork");
        return 1;
    }
    if (child == 0) {
        close(pipefd[0]);
        if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) ||
            syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog))
            _exit(2);
        if (syscall(SYS_gettid) <= 0 || write(pipefd[1], "Y", 1) != 1)
            _exit(3);
        syscall(SYS_getppid);
        _exit(4);
    }

    close(pipefd[1]);
    int status;
    char marker;
    if (waitpid(child, &status, 0) != child ||
        read(pipefd[0], &marker, 1) != 1 || marker != 'Y') {
        fprintf(stderr, "%s: failed to install filter or execute gettid/write\n", argv[1]);
        return 1;
    }
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGSYS) {
        fprintf(stderr, "%s: expected SIGSYS on getppid, wait status %#x\n", argv[1], status);
        return 1;
    }
    printf("%s: gettid allowed, unlisted getppid trapped SIGSYS. PASS\n", argv[1]);
    return 0;
}
