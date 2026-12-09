"""Compile and trace a single-file Java program.  Usage: python3 jtrace.py <Main.java> <stdin.txt> [max_steps]

Finds the class with `public static void main`, compiles with javac -g (debug info = local variable names),
then runs JavaTracer (JDI) on it. Prints the same JSON as the other tracers.
"""
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
JDK = os.environ.get("CODETRACE_JDK", "/opt/homebrew/opt/openjdk/bin")
EXE = ".exe" if os.name == "nt" else ""  # Kaimara on Windows
JAVAC, JAVA = os.path.join(JDK, "javac" + EXE), os.path.join(JDK, "java" + EXE)
TRACER_SRC = os.path.join(HERE, "java", "JavaTracer.java")
TRACER_BIN = os.environ.get("KAIMARA_TRACE_BUILD") or os.path.join(HERE, "java", "build")  # Kaimara: the app bundle is read-only


def fail(stage, msg):
    print(json.dumps({"ok": False, "stage": stage, "error": msg}))
    sys.exit(0)


def main():
    src, stdin_path = sys.argv[1], sys.argv[2]
    max_steps = sys.argv[3] if len(sys.argv) > 3 else "400"
    if not os.path.exists(JAVAC):
        how = "brew install openjdk" if sys.platform == "darwin" else "winget install EclipseAdoptium.Temurin.21.JDK" if os.name == "nt" else "sudo apt install default-jdk"
        fail("setup", f"No JDK found at {JDK}. Install one with: {how}")
    code = open(src, encoding="utf-8").read()
    m = re.search(r"public\s+(?:final\s+)?class\s+(\w+)", code)
    cls = m.group(1) if m else None
    # the class with main: the public class by Java convention, else the first top-level class
    first = re.search(r"^\s*(?:final\s+)?class\s+(\w+)", code, re.M)
    main_cls = cls or (first.group(1) if first else "Main")
    work = os.path.dirname(os.path.abspath(src))
    jfile = os.path.join(work, f"{cls or main_cls}.java")
    with open(jfile, "w", encoding="utf-8") as f:
        f.write(code)
    classes = os.path.join(work, "classes")
    os.makedirs(classes, exist_ok=True)
    cc = subprocess.run([JAVAC, "-g", "-encoding", "UTF-8", "-d", classes, jfile], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    if cc.returncode:
        fail("compile", cc.stderr.replace(work + os.sep, ""))
    # build the tracer once (and again whenever its source changes)
    stamp = os.path.join(TRACER_BIN, "JavaTracer.class")
    if not os.path.exists(stamp) or os.path.getmtime(stamp) < os.path.getmtime(TRACER_SRC):
        os.makedirs(TRACER_BIN, exist_ok=True)
        tb = subprocess.run([JAVAC, "-d", TRACER_BIN, TRACER_SRC], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        if tb.returncode:
            fail("tracer", "Couldn't build JavaTracer:\n" + tb.stderr)
    # UTF-8 both ways whatever the system's own encoding is (Windows defaults to a legacy code page).
    run = subprocess.run([JAVA, "-Dfile.encoding=UTF-8", "-Dstdout.encoding=UTF-8", "-cp", TRACER_BIN, "JavaTracer", classes, main_cls,
                          stdin_path, max_steps, os.path.basename(jfile)],
                         capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=120, stdin=subprocess.DEVNULL)
    if not run.stdout.strip():
        fail("tracer", run.stderr[-2000:] or "tracer produced no output")
    sys.stdout.write(run.stdout)


if __name__ == "__main__":
    main()
