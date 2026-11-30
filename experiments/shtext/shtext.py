#!/usr/bin/env python3
"""Rewrites GCC x86-64 assembly so processes in one address space can share
one copy of a program's code and read-only data, each with its own data.
(Step 1b of docs/junction-perf-plan.md; used with shtext_rt.c.)

    shtext.py rewrite OUTDIR A.s B.s ...   all of the program's .s files
    shtext.py check A.o B.o ...            verify the assembled result
    shtext.py module SERVER IN.s OUT.s     a loadable module's .s (-fPIC)
    shtext.py checkmod SERVER M.so ...     verify linked modules
    shtext.py checklib SERVER FILE ...     verify the libraries FILEs load

Compile with CFLAGS from build.sh: -fPIE -mno-direct-extern-access
-ftls-model=local-exec -fno-common.

Code and read-only data keep PC-relative references to each other: they are
shared as one block. Everything else the code refers to is per-process, and is
reached through %fs (thread-local storage):

  * Writable data, and constants that contain pointers (.data.rel.ro), move
    to .tdata/.tbss.        foo(%rip)      -> %fs:foo@tpoff
                            lea foo(%rip)  -> mov %fs:0 + lea foo@tpoff(reg)
  * Pointers inside that data can't be link-time constants in a TLS image.
    They are zeroed and listed in section "shfix" for shtext_rt.c to fill in
    at startup.
  * External (libc) functions and variables: no GOT or PLT. Each has a TLS
    slot holding its address in this process, also filled in from "shfix".
                            call foo@PLT   -> call *%fs:__shslot_foo@tpoff

Modules (dlopen'ed libraries) aren't shared, but use the program's globals by
name, and those are now thread-local. Ordinary references would silently
resolve to a TLS offset instead of an address. References to the program's
functions and constants would reach its private copy, not the shared one.
"module" gives each object a private pointer to each such symbol, set by a
constructor (which passes non-TLS addresses through shtext_translate() in
shtext_rt.c, so that they point into the shared copy):
    foo@GOTPCREL(%rip) -> __shptr_foo(%rip)
    call foo@PLT       -> call *__shptr_foo(%rip)

Limits: globals become per-thread (only right for single-threaded programs,
and only the main thread's copy is fixed up); C only; no constructors, no
-g. Anything the rewriter doesn't understand is an error.
"""
import os
import re
import subprocess
import sys

SYM = r"[A-Za-z_.$][\w.$]*"
RIP = re.compile(rf"(?:(\d+)\+)?({SYM})((?:[+-]\d+)*)(?:@(\w+))?((?:[+-]\d+)*)\(%rip\)")
LABEL = re.compile(rf"^({SYM}):\s*(.*)$")
BRANCH = re.compile(rf"^(\s*)(call|callq|jmp|j[a-z]+)\s+({SYM})(@PLT)?\s*$")
TEXT, RO, TLS, OTHER = "text", "ro", "tls", "other"
CODE_SECTION = '\t.section\tshtext_code,"ax",@progbits'
FIX_ABS_SHARED, FIX_TLS, FIX_EXTERN = 2, 1, 3


class RewriteError(Exception):
    pass


def section_of(line):
    """(kind, replacement line) if the line switches section, else None."""
    f = line.split(None, 1)
    if not f or f[0] not in (".text", ".data", ".bss", ".section"):
        return None
    name = f[0] if f[0] != ".section" else f[1].split(",")[0].strip().strip('"')
    if name == ".text" or name.startswith(".text."):
        return TEXT, CODE_SECTION
    if name == ".rodata" or name.startswith(".rodata."):
        return RO, line
    if name == ".data" or name.startswith(".data."):
        return TLS, '\t.section\t.tdata,"awT",@progbits'
    if name == ".bss" or name.startswith(".bss."):
        return TLS, '\t.section\t.tbss,"awT",@nobits'
    if name.startswith((".tdata", ".tbss")):
        return TLS, line
    if name.startswith((".note", ".comment", ".eh_frame")):
        return OTHER, line
    raise RewriteError(f"unsupported section {name}")


