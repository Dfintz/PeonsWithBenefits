# SPDX-License-Identifier: Apache-2.0
"""Build the portable CappedDKP Uploader for 64-bit Windows: one folder, and a zip of it, that runs from anywhere
without installing anything or needing Python on the PC.

  CappedDKP-Uploader-<version>-win64\\
    CappedDKP Uploader.exe     launcher: tools\\capped_dkp_uploader_launcher.cs, compiled with the C# compiler of the
                               .NET Framework 4 that is part of Windows (no SDK needed)
    app\\                       the uploader and the companion modules it imports
    runtime\\                   a trimmed copy of the Python running this script: the interpreter, only the extension
                               modules and DLLs the uploader needs, the standard library compiled into pythonXY.zip,
                               and Tcl/Tk; pythonXY._pth isolates it from any installed Python
    data\\                      settings, upload state and the log (the GitHub token stays in Windows Credential
                               Manager)
    update\\                    created at run time by the self-update (tools\\capped_dkp_update.py): a prepared
                               build in ready\\, the replaced files in previous\\; never part of the zip
    README.txt, LICENSE.txt, THIRD-PARTY-NOTICES.txt

Run it with the 64-bit python.org Python for Windows (with tcl/tk) whose runtime should be bundled:

  python tools\\build_uploader_portable.py [--out DIR] [--version X.Y.Z] [--keep-folder] [--force]

The result is checked with the bundled runtime alone (clean PATH, no Python variables): every module the app imports
loads, sys.path and Tcl/Tk stay inside the folder, and the uploader's own --self-check passes (HTTPS certificate
store, Tk, the whole window on empty settings). The zip and a manifest with SHA-256 hashes go to --out. The launcher
is not code-signed.
"""

import argparse
import ast
import ctypes
import hashlib
import importlib.util
import io
import json
import marshal
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

_TOOLS = Path(__file__).resolve().parent
if str(_TOOLS) not in sys.path:
    sys.path.insert(0, str(_TOOLS))

from capped_dkp_uploader import brand_image  # noqa: E402
from capped_dkp_ledger import ToolError  # noqa: E402
from capped_dkp_update import PROTOCOL  # noqa: E402
import capped_dkp_ledger as ledger  # noqa: E402

REPO = _TOOLS.parent
TOC = REPO / "CappedDKP" / "CappedDKP.toc"
LICENSE = REPO / "CappedDKP" / "LICENSE"
LAUNCHER_SOURCE = _TOOLS / "capped_dkp_uploader_launcher.cs"
LAUNCHER = "CappedDKP Uploader.exe"
ENTRY = "capped_dkp_uploader"
APP_EXTRAS = ("capped_dkp_replay.lua", "capped_dkp_lua.py", "pwb-logo.png")
LUA_ARCHIVE_SHA = "353564351aee748dca5d2ef98376cb93305679a3e94170b12936d7526afe8a6c"
LUA_ARCHIVE_URL = ("https://downloads.sourceforge.net/project/luabinaries/5.1.5/Windows%20Libraries/Dynamic/"
                   "lua-5.1.5_Win64_dllw6_lib.zip")
LUA_LICENSE = """\
Lua 5.1.5: Copyright (C) 1994-2012 Lua.org, PUC-Rio.
LuaBinaries: Copyright (C) 2005-2026 Tecgraf/PUC-Rio and the Kepler Project.
Sources: https://www.lua.org/license.html ; https://luabinaries.sourceforge.net/license.html

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
"""

# Extension modules the uploader uses (directly or through the standard library); their DLLs follow automatically.
EXTENSIONS = ("_ctypes", "_hashlib", "_queue", "_socket", "_ssl", "_tkinter", "_wmi", "select", "unicodedata")
LIB_EXCLUDED = {"test", "idlelib", "turtledemo", "ensurepip", "venv", "site-packages", "pydoc_data", "__pycache__",
                "lib2to3", "__phello__"}
TK_EXCLUDED = {"demos", "images"}
STAMP = (2000, 1, 1, 0, 0, 0)  # fixed entry time inside pythonXY.zip, so it builds byte for byte the same

# Windows' own DLLs: never bundled.
SYSTEM_DLLS = ("api-ms-win-", "ext-ms-win-", "kernel32", "kernelbase", "user32", "gdi32", "advapi32", "ws2_32",
               "shell32", "ole32", "oleaut32", "comdlg32", "comctl32", "imm32", "crypt32", "bcrypt", "netapi32",
               "uxtheme", "version", "shlwapi", "iphlpapi", "rpcrt4", "winmm", "dwmapi", "userenv", "msvcrt",
               "ntdll", "secur32", "wbemuuid", "propsys", "shcore")

