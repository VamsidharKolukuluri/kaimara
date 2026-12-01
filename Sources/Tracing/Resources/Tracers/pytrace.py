"""Trace a Python program line by line (sys.settrace) and emit JSON for the Code Trace viewer.

Usage:  python3 -I pytrace.py <source.py> <stdin.txt> [max_steps]
Same step format as trace.py (C++): each step = "the highlighted line just ran; memory afterwards".

Python's model, as drawn here:
- A frame holds NAMES. Every name is a reference (a pointer: 8 bytes on 64-bit, 4 in the browser's 32-bit WebAssembly) to an OBJECT on the heap.
- Small immutable objects (int, float, bool, None, str) are shown inline for readability; the Inspect
  panel explains that they are objects too. Containers and class instances are heap boxes with arrows.
- Addresses are real (id(obj)); sizes are real (sys.getsizeof).
- An object disappears when no reference is left (reference counting): drawn as FREED for one step.
"""
import html
import io
import json
import struct
import sys
import traceback
import types

FILE = "<main>"
MAX_ITEMS = 30
MAX_OBJECTS = 60
PTR = struct.calcsize("P")  # 8 on a normal 64-bit machine, 4 in the browser (32-bit WebAssembly)


def esc(t):
    return html.escape(str(t), quote=False)


class Stop(Exception):
    pass