class File:
    def __init__(self, path):
        self.path = path
        text = open(path).read()
        if re.search(r"^\t\.globl\tmain$", text, re.M):  # shtext_rt.c has main()
            text = "\n".join(
                l if re.match(r'^\s*\.(string|ascii|file|ident)', l)
                else re.sub(r"(?<![\w.$@])main(?![\w.$])", "app_main", l)
                for l in text.split("\n"))
        self.lines = text.split("\n")
        self.defs = {}
        self.globals = set()
        self.weak = set()
        self.native_tls = set()
        self.scan()

    def scan(self):
        kind, native = TEXT, False
        local = set()
        aliases = []
        for n, line in enumerate(self.lines, 1):
            s = line.strip()
            try:
                sec = section_of(s)
            except RewriteError as e:
                raise RewriteError(f"{self.path}:{n}: {e}")
            if sec:
                kind = sec[0]
                native = ".tdata" in s or ".tbss" in s
                continue
            m = LABEL.match(s)
            if m:
                self.defs[m.group(1)] = kind
                if native:
                    self.native_tls.add(m.group(1))
                continue
            f = s.replace(",", " ").split()
            if not f:
                continue
            if f[0] in (".globl", ".global"):
                self.globals.add(f[1])
            elif f[0] == ".weak":
                self.weak.add(f[1])
                self.globals.add(f[1])
            elif f[0] == ".local":
                local.add(f[1])
            elif f[0] in (".comm", ".lcomm"):
                if f[0] == ".comm" and f[1] not in local:
                    raise RewriteError(f"{self.path}:{n}: common symbol (use -fno-common)")
                self.defs[f[1]] = TLS
            elif f[0] == ".set":
                # .set a, b  or  .set .LC1, .LC0+4
                aliases.append((n, f[1], re.split(r"[+-]", "".join(f[2:]))[0]))
            elif f[0] in (".pushsection", ".popsection", ".previous", ".subsection"):
                raise RewriteError(f"{self.path}:{n}: unsupported {f[0]}")
        for n, a, b in aliases:
            if b not in self.defs:
                raise RewriteError(f"{self.path}:{n}: alias of unknown symbol {b}")
            self.defs[a] = self.defs[b]