ZLIB_TERMS = """\
  This software is provided 'as-is', without any express or implied
  warranty.  In no event will the authors be held liable for any damages
  arising from the use of this software.

  Permission is granted to anyone to use this software for any purpose,
  including commercial applications, and to alter it and redistribute it
  freely, subject to the following restrictions:

  1. The origin of this software must not be misrepresented; you must not
     claim that you wrote the original software. If you use this software
     in a product, an acknowledgment in the product documentation would be
     appreciated but is not required.
  2. Altered source versions must be plainly marked as such, and must not be
     misrepresented as being the original software.
  3. This notice may not be removed or altered from any source distribution.

  Jean-loup Gailly        Mark Adler
  jloup@gzip.org          madler@alumni.caltech.edu
"""

# What Python's own LICENSE.txt must contain for THIRD-PARTY-NOTICES.txt to cover the bundled pieces.
LICENSE_MARKERS = {"Python (PSF License)": "PYTHON SOFTWARE FOUNDATION LICENSE VERSION 2",
                   "Microsoft Distributable Code": "Additional Conditions for this Windows binary build",
                   "libffi": "libffi - Copyright", "OpenSSL (Apache License 2.0)": "Apache License",
                   "Tcl/Tk": "Regents of the University of\nCalifornia, Sun Microsystems"}

PROBE = r"""
import importlib, json, sys, tkinter
failed = {}
for name in json.loads(sys.argv[1]):
    try:
        importlib.import_module(name)
    except Exception as error:
        failed[name] = f"{type(error).__name__}: {error}"
root = tkinter.Tk()
root.withdraw()
info = {"failed": failed, "path": sys.path, "base_prefix": sys.base_prefix, "executable": sys.executable,
        "tcl_library": root.eval("info library"), "tk_library": root.eval("set tk_library"),
        "idna": "github.com".encode("idna").decode("ascii")}
root.destroy()
print(json.dumps(info))
"""


# Inputs ---------------------------------------------------------------------------------------------------------------
def addon_version(toc=TOC):
    for line in Path(toc).read_text(encoding="utf-8").splitlines():
        if line.startswith("## Version:"):
            return line.split(":", 1)[1].strip()
    raise ToolError(f"No '## Version:' line in {toc}")


def numeric_version(version):
    """'0.1.41' -> '0.1.41.0', the four numbers a Windows file version needs."""
    parts = version.split(".")
    if not 1 <= len(parts) <= 4 or not all(part.isdigit() and int(part) < 65536 for part in parts):
        raise ToolError(f"The version must be up to four numbers separated by dots, not {version!r}")
    return ".".join(parts + ["0"] * (4 - len(parts)))


def find_runtime():
    """The installed Python to bundle: the one running this script (its base installation, not a venv)."""
    if os.name != "nt":
        raise ToolError("The portable uploader is built on Windows")
    if struct.calcsize("P") != 8:
        raise ToolError("Run this with 64-bit Python; the portable folder is for 64-bit Windows")
    base = Path(sys.base_prefix)
    dll = f"python{sys.version_info.major}{sys.version_info.minor}"
    needed = [base / name for name in ("python.exe", "pythonw.exe", "python3.dll", f"{dll}.dll", "LICENSE.txt")]
    needed += [base / "Lib" / "tkinter" / "__init__.py", base / "tcl" / "tcl8.6" / "init.tcl"]
    missing = [str(path) for path in needed if not path.is_file()]
    if missing:
        raise ToolError("This Python cannot be bundled (use the python.org installer with 'tcl/tk and IDLE'); "
                        "missing: " + ", ".join(missing))
    if "zlib" not in sys.builtin_module_names:
        raise ToolError("This Python has no built-in zlib, so it could not read its own compressed standard library")
    return base, dll


def app_closure(entry=ENTRY, tools=_TOOLS):
    """The tools modules `entry` imports, directly or indirectly, and every other module those import."""
    local, external, todo = set(), set(), [entry]
    while todo:
        name = todo.pop()
        if name in local:
            continue
        local.add(name)
        for node in ast.walk(ast.parse((Path(tools) / f"{name}.py").read_text(encoding="utf-8"))):
            if isinstance(node, ast.Import):
                found = [alias.name for alias in node.names]
            elif isinstance(node, ast.ImportFrom) and node.module and not node.level:
                found = [node.module]
            else:
                continue
            for module in found:
                if (Path(tools) / f"{module.split('.')[0]}.py").is_file():
                    todo.append(module.split(".")[0])
                else:
                    external.add(module)
    return sorted(local), sorted(external)


# Building blocks ------------------------------------------------------------------------------------------------------
def pyc_bytes(source, filename):
    """A hash-based, unchecked .pyc (PEP 552): no source timestamp inside, and zipimport never looks for the source."""
    code = compile(source, filename, "exec", dont_inherit=True)
    return (importlib.util.MAGIC_NUMBER + struct.pack("<I", 0b01) + importlib.util.source_hash(source)
            + marshal.dumps(code))


