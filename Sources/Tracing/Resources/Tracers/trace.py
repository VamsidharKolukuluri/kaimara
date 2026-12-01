"""Trace a single-file C++ program line by line under LLDB and emit JSON for the Code Trace viewer.

Usage (needs LLDB's Python, see server.py):  trace.py <source.cpp> <stdin.txt> [max_steps]
Prints one JSON object: {ok, code, steps} or {ok: false, stage, error}.

Each step = "the highlighted line just ran; this is memory afterwards".
"""
import bisect
import html
import json
import os
import re
import subprocess
import sys
import tempfile

import lldb

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import memhooks  # noqa: E402  (heap event callbacks: free / malloc)

MAX_CELLS = 40  # heap cells shown per container


def esc(t):
    return html.escape(str(t), quote=False)


def pretty_type(t):
    """std::__1::vector<int, std::__1::allocator<int> > -> vector<int> (drops default template arguments, any nesting)."""
    t = t.replace("std::__1::", "std::")
    for junk in (", std::allocator<", ", std::less<", ", std::greater<void", ", std::hash<", ", std::equal_to<", ", std::char_traits<", ", std::default_delete<"):
        while junk in t:
            i = t.index(junk)
            j, depth = i + len(junk), 1
            while j < len(t) and depth:
                depth += {"<": 1, ">": -1}.get(t[j], 0)
                j += 1
            t = t[:i] + t[j:]
    t = re.sub(r"std::basic_string<char\s*>", "string", t)
    t = t.replace("std::", "").replace(" >", ">").replace(" &", "&").replace(" *", "*")
    return t.strip()


