"""Windows x64: observe a single sustained Snipping Tool clipboard incident."""

import argparse
import ctypes as native
import json
import msvcrt
import os
import time
from ctypes import wintypes as win
from datetime import datetime
from pathlib import Path


def bind(library, name, result, *params):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = params
    return function


user = native.WinDLL('user32', use_last_error=True)
kernel = native.WinDLL('kernel32', use_last_error=True)
advapi = native.WinDLL('advapi32', use_last_error=True)
ole = native.WinDLL('ole32', use_last_error=True)
debug = native.WinDLL('dbghelp', use_last_error=True)
pointer = native.c_void_p
dword = win.DWORD
byref = native.byref
get_window = bind(user, 'GetOpenClipboardWindow', win.HWND)
get_ids = bind(user, 'GetWindowThreadProcessId', dword, win.HWND, win.LPDWORD)
get_seq = bind(user, 'GetClipboardSequenceNumber', dword)
get_class = bind(user, 'GetClassNameW', native.c_int, win.HWND, win.LPWSTR, native.c_int)
open_process = bind(kernel, 'OpenProcess', win.HANDLE, dword, win.BOOL, dword)
close = bind(kernel, 'CloseHandle', win.BOOL, win.HANDLE)
image_name = bind(kernel, 'QueryFullProcessImageNameW', win.BOOL, win.HANDLE, dword, win.LPWSTR, win.LPDWORD)
write_dump = bind(debug, 'MiniDumpWriteDump', win.BOOL, win.HANDLE, dword, win.HANDLE, dword, pointer, pointer, pointer)
start_wct = bind(advapi, 'OpenThreadWaitChainSession', win.HANDLE, dword, pointer)
stop_wct = bind(advapi, 'CloseThreadWaitChainSession', None, win.HANDLE)
query_wct = bind(advapi, 'GetThreadWaitChain', win.BOOL, win.HANDLE, native.c_size_t, dword,
                 dword, win.LPDWORD, pointer, native.POINTER(win.BOOL))
register_com = bind(advapi, 'RegisterWaitChainCOMCallback', None, pointer, pointer)
if hasattr(ole, 'CoGetCallState') and hasattr(ole, 'CoGetActivationState'):
    register_com(ole.CoGetCallState, ole.CoGetActivationState)


class LockInfo(native.Structure):
    _fields_ = [('name', win.WCHAR * 128), ('timeout', native.c_int64), ('alertable', win.BOOL)]


class Details(native.Union):
    _fields_ = [('lock', LockInfo), ('thread', dword * 4)]


class Node(native.Structure):
    _fields_ = [('kind', dword), ('status', dword), ('details', Details)]


KINDS = 'None CriticalSection SendMessage Mutex ALPC COM ThreadWait ProcessWait Thread COMActivation Unknown SocketIO SMBIO'.split()
STATES = 'None NoAccess Running Blocked PidOnly PidOnlyRpcss Owned NotOwned Abandoned Unknown Error'.split()


def wait_chain(tid):
    session = start_wct(0, None)
    if not session:
        return {'error': native.get_last_error()}
    try:
        nodes = (Node * 16)()
        count, cycle = dword(len(nodes)), win.BOOL()
        if not query_wct(session, 0, 7, tid, byref(count), nodes, byref(cycle)):
            return {'error': native.get_last_error()}
        chain = []
        for node in nodes[:count.value]:
            entry = {'type': KINDS[node.kind] if node.kind < len(KINDS) else node.kind,
                     'status': STATES[node.status] if node.status < len(STATES) else node.status}
            if node.kind == 8:
                entry.update(pid=node.details.thread[0], tid=node.details.thread[1])
            chain.append(entry)
        return {'cycle': bool(cycle.value), 'nodes': chain}
    finally:
        stop_wct(session)


def sample():
    window = get_window()
    if window:
        pid = dword()
        tid = get_ids(window, byref(pid))
        if tid and pid.value and get_window() == window:
            return window, pid.value, tid
    return None