def library_sources(lib):
    """(path inside the zip, source file) for the standard library, without tests, IDLE, demos and site-packages."""
    for path in sorted(Path(lib).rglob("*.py")):
        relative = path.relative_to(lib)
        if relative.parts[0] in LIB_EXCLUDED or "__pycache__" in relative.parts:
            continue
        yield relative.with_suffix(".pyc").as_posix(), path


def write_library(lib, target):
    count = 0
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name, path in library_sources(lib):
            try:
                data = pyc_bytes(path.read_bytes(), name[:-1])
            except (SyntaxError, ValueError) as error:
                raise ToolError(f"Could not compile {path}: {error}") from None
            info = zipfile.ZipInfo(name, STAMP)
            info.compress_type, info.external_attr = zipfile.ZIP_DEFLATED, 0o644 << 16
            archive.writestr(info, data)
            count += 1
    return count


def ico_bytes(sizes=(16, 20, 24, 32, 40, 48, 64, 256)):
    """Guild logo as a Windows icon: masked bitmaps for small sizes, PNG for 256."""
    import tkinter as tk
    images = []
    root = tk.Tk()
    root.withdraw()
    try:
        for size in sizes:
            image = brand_image(root, size)
            rows = [[(*image.get(x, y), 0 if image.transparency_get(x, y) else 255)
                     for x in range(size)] for y in range(size)]
            images.append((size, root.tk.call(image, "data", "-format", "png")
                           if size >= 256 else icon_bitmap(rows)))
    finally:
        root.destroy()
    header = struct.pack("<HHH", 0, 1, len(images))
    offset, entries, blobs = 6 + 16 * len(images), b"", b""
    for size, data in images:
        entries += struct.pack("<BBBBHHII", size % 256, size % 256, 0, 0, 1, 32, len(data), offset + len(blobs))
        blobs += data
    return header + entries + blobs


def icon_bitmap(rows):
    size = len(rows)
    header = struct.pack("<IiiHHIIiiII", 40, size, size * 2, 1, 32, 0, 0, 0, 0, 0, 0)
    pixels, mask = bytearray(), bytearray()
    stride = (size + 31) // 32 * 4
    for row in reversed(rows):  # bitmaps are stored bottom-up
        line = bytearray(stride)
        for x, (red, green, blue, alpha) in enumerate(row):
            pixels += bytes((round(blue), round(green), round(red), round(alpha)))
            if round(alpha) == 0:
                line[x // 8] |= 0x80 >> (x % 8)
        mask += line
    return header + bytes(pixels) + bytes(mask)


def pe_imports(path):
    """Names of the DLLs a Windows executable or DLL imports (its import directory)."""
    data = Path(path).read_bytes()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise ToolError(f"{path} is not a Windows executable")
    sections, optional_size = struct.unpack_from("<H", data, pe + 6)[0], struct.unpack_from("<H", data, pe + 20)[0]
    optional = pe + 24
    directory = optional + (112 if struct.unpack_from("<H", data, optional)[0] == 0x20B else 96)
    rva = struct.unpack_from("<I", data, directory + 8)[0]
    table = [struct.unpack_from("<IIII", data, optional + optional_size + 40 * i + 8) for i in range(sections)]

    def offset(address):
        for virtual_size, virtual, raw_size, raw in table:
            if virtual <= address < virtual + max(virtual_size, raw_size):
                return address - virtual + raw
        raise ToolError(f"{path} has a damaged import table")
    names, cursor = [], offset(rva) if rva else None
    while cursor is not None and struct.unpack_from("<I", data, cursor + 12)[0]:
        start = offset(struct.unpack_from("<I", data, cursor + 12)[0])
        names.append(data[start:data.index(b"\0", start)].decode("ascii"))
        cursor += 20
    return names


def is_system_dll(name):
    return name.lower().startswith(SYSTEM_DLLS)


def file_info(path):
    """(file version, legal copyright) from a Windows file's version resource, or (None, None)."""
    try:
        from ctypes import wintypes
        api = ctypes.WinDLL("version")
        api.GetFileVersionInfoSizeW.argtypes = [wintypes.LPCWSTR, ctypes.POINTER(wintypes.DWORD)]
        api.GetFileVersionInfoW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p]
        api.VerQueryValueW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR, ctypes.POINTER(ctypes.c_void_p),
                                       ctypes.POINTER(wintypes.UINT)]
        size = api.GetFileVersionInfoSizeW(str(path), None)
        buffer = ctypes.create_string_buffer(size)
        if not size or not api.GetFileVersionInfoW(str(path), 0, size, buffer):
            return None, None

        def query(name):
            pointer, length = ctypes.c_void_p(), wintypes.UINT()
            if api.VerQueryValueW(buffer, name, ctypes.byref(pointer), ctypes.byref(length)) and length.value:
                return pointer, length.value
            return None, 0
        pointer, _ = query("\\")
        version = None
        if pointer:
            fixed = ctypes.cast(pointer, ctypes.POINTER(ctypes.c_uint32 * 4)).contents
            numbers = [fixed[2] >> 16, fixed[2] & 0xFFFF, fixed[3] >> 16, fixed[3] & 0xFFFF]
            version = ".".join(map(str, numbers[:3] if numbers[3] == 0 else numbers))
        pointer, _ = query("\\VarFileInfo\\Translation")
        copyright_ = None
        if pointer:
            language, codepage = ctypes.cast(pointer, ctypes.POINTER(ctypes.c_uint16 * 2)).contents
            pointer, length = query(f"\\StringFileInfo\\{language:04x}{codepage:04x}\\LegalCopyright")
            if pointer:
                copyright_ = ctypes.wstring_at(pointer, length).rstrip("\0").strip() or None
        return version, copyright_
    except (AttributeError, OSError):
        return None, None


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def find_csc(environ=None):
    windows = Path((environ or os.environ).get("SystemRoot", r"C:\Windows"))
    for framework in ("Framework64", "Framework"):
        candidate = windows / "Microsoft.NET" / framework / "v4.0.30319" / "csc.exe"
        if candidate.is_file():
            return candidate
    raise ToolError("The C# compiler of the .NET Framework 4 (csc.exe) was not found; it is part of Windows 10 and "
                    "11. Turn on '.NET Framework 4.8 Advanced Services' in Windows Features if it was removed.")