class PyTracer:
    def __init__(self, code, stdin_text, max_steps):
        self.code = code
        self.stdin_text = stdin_text
        self.max_steps = max_steps
        self.steps = []
        self.out = io.StringIO()
        self.last_line = {}      # id(frame) -> last line that started in that frame
        self.prev = None
        self.truncated = False

    # ---------- memory snapshot ----------
    @staticmethod
    def inline(obj):
        return obj is None or isinstance(obj, (bool, int, float, complex, str, bytes, range))

    def ref(self, obj, heap):
        """How a slot (variable, list cell, attribute) shows obj: inline value or an arrow to a heap object."""
        if self.inline(obj):
            r = repr(obj)
            return {"v": r if len(r) <= 40 else r[:37] + "…"}
        if isinstance(obj, (types.FunctionType, types.BuiltinFunctionType, types.MethodType, types.ModuleType)):
            return {"v": f"<function {getattr(obj, '__name__', '')}>"}
        if isinstance(obj, type):
            return {"v": f"<class {obj.__name__}>"}
        hid = f"o{id(obj):x}"
        if hid not in heap and len(heap) < MAX_OBJECTS:
            self.build(obj, hid, heap)
        return {"ptr": hid, "pval": hex(id(obj))} if hid in heap else {"v": f"<{type(obj).__name__}>"}

    def build(self, obj, hid, heap):
        t = type(obj).__name__
        node = {"id": hid, "kind": "node", "order": len(heap), "addr": hex(id(obj)), "nbytes": sys.getsizeof(obj), "fields": [], "pytype": t}
        heap[hid] = node  # register first: cycles (a.next = a) must not recurse forever
        if isinstance(obj, (list, tuple)):
            node["title"] = f"{t} (heap object, len {len(obj)})"
            items = [(f"[{i}]", x) for i, x in enumerate(obj[:MAX_ITEMS])]
        elif isinstance(obj, dict):
            node["title"] = f"dict (heap object, {len(obj)} keys)"
            items = [(repr(k)[:24], v) for k, v in list(obj.items())[:MAX_ITEMS]]
        elif isinstance(obj, (set, frozenset)):
            node["title"] = f"{t} (heap object, {len(obj)} items)"
            items = [("·", x) for x in list(obj)[:MAX_ITEMS]]
        elif hasattr(obj, "__dict__"):
            node["title"] = f"{t} object (heap)"
            items = [(k, v) for k, v in vars(obj).items() if not k.startswith("__")][:MAX_ITEMS]
        else:
            node["title"] = f"{t} (heap object)"
            items = [("value", repr(obj)[:40])]
            node["fields"].append({"k": "value", "v": repr(obj)[:40]})
            return
        for k, x in items:
            fld = {"k": k, "b": 8, "id": f"{hid}.{k}"}
            fld.update(self.ref(x, heap))
            node["fields"].append(fld)

    def snapshot(self, frame, ret=None):
        frames = []
        f = frame
        while f is not None:
            if f.f_code.co_filename == FILE and self.is_frame_we_show(f.f_code):
                frames.append(f)
            f = f.f_back
        frames.reverse()
        heap = {}
        stack = []
        for i, f in enumerate(frames):
            co = f.f_code
            name = "main (module)" if co.co_name == "<module>" else co.co_name
            slf = f.f_locals.get("self")
            if slf is not None and co.co_name != "<module>":
                name = f"{type(slf).__name__}.{co.co_name}"
            fr = {"name": name, "vars": []}
            if f is not frame:
                fr["at"] = f.f_lineno
            params = set(co.co_varnames[:co.co_argcount + co.co_kwonlyargcount])
            for k, v in list(f.f_locals.items()):
                if k.startswith("__") or isinstance(v, types.ModuleType):
                    continue
                var = {"id": f"f{i}_{k}", "name": k, "type": type(v).__name__, "bytes": PTR,
                       "role": "param" if k in params else "local", "lang": "python"}
                var.update(self.ref(v, heap))
                fr["vars"].append(var)
            if f is frame and ret is not None:
                fr["ret"] = ret
            stack.append(fr)
        return {"stack": stack, "heap": sorted(heap.values(), key=lambda h: h["order"]), "out": self.out.getvalue()}

    # ---------- notes ----------
    def describe(self, prev, cur):
        if prev is None:
            return "The program starts. The module itself runs in a frame; its variables are the program's globals."
        msgs = []
        pf, cf = [f["name"] for f in prev["stack"]], [f["name"] for f in cur["stack"]]
        if len(cf) > len(pf):
            top = cur["stack"][-1]
            ps = [f"<code>{esc(v['name'])}</code>" for v in top["vars"] if v["role"] == "param"]
            msgs.append(f"Called <b>{esc(top['name'])}</b>: a new frame is pushed." + (f" Parameters {', '.join(ps)} are new names bound to the <b>same objects</b> the caller passed (Python passes references, never copies)." if ps else ""))
        elif len(cf) < len(pf):
            msgs.append(f"<b>{esc(pf[-1])}</b> returned. Its frame and all its names are gone; objects that nothing else refers to are freed.")
        by_obj = {}
        for i in range(min(len(pf), len(cf))):
            if pf[i] != cf[i]:
                break
            before = {v["name"]: v for v in prev["stack"][i]["vars"]}
            for v in cur["stack"][i]["vars"]:
                o = before.get(v["name"])
                if o is None:
                    v["hl"] = True
                    if v["type"] == "function":
                        msgs.append(f"<code>def</code> created a <b>function object</b> and bound the name <code>{esc(v['name'])}</code> to it. Its body hasn't run yet.")
                    elif v["type"] == "type":
                        msgs.append(f"<code>class</code> created the class <code>{esc(v['name'])}</code>.")
                    else:
                        msgs.append(f"<code>{esc(v['name'])}</code> is created" + (f" = {esc(v['v'])}" if "v" in v else f", referring to a <b>{esc(v['type'])}</b> object at …{v['pval'][-3:]}") + ".")
                elif o.get("v") != v.get("v") or o.get("ptr") != v.get("ptr"):
                    v["hl"] = True
                    if "v" in v and "v" in o:
                        msgs.append(f"<code>{esc(v['name'])}</code>: {esc(o['v'])} → {esc(v['v'])}. (The name now points to a different object; {esc(v['type'])} objects can't change.)")
                    elif "v" in v:
                        msgs.append(f"<code>{esc(v['name'])}</code> now refers to {esc(v['v'])}" + (": no object. The object it referred to lost one reference." if v["v"] == "None" else "."))
                    else:
                        msgs.append(f"<code>{esc(v['name'])}</code> now refers to a <b>different</b> {esc(v['type'])} object (…{v['pval'][-3:]}). Rebinding a name never changes the old object.")
        for fr in cur["stack"]:
            for v in fr["vars"]:
                if v.get("ptr"):
                    by_obj.setdefault(v["ptr"], []).append(v["name"])
        prev_names = {}
        for fr in prev["stack"]:
            for v in fr["vars"]:
                if v.get("ptr"):
                    prev_names.setdefault(v["ptr"], set()).add(v["name"])
        for oid, names in by_obj.items():
            if len(names) > 1 and set(names) - prev_names.get(oid, set()):
                msgs.append(f"<b>{', '.join(f'<code>{esc(n)}</code>' for n in names)}</b> all refer to the <b>same</b> object (…{oid[-3:]}). No copy was made: a change through one name is seen through all of them.")
        ph = {h["id"]: h for h in prev["heap"]}
        for h in cur["heap"]:
            o = ph.get(h["id"])
            if o is None:
                h["hl"] = True
            elif json.dumps(o["fields"], sort_keys=True) != json.dumps(h["fields"], sort_keys=True):
                for a, b in zip(o["fields"], h["fields"]):
                    if a != b:
                        b["hl"] = True
                if len(h["fields"]) > len(o["fields"]):
                    for b in h["fields"][len(o["fields"]):]:
                        b["hl"] = True
                msgs.append(f"The {esc(h.get('pytype', 'object'))} at …{h['addr'][-3:]} was <b>changed in place</b> (mutated): every name referring to it sees the change.")
        gone = [h for h in prev["heap"] if h["id"] not in {x["id"] for x in cur["heap"]} and not h.get("freed")]
        for h in gone:
            msgs.append(f"The {esc(h.get('pytype', 'object'))} at …{h['addr'][-3:]} has <b>no references left</b>, so Python freed it (reference count reached 0).")
        if len(cur["out"]) > len(prev["out"]):
            msgs.append(f"Printed: <code>{esc(cur['out'][len(prev['out']):].rstrip())}</code>")
        return " ".join(msgs) or "This line ran. Nothing visible in memory changed."

    def add(self, line, state, extra=None):
        if len(self.steps) >= self.max_steps:
            self.truncated = True
            raise Stop()
        clean = json.loads(json.dumps(state))
        note = extra or self.describe(self.prev, state)
        disp = json.loads(json.dumps(state))
        if self.prev is not None:  # objects freed in this step: show them once, faded
            live = {h["id"] for h in state["heap"]}
            for h in self.prev["heap"]:
                if h["id"] not in live and not h.get("freed"):
                    g = json.loads(json.dumps(h))
                    g["freed"] = True
                    g.pop("hl", None)
                    for fl in g["fields"]:
                        if "ptr" in fl:
                            fl["v"] = "…" + fl.pop("pval", "")[-3:]
                            fl.pop("ptr")
                    disp["heap"].append(g)
            for fr in self.prev["stack"][len(state["stack"]):] if len(self.prev["stack"]) > len(state["stack"]) else []:
                disp["stack"].append({"name": fr["name"], "ghost": True, "vars": [dict({k: v[k] for k in ("id", "name", "type", "bytes", "role", "lang", "v") if k in v},
                                      **({} if "v" in v else {"v": "→ …" + v.get("pval", "")[-3:]})) for v in fr["vars"]]})
        for fr in disp["stack"]:              # the viewer calls an inline value "val"
            for v in fr["vars"]:
                if "v" in v:
                    v["val"] = v.pop("v")
        self.steps.append({"line": line, "note": note, "idea": None, "state": disp})
        self.prev = clean

    # ---------- sys.settrace callback ----------
    @staticmethod
    def is_frame_we_show(code):
        return code.co_name == "<module>" or bool(code.co_flags & 0x2)   # CO_NEWLOCALS: a real function, not a class body

    def trace(self, frame, event, arg):
        if frame.f_code.co_filename != FILE or not self.is_frame_we_show(frame.f_code):
            return None
        fid = id(frame)
        if event == "call":
            if frame.f_code.co_name != "<module>":
                caller = frame.f_back
                self.add(caller.f_lineno if caller and caller.f_code.co_filename == FILE else frame.f_lineno, self.snapshot(frame))
            self.last_line[fid] = None
        elif event == "line":
            ran = self.last_line.get(fid)
            if ran is not None:
                self.add(ran, self.snapshot(frame))
            elif not self.steps:
                self.add(frame.f_lineno, self.snapshot(frame))
            self.last_line[fid] = frame.f_lineno
        elif event == "return":
            ran = self.last_line.get(fid) or frame.f_lineno
            r = repr(arg)
            st = self.snapshot(frame, ret=(r if len(r) <= 40 else r[:37] + "…") if frame.f_code.co_name != "<module>" else None)
            self.add(ran, st)
            self.last_line.pop(fid, None)
        return self.trace

    def run(self):
        try:
            compiled = compile(self.code, FILE, "exec")
        except SyntaxError as e:
            return {"ok": False, "stage": "compile", "error": f"main.py:{e.lineno}:{e.offset}: SyntaxError: {e.msg}\n    {(e.text or '').rstrip()}"}
        g = {"__name__": "__main__", "__builtins__": __builtins__}
        real_out, real_in = sys.stdout, sys.stdin
        sys.stdout, sys.stdin = self.out, io.StringIO(self.stdin_text)
        crash = None
        sys.settrace(self.trace)
        try:
            exec(compiled, g)
        except Stop:
            pass
        except BaseException as e:  # the user's program raised: report it as the last step
            tb = [fr for fr in traceback.extract_tb(e.__traceback__) if fr.filename == FILE]
            crash = (tb[-1].lineno if tb else 1, f"{type(e).__name__}: {e}")
        finally:
            sys.settrace(None)
            sys.stdout, sys.stdin = real_out, real_in
        last = self.steps[-1]["line"] if self.steps else 1
        if not self.truncated:
            if crash:
                line, msg = crash
                self.steps.append({"line": line, "note": f"<b style='color:var(--bad)'>The program crashed on line {line}:</b> <code>{esc(msg)}</code>. Python stopped here and unwound every frame.",
                                   "idea": None, "crash": True, "state": dict(self.prev or {"stack": [], "heap": []}, out=self.out.getvalue())})
            else:
                self.steps.append({"line": last, "note": "The program finished. Every frame is gone; Python frees each object as its last reference disappears.",
                                   "idea": None, "state": {"stack": [], "heap": [], "out": self.out.getvalue()}})
        return {"ok": True, "lang": "python", "steps": self.steps, "truncated": self.truncated}


def main():
    src, stdin_path = sys.argv[1], sys.argv[2]
    max_steps = int(sys.argv[3]) if len(sys.argv) > 3 else 400
    if len(sys.argv) > 4:  # Kaimara: the program's own folder, so its relative imports and files work under -I
        import os
        os.chdir(sys.argv[4])
        sys.path.insert(0, sys.argv[4])
    res = PyTracer(open(src).read(), open(stdin_path).read(), max_steps).run()
    sys.stdout.write(json.dumps(res))


if __name__ == "__main__":
    main()