def is_snip(handle):
    path = native.create_unicode_buffer(32768)
    size = dword(len(path))
    if not image_name(handle, 0, path, byref(size)):
        raise native.WinError(native.get_last_error())
    image = Path(path.value.lower())
    return (image.name == 'snippingtool.exe' and image.parent.name == 'snippingtool'
            and image.parents[1].name.startswith('microsoft.screensketch_')
            and image.parents[1].name.endswith('__8wekyb3d8bbwe')
            and image.parents[2].name == 'windowsapps')


def capture(target, path):
    window, pid, tid = target
    handle = open_process(0x0410, False, pid)
    if not handle:
        raise native.WinError(native.get_last_error())
    try:
        if not is_snip(handle) or sample() != (window, pid, tid):
            return 'target changed'
        with path.open('xb') as stream:
            if not write_dump(handle, pid, msvcrt.get_osfhandle(stream.fileno()), 0x1000, None, None, None):
                raise native.WinError(native.get_last_error())
        return path.name
    finally:
        close(handle)


def watch(output, minutes, dumps):
    start = time.monotonic()
    previous = since = start
    target = None
    active = False
    checked = False
    thresholds = (2, 10, 45)
    index = 0
    print('Watching for one Snipping Tool incident. Ctrl+C stops. Dumps:', dumps, flush=True)

    def log(event, **details):
        row = dict(time=datetime.now().astimezone().isoformat(timespec='milliseconds'),
                   event=event, sequence=get_seq(), **details)
        text = json.dumps(row, ensure_ascii=True)
        print(text, flush=True)
        with (output / 'wait.jsonl').open('a', encoding='utf-8') as stream:
            print(text, file=stream)

    while time.monotonic() - start < minutes * 60:
        current = sample()
        now = time.monotonic()
        gap = now - previous
        previous = now
        if current != target or gap > 1.5:
            if active:
                log('sampling_gap' if gap > 1.5 else 'window_changed', last_observed_s=round(now-gap-since, 3), gap_s=round(gap, 3))
                return
            target, since, checked = current, now, False
        elapsed = now - since
        if target and not checked and elapsed >= thresholds[0]:
            checked = True
            window, pid, tid = target
            name = native.create_unicode_buffer(128)
            get_class(window, name, len(name))
            handle = open_process(0x1000, False, pid)
            if handle:
                try:
                    active = is_snip(handle) and sample() == target
                except OSError as error:
                    print('Image check failed:', error, flush=True)
                finally:
                    close(handle)
            elif name.value == 'CLIPBRDWNDCLASS':
                print('Cannot verify OLE process:', native.get_last_error(), flush=True)
            if active:
                output.mkdir(parents=True, exist_ok=False)
                log('matched', pid=pid, tid=tid, hwnd=hex(window), window_class=name.value,
                    first_seen_s_ago=round(elapsed, 3), dumps=dumps)
        if active and index < len(thresholds) and elapsed >= thresholds[index]:
            mark = thresholds[index]
            index += 1
            log('snapshot', elapsed_s=round(elapsed, 3), tid=tid)
            if dumps:
                try:
                    result = capture(target, output / f'snip-{pid}-{tid}-{mark}s.dmp')
                    log('dump', result=result)
                except OSError as error:
                    log('dump_failed', error=str(error))
            if sample() == target:
                log('wait_chain', tid=tid, **wait_chain(tid))
            log('after_snapshot', same_window=sample() == target, duration_s=round(time.monotonic()-now, 3))
            previous = time.monotonic()
        time.sleep(0.2)
    if active:
        log('time_limit')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--minutes', type=int, default=480, help='monitor duration, default 480')
    parser.add_argument('--dump', action='store_true', help='also save up to three private thread minidumps')
    parser.add_argument('--self-test', action='store_true', help='query only the observer thread and exit')
    args = parser.parse_args()
    if args.minutes <= 0 or native.sizeof(pointer) != 8 or native.sizeof(Node) != 280:
        parser.error('Use 64-bit Windows Python and a positive number of minutes.')
    if args.self_test:
        print(wait_chain(kernel.GetCurrentThreadId()))
    else:
        destination = Path(os.environ['LOCALAPPDATA']) / 'SnipWait' / datetime.now().strftime('%Y%m%d-%H%M%S-%f')
        print('Only on trigger:', destination, flush=True)
        try:
            watch(destination, args.minutes, args.dump)
        except KeyboardInterrupt:
            print('Stopped.')