class Rewriter:
    def __init__(self, files):
        self.files = files
        self.gdefs = {}
        self.weak = set()
        self.slots = {}  # symbol -> kind (None: external)
        self.nfix = 0
        self.nstub = 0
        self.errors = []
        for f in files:
            for s in f.globals:
                if s in f.defs:
                    self.gdefs[s] = f.defs[s]
            self.weak |= f.weak

    def kind(self, f, sym):
        """text/ro/tls for the program's own symbols, None for external."""
        k = f.defs.get(sym) or self.gdefs.get(sym)
        if k is None and sym.startswith(".L"):
            raise RewriteError(f"undefined local label {sym}")
        if k == OTHER:
            raise RewriteError(f"reference to {sym} in an unshared section")
        return k

    @staticmethod
    def name(sym, kind):
        # .L labels don't reach the symbol table, and TLS relocations need a
        # real TLS symbol.
        return "shl_" + sym[1:].replace(".", "_") if kind == TLS and sym.startswith(".L") else sym

    def slot(self, f, sym):
        k = self.kind(f, sym)
        if k is not None and sym not in self.gdefs:
            raise RewriteError(f"slot for file-local symbol {sym}")
        self.slots[sym] = k
        return f"%fs:__shslot_{sym}@tpoff"

    @staticmethod
    def fixup(loc, kind, sym, add):
        """shfix entry: { int32 kind, int32 loc_tpoff, int64 value }."""
        out = ['\t.pushsection\tshfix,"aw",@progbits', "\t.balign\t8"]
        if kind == TLS:
            out += [f"\t.long\t{FIX_TLS}", f"\t.long\t{loc}@tpoff",
                    f"\t.long\t{sym}@tpoff{add}", "\t.long\t0"]
        else:
            k = FIX_EXTERN if kind is None else FIX_ABS_SHARED
            out += [f"\t.long\t{k}", f"\t.long\t{loc}@tpoff", f"\t.quad\t{sym}{add}"]
        return out + ["\t.popsection"]

    def instruction(self, f, line):
        code = line.split("#")[0].rstrip()
        m = BRANCH.match(code)
        if m:
            ind, op, sym, _ = m.groups()
            k = self.kind(f, sym)
            if k == TEXT:
                return [f"{ind}{op}\t{sym}"]
            if k is not None:
                raise RewriteError(f"branch to data symbol {sym}")
            if op not in ("call", "callq", "jmp"):
                # Invert the condition and jump over an indirect jump.
                inv = invert(op)
                skip = f".Lshskip_{self.nstub}"
                self.nstub += 1
                return [f"{ind}{inv}\t{skip}", f"{ind}jmp\t*{self.slot(f, sym)}", f"{skip}:"]
            return [f"{ind}{op}\t*{self.slot(f, sym)}"]
        if re.search(r"@(gottpoff|tlsgd|tlsld|dtpoff|GOTOFF|GOT\b|PLT)", code, re.I):
            raise RewriteError("unsupported relocation")
        if code.count("(%rip)") == 0:
            return [line]
        ms = list(RIP.finditer(code))
        if len(ms) != 1 or code.count("(%rip)") != 1:
            raise RewriteError("can't parse the PC-relative operand")
        m = ms[0]
        pre, sym, off1, rel, off2 = m.groups()
        add = (f"+{pre}" if pre else "") + off1 + off2
        k = self.kind(f, sym)
        body = re.match(r"^\s*(\w+)\s+(.*)$", code)
        op = body.group(1)
        # "OP operand, %reg" with nothing else on the line
        reg = re.match(r"^,\s*(%r\w+)$", code[m.end():])
        simple = reg and code[:m.start()].split() == [op]
        if rel == "GOTPCREL":
            if add:
                raise RewriteError("GOT reference with an offset")
            if op in ("mov", "movq") and simple and k is not None:
                if k == TLS:
                    return self.tls_address(sym, "", reg.group(1))
                return [f"\tleaq\t{sym}(%rip), {reg.group(1)}"]
            return [code[:m.start()] + self.slot(f, sym) + code[m.end():]]
        if rel:
            raise RewriteError(f"unsupported relocation @{rel}")
        if k in (TEXT, RO):
            return [line]
        if k is None:
            raise RewriteError(f"direct reference to external {sym} "
                               "(use -mno-direct-extern-access)")
        if op.startswith("lea"):
            if not simple or op not in ("lea", "leaq"):
                raise RewriteError("unsupported lea form")
            return self.tls_address(sym, add, reg.group(1))
        if ";" in code and re.search(r"\blea", code):
            raise RewriteError("lea in a multi-statement line")
        return [f"{code[:m.start()]}%fs:{self.name(sym, k)}@tpoff{add}{code[m.end():]}"]

    def tls_address(self, sym, add, reg):
        # mov and lea leave the flags alone, as the original lea/mov did.
        return [f"\tmovq\t%fs:0, {reg}",
                f"\tleaq\t{self.name(sym, TLS)}@tpoff{add}({reg}), {reg}"]

    def data(self, f, line):
        """A data directive in a TLS section."""
        m = re.match(r"^\s*\.(quad|long|value|byte|8byte|4byte)\s+(.*)$", line)
        if not m:
            return [line]
        out = []
        for v in (x.strip() for x in m.group(2).split(",")):
            if re.match(r"^[-+]?\w+$", v) and re.match(r"^[-+]?\d", v):
                out.append(f"\t.{m.group(1)}\t{v}")
                continue
            e = re.match(rf"^({SYM})((?:[+-]\d+)*)$", v)
            if not e or m.group(1) not in ("quad", "8byte"):
                raise RewriteError(f"unsupported initialiser {v}")
            sym, add = e.groups()
            k = self.kind(f, sym)
            loc = f"shfix_loc_{self.nfix}"
            self.nfix += 1
            out += [f"{loc}:", "\t.quad\t0"]
            out += self.fixup(loc, k, self.name(sym, k), add)
        return out

    def rewrite(self, f):
        out = [CODE_SECTION]
        kind = TEXT
        local_comm = set()
        for n, line in enumerate(f.lines, 1):
            s = line.strip()
            try:
                sec = section_of(s)
                if sec:
                    kind = sec[0]
                    out.append(sec[1])
                    continue
                if kind == OTHER:  # notes: no code or data to rewrite
                    out.append(line)
                    continue
                m = LABEL.match(s)
                if m:
                    out.append(f"{self.name(m.group(1), kind)}:")
                    if m.group(2):
                        raise RewriteError("statement after a label")
                    continue
                if s.startswith(".comm") or s.startswith(".lcomm"):
                    a = s.replace(",", " ").split()
                    align = a[3] if len(a) > 3 else "16"
                    out += ['\t.pushsection\t.tbss,"awT",@nobits',
                            f"\t.balign\t{align}", f"\t.type\t{a[1]}, @tls_object",
                            f"\t.size\t{a[1]}, {a[2]}",
                            f"{a[1]}:", f"\t.zero\t{a[2]}", "\t.popsection"]
                    continue
                if s.startswith(".type"):
                    a = s.replace(",", " ").split()
                    if f.defs.get(a[1]) == TLS:
                        line = f"\t.type\t{self.name(a[1], TLS)}, @tls_object"
                    out.append(line)
                    continue
                if s.startswith(".set"):
                    a, b = (x.strip() for x in s[4:].split(",", 1))
                    e = re.match(rf"^({SYM})((?:[+-]\d+)*)$", b)
                    if not e:
                        raise RewriteError("unsupported .set")
                    k = f.defs[a]
                    out.append(f"\t.set\t{self.name(a, k)},{self.name(e.group(1), k)}{e.group(2)}")
                    continue
                if s.startswith("."):
                    if kind == TLS:
                        out += self.data(f, line)
                    elif kind == RO and re.match(r"^\.(quad|8byte)\s+[A-Za-z_.]", s):
                        raise RewriteError("absolute pointer in read-only data")
                    else:
                        out.append(line)
                    continue
                if not s or s.startswith("#"):
                    out.append(line)
                    continue
                if kind != TEXT:
                    raise RewriteError("instruction outside a text section")
                out += self.instruction(f, line)
            except RewriteError as e:
                self.errors.append((str(e), f"{f.path}:{n}: {line.strip()}"))
        return out

    def slots_file(self):
        out = []
        for sym, k in sorted(self.slots.items()):
            s = f"__shslot_{sym}"
            if sym in self.weak and k is None:
                out.append(f"\t.weak\t{sym}")
            out += ['\t.section\t.tbss,"awT",@nobits', "\t.balign\t8",
                    f"\t.globl\t{s}", f"\t.hidden\t{s}",
                    f"\t.type\t{s}, @tls_object", f"\t.size\t{s}, 8",
                    f"{s}:", "\t.zero\t8"]
            out += self.fixup(s, k, sym, "")
        return out + ['\t.section\t.note.GNU-stack,"",@progbits']


