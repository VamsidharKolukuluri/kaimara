// Trace a Java program line by line with the Java Debug Interface (JDI) and print JSON for the Code Trace viewer.
// Usage: java -cp <this dir> JavaTracer <classDir> <MainClass> <stdin.txt> <maxSteps> <sourceFileName>
// Same step format as the C++ and Python tracers: each step = "the highlighted line just ran; memory afterwards".
//
// Java's model, as drawn here:
// - Primitives (int, double, boolean, char…) live directly in the frame.
// - Every object (arrays, Strings, ArrayList, your classes) lives on the heap; variables hold REFERENCES to them.
//   With compressed oops (the HotSpot default for heaps < 32 GB) a reference is 4 bytes.
// - An object nobody references any more is garbage: the GC frees it LATER, not immediately.
import com.sun.jdi.*;
import com.sun.jdi.connect.*;
import com.sun.jdi.event.*;
import com.sun.jdi.request.*;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;

public class JavaTracer {
    static final String[] EXCLUDE = {"java.*", "javax.*", "jdk.*", "sun.*", "com.sun.*"};
    static final int MAX_OBJECTS = 60, MAX_ITEMS = 30;

    final String mainClass, srcName;
    final int maxSteps;
    final List<Map<String, Object>> steps = new ArrayList<>();
    final StringBuilder out = new StringBuilder();
    InputStream procOut, procErr;
    Map<String, Object> prev = null;           // clean state of the previous step (no highlight flags)
    final Map<Integer, Integer> lastLine = new HashMap<>();
    int prevDepth = 0;
    boolean truncated = false;
    Map<String, Object> crash = null;

    JavaTracer(String mainClass, int maxSteps, String srcName) {
        this.mainClass = mainClass;
        this.maxSteps = maxSteps;
        this.srcName = srcName;
    }

