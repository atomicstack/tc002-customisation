/* the tc002 port: everything berry asks of the outside world.
 *
 * output goes wherever the host sends it -- the log ring in berryd, a buffer in the fixture
 * harness. there is no filesystem: the four entry points below exist only because be_exec.c and
 * be_baselib.c reference them unconditionally, and they refuse rather than pretend. scripts reach
 * storage through the api instead.
 */
#include "berry.h"
#include "be_exec.h"

BERRY_API void be_writebuffer(const char *buffer, size_t length)
{
    tc002_berry_write(buffer, length);
}

BERRY_API char* be_readstring(char *buffer, size_t size)
{
    /* no console: berryd has none. `input()` pushes the buffer as a string whether or not
     * anything was read into it, so it is left holding an empty one rather than whatever the
     * allocator handed over */
    if (size > 0) buffer[0] = '\0';
    return NULL;
}

void* be_fopen(const char *filename, const char *modes)
{
    (void)filename; (void)modes;
    return NULL;
}

int be_fclose(void *hfile)
{
    (void)hfile;
    return -1;
}

size_t be_fread(void *hfile, void *buffer, size_t length)
{
    (void)hfile; (void)buffer; (void)length;
    return 0;
}

/* the `open()` builtin, which exists only because be_baselib.c always registers it */
int be_nfunc_open(bvm *vm)
{
    be_raise(vm, "io_error", "this device has no filesystem");
    return 0;
}

/* -- the watchdog --------------------------------------------------------------------------
 *
 * berry calls this hook every 2^(BE_VM_OBSERVABILITY_SAMPLING - 1) instructions. the decision
 * about whether a script has outstayed its welcome belongs to the host, but the *throw* has to
 * happen here: it longjmps back to the enclosing be_pcall, and a longjmp must not cross a zig
 * frame. so the zig side answers a yes/no question and this file does the jumping.
 *
 * it is a throw of a status of our own and not a raise. a raise is an exception, and a script
 * can catch an exception: `try while true end except .. end` swallowed the timeout, and since
 * the deadline is disarmed in order to deliver it, whatever the script did next ran with no
 * watchdog at all. berry rethrows any status that is not BE_EXCEPTION past every except block
 * (be_except_block_resume), which is how running out of memory already behaves, so this cannot
 * be caught. the status comes back from be_pcall with nothing left on the stack; vm.zig turns
 * it into the message.
 *
 * the hook is variadic because berry passes an argument for some events; zig cannot define a
 * variadic function, which is the other reason this shim exists.
 */
extern int tc002_berry_should_stop(int after_native);

/* TC002_OBS_NATIVE_RETURN in be_vm.c: the hook is also visited each time a native returns */
#define TC002_OBS_NATIVE_RETURN 100

/* above every status berry defines (berry.h, `enum berrorcode`); `Status.timeout` in vm.zig */
#define TC002_BE_TIMEOUT 64

static void tc002_obs_hook(bvm *vm, int event, ...)
{
    if ((event == BE_OBS_VM_HEARTBEAT || event == TC002_OBS_NATIVE_RETURN)
        && tc002_berry_should_stop(event == TC002_OBS_NATIVE_RETURN)) {
        be_throw(vm, TC002_BE_TIMEOUT);
    }
}

void tc002_berry_install_hook(bvm *vm)
{
    be_set_obs_hook(vm, tc002_obs_hook);
}
