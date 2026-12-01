"""LLDB breakpoint callbacks that record heap events while the tracer steps.

free(p)      -> ("free", p)      : operator delete / delete[] end up here
malloc(n)    -> ("malloc", p)    : caught at the return address, so p is the new block's address
The callbacks return False, so the program never stops for them; the tracer reads EVENTS after each step.
Breaking on operator delete itself does not work: single-stepping lands exactly on its first instruction,
and LLDB doesn't report a breakpoint you are already standing on. free/malloc are one call deeper.
"""
import lldb

EVENTS = []
_SIZES = []   # requested sizes of malloc calls in flight (entry -> return)


def _reg(frame, *names):
    for n in names:
        r = frame.FindRegister(n)
        if r.IsValid():
            return r.GetValueAsUnsigned()
    return 0


def on_free(frame, bp_loc, extra_args, internal_dict):
    a = _reg(frame, "x0", "rdi")
    if a:
        EVENTS.append(("free", a, 0))
    return False


def on_malloc(frame, bp_loc, extra_args, internal_dict):
    _SIZES.append(_reg(frame, "x0", "rdi"))  # first argument = number of bytes requested
    ret = _reg(frame, "lr", "x30")
    if not ret:  # x86_64: return address is on the stack
        sp = _reg(frame, "rsp")
        err = lldb.SBError()
        ret = frame.GetThread().GetProcess().ReadPointerFromMemory(sp, err) if sp else 0
    if ret:
        t = frame.GetThread().GetProcess().GetTarget()
        b = t.BreakpointCreateByAddress(ret)
        b.SetOneShot(True)
        b.SetThreadID(frame.GetThread().GetThreadID())
        b.SetScriptCallbackFunction("memhooks.on_malloc_return")
    return False


def on_malloc_return(frame, bp_loc, extra_args, internal_dict):
    a = _reg(frame, "x0", "rax")
    size = _SIZES.pop() if _SIZES else 0
    if a:
        EVENTS.append(("malloc", a, size))
    return False


def install(debugger, target):
    debugger.HandleCommand("script import memhooks")
    for name in ("free",):
        target.BreakpointCreateByName(name).SetScriptCallbackFunction("memhooks.on_free")
    for name in ("malloc", "malloc_type_malloc"):
        target.BreakpointCreateByName(name).SetScriptCallbackFunction("memhooks.on_malloc")