class Tracer:
    def __init__(self, src, stdin_path, max_steps):
        self.src = os.path.realpath(src)
        self.stdin_path = stdin_path
        self.max_steps = max_steps
        self.steps = []
        self.out = ""
        self.seen = {}          # frame key -> set of var names already shown (survives loops)
        self.dead_blocks = {}   # begin addr -> last snapshot of a heap block that is gone
        self.live_blocks = {}   # begin addr -> block dict, this step
        self.ever = set()       # (frame index, name) of every variable ever shown
        self.prev_depth = 0     # number of user frames at the previous snapshot
        self.freed = set()      # addresses freed (delete) and not handed out again by new/malloc
        self.node_cache = {}    # address -> last seen picture of a heap node (to draw it after it dies)
        self.leaked = {}        # address -> node that became unreachable without delete
        self.prev_live_nodes = set()
        self.step_freed = []    # nodes freed during the current step (for the note)
        self.step_leaked = []
        self.bad_ptrs = {}      # variable id -> address it held when it became dangling
        self.allocated = {}     # start address -> size, for every block malloc/new handed out since main began (not yet freed)
        self.alloc_starts = []  # sorted starts, for "is this address inside a live allocation?"
        self.node_owner = {}    # node address -> "unique" / "shared" (owned by a smart pointer)
        self.maybe_leak = set() # unreachable for one step; confirmed as a leak only if still unreachable next step
        self.pending_seen = set()  # (frame key, name) shown as "?" while waiting for a call

    # ---------- process control ----------
    def run(self):
        exe = os.path.join(os.path.dirname(self.src), "prog_traced")
        # Kaimara: the compiler comes from the editor (C files are compiled as C).
        compiler = os.environ.get("KAIMARA_TRACE_CC", "clang++ -std=c++17").split()
        cc = subprocess.run(compiler + ["-g", "-O0", "-fno-omit-frame-pointer", self.src, "-o", exe],
                            capture_output=True, text=True)
        if cc.returncode != 0:
            return {"ok": False, "stage": "compile", "error": cc.stderr.replace(self.src, "main.cpp")}

        dbg = lldb.SBDebugger.Create()
        dbg.SetAsync(False)
        tgt = dbg.CreateTarget(exe)
        tgt.BreakpointCreateByName("main")
        li = lldb.SBLaunchInfo(None)
        li.SetWorkingDirectory(os.environ.get("KAIMARA_TRACE_CWD") or os.path.dirname(self.src))
        li.AddOpenFileAction(0, self.stdin_path, True, False)
        err = lldb.SBError()
        self.proc = tgt.Launch(li, err)
        if not err.Success():
            return {"ok": False, "stage": "launch", "error": str(err)}
        self.th = self.proc.GetSelectedThread()
        memhooks.EVENTS.clear()
        memhooks.install(dbg, tgt)  # installed at main: start-up allocations are ignored
        self.tgt = tgt

        prev_state = None
        first = True
        truncated = False
        while self.proc.GetState() == lldb.eStateStopped:
            if len(self.steps) >= self.max_steps:
                truncated = True
                break
            frames = self.user_frames()
            if not frames:
                if any(self.in_user(self.th.GetFrameAtIndex(i)) for i in range(self.th.GetNumFrames())):
                    self.th.StepOut()
                else:
                    self.tgt.DisableAllBreakpoints()
                    self.proc.Continue()
                continue
            top_line = frames[0].GetLineEntry().GetLine()
            if first:
                fn_line = frames[0].GetFunction().GetStartAddress().GetLineEntry().GetLine() or top_line
                state = self.snapshot(frames, last_line=None)
                self.add_step(fn_line, state, None)
                prev_state, first = state, False
            # run one line
            ran_line = top_line
            ran_depth = len(frames)
            if os.environ.get("TRACE_DEBUG"):
                print(f"step {len(self.steps)} line {ran_line} depth {ran_depth}", file=sys.stderr, flush=True)
            self.th.StepInto()
            if self.crashed():
                self.crash_step(prev_state)
                return {"ok": True, "steps": self.steps, "truncated": False, "crashed": True}
            # skip library code (std headers): step back out to user code
            guard = 0
            while self.proc.GetState() == lldb.eStateStopped and guard < 200:
                if self.crashed():
                    self.crash_step(prev_state)
                    return {"ok": True, "steps": self.steps, "truncated": False, "crashed": True}
                f0 = self.th.GetFrameAtIndex(0)
                if self.in_user(f0) and f0.GetLineEntry().GetLine() > 0:
                    break
                if not any(self.in_user(self.th.GetFrameAtIndex(i)) for i in range(self.th.GetNumFrames())):
                    self.tgt.DisableAllBreakpoints()
                    self.proc.Continue()  # main has returned: let the program finish
                    break
                if os.environ.get("TRACE_DEBUG"):
                    print(f"  stepout from {f0.GetFunctionName()}", file=sys.stderr, flush=True)
                self.th.StepOut()
                guard += 1
            self.collect_stdout()
            self.consume_heap_events()
            if self.proc.GetState() != lldb.eStateStopped:
                break
            frames = self.user_frames()
            if not frames:
                continue
            state = self.snapshot(frames, last_line=ran_line if len(frames) == ran_depth else None)
            if json.dumps(state, sort_keys=True) == json.dumps(prev_state, sort_keys=True) and ran_line == self.steps[-1]["line"]:
                continue  # nothing visible changed (e.g. came back from library code mid-line)
            self.add_step(ran_line, state, prev_state)
            prev_state = state

        self.collect_stdout()
        end_line = self.steps[-1]["line"] if self.steps else 1
        if not truncated:
            leaked = [h for h in (prev_state or {}).get("heap", []) if h.get("kind") == "node" and not h.get("freed")
                      and int(h["addr"], 16) not in self.freed]   # freed while main ended (e.g. unique_ptr destructors)
            auto = [a for a in self.step_freed if self.node_owner.get(a)]
            final = {"stack": [], "heap": [], "out": self.out}
            for h in leaked:
                g = json.loads(json.dumps(h))
                g.update(leaked=True, title=g["title"].replace("(heap, from new)", "(LEAKED)"))
                for fl in g["fields"]:
                    if "ptr" in fl:
                        fl["v"] = "…" + fl.pop("pval", "")[-3:]
                        fl.pop("ptr", None)
                final["heap"].append(g)
            code = self.proc.GetExitStatus()
            msg = f"main returned {code}. Every frame is gone, and every heap block owned by a local (vectors, strings…) was freed by its destructor."
            if final["heap"]:
                total = sum(h.get("nbytes", 0) for h in final["heap"])
                msg += f" <b style='color:var(--bad)'>But {len(final['heap'])} node(s) made with <code>new</code> were never deleted: {total} B leaked.</b> The OS reclaims it when the process exits, but a long-running program leaking in a loop would keep growing."
            else:
                msg += " Nothing made with <code>new</code> was left behind: no leaks."
            if auto:
                msg += f" The smart pointers deleted {len(auto)} object(s) <b>automatically</b> as main's locals were destroyed: no <code>delete</code> needed (RAII)."
            self.step_freed = []
            self.add_step(end_line, final, prev_state, extra=msg)
        else:
            self.proc.Kill()
        return {"ok": True, "steps": self.steps, "truncated": truncated}

    def consume_heap_events(self):
        for kind, addr, size in memhooks.EVENTS:
            if kind == "free":
                inner = [a for a in self.node_cache if addr <= a < addr + self.allocated.get(addr, 0)] or [addr]
                for a in inner:            # make_shared: the object sits inside the freed block
                    self.freed.add(a)
                    if a in self.node_cache:
                        self.step_freed.append(a)
                if addr in self.allocated:
                    del self.allocated[addr]
                    self.alloc_starts.remove(addr)
            else:
                if addr not in self.allocated:
                    bisect.insort(self.alloc_starts, addr)
                self.allocated[addr] = max(size, self.allocated.get(addr, 0), 1)  # nested malloc callbacks report 0
                for a in [a for a in self.freed if addr <= a < addr + max(size, 1)]:
                    self.freed.discard(a)  # this memory was handed out again: it is alive
                    self.leaked.pop(a, None)
        memhooks.EVENTS.clear()

    def is_allocated(self, addr):
        i = bisect.bisect_right(self.alloc_starts, addr) - 1
        return i >= 0 and addr < self.alloc_starts[i] + self.allocated[self.alloc_starts[i]]

    @staticmethod
    def smart(v):
        """unique_ptr / shared_ptr -> (kind, pointer SBValue, strong count) or None."""
        name = v.GetType().GetCanonicalType().GetName()
        m = re.match(r"^(const )?std::(__1::)?(unique|shared)_ptr<", name)   # the variable IS a smart pointer
        if not m:
            return None
        kind = m.group(3)
        p = v.GetChildMemberWithName("pointer")
        if not p.IsValid():
            return None
        strong = None
        m = re.search(r"strong=(\d+)", v.GetSummary() or "")
        if m:
            strong = int(m.group(1))
        return kind, p, strong

    def in_user(self, f):
        fs = f.GetLineEntry().GetFileSpec()
        return fs.IsValid() and os.path.realpath(fs.fullpath) == self.src

    def user_frames(self, skip_top_library=False):
        out = []
        for i in range(self.th.GetNumFrames()):
            f = self.th.GetFrameAtIndex(i)
            if not self.in_user(f):
                if out or skip_top_library:
                    continue  # library frame between user frames (e.g. std::sort calling a lambda), or abort() on top
                else:
                    return []
            out.append(f)
        return out

    def crashed(self):
        st = self.proc.GetState()
        if st == lldb.eStateCrashed:
            return True
        if st != lldb.eStateStopped:
            return False
        r = self.th.GetStopReason()
        return r in (lldb.eStopReasonException, lldb.eStopReasonSignal)

    def crash_step(self, prev_state):
        """The program crashed: one final step pointing at the user's line, explaining the cause."""
        self.collect_stdout()
        desc = self.th.GetStopDescription(300) or "crashed"
        frames = self.user_frames(skip_top_library=True)
        line = frames[0].GetLineEntry().GetLine() if frames else (self.steps[-1]["line"] if self.steps else 1)
        state = self.snapshot(frames, last_line=None) if frames else dict(prev_state or {"stack": [], "heap": []}, out=self.out)
        out_tail = self.out.strip().splitlines()[-1] if self.out.strip() else ""
        m = re.search(r"address=(0x[0-9a-f]+)", desc)
        if m:
            addr = int(m.group(1), 16)
            if addr < 0x10000:
                why = (f"it tried to read or write memory at address <code>{m.group(1)}</code>, which is (almost) zero: "
                       "the program followed a <b>nullptr</b> (or a pointer to nothing). Check <code>if (p)</code> before using <code>p-&gt;…</code>.")
            elif any(a <= addr < a + 4096 for a in self.freed):
                why = f"it used memory at <code>{m.group(1)}</code> that was already <b>deleted</b> (use-after-free)."
            elif self.stack_lo - 0x100000 <= addr <= self.stack_hi + 0x1000:
                why = f"it touched stack memory at <code>{m.group(1)}</code> it doesn't own: often a <b>stack overflow</b> (recursion that never stops) or an array index far out of bounds."
            else:
                why = f"it accessed address <code>{m.group(1)}</code>, which this program doesn't own: an uninitialised or garbage pointer, or an index far out of bounds."
            title = "Segmentation fault (EXC_BAD_ACCESS)"
        elif "Assertion failed" in self.out:
            title, why = "Assertion failed", f"an <code>assert(...)</code> condition was false, so the program called <code>abort()</code>. The message: <code>{esc(out_tail)}</code>"
        elif "uncaught exception" in self.out or "terminating" in self.out:
            title, why = "Uncaught exception", (f"an exception was thrown and nothing caught it, so <code>std::terminate</code> ended the program. The message: <code>{esc(out_tail)}</code>. "
                                                "For example <code>v.at(i)</code> throws <code>std::out_of_range</code> when i is too big (plain <code>v[i]</code> wouldn't even check).")
        elif "SIGABRT" in desc or "signal" in desc.lower():
            title, why = "Aborted", f"the program called <code>abort()</code> ({esc(desc)})."
        else:
            title, why = "Crashed", esc(desc)
        note = f"<b style='color:var(--bad)'>💥 {title} on line {line}.</b> The program crashed because {why}"
        self.steps.append({"line": line, "note": note, "idea": "The frames below are the moment of the crash: inspect the variables to see which value was wrong.",
                           "crash": True, "state": self.with_ghosts(prev_state, state)})
        self.proc.Kill()

    def collect_stdout(self):
        while True:
            chunk = self.proc.GetSTDOUT(4096)
            if not chunk:
                break
            self.out += chunk.replace("\r\n", "\n")

    # ---------- memory snapshot ----------
    def snapshot(self, frames, last_line):
        returned_now = len(frames) < self.prev_depth   # read before prev_depth is updated below
        self.live_blocks = {}
        heap = []
        stack = []
        addr_to_id = {}
        pending_ptrs = []  # (target_dict, address) to resolve after all vars are known
        n = len(frames)
        for depth, f in enumerate(frames):
            idx = n - 1 - depth  # 0 = main (bottom)
            key = f"{idx}:{f.GetCFA():x}"
            if idx >= self.prev_depth:
                self.seen[key] = set()  # a brand-new call: nothing declared yet (even if an older call used this slot)
            seen = self.seen.setdefault(key, set())
            line = f.GetLineEntry().GetLine()
            fname = (f.GetFunction().GetDisplayName() or f.GetFunctionName() or "?").split("(")[0]
            frame = {"name": fname, "vars": []}
            if depth > 0:
                frame["at"] = line
            vals = f.GetVariables(True, True, False, True)
            for v in vals:
                name = v.GetName()
                is_param = v.GetValueType() == lldb.eValueTypeVariableArgument
                decl = v.GetDeclaration().GetLine()
                pending = False
                if not is_param and name not in seen:
                    if depth == 0:
                        # declared only if its line has actually RUN: a `return` or `continue` can jump over declarations
                        ran_it = decl <= last_line if last_line is not None else decl < line
                        if not ran_it:
                            if (key, name) in self.pending_seen and decl == line:
                                pending = True   # the call returned, but the result isn't stored yet
                            else:
                                continue
                    else:
                        if decl > line:
                            continue
                        if decl == line:
                            pending = True  # declared on the call line, value arrives when the call returns
                if not pending:
                    seen.add(name)
                    self.pending_seen.discard((key, name))
                else:
                    self.pending_seen.add((key, name))
                vid = f"f{idx}_{name}"
                var = self.describe(v, vid, heap, pending_ptrs)
                var["role"] = "param" if is_param else "local"
                var["id"] = vid
                var["addr"] = f"{v.GetLoadAddress():#x}"
                if pending:
                    var["pending"] = True
                    var.pop("fields", None)
                    var.pop("ptr", None)
                    var["val"] = "?"
                    var["note"] = "declared on this line; gets its value when the call returns"
                addr_to_id[v.GetLoadAddress()] = (vid, name)
                frame["vars"].append(var)
            stack.append(frame)
        stack.reverse()  # bottom (main) first
        self.prev_depth = n

        # resolve pointers and references now that every stack var and heap cell is known
        self.nodes = {}
        self.stack_hi = max((f.GetCFA() for f in frames), default=0)
        self.stack_lo = min((a for a in addr_to_id), default=0) - 0x4000
        i = 0
        while i < len(pending_ptrs):
            target, addr, kind, sbv = pending_ptrs[i]
            self.resolve(target, addr, kind, addr_to_id, heap, sbv, pending_ptrs)
            i += 1
        live = set()
        for h in heap:
            if h.get("kind") == "node" and not h.get("freed"):
                a = int(h["addr"], 16)
                live.add(a)
                self.node_cache[a] = json.loads(json.dumps(h))
        # A node nobody points to is a leak, unless the pointer is only "in flight": a function just returned it
        # (it sits in a CPU register until `x = f()` stores it) or a variable is still waiting for a call's result.
        in_flight = returned_now or any(v.get("pending") for fr in stack for v in fr["vars"])
        lost = {a for a in (self.prev_live_nodes | self.maybe_leak) if a not in live and a not in self.freed and a in self.node_cache}
        if in_flight:
            self.maybe_leak = lost
        else:
            for a in lost:
                self.leaked[a] = self.node_cache[a]
                self.step_leaked.append(a)
            self.maybe_leak = set()
        for a in live:
            self.leaked.pop(a, None)
        self.prev_live_nodes = live | self.maybe_leak
        for a, n in self.leaked.items():
            g = json.loads(json.dumps(n))
            g.update(leaked=True, keep=True, order=5000 + len(heap), title=g["title"].replace("(heap, from new)", "(LEAKED)"))
            for fl in g["fields"]:
                if "ptr" in fl:
                    fl["v"] = "…" + fl.pop("pval", "")[-3:]
                    fl.pop("ptr", None)
            heap.append(g)
        heap.sort(key=lambda h: h.get("order", 0))
        return {"stack": stack, "heap": heap, "out": self.out}

    def describe(self, v, vid, heap, pending_ptrs):
        t = v.GetType()
        tname = pretty_type(t.GetCanonicalType().GetName() if not t.IsReferenceType() else v.GetTypeName())
        var = {"type": tname, "name": v.GetName(), "bytes": v.GetByteSize()}
        if t.IsReferenceType():
            pending_ptrs.append((var, v.Dereference().GetLoadAddress(), "ref", None))
            d = v.Dereference()
            var["peek"] = self.short(d)
            return var
        if t.IsPointerType():
            a = v.GetValueAsUnsigned()
            if a == 0:
                var["val"] = "nullptr"
            else:
                pending_ptrs.append((var, a, "ptr", v))
            return var
        sm = self.smart(v)
        if sm:
            kind, p, strong = sm
            var["owner"] = kind
            if strong is not None:
                var["strong"] = strong
            a = p.GetValueAsUnsigned()
            if a == 0:
                var["val"] = "nullptr"
            else:
                pending_ptrs.append((var, a, "ptr", p))
            return var
        raw = v.GetNonSyntheticValue()
        if tname.startswith("array<") or t.IsArrayType():
            # std::array and C arrays live INSIDE the frame (stack), not on the heap
            arr = v
            if tname.startswith("array<"):
                inner = raw.GetChildMemberWithName("__elems_")
                if inner.IsValid() and inner.GetType().IsArrayType():
                    arr = inner
            n = arr.GetNumChildren()
            var["cells"] = [self.short(arr.GetChildAtIndex(i)) for i in range(min(n, 64))]
            if n > 64:
                var["more"] = n - 64
            if var["cells"] and all(c == "" for c in var["cells"]):
                var["cells"] = [str(arr.GetChildAtIndex(i).GetValue()) for i in range(min(n, 64))]
            inner = arr.GetChildAtIndex(0) if n else None
            if inner is not None and inner.GetType().IsArrayType():
                var["note"] = f"{n} rows × {inner.GetNumChildren()} columns, all stored right here in the frame (stack), row after row; no heap"
            else:
                var["note"] = f"{n} elements stored right here in the frame (stack), side by side; no heap"
            return var
        if tname.startswith(("priority_queue<", "queue<", "stack<")):
            inner = raw.GetChildMemberWithName("c")
            if inner.IsValid():
                syn = inner.GetSyntheticValue()  # the element view (raw members would be __begin_ etc.)
                if syn.IsValid():
                    inner = syn
                sub = self.describe(inner, vid, heap, pending_ptrs)
                for h in heap:
                    if h.get("owner") == "c":
                        h["owner"] = v.GetName()
                        h["title"] = h["title"].replace("c's", f"{v.GetName()}'s")
                kind = tname.split("<")[0]
                sub.update({"type": tname, "name": v.GetName(), "bytes": v.GetByteSize()})
                sub["note"] = {"priority_queue": "a vector arranged as a binary heap: the top (largest, or smallest with greater<>) is always at [0]",
                               "queue": "first in, first out: push at the back, pop from the front",
                               "stack": "last in, first out: push and pop at the top (the end)"}[kind]
                return sub
        if tname.startswith("vector<"):
            return self.vector(v, raw, var, vid, heap)
        if tname == "string":
            var["val"] = v.GetSummary() or ""
            return var
        nchild = v.GetNumChildren()
        summ = v.GetSummary() or ""
        if summ.startswith("size=") and v.MightHaveChildren():
            items, addrs = [], []
            for i in range(min(nchild, MAX_CELLS)):
                c = v.GetChildAtIndex(i)
                items.append(self.short(c))
                a = c.GetLoadAddress()
                addrs.append(f"{a:#x}" if a != lldb.LLDB_INVALID_ADDRESS else "")
            hid = f"c_{vid}"
            heap.append({"id": hid, "order": len(heap), "title": f"{v.GetName()}'s items (heap nodes, each allocated separately)", "kind": "array",
                         "cells": items or [], "elem": 0, "owner": v.GetName(), "addrs": addrs, "contiguous": False})
            var["fields"] = [{"k": "items", "b": v.GetByteSize(), "ptr": hid}, {"k": "size", "v": nchild}]
            return var
        if t.GetTypeClass() in (lldb.eTypeClassStruct, lldb.eTypeClassClass) and nchild > 0:
            var["fields"] = []
            for i in range(min(nchild, 12)):
                c = v.GetChildAtIndex(i)
                fld = {"k": c.GetName(), "b": c.GetByteSize()}
                sm = self.smart(c)
                if sm:
                    fld["owner"] = sm[0]
                    a = sm[1].GetValueAsUnsigned()
                    if a:
                        pending_ptrs.append((fld, a, "ptr", sm[1]))
                    else:
                        fld["v"] = "nullptr"
                elif c.GetType().IsPointerType():
                    a = c.GetValueAsUnsigned()
                    if a:
                        pending_ptrs.append((fld, a, "ptr", c))
                    else:
                        fld["v"] = "nullptr"
                else:
                    fld["v"] = self.short(c)
                var["fields"].append(fld)
            return var
        var["val"] = self.short(v)
        return var

    def vector(self, v, raw, var, vid, heap):
        def ptr_of(*names):
            for n in names:
                c = raw.GetChildMemberWithName(n)
                if c.IsValid():
                    return c.GetValueAsUnsigned()
            return None
        begin = ptr_of("__begin_")
        end = ptr_of("__end_")
        cap = ptr_of("__cap_")
        if cap is None:
            ec = raw.GetChildMemberWithName("__end_cap_")
            cap = ec.GetChildAtIndex(0).GetValueAsUnsigned() if ec.IsValid() else end
        et = v.GetType().GetTemplateArgumentType(0)
        esz = max(1, et.GetByteSize())
        size = (end - begin) // esz if begin else 0
        capacity = (cap - begin) // esz if begin else 0
        fields = []
        if begin:
            hid = f"b{begin:x}"
            cells = [self.short(v.GetChildAtIndex(i)) for i in range(min(size, MAX_CELLS))]
            cells += [""] * max(0, min(capacity, MAX_CELLS) - len(cells))
            block = {"id": hid, "order": len(heap), "title": f"{v.GetName()}'s elements (heap)", "kind": "array",
                     "cells": cells, "elem": esz, "begin": begin, "end_cap": cap, "owner": v.GetName(),
                     "addr": f"{begin:#x}", "addrs": [f"{begin + i * esz:#x}" for i in range(len(cells))], "contiguous": True}
            if capacity > MAX_CELLS:
                block["more"] = capacity - MAX_CELLS
            heap.append(block)
            self.live_blocks[begin] = block
            fields.append({"k": "data", "b": 8, "ptr": hid, "pval": f"{begin:#x}"})
        else:
            fields.append({"k": "data", "b": 8, "v": "nullptr"})
        fields.append({"k": "size", "b": 8, "v": size})
        fields.append({"k": "capacity", "b": 8, "v": capacity})
        var["fields"] = fields
        return var

    def short(self, v):
        if v.GetType().IsArrayType():   # a row of a 2D array: [1, 2, 3]
            n = v.GetNumChildren()
            return "[" + ", ".join(self.short(v.GetChildAtIndex(i)) for i in range(min(n, 16))) + (", …" if n > 16 else "") + "]"
        s = v.GetSummary()
        k, val2 = v.GetChildMemberWithName("first"), v.GetChildMemberWithName("second")
        if k.IsValid() and val2.IsValid() and v.GetNumChildren() == 2:
            return f"{self.short(k)} → {self.short(val2)}"
        if s and s.startswith("size=") and v.MightHaveChildren():
            n = v.GetNumChildren()
            if n <= 16:
                return "[" + ", ".join(self.short(v.GetChildAtIndex(i)) for i in range(n)) + "]"
        if s:
            return s
        val = v.GetValue()
        if val is None:
            n = v.GetNumChildren()
            if n:
                parts = [f"{c.GetName()}: {self.short(c)}" for c in (v.GetChildAtIndex(i) for i in range(min(n, 4)))]
                return "{" + ", ".join(parts) + (", …" if n > 4 else "") + "}"
            return ""
        if v.GetType().IsPointerType():
            return val
        return val

    def resolve(self, target, addr, kind, addr_to_id, heap, sbv=None, pending_ptrs=None):
        if target.get("pending"):
            return
        if kind == "ptr":
            target["pval"] = f"{addr:#x}"  # the address the pointer holds
            tid = target.get("id")
            if tid and tid in self.bad_ptrs and self.bad_ptrs[tid] != addr:
                del self.bad_ptrs[tid]     # the pointer was given a new value: no longer dangling
            if tid and self.bad_ptrs.get(tid) == addr and addr not in self.freed:
                # still holding the old address, but new/malloc has handed that memory to something else
                self.resolve(target, addr, "ptr_inner", addr_to_id, heap, sbv, pending_ptrs)
                target["bad"] = True
                target["note"] = ("<b style='color:var(--bad)'>STILL DANGLING</b>: its memory was deleted and then <b>reused</b> by a new allocation. "
                                  "It now points at a different object, so reading it gives that object's data, silently. No crash, wrong answer.")
                return
        if kind == "ptr_inner":
            kind = "ptr"
        # 1) a stack variable?
        if addr in addr_to_id:
            vid, name = addr_to_id[addr]
            if kind == "ref":
                target["ref"] = vid
                target["refName"] = name
            else:
                target["ptr"] = vid
                target["ptrName"] = name
            return
        # 2) inside a live heap block?
        for b in self.live_blocks.values():
            if b["begin"] <= addr < b["end_cap"]:
                i = (addr - b["begin"]) // b["elem"]
                target["ptr"] = f"{b['id']}:{i}" if i < len(b["cells"]) else b["id"]
                if kind == "ref":
                    target["refHeap"] = True
                return
        # 3) inside a block that existed before and is gone now -> dangling
        for begin, b in self.dead_blocks.items():
            if begin <= addr < b["end_cap"]:
                ghost = dict(b, freed=True, keep=True, order=len(heap))
                if not any(h["id"] == ghost["id"] for h in heap):
                    heap.append(ghost)
                i = (addr - begin) // b["elem"]
                target["ptr"] = f"{b['id']}:{i}" if i < len(b["cells"]) else b["id"]
                target["bad"] = True
                target["note"] = "<b style='color:var(--bad)'>DANGLING</b>: points into memory that was freed"
                return
        # 4) memory from `new` (list/tree nodes, single objects): read the pointee and draw it as its own heap box
        if kind == "ptr" and sbv is not None and not (self.stack_lo <= addr <= self.stack_hi) and addr in self.freed:
            hid = f"n{addr:x}"
            if hid not in self.nodes and addr in self.node_cache:
                ghost = json.loads(json.dumps(self.node_cache[addr]))
                ghost.update(freed=True, keep=True, order=1000 + len(self.nodes), title=ghost["title"].replace("(heap, from new)", "(deleted)"))
                for fl in ghost["fields"]:
                    if "ptr" in fl:
                        fl["v"] = "…" + fl.pop("pval", "")[-3:]
                        fl.pop("ptr", None)
                self.nodes[hid] = ghost
                heap.append(ghost)
            if hid in self.nodes:
                target["ptr"] = hid
            else:
                target["val"] = f"{addr:#x}"
            target["bad"] = True
            target["note"] = "<b style='color:var(--bad)'>DANGLING</b>: points to memory that was deleted"
            if target.get("id"):
                self.bad_ptrs[target["id"]] = addr
            return
        if kind == "ptr" and sbv is not None and not (self.stack_lo <= addr <= self.stack_hi) and not self.is_allocated(addr):
            target["val"] = f"{addr:#x}"
            target["note"] = ("Holds an address that this program never got from <code>new</code>: most likely an "
                              "<b>uninitialised pointer</b> (leftover bytes). Following it would read random memory or crash.")
            return
        if kind == "ptr" and sbv is not None and not (self.stack_lo <= addr <= self.stack_hi):
            hid = f"n{addr:x}"
            if hid not in self.nodes and len(self.nodes) < 60:
                d = sbv.Dereference()
                pt = sbv.GetType().GetPointeeType()
                if not d.IsValid() or pt.GetByteSize() == 0 or pt.GetName() in ("char", "const char"):
                    target["val"] = f"{addr:#x}"
                    return
                node = {"id": hid, "order": 1000 + len(self.nodes), "kind": "node", "title": f"{pretty_type(pt.GetName())} (heap, from new)",
                        "nbytes": pt.GetByteSize(), "addr": f"{addr:#x}", "fields": []}
                self.nodes[hid] = node
                heap.append(node)
                if d.GetNumChildren() and pt.GetTypeClass() in (lldb.eTypeClassStruct, lldb.eTypeClassClass):
                    for j in range(min(d.GetNumChildren(), 8)):
                        c = d.GetChildAtIndex(j)
                        fld = {"k": c.GetName(), "b": c.GetByteSize(), "id": f"{hid}.{c.GetName()}"}  # id: track dangling fields too
                        sm = self.smart(c)
                        if sm:
                            fld["owner"] = sm[0]
                            ca = sm[1].GetValueAsUnsigned()
                            if ca:
                                pending_ptrs.append((fld, ca, "ptr", sm[1]))
                            else:
                                fld["v"] = "nullptr"
                        elif c.GetType().IsPointerType():
                            ca = c.GetValueAsUnsigned()
                            if ca:
                                pending_ptrs.append((fld, ca, "ptr", c))
                            else:
                                fld["v"] = "nullptr"
                        else:
                            fld["v"] = self.short(c)
                        node["fields"].append(fld)
                else:
                    node["fields"].append({"k": "value", "b": pt.GetByteSize(), "v": self.short(d)})
                self.node_addr = getattr(self, "node_addr", {})
                self.node_addr[hid] = addr
            if hid in self.nodes:
                target["ptr"] = hid
                if target.get("owner"):
                    self.node_owner[addr] = target["owner"]
                    n = self.nodes[hid]
                    n["title"] = n["title"].replace("(heap, from new)", f"(heap, owned by {target['owner']}_ptr)")
                    if target.get("strong") is not None:
                        n["owners"] = target["strong"]
                return
        target["val"] = f"{addr:#x}"

    # ---------- steps and notes ----------
    def add_step(self, line, state, prev, extra=None):
        for b in list(self.dead_blocks):
            if b in self.live_blocks:
                del self.dead_blocks[b]
        note, idea = self.describe_change(prev, state)
        for a in self.step_freed:
            n = self.node_cache.get(a)
            if n:
                who = self.node_owner.get(a)
                if who:
                    note += (f" The <b>{who}_ptr</b> deleted the <b>{esc(n['title'].split(' (')[0])}</b> at …{format(a, 'x')[-3:]} <b>automatically</b>"
                             f" ({'its owner went away or was reset' if who == 'unique' else 'the last shared_ptr to it went away'}). No <code>delete</code> written: that's RAII.")
                else:
                    note += f" <code>delete</code> freed the <b>{esc(n['title'].split(' (')[0])}</b> at …{format(a, 'x')[-3:]}: its {n.get('nbytes', '?')} B went back to the system."
        for a in self.step_leaked:
            n = self.node_cache.get(a)
            if n:
                note += f" <b style='color:var(--bad)'>Memory leak:</b> the node at …{format(a, 'x')[-3:]} is no longer reachable from any pointer, and it was never deleted."
        self.step_freed, self.step_leaked = [], []
        if extra:
            note = extra
        self.steps.append({"line": line, "note": note, "idea": idea, "state": self.with_ghosts(prev, state)})
        # remember blocks so we can recognise dangling pointers later
        for begin, b in self.live_blocks.items():
            self.dead_blocks[begin] = {k: b[k] for k in ("id", "title", "kind", "cells", "elem", "begin", "end_cap", "owner", "addrs", "contiguous")}

    def describe_change(self, prev, cur):
        if prev is None:
            return "The program starts at <b>main</b>, which gets its frame on the stack.", None
        msgs, idea = [], None
        pf = [f["name"] for f in prev["stack"]]
        cf = [f["name"] for f in cur["stack"]]
        if len(cf) > len(pf):
            top = cur["stack"][-1]
            params = [v for v in top["vars"] if v.get("role") == "param"]
            ps = []
            for p in params:
                if "ref" in p:
                    ps.append(f"<code>{esc(p['name'])}</code> is an <b>alias</b> of {esc(p['refName'])} (no copy)")
                else:
                    ps.append(f"<code>{esc(p['name'])}</code> is a <b>copy</b> ({p.get('bytes', '?')} B)")
            msgs.append(f"Called <b>{esc(top['name'])}</b>. The caller pauses and a new frame is pushed." +
                        (" " + "; ".join(ps) + "." if ps else ""))
            if any("ref" not in p and p.get("fields") for p in params):
                idea = "A container passed <b>by value</b> is copied: a new heap block is allocated and every element is copied. Use <code>const T&amp;</code> to avoid that."
        elif len(cf) < len(pf):
            gone = pf[len(cf):]
            msgs.append(f"<b>{esc(gone[-1])}</b> returned. Its frame (faded) is destroyed, along with all of its locals. "
                        "Any heap memory those locals owned is freed by their destructors. Next step: it's gone.")
        # variable changes in frames that exist in both
        for i in range(min(len(pf), len(cf))):
            if pf[i] != cf[i]:
                break
            before = {v["name"]: v for v in prev["stack"][i]["vars"]}
            now = {v["name"] for v in cur["stack"][i]["vars"]}
            for name in before:
                if name not in now:
                    msgs.append(f"<code>{esc(name)}</code> goes <b>out of scope</b>: its block <code>{{ }}</code> ended, so it is destroyed.")
            for v in cur["stack"][i]["vars"]:
                old = before.get(v["name"])
                if old is None:
                    again = (i, v["name"]) in self.ever
                    self.ever.add((i, v["name"]))
                    if v.get("val") != "?":
                        msgs.append(f"A <b>new</b> <code>{esc(v['name'])}</code> is created for this round of the loop{self.valtext(v)}."
                                    if again else f"<code>{esc(v['name'])}</code> is created{self.valtext(v)}.")
                        v["hl"] = True
                    else:
                        v["hl"] = True
                    continue
                if v.get("bad") and "reused" in (v.get("note") or "") and "reused" not in (old.get("note") or ""):
                    v["hl"] = True
                    msgs.append(f"<b style='color:var(--bad)'>Address reused:</b> <code>new</code> handed out the memory that <code>{esc(v['name'])}</code> still points to. "
                                f"<code>{esc(v['name'])}</code> is still dangling, but now it silently reads the new object.")
                if v.get("owner") and old.get("owner"):
                    if old.get("pval") and v.get("val") == "nullptr":
                        others = [w for fr in cur["stack"] for w in fr["vars"] if w is not v and w.get("pval") == old.get("pval")]
                        new_owner = [w for w in others if not any(o.get("name") == w["name"] and o.get("pval") == w.get("pval") for fr in prev["stack"] for o in fr["vars"])]
                        if v["owner"] == "unique":
                            msgs.append(f"<code>{esc(v['name'])}</code> is now <b>empty</b> (nullptr)" + (f": ownership was <b>moved</b> to <code>{esc(new_owner[0]['name'])}</code> (std::move). A unique_ptr can't be copied, only moved." if new_owner else ": it no longer owns anything."))
                        else:
                            msgs.append(f"<code>{esc(v['name'])}</code> gave up its share (reset or moved): it is now empty." + (f" The object lives on, because <code>{esc(others[0]['name'])}</code> still owns it." if others else ""))
                    if v.get("strong") is not None and old.get("strong") is not None and v["strong"] != old["strong"]:
                        msgs.append(f"Reference count of <code>{esc(v['name'])}</code>'s object: {old['strong']} → {v['strong']}.")
                if self.sig(old) != self.sig(v):
                    v["hl"] = True
                    for fo, fn in zip(old.get("fields", []), v.get("fields", [])):
                        if fo.get("v") != fn.get("v") or fo.get("ptr") != fn.get("ptr"):
                            fn["hl"] = True
                    if v.get("fields") and old.get("fields"):
                        od = {f["k"]: f for f in old["fields"]}
                        changes = []
                        for f in v["fields"]:
                            o = od.get(f["k"])
                            if o is None or (o.get("v") == f.get("v") and o.get("ptr") == f.get("ptr")):
                                continue
                            changes.append(f"{f['k']} now points to a new heap block" if f.get("ptr") and o.get("ptr")
                                           else f"{f['k']} {o.get('v', 'address')} → {f.get('v', 'address')}")
                        if changes:
                            msgs.append(f"<code>{esc(v['name'])}</code> changed: {esc(', '.join(changes))}.")
                        oldp = next((f.get("ptr") for f in old["fields"] if f["k"] == "data"), None)
                        newp = next((f.get("ptr") for f in v["fields"] if f["k"] == "data"), None)
                        if oldp and newp and oldp != newp:
                            idea = (f"<b>{esc(v['name'])} grew:</b> it was full, so it got a <b>new, bigger heap block</b>, copied the elements over and "
                                    "<b>freed the old block</b>. Any pointer or reference into the old block is now dangling.")
                    elif v.get("cells") is not None and old.get("cells") is not None:
                        ch = [i for i, (a, b) in enumerate(zip(old["cells"], v["cells"])) if a != b]
                        v["hlCells"] = ch
                        msgs.append(f"<code>{esc(v['name'])}</code>: " + ", ".join(f"[{i}] {esc(old['cells'][i])} → {esc(v['cells'][i])}" for i in ch[:4]) + ".")
                    elif v.get("bad") and not old.get("bad"):
                        msgs.append(f"<code>{esc(v['name'])}</code> is now <b>dangling</b>: the memory it points to was freed.")
                    elif not (v.get("owner") and (old.get("pval") == v.get("pval") or v.get("val") == "nullptr")):
                        msgs.append(f"<code>{esc(v['name'])}</code>: {esc(self.show(old))} → {esc(self.show(v))}.")
        # heap highlights
        pc = {h["id"]: h.get("cells", []) for h in prev["heap"] if "cells" in h}
        cell_notes = []
        pf_nodes = {h["id"]: h for h in prev["heap"] if h.get("kind") == "node"}
        for h in cur["heap"]:
            if h.get("kind") == "node":
                old = pf_nodes.get(h["id"])
                if old is None:
                    h["hl"] = True
                    what = h['title'].split(' (')[0]
                    how = "<code>make_unique</code>" if "unique_ptr" in h["title"] else "<code>make_shared</code>" if "shared_ptr" in h["title"] else "<code>new</code>"
                    msgs.append(f"{how} made {'an' if what[:1].lower() in 'aeiou' else 'a'} <b>{esc(what)}</b> on the heap at …{h['addr'][-3:]}.")
                else:
                    for fo, fn in zip(old["fields"], h["fields"]):
                        if fo.get("v") != fn.get("v") or fo.get("pval") != fn.get("pval"):
                            fn["hl"] = True
                            msgs.append(f"Node …{h['addr'][-3:]}: <code>{esc(fn['k'])}</code> now {'points to …' + fn['pval'][-3:] if fn.get('pval') else '= ' + esc(fn.get('v'))}.")
                continue
            if h["id"] not in pc:
                if not h.get("freed"):
                    h["hl"] = list(range(len(h["cells"])))
            else:
                h["hl"] = [i for i, c in enumerate(h["cells"]) if i >= len(pc[h["id"]]) or pc[h["id"]][i] != c]
                # Kaimara: a write into an element (through a pointer, a reference or an index) is said in words too.
                for i in h["hl"]:
                    if i < len(pc[h["id"]]) and h["cells"][i] != "":
                        cell_notes.append(f"<b>{esc(h.get('owner') or 'the block')}[{i}]</b> changed: {esc(pc[h['id']][i]) or 'unused'} → <b>{esc(h['cells'][i])}</b>, written in place on the heap.")
        if not msgs:
            msgs.extend(cell_notes[:3])
        if len(cur["out"]) > len(prev["out"]):
            msgs.append(f"Printed: <code>{esc(cur['out'][len(prev['out']):].rstrip())}</code>")
        if not msgs and len(cf) == len(pf) and self.steps and "returned" in (self.steps[-1]["note"] or ""):
            msgs.append(f"Back in <b>{esc(cf[-1])}</b>, on the line where it was paused. The call is finished.")
        return (" ".join(msgs) if msgs else "This line ran. Nothing visible in memory changed."), idea

    @staticmethod
    def with_ghosts(prev, cur):
        """For display only: frames that just returned stay one step, faded; heap blocks that just disappeared show as FREED."""
        if prev is None:
            return cur
        disp = json.loads(json.dumps(cur))
        pn, cn = len(prev["stack"]), len(cur["stack"])
        for f in prev["stack"][cn:] if pn > cn else []:
            g = {"name": f["name"], "ghost": True, "vars": []}
            for v in f["vars"]:
                gv = {k: v[k] for k in ("name", "type", "bytes", "role", "addr") if k in v}
                if "fields" in v:
                    gv["fields"] = [{"k": x["k"], "b": x.get("b"), "v": "(freed)" if x.get("ptr") else x.get("v")} for x in v["fields"]]
                elif "ref" in v or "refHeap" in v:
                    gv["val"] = f"alias of {v.get('refName', 'heap element')} (only the name dies)"
                elif "ptr" in v:
                    gv["val"] = v.get("pval", "address")
                else:
                    gv["val"] = v.get("val", "?")
                g["vars"].append(gv)
            disp["stack"].append(g)
        live = {h["id"] for h in cur["heap"]}
        for h in prev["heap"]:
            if h["id"] not in live and not h.get("freed"):
                gh = dict(h, freed=True)
                gh.pop("hl", None)
                disp["heap"].append(gh)
        return disp

    @staticmethod
    def sig(v):
        fields = [{k: f.get(k) for k in ("k", "v", "ptr")} for f in v.get("fields", [])]
        return json.dumps({"val": v.get("val"), "peek": v.get("peek"), "ptr": v.get("ptr"), "bad": v.get("bad"), "fields": fields, "cells": v.get("cells"), "strong": v.get("strong")}, sort_keys=True)

    @staticmethod
    def show(v):
        if "val" in v:
            return str(v["val"])
        if "peek" in v:
            return str(v["peek"])
        if "ptr" in v:
            return "address"
        return "?"

    def valtext(self, v):
        if "val" in v:
            return f" = {esc(v['val'])}"
        if "ref" in v:
            return f" as an alias of {esc(v['refName'])}"
        if "ptr" in v:
            return f", pointing to {esc(v.get('ptrName', 'memory'))}"
        return ""


def main():
    src, stdin_path = sys.argv[1], sys.argv[2]
    max_steps = int(sys.argv[3]) if len(sys.argv) > 3 else 400
    res = Tracer(src, stdin_path, max_steps).run()
    print(json.dumps(res))


if __name__ == "__main__":
    main()