def rewrite(outdir, paths):
    names = [os.path.basename(p) for p in paths]
    if len(set(names)) != len(names) or "shtext_slots.s" in names:
        raise RewriteError("input files need distinct basenames")
    rw = Rewriter([File(p) for p in paths])
    results = [(n, rw.rewrite(f)) for n, f in zip(names, rw.files)]
    if rw.errors:
        groups = {}
        for e, where in rw.errors:
            groups.setdefault(e, []).append(where)
        for e, wheres in sorted(groups.items(), key=lambda g: -len(g[1])):
            print(f"{len(wheres)}x {e}", file=sys.stderr)
            for w in wheres[:4]:
                print(f"    {w}", file=sys.stderr)
        raise RewriteError(f"{len(rw.errors)} problems")
    results.append(("shtext_slots.s", rw.slots_file()))
    os.makedirs(outdir, exist_ok=True)
    for name, lines in results:
        with open(os.path.join(outdir, name), "w") as o:
            o.write("\n".join(lines) + "\n")
    ext = sum(k is None for k in rw.slots.values())
    print(f"{len(paths)} files, {rw.nfix} pointer fixups, {len(rw.slots)} slots ({ext} external)")


def run(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout


def check(objs):
    """Independent check on the object files, from their relocations."""
    shared, tls, bad = set(), set(), []
    for o in objs:  # program-wide definitions
        for l in run("nm", "-f", "posix", "-g", "--defined-only", o).splitlines():
            name, typ = l.split()[:2]
            (tls if typ in "DB" else shared).add(name)
    counts = {}
    for o in objs:
        secs = {}
        for l in run("readelf", "-SW", o).splitlines():
            m = re.match(r"\s*\[\s*(\d+)\]\s+(\S+)\s+(\S+)\s+\S+\s+\S+\s+(\S+)\s+\S+\s+([A-Za-z]*)\s", l)
            if not m:
                continue
            idx, name, _, size, flags = m.groups()
            secs[int(idx)] = (name, flags)
            if "W" in flags and "A" in flags and int(size, 16) and "T" not in flags \
                    and name != "shfix":
                bad.append(f"{o}: writable unshared section {name} ({size})")
            if "X" in flags and int(size, 16) and name != "shtext_code":
                bad.append(f"{o}: code outside shtext_code in {name}")
        syms = {}  # file-local symbol -> section index, and undefined symbols
        for l in run("readelf", "-sW", o).splitlines():
            p = l.split()
            if len(p) >= 8 and p[0].rstrip(":").isdigit():
                syms[p[7]] = p[6]
        target = None
        for l in run("readelf", "-rW", o).splitlines():
            m = re.match(r"Relocation section '\.rela(\S+)'", l)
            if m:
                target = m.group(1)
                continue
            p = l.split()
            if len(p) < 5 or not p[2].startswith("R_X86_64_"):
                continue
            rtype, sym = p[2], p[4]
            if not (target == "shtext_code" or target.startswith(".rodata")):
                continue
            counts[rtype] = counts.get(rtype, 0) + 1
            if rtype in ("R_X86_64_PC32", "R_X86_64_PLT32"):
                where = syms.get(sym)
                if where and where.isdigit():
                    name, flags = secs[int(where)]
                    ok = "W" not in flags
                elif sym.startswith((".rodata", "shtext_code")):
                    ok = True
                else:
                    ok = sym in shared
                if not ok:
                    bad.append(f"{o}: {target}: {rtype} to unshared {sym}")
            elif rtype not in ("R_X86_64_TPOFF32",) or target != "shtext_code":
                bad.append(f"{o}: {target}: {rtype} {sym}")
    for b in bad[:40]:
        print("BAD", b)
    print(f"check: {len(objs)} objects, relocations {counts}, {len(bad)} problems")
    return 1 if bad else 0


def server_tls(server):
    """Names of the thread-local symbols the server exports."""
    out = set()
    for l in run("readelf", "--dyn-syms", "-W", server).splitlines():
        p = l.split()
        if len(p) >= 8 and p[3] == "TLS" and p[6] != "UND":
            out.add(p[7].split("@")[0])
    return out


def server_shared(server):
    """Names of exported symbols in the server's shared code and constants."""
    secs = {}
    for l in run("readelf", "-SW", server).splitlines():
        m = re.match(r"\s*\[\s*(\d+)\]\s+(\S+)", l)
        if m:
            secs[m.group(1)] = m.group(2)
    out = set()
    for l in run("readelf", "--dyn-syms", "-W", server).splitlines():
        p = l.split()
        if len(p) >= 8 and secs.get(p[6]) in ("shtext_code", ".rodata"):
            out.add(p[7].split("@")[0])
    return out


def invert(op):
    """The opposite conditional jump."""
    if op in ("jp", "jnp", "jpe", "jpo", "jcxz", "jecxz", "jrcxz"):
        raise RewriteError(f"unsupported conditional branch {op}")
    return "j" + (op[2:] if op[1] == "n" else "n" + op[1:])


def module(server, path, outpath):
    tls, shared = server_tls(server), server_shared(server)
    lines = open(path).read().split("\n")
    defined = set()
    for l in lines:
        m = LABEL.match(l.strip())
        if m:
            defined.add(m.group(1))
        f = l.replace(",", " ").split()
        if f and f[0] in (".comm", ".lcomm", ".set"):
            defined.add(f[1])
    names = (tls | shared) - defined
    nskip = 0
    word = re.compile(rf"(?<![\w.$])({SYM})")
    out, ptrs, data = [], set(), []
    for n, line in enumerate(lines, 1):
        s = line.strip()
        where = f"{path}:{n}: {s}"
        if s.startswith((".string", ".ascii", ".file", ".ident", "#")):
            out.append(line)
            continue
        if not any(w in names for w in word.findall(s)):
            # A constructor can't write .data.rel.ro: it is read-only by then.
            if re.match(r"\.section\s+\.data\.rel\.ro", s):
                line = "\t.data"
            out.append(line)
            continue
        if s.startswith((".type", ".size", ".globl", ".hidden", ".weak")):
            raise RewriteError(f"directive for a server global: {where}")
        m = re.match(rf"^\.(?:quad|8byte)\s+({SYM})((?:[+-]\d+)*)$", s)
        if m:
            loc = f".Lshmod_{len(data)}"
            data.append((loc, m.group(1), m.group(2)))
            out += [f"{loc}:", "\t.quad\t0"]
            continue
        m = BRANCH.match(line.split("#")[0].rstrip())
        if m and m.group(3) in shared:
            ind, op, sym, _ = m.groups()
            ptrs.add(sym)
            if op in ("call", "callq", "jmp"):
                out.append(f"{ind}{op}\t*__shptr_{sym}(%rip)")
            else:
                skip = f".Lshskip_{nskip}"
                nskip += 1
                out += [f"{ind}{invert(op)}\t{skip}",
                        f"{ind}jmp\t*__shptr_{sym}(%rip)", f"{skip}:"]
            continue
        ms = list(RIP.finditer(line))
        if s.startswith(".") or len(ms) != 1 or ms[0].group(4) != "GOTPCREL" \
                or ms[0].group(1) or ms[0].group(3) or ms[0].group(5):
            raise RewriteError(f"unsupported use of a server global: {where}")
        m = ms[0]
        ptrs.add(m.group(2))
        out.append(f"{line[:m.start()]}__shptr_{m.group(2)}(%rip){line[m.end():]}")
    if ptrs or data:
        for p in sorted(ptrs):
            out += [f"\t.local\t__shptr_{p}", f"\t.comm\t__shptr_{p},8,8"]
        out += ["\t.text", "\t.p2align 4", "\t.type\tshmod_init, @function", "shmod_init:",
                "\tsubq\t$8, %rsp"]

        def addr(sym):
            if sym in shared:
                return [f"\tmovq\t{sym}@GOTPCREL(%rip), %rdi",
                        "\tcall\tshtext_translate@PLT"]
            return ["\tmovq\t%fs:0, %rax", f"\taddq\t{sym}@gottpoff(%rip), %rax"]
        for p in sorted(ptrs):
            out += addr(p) + [f"\tmovq\t%rax, __shptr_{p}(%rip)"]
        for loc, sym, add in data:
            out += addr(sym)
            if add:
                out.append(f"\tleaq\t{add.lstrip('+')}(%rax), %rax")
            out.append(f"\tmovq\t%rax, {loc}(%rip)")
        out += ["\taddq\t$8, %rsp", "\tret", "\t.size\tshmod_init, .-shmod_init",
                '\t.section\t.init_array,"aw"', "\t.align 8", "\t.quad\tshmod_init"]
    with open(outpath, "w") as o:
        o.write("\n".join(out) + "\n")


def checkmod(server, mods):
    """Relocations against a server TLS symbol must be TPOFF64. Those against
    shared code or constants must be GLOB_DAT (the constructor's GOT load),
    never a PLT slot or a direct pointer."""
    tls, shared, bad, good, users, nshared = \
        server_tls(server), server_shared(server), [], 0, 0, 0
    for mod in mods:
        before = good
        for l in run("readelf", "-rW", mod).splitlines():
            p = l.split()
            if len(p) < 5 or not p[2].startswith("R_X86_64_"):
                continue
            sym = p[4].split("@")[0]
            if sym in shared:
                nshared += 1
                if p[2] != "R_X86_64_GLOB_DAT":
                    bad.append(f"{mod}: {p[2]} {sym}")
                continue
            if sym not in tls:
                continue
            if p[2] == "R_X86_64_TPOFF64":
                good += 1
            else:
                bad.append(f"{mod}: {p[2]} {sym}")
        users += good > before
        for l in run("readelf", "--dyn-syms", "-W", mod).splitlines():
            p = l.split()
            if len(p) >= 8 and p[6] != "UND" and p[7].split("@")[0] in tls | shared:
                bad.append(f"{mod}: defines {p[7]}, also in the server")
    for b in bad[:20]:
        print("BAD", b)
    print(f"checkmod: {len(mods)} modules, {users} use server globals "
          f"({good} references), {nshared} references to shared code or "
          f"constants, {len(bad)} problems")
    return 1 if bad else 0


def checklib(server, files):
    """Ordinary libraries (libpq, libc, ...) must not bind to the server's
    symbols. If both define a name, the dynamic linker picks the server's,
    even for the library's own calls (unless linked with -Bsymbolic)."""
    names = server_tls(server) | server_shared(server)
    libs = set()
    for f in files:
        for l in run("ldd", f).splitlines():
            m = re.search(r"=> (/\S+)", l) or re.match(r"\s*(/\S+)", l)
            if m:
                libs.add(os.path.realpath(m.group(1)))
            elif "not found" in l:
                print("BAD", f, l.strip())
                return 1
    bad = []
    for lib in sorted(libs):
        for l in run("readelf", "-rW", lib).splitlines():
            p = l.split()
            if len(p) >= 5 and p[2].startswith("R_X86_64_") and p[4].split("@")[0] in names:
                bad.append(f"{lib}: {p[2]} {p[4]}")
    for b in bad[:20]:
        print("BAD", b)
    print(f"checklib: {len(libs)} libraries ({', '.join(os.path.basename(x) for x in sorted(libs))}), "
          f"{len(bad)} problems")
    return 1 if bad else 0


def main():
    if len(sys.argv) >= 4 and sys.argv[1] == "checklib":
        return checklib(sys.argv[2], sys.argv[3:])
    if len(sys.argv) == 5 and sys.argv[1] == "module":
        try:
            module(*sys.argv[2:])
        except RewriteError as e:
            print(f"shtext: {e}", file=sys.stderr)
            return 1
        return 0
    if len(sys.argv) >= 4 and sys.argv[1] == "checkmod":
        return checkmod(sys.argv[2], sys.argv[3:])
    if len(sys.argv) >= 4 and sys.argv[1] == "rewrite":
        try:
            rewrite(sys.argv[2], sys.argv[3:])
        except RewriteError as e:
            print(f"shtext: {e}", file=sys.stderr)
            return 1
        return 0
    if len(sys.argv) >= 3 and sys.argv[1] == "check":
        return check(sys.argv[2:])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
