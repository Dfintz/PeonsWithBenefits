# SPDX-License-Identifier: Apache-2.0
"""Small isolated Lua 5.1 DLL host for the portable uploader's rule replay. No installed interpreter needed."""

import ctypes
import os
import sys
from pathlib import Path


def run(dll, arguments):
    library = ctypes.CDLL(str(Path(dll).resolve()))
    signatures = {
        "luaL_newstate": (ctypes.c_void_p, []),
        "lua_close": (None, [ctypes.c_void_p]),
        "luaL_openlibs": (None, [ctypes.c_void_p]),
        "lua_getfield": (None, [ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p]),
        "lua_tolstring": (ctypes.c_void_p, [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]),
        "lua_createtable": (None, [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]),
        "lua_pushstring": (None, [ctypes.c_void_p, ctypes.c_char_p]),
        "lua_rawseti": (None, [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]),
        "lua_setfield": (None, [ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p]),
        "luaL_loadfile": (ctypes.c_int, [ctypes.c_void_p, ctypes.c_char_p]),
        "lua_pcall": (ctypes.c_int, [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]),
    }
    for name, (result, args) in signatures.items():
        function = getattr(library, name)
        function.restype, function.argtypes = result, args
    state = library.luaL_newstate()
    if not state:
        raise RuntimeError("Lua could not allocate a state")

    def text():
        size = ctypes.c_size_t()
        pointer = library.lua_tolstring(state, -1, ctypes.byref(size))
        return ctypes.string_at(pointer, size.value).decode("utf-8", "replace") if pointer else "Unknown Lua error"

    try:
        library.luaL_openlibs(state)
        library.lua_getfield(state, -10002, b"_VERSION")
        version = text()
        if version != "Lua 5.1":
            raise RuntimeError(f"Expected Lua 5.1, found {version}")
        if arguments == ["-v"]:
            print(version)
            return 0
        if not arguments:
            raise ValueError("A replay script is required")
        library.lua_createtable(state, len(arguments), 0)
        # Lua 5.1's Windows file API uses the ANSI code page, as does the normal Lua executable.
        encode = lambda value: value.encode("mbcs" if os.name == "nt" else "utf-8")
        for index, value in enumerate(arguments):
            library.lua_pushstring(state, encode(value))
            library.lua_rawseti(state, -2, index)
        library.lua_setfield(state, -10002, b"arg")
        if library.luaL_loadfile(state, encode(arguments[0])) or library.lua_pcall(state, 0, 0, 0):
            print(text(), file=sys.stderr)
            return 1
        return 0
    finally:
        library.lua_close(state)


if __name__ == "__main__":
    try:
        if len(sys.argv) < 3:
            raise ValueError("Usage: capped_dkp_lua.py LUA_DLL SCRIPT [ARGS] (or -v)")
        sys.exit(run(sys.argv[1], sys.argv[2:]))
    except (OSError, AttributeError, ValueError, RuntimeError) as error:
        print(f"Lua replay host: {error}", file=sys.stderr)
        sys.exit(1)