def clean_environment():
    """The variables the bundled runtime runs with during the checks: no Python or Tcl settings, Windows on PATH."""
    environ = {key: value for key, value in os.environ.items()
               if not key.upper().startswith(("PYTHON", "TCL_", "TK_", "VIRTUAL_ENV"))}
    system = os.environ.get("SystemRoot", r"C:\Windows")  # os.environ ignores case on Windows; the copy does not
    environ["PATH"] = os.pathsep.join([str(Path(system) / "System32"), system])
    return environ


def inside(path, folder):
    try:
        Path(path).resolve().relative_to(Path(folder).resolve())
        return True
    except ValueError:
        return False


# The build ------------------------------------------------------------------------------------------------------------
class Build:
    def __init__(self, folder, version, out=print, lua_runtime=None):
        self.folder, self.version, self.say = Path(folder), version, out
        self.base, self.dll = find_runtime()
        self.runtime, self.app = self.folder / "runtime", self.folder / "app"
        self.facts = {}
        self.lua_runtime = lua_runtime or os.environ.get("CAPPED_DKP_LUA_ARCHIVE")

    def run(self):
        for path in (self.runtime, self.app, self.folder / "data"):
            path.mkdir(parents=True)
        self.copy_runtime()
        modules = self.copy_app()
        self.copy_lua()
        self.write_texts()
        self.build_launcher()
        self.check(modules)
        return self.facts

    def copy_runtime(self):
        available = {path.name.lower(): path for folder in (self.base, self.base / "DLLs")
                     for path in folder.iterdir() if path.is_file()}
        pending = ["python.exe", "pythonw.exe", "python3.dll", f"{self.dll}.dll"]
        pending += [f"{name}.pyd" for name in EXTENSIONS]
        copied = set()
        while pending:
            name = pending.pop().lower()
            if name in copied:
                continue
            source = available.get(name)
            if source is None:
                raise ToolError(f"{name} was not found in {self.base}")
            shutil.copy2(source, self.runtime / source.name)
            copied.add(name)
            pending += [dependency for dependency in pe_imports(source) if not is_system_dll(dependency)]
        self.facts["runtimeFiles"] = len(copied)
        count = write_library(self.base / "Lib", self.runtime / f"{self.dll}.zip")
        self.say(f"Standard library: {count} modules compiled into runtime\\{self.dll}.zip")
        (self.runtime / f"{self.dll}._pth").write_text(f"{self.dll}.zip\n.\n..\\app\n", encoding="ascii")
        tcl = self.base / "tcl"
        for name in ("tcl8.6", "tk8.6", "tcl8"):
            if (tcl / name).is_dir():
                shutil.copytree(tcl / name, self.runtime / "tcl" / name,
                                ignore=lambda folder, entries: [entry for entry in entries
                                                                if Path(folder).name == "tk8.6"
                                                                and entry in TK_EXCLUDED])

    def copy_app(self):
        modules, imports = app_closure()
        for name in modules:
            shutil.copy2(_TOOLS / f"{name}.py", self.app / f"{name}.py")
        for name in APP_EXTRAS:
            shutil.copy2(_TOOLS / name, self.app / name)
        for name in (*ledger.LUA_MODULES, "LICENSE", "NOTICE"):
            target = self.app / "addon" / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / "CappedDKP" / name, target)
        self.facts["app"] = modules
        (self.app / "version.json").write_text(
            json.dumps({"format": "capped-dkp-uploader-build", "version": self.version, "updateProtocol": PROTOCOL},
                       indent=2) + "\n", encoding="utf-8")
        # Standard library modules the app imports that this (Windows) Python has: all must load from the bundle.
        wanted = {name for name in imports if importlib.util.find_spec(name.split(".")[0]) is not None}
        return sorted(wanted | {"encodings.idna", "ssl", "tkinter.ttk", "ctypes.wintypes"})

    def copy_lua(self):
        if not self.lua_runtime or not Path(self.lua_runtime).is_file():
            raise ToolError("Pass --lua-runtime with the LuaBinaries 5.1.5 Win64 dllw6 archive: " + LUA_ARCHIVE_URL)
        with open(Path(self.lua_runtime).resolve(strict=True), "rb") as handle:
            data = handle.read(8 * 1024 * 1024 + 1)
        if len(data) > 8 * 1024 * 1024 or hashlib.sha256(data).hexdigest() != LUA_ARCHIVE_SHA:
            raise ToolError("Lua runtime archive SHA-256 does not match the pinned LuaBinaries build")
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            (self.runtime / "lua5.1.dll").write_bytes(archive.read("lua5.1.dll"))
        write_text(self.runtime / "LUA-LICENSE.txt", LUA_LICENSE)
        self.facts["lua"] = {"version": "5.1.5", "source": LUA_ARCHIVE_URL, "archiveSha256": LUA_ARCHIVE_SHA}

    def write_texts(self):
        import ssl
        import tkinter
        python_license = (self.base / "LICENSE.txt").read_text(encoding="utf-8")
        missing = [name for name, marker in LICENSE_MARKERS.items() if marker not in python_license]
        if missing:
            raise ToolError("Python's LICENSE.txt does not contain the terms for: " + ", ".join(missing))
        zlib_version, zlib_copyright = file_info(self.runtime / "zlib1.dll")
        tk_version = tkinter.Tcl().eval("info patchlevel")
        self.facts.update(python=sys.version.split()[0], openssl=ssl.OPENSSL_VERSION, tcl=tk_version,
                          zlib=zlib_version)
        bundled = [f"Python {self.facts['python']} (python.org Windows build): interpreter, standard library and "
                   "extension modules - PSF License Version 2",
                   f"{ssl.OPENSSL_VERSION} (libssl-3.dll, libcrypto-3.dll) - Apache License 2.0",
                   f"Tcl/Tk {tk_version} (tcl86t.dll, tk86t.dll, runtime\\tcl) - Tcl/Tk license",
                   "libffi (libffi-8.dll) - MIT-style license",
                   f"zlib {zlib_version or ''} (zlib1.dll, used by Tcl) - zlib license".replace("  ", " "),
                   "Microsoft Visual C++ runtime (vcruntime140.dll, vcruntime140_1.dll) - redistributed with Python "
                   "under Microsoft's terms, see 'Additional Conditions for this Windows binary build' below"]
        if not (self.runtime / "vcruntime140_1.dll").exists():
            bundled[-1] = bundled[-1].replace(", vcruntime140_1.dll", "")
        rule = "=" * 78
        notices = [
            "Peons with Benefits DKP Uploader - third-party notices", rule, "",
            "app\\pwb-logo.png is the existing guild-supplied Peons with Benefits logo. Its original rights",
            "are retained; the code's Apache-2.0 license does not relicense the artwork.", "",
            "The runtime folder holds these unmodified files from the Python for Windows installer (some modules",
            "left out, the standard library compiled into a zip):", "",
            *[f"  * {line}" for line in bundled], "",
            "Their license terms follow: first Python's LICENSE.txt exactly as shipped with Python (it also covers",
            "libffi, OpenSSL and Tcl/Tk; bzip2 is listed there but not included here), then zlib's license.",
            "Tk's own license.terms is also kept at runtime\\tcl\\tk8.6\\license.terms.", "",
            rule, "Python LICENSE.txt", rule, "", python_license.rstrip(), "", "",
            rule, "zlib", rule, "",
            f"  zlib {zlib_version or ''}".rstrip(), f"  {zlib_copyright or 'Copyright (C) Jean-loup Gailly and Mark Adler'}",
            "", ZLIB_TERMS.rstrip(), "", rule, "Lua 5.1.5 and LuaBinaries (MIT)", rule, "", LUA_LICENSE]
        write_text(self.folder / "THIRD-PARTY-NOTICES.txt", "\n".join(notices))
        write_text(self.folder / "LICENSE.txt", LICENSE.read_text(encoding="utf-8"))
        write_text(self.folder / "README.txt", readme(self.version))
        write_text(self.folder / "data" / "README.txt", DATA_README)

    def build_launcher(self):
        with tempfile.TemporaryDirectory() as scratch:
            scratch = Path(scratch)
            (scratch / "coin.ico").write_bytes(ico_bytes())
            numeric = numeric_version(self.version)
            (scratch / "AssemblyInfo.cs").write_text(
                "using System.Reflection;\n"
                '[assembly: AssemblyTitle("Peons with Benefits DKP Uploader")]\n'
                '[assembly: AssemblyProduct("Peons with Benefits")]\n'
                '[assembly: AssemblyDescription("Uploads CappedDKP data to the guild\'s GitHub ledger")]\n'
                '[assembly: AssemblyCopyright("Apache License 2.0")]\n'
                f'[assembly: AssemblyVersion("{numeric}")]\n'
                f'[assembly: AssemblyFileVersion("{numeric}")]\n'
                f'[assembly: AssemblyInformationalVersion("{self.version}")]\n', encoding="utf-8")
            command = [str(find_csc()), "/nologo", "/target:winexe", "/platform:anycpu", "/optimize+",
                       f"/win32icon:{scratch / 'coin.ico'}", "/reference:System.Windows.Forms.dll",
                       f"/out:{self.folder / LAUNCHER}", str(LAUNCHER_SOURCE), str(scratch / "AssemblyInfo.cs")]
            result = subprocess.run(command, capture_output=True, text=True, errors="replace", cwd=scratch)
            if result.returncode or not (self.folder / LAUNCHER).is_file():
                raise ToolError("The launcher did not compile:\n" + (result.stdout + result.stderr).strip())

    def check(self, modules):
        python, environ = self.runtime / "python.exe", clean_environment()
        for binary in sorted(self.runtime.glob("*.dll")) + sorted(self.runtime.glob("*.pyd")) + [python]:
            absent = [name for name in pe_imports(binary)
                      if not is_system_dll(name) and not (self.runtime / name).is_file()]
            if absent:
                raise ToolError(f"{binary.name} needs {', '.join(absent)}, which is not in the runtime folder")
        # -B: the checks must not leave __pycache__ folders behind in the package.
        with tempfile.TemporaryDirectory() as elsewhere:
            probe = subprocess.run([str(python), "-B", "-c", PROBE, json.dumps(modules)], capture_output=True,
                                   text=True, errors="replace", env=environ, cwd=elsewhere, timeout=120)
            if probe.returncode:
                raise ToolError("The bundled Python failed the import check:\n" + probe.stderr.strip())
            info = json.loads(probe.stdout.strip().splitlines()[-1])
            outside = [entry for entry in info["path"] if entry and not inside(entry, self.folder)]
            problems = [f"{name}: {error}" for name, error in info["failed"].items()]
            problems += [f"sys.path reaches outside the folder: {entry}" for entry in outside]
            problems += [f"{key} is outside the folder: {info[key]}" for key in ("base_prefix", "tcl_library",
                                                                                  "tk_library")
                         if not inside(info[key], self.runtime)]
            if problems:
                raise ToolError("The bundled Python is not self-contained:\n  " + "\n  ".join(problems))
            replay = subprocess.run(
                [str(python), "-B", "-c",
                 "import capped_dkp_companion as c, capped_dkp_ledger as s; "
                 "r=c.Companion.publication_replay({}); "
                 "assert s.lua_rows(r.addon,r.lua,[],{'version':s.snapshot.DB_VERSION}) == []; "
                 "print('ok: isolated Lua addon replay')"],
                capture_output=True, text=True, errors="replace", env=environ, cwd=elsewhere, timeout=120)
            if replay.returncode:
                raise ToolError("The bundled Lua replay failed:\n" + (replay.stdout + replay.stderr).strip())
            self.facts["luaSelfCheck"] = replay.stdout.strip()
            check = subprocess.run([str(python), "-B", str(self.app / f"{ENTRY}.py"), "--self-check"],
                                   capture_output=True, text=True, errors="replace", env=environ, cwd=elsewhere,
                                   timeout=180)
        line = (check.stdout.strip().splitlines() or [""])[-1]
        if check.returncode or not line.startswith("ok:"):
            raise ToolError("The uploader's self-check failed with the bundled runtime:\n"
                            + (check.stdout + check.stderr).strip())
        self.facts.update(importsChecked=len(modules), selfCheck=line)
        self.say(f"Self-check with the bundled runtime: {line}")