    // ------------------------------------------------------------------ JSON helpers
    static Map<String, Object> obj(Object... kv) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i < kv.length; i += 2) m.put((String) kv[i], kv[i + 1]);
        return m;
    }

    static void json(Object o, StringBuilder sb) {
        if (o == null) sb.append("null");
        else if (o instanceof String s) {
            sb.append('"');
            for (char c : s.toCharArray()) {
                switch (c) {
                    case '"' -> sb.append("\\\"");
                    case '\\' -> sb.append("\\\\");
                    case '\n' -> sb.append("\\n");
                    case '\r' -> sb.append("\\r");
                    case '\t' -> sb.append("\\t");
                    default -> { if (c < 0x20) sb.append(String.format("\\u%04x", (int) c)); else sb.append(c); }
                }
            }
            sb.append('"');
        } else if (o instanceof Number || o instanceof Boolean) sb.append(o);
        else if (o instanceof Map<?, ?> m) {
            sb.append('{');
            boolean first = true;
            for (Map.Entry<?, ?> e : m.entrySet()) {
                if (!first) sb.append(',');
                first = false;
                json(String.valueOf(e.getKey()), sb);
                sb.append(':');
                json(e.getValue(), sb);
            }
            sb.append('}');
        } else if (o instanceof Collection<?> c) {
            sb.append('[');
            boolean first = true;
            for (Object x : c) {
                if (!first) sb.append(',');
                first = false;
                json(x, sb);
            }
            sb.append(']');
        } else json(o.toString(), sb);
    }

    static String toJson(Object o) {
        StringBuilder sb = new StringBuilder();
        json(o, sb);
        return sb.toString();
    }

    @SuppressWarnings("unchecked")
    static Map<String, Object> deepCopy(Map<String, Object> m) {
        Map<String, Object> r = new LinkedHashMap<>();
        for (Map.Entry<String, Object> e : m.entrySet()) r.put(e.getKey(), copyVal(e.getValue()));
        return r;
    }

    @SuppressWarnings("unchecked")
    static Object copyVal(Object v) {
        if (v instanceof Map<?, ?> m) return deepCopy((Map<String, Object>) m);
        if (v instanceof List<?> l) {
            List<Object> r = new ArrayList<>();
            for (Object x : l) r.add(copyVal(x));
            return r;
        }
        return v;
    }

    static String esc(String s) {
        return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;");
    }

    // ------------------------------------------------------------------ sizes
    static int sizeOf(String type) {
        return switch (type) {
            case "boolean", "byte" -> 1;
            case "char", "short" -> 2;
            case "int", "float" -> 4;
            case "long", "double" -> 8;
            default -> 4;  // a reference (compressed oop)
        };
    }

    static String simple(String type) {
        String t = type.replace("java.lang.", "").replace("java.util.", "");
        int d = t.lastIndexOf('$');
        return d >= 0 ? t.substring(d + 1) : t;
    }

    static boolean isUser(ReferenceType t) {
        String n = t.name();
        return !(n.startsWith("java.") || n.startsWith("javax.") || n.startsWith("jdk.") || n.startsWith("sun.") || n.startsWith("com.sun."));
    }

    // ------------------------------------------------------------------ memory snapshot
    Map<String, Map<String, Object>> heap;

    Map<String, Object> ref(Value v) {
        if (v == null) return obj("v", "null");
        if (v instanceof CharValue c) return obj("v", "'" + c.value() + "'");
        if (v instanceof PrimitiveValue p) return obj("v", p.toString());
        if (v instanceof StringReference s) {
            String t = s.value();
            return obj("v", "\"" + (t.length() > 40 ? t.substring(0, 37) + "…" : t) + "\"", "strObj", true);
        }
        ObjectReference o = (ObjectReference) v;
        String tn = o.referenceType().name();
        if (tn.startsWith("java.lang.") && List.of("Integer", "Long", "Double", "Float", "Short", "Byte", "Character", "Boolean").contains(tn.substring(10))) {
            Field f = o.referenceType().fieldByName("value");
            return obj("v", String.valueOf(o.getValue(f)), "boxed", tn.substring(10));
        }
        String hid = "j" + Long.toHexString(o.uniqueID());
        if (!heap.containsKey(hid) && heap.size() < MAX_OBJECTS) build(o, hid);
        if (heap.containsKey(hid)) return obj("ptr", hid, "pval", "#" + o.uniqueID());
        return obj("v", "<" + simple(tn) + ">");
    }

    void addField(Map<String, Object> node, String k, String type, Value v) {
        Map<String, Object> f = obj("k", k, "b", sizeOf(type), "id", node.get("id") + "." + k);
        f.putAll(ref(v));
        @SuppressWarnings("unchecked") List<Object> fl = (List<Object>) node.get("fields");
        fl.add(f);
    }

    void build(ObjectReference o, String hid) {
        String tn = o.referenceType().name();
        List<Object> fields = new ArrayList<>();
        Map<String, Object> node = obj("id", hid, "kind", "node", "order", heap.size(), "addr", "#" + o.uniqueID(), "fields", fields, "jtype", simple(tn));
        heap.put(hid, node);  // register first: cycles must not recurse forever
        if (o instanceof ArrayReference a) {
            String comp = ((ArrayType) a.referenceType()).componentTypeName();
            int n = a.length();
            node.put("title", simple(comp) + "[" + n + "] (array object)");
            node.put("nbytes", (16 + n * sizeOf(comp) + 7) / 8 * 8);
            for (int i = 0; i < Math.min(n, MAX_ITEMS); i++) addField(node, "[" + i + "]", comp, a.getValue(i));
            return;
        }
        ReferenceType rt = o.referenceType();
        if (tn.equals("java.util.ArrayList")) {
            ArrayReference data = (ArrayReference) o.getValue(rt.fieldByName("elementData"));
            int size = ((IntegerValue) o.getValue(rt.fieldByName("size"))).value();
            int cap = data == null ? 0 : data.length();
            node.put("title", "ArrayList (size " + size + ", capacity " + cap + ")");
            node.put("nbytes", 24 + (16 + cap * 4 + 7) / 8 * 8);
            node.put("collection", "list");
            for (int i = 0; i < Math.min(size, MAX_ITEMS); i++) addField(node, "[" + i + "]", "java.lang.Object", data.getValue(i));
            return;
        }
        if (tn.equals("java.util.HashMap") || tn.equals("java.util.LinkedHashMap") || tn.equals("java.util.HashSet")) {
            boolean set = tn.equals("java.util.HashSet");
            ObjectReference map = set ? (ObjectReference) o.getValue(rt.fieldByName("map")) : o;
            ReferenceType mt = map.referenceType();
            Field tableF = null;
            for (ReferenceType t = mt; t != null && tableF == null; t = (t instanceof ClassType ct) ? ct.superclass() : null) tableF = t.fieldByName("table");
            Field sizeF = null;
            for (ReferenceType t = mt; t != null && sizeF == null; t = (t instanceof ClassType ct) ? ct.superclass() : null) sizeF = t.fieldByName("size");
            ArrayReference table = tableF == null ? null : (ArrayReference) map.getValue(tableF);
            int size = sizeF == null ? 0 : ((IntegerValue) map.getValue(sizeF)).value();
            node.put("title", simple(tn) + " (" + size + (set ? " items" : " entries") + ", " + (table == null ? 0 : table.length()) + " buckets)");
            node.put("nbytes", 48 + (table == null ? 0 : 16 + table.length() * 4) + size * 32);
            node.put("collection", set ? "set" : "map");
            int count = 0;
            if (table != null) {
                for (int b = 0; b < table.length() && count < MAX_ITEMS; b++) {
                    ObjectReference e = (ObjectReference) table.getValue(b);
                    while (e != null && count < MAX_ITEMS) {
                        ReferenceType et = e.referenceType();
                        Value key = e.getValue(et.fieldByName("key"));
                        Value val = e.getValue(et.fieldByName("value"));
                        Map<String, Object> kr = ref(key);
                        String label = kr.containsKey("v") ? String.valueOf(kr.get("v")) : "obj";
                        if (set) addField(node, "·", "java.lang.Object", key);
                        else addField(node, label, "java.lang.Object", val);
                        count++;
                        e = (ObjectReference) e.getValue(et.fieldByName("next"));
                    }
                }
            }
            return;
        }
        if (!isUser(rt)) {  // library internals (Scanner buffers, streams…) are noise for a learner: one labelled box
            node.put("title", simple(tn) + " object (library internals hidden)");
            node.put("nbytes", 16);
            node.put("library", true);
            return;
        }
        // your own classes: every instance field
        int bytes = 12;
        node.put("title", simple(tn) + " object");
        int shown = 0;
        for (Field f : rt.allFields()) {
            if (f.isStatic() || f.isSynthetic()) continue;
            bytes += sizeOf(f.typeName());
            if (shown++ < 12) addField(node, f.name(), f.typeName(), o.getValue(f));
        }
        node.put("nbytes", (bytes + 7) / 8 * 8);
    }

    List<StackFrame> userFrames(ThreadReference th) throws IncompatibleThreadStateException {
        List<StackFrame> r = new ArrayList<>();
        for (StackFrame f : th.frames()) if (isUser(f.location().declaringType())) r.add(f);
        Collections.reverse(r);  // bottom (main) first
        return r;
    }

    Map<String, Object> snapshot(ThreadReference th, Value ret) throws Exception {
        heap = new LinkedHashMap<>();
        List<Object> stack = new ArrayList<>();
        List<StackFrame> frames = userFrames(th);
        for (int i = 0; i < frames.size(); i++) {
            StackFrame f = frames.get(i);
            Method m = f.location().method();
            String cls = simple(f.location().declaringType().name());
            String name = m.isConstructor() ? cls + " (constructor)" : cls + "." + m.name();
            List<Object> vars = new ArrayList<>();
            Map<String, Object> fr = obj("name", name, "vars", vars);
            if (i < frames.size() - 1) fr.put("at", f.location().lineNumber());
            ObjectReference self = f.thisObject();
            if (self != null) {
                Map<String, Object> v = obj("id", "f" + i + "_this", "name", "this", "type", simple(self.referenceType().name()), "bytes", 4, "role", "param", "lang", "java");
                v.putAll(ref(self));
                vars.add(v);
            }
            try {
                for (LocalVariable lv : f.visibleVariables()) {
                    Map<String, Object> v = obj("id", "f" + i + "_" + lv.name(), "name", lv.name(), "type", simple(lv.typeName()),
                            "bytes", sizeOf(lv.typeName()), "role", lv.isArgument() ? "param" : "local", "lang", "java");
                    v.putAll(ref(f.getValue(lv)));
                    vars.add(v);
                }
            } catch (AbsentInformationException e) { /* compiled without -g */ }
            if (i == frames.size() - 1 && ret != null && !(ret instanceof VoidValue)) {
                Map<String, Object> r = ref(ret);
                fr.put("ret", r.containsKey("v") ? r.get("v") : "a reference to an object");
            }
            stack.add(fr);
        }
        List<Object> hl = new ArrayList<>(heap.values());
        return obj("stack", stack, "heap", hl, "out", out.toString());
    }

    void drainOutput() throws IOException {
        while (procOut.available() > 0) {
            byte[] b = new byte[procOut.available()];
            int n = procOut.read(b);
            if (n > 0) out.append(new String(b, 0, n, StandardCharsets.UTF_8));
        }
        while (procErr.available() > 0) procErr.read(new byte[procErr.available()]);
    }

    // ------------------------------------------------------------------ notes
    @SuppressWarnings("unchecked")
    String describe(Map<String, Object> p, Map<String, Object> c) {
        if (p == null) return "The program starts in <b>main</b>, which gets its frame on the stack.";
        List<String> msgs = new ArrayList<>();
        List<Map<String, Object>> pf = (List<Map<String, Object>>) (List<?>) p.get("stack"), cf = (List<Map<String, Object>>) (List<?>) c.get("stack");
        if (cf.size() > pf.size()) {
            Map<String, Object> top = cf.get(cf.size() - 1);
            List<String> ps = new ArrayList<>();
            for (Map<String, Object> v : (List<Map<String, Object>>) top.get("vars")) {
                if (!"param".equals(v.get("role")) || "this".equals(v.get("name"))) continue;
                ps.add("<code>" + esc((String) v.get("name")) + "</code>" + (v.containsKey("ptr") ? " (a copy of the <b>reference</b>: same object)" : " (a <b>copy</b> of the value)"));
            }
            msgs.add("Called <b>" + esc((String) top.get("name")) + "</b>: a new frame is pushed." + (ps.isEmpty() ? "" : " Parameters: " + String.join(", ", ps) + ". Java always passes by value, but for objects the value is a reference."));
        } else if (cf.size() < pf.size()) {
            msgs.add("<b>" + esc((String) pf.get(pf.size() - 1).get("name")) + "</b> returned: its frame and local variables are gone.");
        }
        for (int i = 0; i < Math.min(pf.size(), cf.size()); i++) {
            if (!pf.get(i).get("name").equals(cf.get(i).get("name"))) break;
            Map<String, Map<String, Object>> before = new HashMap<>();
            for (Map<String, Object> v : (List<Map<String, Object>>) pf.get(i).get("vars")) before.put((String) v.get("name"), v);
            for (Map<String, Object> v : (List<Map<String, Object>>) cf.get(i).get("vars")) {
                Map<String, Object> o = before.get(v.get("name"));
                String nm = "<code>" + esc((String) v.get("name")) + "</code>";
                if (o == null) {
                    v.put("hl", true);
                    msgs.add(nm + " is created" + (v.containsKey("v") ? " = " + esc(String.valueOf(v.get("v"))) : ", referring to a <b>" + esc((String) v.get("type")) + "</b> object on the heap") + ".");
                } else if (!Objects.equals(o.get("v"), v.get("v")) || !Objects.equals(o.get("ptr"), v.get("ptr"))) {
                    v.put("hl", true);
                    if (v.containsKey("v") && o.containsKey("v")) msgs.add(nm + ": " + esc(String.valueOf(o.get("v"))) + " → " + esc(String.valueOf(v.get("v"))) + ".");
                    else if ("null".equals(v.get("v"))) msgs.add(nm + " is now <code>null</code>: it refers to no object.");
                    else msgs.add(nm + " now refers to a different object.");
                }
            }
        }
        Map<String, Set<String>> byObj = new LinkedHashMap<>(), prevByObj = new HashMap<>();
        for (Map<String, Object> f : cf) for (Map<String, Object> v : (List<Map<String, Object>>) f.get("vars"))
            if (v.containsKey("ptr")) byObj.computeIfAbsent((String) v.get("ptr"), k -> new LinkedHashSet<>()).add((String) v.get("name"));
        for (Map<String, Object> f : pf) for (Map<String, Object> v : (List<Map<String, Object>>) f.get("vars"))
            if (v.containsKey("ptr")) prevByObj.computeIfAbsent((String) v.get("ptr"), k -> new HashSet<>()).add((String) v.get("name"));
        for (Map.Entry<String, Set<String>> e : byObj.entrySet()) {
            Set<String> names = e.getValue(), was = prevByObj.getOrDefault(e.getKey(), Set.of());
            if (names.size() > 1 && !was.containsAll(names)) {
                List<String> codes = new ArrayList<>();
                for (String n : names) codes.add("<code>" + esc(n) + "</code>");
                msgs.add(String.join(", ", codes) + " refer to the <b>same</b> object. No copy was made: a change through one is seen through the others.");
            }
        }
        Map<String, Map<String, Object>> ph = new HashMap<>();
        for (Map<String, Object> h : (List<Map<String, Object>>) (List<?>) p.get("heap")) ph.put((String) h.get("id"), h);
        Set<String> live = new HashSet<>();
        for (Map<String, Object> h : (List<Map<String, Object>>) (List<?>) c.get("heap")) {
            live.add((String) h.get("id"));
            Map<String, Object> o = ph.get(h.get("id"));
            if (o == null) { h.put("hl", true); continue; }
            if (!toJson(o.get("fields")).equals(toJson(h.get("fields")))) {
                List<Map<String, Object>> of = (List<Map<String, Object>>) o.get("fields"), nf = (List<Map<String, Object>>) h.get("fields");
                for (int k = 0; k < nf.size(); k++) if (k >= of.size() || !toJson(of.get(k)).equals(toJson(nf.get(k)))) nf.get(k).put("hl", true);
                msgs.add("The " + esc((String) h.get("jtype")) + " object was <b>changed</b>: every reference to it sees the change.");
            }
        }
        for (String id : ph.keySet()) if (!live.contains(id))
            msgs.add("A " + esc((String) ph.get(id).get("jtype")) + " object is now <b>unreachable</b> (no references left). Java doesn't free it now: the <b>garbage collector</b> reclaims it later.");
        String po = (String) p.get("out"), co = (String) c.get("out");
        if (co.length() > po.length()) msgs.add("Printed: <code>" + esc(co.substring(po.length()).strip()) + "</code>");
        return msgs.isEmpty() ? "This line ran. Nothing visible in memory changed." : String.join(" ", msgs);
    }

    @SuppressWarnings("unchecked")
    void add(int line, Map<String, Object> state, String extra) {
        if (steps.size() >= maxSteps) { truncated = true; return; }
        Map<String, Object> clean = deepCopy(state);
        String note = extra != null ? extra : describe(prev, state);
        Map<String, Object> disp = deepCopy(state);
        if (prev != null) {
            Set<String> live = new HashSet<>();
            for (Map<String, Object> h : (List<Map<String, Object>>) (List<?>) state.get("heap")) live.add((String) h.get("id"));
            for (Map<String, Object> h : (List<Map<String, Object>>) (List<?>) prev.get("heap")) {
                if (live.contains(h.get("id")) || Boolean.TRUE.equals(h.get("freed"))) continue;
                Map<String, Object> g = deepCopy(h);
                g.put("unreachable", true);
                g.put("title", g.get("title") + " · unreachable (GC will free it)");
                for (Map<String, Object> fl : (List<Map<String, Object>>) g.get("fields")) {
                    if (fl.containsKey("ptr")) { fl.put("v", "→ obj"); fl.remove("ptr"); }
                }
                ((List<Object>) disp.get("heap")).add(g);
            }
            List<Object> ps = (List<Object>) prev.get("stack"), cs = (List<Object>) state.get("stack");
            for (int i = cs.size(); i < ps.size(); i++) {
                Map<String, Object> g = deepCopy((Map<String, Object>) ps.get(i));
                g.put("ghost", true);
                g.remove("ret");
                ((List<Object>) disp.get("stack")).add(g);
            }
        }
        for (Object fo : (List<Object>) disp.get("stack"))
            for (Map<String, Object> v : (List<Map<String, Object>>) ((Map<String, Object>) fo).get("vars"))
                if (v.containsKey("v")) v.put("val", v.remove("v"));
        steps.add(obj("line", line, "note", note, "idea", null, "state", disp));
        prev = clean;
    }

    // ------------------------------------------------------------------ main loop
    Map<String, Object> run(String classDir, String stdinText) throws Exception {
        VirtualMachineManager vmm = Bootstrap.virtualMachineManager();
        LaunchingConnector conn = vmm.defaultConnector();
        Map<String, Connector.Argument> args = conn.defaultArguments();
        args.get("main").setValue(mainClass);
        args.get("options").setValue("-cp \"" + classDir + "\" -Xint -XX:+UseSerialGC");  // quoted: the folder may have spaces
        VirtualMachine vm = conn.launch(args);
        Process proc = vm.process();
        procOut = proc.getInputStream();
        procErr = proc.getErrorStream();
        try (OutputStream in = proc.getOutputStream()) { in.write(stdinText.getBytes(StandardCharsets.UTF_8)); }
        EventRequestManager erm = vm.eventRequestManager();
        ClassPrepareRequest cpr = erm.createClassPrepareRequest();
        cpr.addClassFilter(mainClass);
        cpr.enable();
        ExceptionRequest exr = erm.createExceptionRequest(null, false, true);  // uncaught only
        exr.enable();
        MethodExitRequest mex = erm.createMethodExitRequest();
        for (String x : EXCLUDE) mex.addClassExclusionFilter(x);
        mex.setSuspendPolicy(EventRequest.SUSPEND_EVENT_THREAD);
        StepRequest step = null;
        boolean done = false;
        EventQueue q = vm.eventQueue();
        while (!done) {
            EventSet es = q.remove();
            for (Event ev : es) {
                if (ev instanceof ClassPrepareEvent cp) {
                    for (Method m : cp.referenceType().methodsByName("main")) {
                        if (!m.isStatic()) continue;
                        BreakpointRequest bp = erm.createBreakpointRequest(m.location());
                        bp.enable();
                    }
                } else if (ev instanceof BreakpointEvent be) {
                    erm.deleteEventRequest(be.request());
                    ThreadReference th = be.thread();
                    drainOutput();
                    add(be.location().lineNumber(), snapshot(th, null), null);
                    prevDepth = userFrames(th).size();
                    lastLine.put(prevDepth, be.location().lineNumber());
                    step = erm.createStepRequest(th, StepRequest.STEP_LINE, StepRequest.STEP_INTO);
                    for (String x : EXCLUDE) step.addClassExclusionFilter(x);
                    step.enable();
                    mex.enable();
                } else if (ev instanceof StepEvent se) {
                    ThreadReference th = se.thread();
                    drainOutput();
                    int d = userFrames(th).size(), L = se.location().lineNumber();
                    if (d > prevDepth) {
                        List<StackFrame> fr = userFrames(th);
                        int callLine = fr.size() >= 2 ? fr.get(fr.size() - 2).location().lineNumber() : L;
                        add(callLine, snapshot(th, null), null);
                    } else {
                        Integer ran = lastLine.get(d);
                        if (ran != null) add(ran, snapshot(th, null), null);
                    }
                    lastLine.put(d, L);
                    prevDepth = d;
                } else if (ev instanceof MethodExitEvent mx) {
                    ThreadReference th = mx.thread();
                    if (!isUser(mx.location().declaringType())) continue;
                    drainOutput();
                    int d = userFrames(th).size();
                    Integer ran = lastLine.get(d);
                    Value rv = vm.canGetMethodReturnValues() ? mx.returnValue() : null;
                    add(ran != null ? ran : mx.location().lineNumber(), snapshot(th, rv), null);
                    lastLine.remove(d);
                    prevDepth = d;  // the frame is about to be popped; the next step event will be in the caller
                } else if (ev instanceof ExceptionEvent xe) {
                    ThreadReference th = xe.thread();
                    drainOutput();
                    ObjectReference ex = xe.exception();
                    String type = simple(ex.referenceType().name());
                    String msg = null;
                    for (ReferenceType t = ex.referenceType(); t != null && msg == null; t = (t instanceof ClassType ct) ? ct.superclass() : null) {
                        Field f = t.fieldByName("detailMessage");
                        if (f != null) { Value v = ex.getValue(f); msg = v instanceof StringReference s ? s.value() : ""; }
                    }
                    List<StackFrame> fr = userFrames(th);
                    int line = fr.isEmpty() ? xe.location().lineNumber() : fr.get(fr.size() - 1).location().lineNumber();
                    String hint = switch (type) {
                        case "NullPointerException" -> " You used a reference that is <code>null</code> (it points to no object): call a method or read a field only on a real object.";
                        case "ArrayIndexOutOfBoundsException", "IndexOutOfBoundsException", "StringIndexOutOfBoundsException" -> " An index was outside 0 … length−1. Unlike C++, Java checks every index and stops instead of reading random memory.";
                        case "ArithmeticException" -> " For example, an integer division by zero.";
                        case "StackOverflowError" -> " Too many nested calls: recursion that never reaches its base case.";
                        case "OutOfMemoryError" -> " The heap is full: objects are still referenced, so the GC can't free them.";
                        default -> "";
                    };
                    Map<String, Object> st = snapshot(th, null);
                    add(line, st, "<b style='color:var(--bad)'>💥 Uncaught " + esc(type) + " on line " + line + ".</b> <code>" + esc(type + (msg == null || msg.isEmpty() ? "" : ": " + msg)) + "</code>." + hint);
                    if (!steps.isEmpty()) steps.get(steps.size() - 1).put("crash", true);
                    crash = obj("type", type);
                } else if (ev instanceof VMDeathEvent || ev instanceof VMDisconnectEvent) {
                    done = true;
                }
                if (truncated) { done = true; break; }
            }
            if (truncated) {
                try { vm.exit(0); } catch (Exception ignore) { }
                break;
            }
            if (!done) es.resume();
        }
        try { Thread.sleep(50); drainOutput(); } catch (Exception ignore) { }
        if (!truncated && crash == null) {
            int last = steps.isEmpty() ? 1 : (Integer) steps.get(steps.size() - 1).get("line");
            add(last, obj("stack", new ArrayList<>(), "heap", new ArrayList<>(), "out", out.toString()),
                    "main finished. Every frame is gone. Objects left on the heap are unreachable now; the garbage collector (or the JVM exiting) reclaims them: Java has no <code>delete</code>.");
        }
        return obj("ok", true, "lang", "java", "steps", steps, "truncated", truncated);
    }

    public static void main(String[] a) throws Exception {
        String classDir = a[0], mainClass = a[1], stdin = Files.readString(Path.of(a[2]));
        int max = Integer.parseInt(a[3]);
        JavaTracer t = new JavaTracer(mainClass, max, a.length > 4 ? a[4] : "Main.java");
        Map<String, Object> res;
        try {
            res = t.run(classDir, stdin);
        } catch (Exception e) {
            res = obj("ok", false, "stage", "tracer", "error", e.toString());
        }
        PrintStream ps = new PrintStream(new FileOutputStream(FileDescriptor.out), true, StandardCharsets.UTF_8);
        ps.print(toJson(res));
        ps.flush();
    }
}