def write_text(path, text):
    """Plain text files for Notepad: UTF-8 with Windows line endings."""
    Path(path).write_bytes(text.replace("\r\n", "\n").replace("\n", "\r\n").encode("utf-8"))


DATA_README = """\
This folder keeps the uploader's settings (companion.json, uploader.json), its upload state and the activity log.
companion.lock only marks that an uploader is running; Windows releases it when the uploader closes.
Keep this folder with the rest. Deleting it resets the uploader to "Finish setup".

The GitHub token is not stored here. It is kept in Windows Credential Manager as "CappedDKP/GitHub" for your Windows
account only, so it does not travel with this folder: paste it once on each PC.
"""


def readme(version):
    return f"""\
Peons with Benefits DKP Uploader {version} - portable, for 64-bit Windows 10 and 11
=====================================================================

Double-click "CappedDKP Uploader.exe". Nothing is installed and Python is not needed: everything the uploader
uses is inside this folder. The folder can live anywhere you can write to, for example Documents or a USB drive.

The uploader reads WTF\\Account\\<account>\\SavedVariables\\CappedDKP.lua after you log out or type /reload in
World of Warcraft, and keeps one pull request in the guild's private GitHub ledger repository up to date. A second
officer reviews and merges it on GitHub. The uploader never merges anything and never changes your game files.

Optional public publishing without private Actions
--------------------------------------------------
Set Public repository to Dfintz/PeonsWithBenefits (public branch main, data folder data). Leave blank to disable.
The token needs Contents read/write on both repositories and Pull requests read/write on the private repository.
The private officers.json must name the real GitHub officers; at least one other officer must approve the final
PR commit. The uploader checks these reviews and replays the merged journal locally using its bundled Lua rules.
While automatic uploads are on it checks for approved merges every minute, even without another logout.
"Publish page" also retries immediately. Only sanitized standings.json and history.json are sent to the public
repository. Private Actions can remain disabled; no mirror token secret is needed in either repository.
Keep this uploader running until the public data is pushed. The public workflow then deploys GitHub Pages.
Publication errors never undo a private upload; a retry cannot add DKP again. A reference bonus manifest is not
a recorded journal: it must be applied through the addon after guild setup and account verification.

Guild Master-only publishing (opt-in)
-------------------------------------
Only for guilds whose other officers have no GitHub accounts, and only on the Guild Master's PC. It is off unless
set with: setup --publication-policy guild-master --guild-master <GitHub username> (not a WoW character name).
Merged events then show "Review needed" and are never published automatically. The Guild Master uses
"Review and publish..." (or publish --review, then publish --authorize --events N --chain-head HASH) and the token
on that PC must authenticate as the Guild Master. The ledger checks and the sanitized public data are unchanged.
See README.md in the repository's tools folder, including how to publish an already-merged batch.

Addon compatibility and upgrades
--------------------------------
This uploader reads both legacy SavedVariables tables and the compact storage introduced in addon 0.1.43.
Update the uploader before using addon 0.1.43; older uploaders cannot read its compact saved journal.
Addon 0.1.44 needs uploader 0.1.44 or later: older uploaders refuse its journals during replay (no tier setup,
categories and teams, Loot Master takeovers). This uploader still replays journals from addon 0.1.43.
Addon 0.1.47 needs uploader 0.1.47 or later: older uploaders refuse the next records of a Guild Master whose
roles addon 0.1.44 recorded with a realm.
Close the old uploader, extract this new folder, and copy the old folder's data directory into it to keep your
settings and upload state. Keep the old folder until the upgrade is confirmed; do not run both copies.
If "Start with Windows" was enabled, turn it off and on from the new folder to update its launcher path.

First start
-----------
The uploader automatically looks for SavedVariables in known local WoW installations. One match fills in the
file path; multiple matches are listed for you to choose explicitly. Nothing is saved or uploaded by discovery.
Existing saved paths are never replaced automatically. Use "Find automatically" to search again, or Browse for
a custom installation. The search uses registry install hints and common folders on fixed local drives; it
does not crawl entire drives or search network shares.

1. Windows may show "Windows protected your PC", because the launcher is not code-signed. Choose "More info",
   check that the app is "CappedDKP Uploader.exe", then "Run anyway". To avoid the message, right-click the
   downloaded zip file, choose Properties, tick "Unblock" and press OK before extracting it.
2. On the Settings page choose your World of Warcraft folder (and your WoW account if there are several), enter
   the ledger repository as owner/name, and paste the GitHub token you were given. Press "Save settings", then
   "Test connection".
3. Leave "Upload after each logout" on. Turn on "Start with Windows" if the uploader should open (minimized)
   when you sign in.

Where things are kept
---------------------
data\\          settings, upload state and the activity log
GitHub token   Windows Credential Manager, entry "CappedDKP/GitHub", for your Windows account only. It is never
               written into this folder, so paste it once on each PC you use.
Start with     one entry in your Windows sign-in list that starts this folder's launcher. If you move the
Windows        folder, open the uploader from its new place and turn "Start with Windows" off and on again.

The uploader only connects to github.com: api.github.com for the ledger, using the token you gave it, and
GitHub's release pages and download servers to look for and fetch updates (no token is sent to those).

Updates
-------
When a new build is published as a release in the public repository (Dfintz/PeonsWithBenefits), the uploader finds
it (about every six hours), downloads it, checks its SHA-256 against the release's manifest, runs the new build's
own self-check, and installs it the next time it starts: right away when the window is minimized and idle, or when
you press "Restart to update". Your settings are kept: the data folder, the GitHub token in Windows Credential
Manager and the "Start with Windows" entry are never touched. The folders replaced are kept in update\\previous
until the next update, and if the swap fails the old version is put back and starts as before.
Turn updates off with "Keep the uploader up to date" on the Overview page (Check now still looks).
Updates reach this folder only from versions that already contain this feature. To start using it from an older
folder, extract this build, copy the old data folder into it, and use the new folder from then on.

Command line (optional)
-----------------------
The same work without a window, from a terminal in this folder:

  runtime\\python.exe app\\capped_dkp_companion.py --home data status
  runtime\\python.exe app\\capped_dkp_companion.py --home data submit --dry-run

Only one of the window and the command line can run at a time.

Removing it
-----------
Turn off "Start with Windows", press "Remove" next to the GitHub token on the Settings page, close the uploader
and delete this folder.

Licences
--------
CappedDKP tools: Apache License 2.0 (LICENSE.txt). The runtime folder holds Python, OpenSSL, Tcl/Tk, libffi, zlib
and the Microsoft Visual C++ runtime under their own terms (THIRD-PARTY-NOTICES.txt).
"""


def package(folder, zip_path):
    entries = sorted(path for path in Path(folder).rglob("*") if path.is_file())
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for path in entries:
            archive.write(path, f"{Path(folder).name}/{path.relative_to(folder).as_posix()}")
    return [{"path": path.relative_to(folder).as_posix(), "bytes": path.stat().st_size, "sha256": sha256(path)}
            for path in entries]


def remove_previous(path, force):
    if not path.exists():
        return
    if not force:
        raise ToolError(f"{path} already exists; use --force to replace it")
    if path.is_dir():
        if any(path.iterdir()) and not (path / LAUNCHER).is_file() and not (path / "runtime").is_dir():
            raise ToolError(f"{path} does not look like a portable uploader folder; not removing it")
        shutil.rmtree(path)
    else:
        path.unlink()


def main(argv=None):
    parser = argparse.ArgumentParser(description="Build the portable CappedDKP Uploader for 64-bit Windows")
    parser.add_argument("--out", metavar="DIR", default=str(REPO), help="where the zip and manifest go "
                        "(default: the repository root)")
    parser.add_argument("--version", help="version in the names (default: the addon's ## Version)")
    parser.add_argument("--keep-folder", action="store_true", help="also leave the unzipped folder in --out")
    parser.add_argument("--force", action="store_true", help="replace an existing zip, manifest or folder")
    parser.add_argument("--lua-runtime", metavar="ZIP", help="pinned LuaBinaries Win64 DLL archive; alternatively "
                        "set CAPPED_DKP_LUA_ARCHIVE")
    args = parser.parse_args(argv)
    try:
        version = args.version or addon_version()
        numeric_version(version)
        out = Path(args.out).resolve()
        out.mkdir(parents=True, exist_ok=True)
        name = f"CappedDKP-Uploader-{version}-win64"
        zip_path, manifest_path = out / f"{name}.zip", out / f"{name}-manifest.json"
        targets = [zip_path, manifest_path] + ([out / name] if args.keep_folder else [])
        for path in targets:
            remove_previous(path, args.force)
        with tempfile.TemporaryDirectory() as scratch:
            folder = (out if args.keep_folder else Path(scratch)) / name
            facts = Build(folder, version, lua_runtime=args.lua_runtime).run()
            files = package(folder, zip_path)
        manifest = {"format": "capped-dkp-uploader-portable", "version": version, "updateProtocol": PROTOCOL,
                    "zip": zip_path.name,
                    "zipBytes": zip_path.stat().st_size, "zipSha256": sha256(zip_path), "builtWith": facts,
                    "codeSigned": False, "files": files}
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    except ToolError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    print(f"Built {zip_path} ({manifest['zipBytes']:,} bytes, {len(files)} files)")
    print(f"SHA-256 {manifest['zipSha256']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
