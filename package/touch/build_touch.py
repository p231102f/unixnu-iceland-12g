# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build helper for OnePlus Pad 3 Pro (OPD2513) NT36536 SPI Touch + IOHIDDevice (26C5035r)."""
import json
import os
import shutil
import subprocess
from pathlib import Path


def build_touch_objects(
    *,
    tree: Path,
    pkg: Path,
    out: Path,
    slide: int,
    abi_sha: str,
    pure_target: int,
    sdk: str,
    triple: str,
    objcopy: str,
    compile_c,
    compile_cpp,
    assemble,
    make_late,
    object_symbols,
    object_vtable,
    discriminator,
    require,
    run,
):
    touch_dir = pkg / 'touch'
    touch_out = out / 'touch'
    touch_out.mkdir(parents=True, exist_ok=True)
    ws_root = pkg.parents[2]
    sheng_hid = ws_root / 'checkouts/UniXNU-sheng/drivers/ShengHidInput/NativeHidInput.cpp'
    geni_spi_dir = ws_root / 'checkouts/UniXNU/drivers/QcomGeniSpi'
    require(sheng_hid.is_file(), f'Missing {sheng_hid}')
    require((geni_spi_dir / 'GeniSpi.c').is_file(), f'Missing {geni_spi_dir / "GeniSpi.c"}')

    # 1. Embed OPD2513 NT36536 firmware (FW_NT36536_HUAXING.img + 0x50) in __DATA,__firmware
    fw_path = ws_root / 'inputs/touch-fw/FW_NT36536_HUAXING.img'
    require(fw_path.is_file(), f'Missing {fw_path}')
    fw_raw = fw_path.read_bytes()
    require(len(fw_raw) > 0x50 + 0x250, 'FW_NT36536_HUAXING.img too small')
    fw_bin = touch_out / 'nt36536_fw.bin'
    fw_data = fw_raw[0x50:]
    fw_bin.write_bytes(fw_data)
    fw_s = touch_out / 'iceland_touch_fw.S'
    fw_s.write_text(
        '.section __DATA,__firmware\n'
        '.p2align 3\n'
        '.globl _iceland_touch_fw\n'
        '_iceland_touch_fw:\n'
        f'.incbin "{fw_bin}"\n'
        '.p2align 2\n'
        '.globl _iceland_touch_fw_size\n'
        '_iceland_touch_fw_size:\n'
        f'.long {len(fw_data)}\n'
    )
    fw_o = touch_out / 'iceland_touch_fw.o'
    assemble(fw_s, fw_o)

    # 2. Compile QcomGeniSpi (PIO/FIFO), IcelandNvtProtocol, IcelandTouchProbe, IcelandHidProbe
    inc_flags = ('-I', str(touch_dir), '-I', str(geni_spi_dir))
    geni_o = touch_out / 'GeniSpi.o'
    nvt_o = touch_out / 'IcelandNvtProtocol.o'
    probe_o = touch_out / 'IcelandTouchProbe.o'
    hid_probe_o = touch_out / 'IcelandHidProbe.o'
    compile_c(geni_spi_dir / 'GeniSpi.c', geni_o, inc_flags)
    compile_c(touch_dir / 'IcelandNvtProtocol.c', nvt_o, inc_flags)
    compile_cpp(touch_dir / 'IcelandTouchProbe.cpp', probe_o, inc_flags)
    compile_cpp(touch_dir / 'IcelandHidProbe.cpp', hid_probe_o, inc_flags)

    # 3. Compile NativeHidInput.cpp against pinned IOHIDFamily headers + bind against hid-device-26C5035r.json
    hid_abi_path = pkg / 'hid-device-26C5035r.json'
    hid_abi = json.loads(hid_abi_path.read_text())
    require(hid_abi['kernelcache_sha256'] == abi_sha, 'hid-device-26C5035r.json kernelcache mismatch')
    hid_slots = [(int(t, 16), int(d, 16)) for t, d in hid_abi['slots']]
    hid_pure = {i for i, (t, _) in enumerate(hid_slots) if t == pure_target}

    iohid_src = (tree / 'refer/IOHIDFamily').resolve()
    require((iohid_src / 'IOHIDFamily/IOHIDDevice.h').is_file(), f'Missing IOHIDFamily at {iohid_src}')
    hid_inc = touch_out / 'include'
    for src_sub, dst_sub in (
        (iohid_src / 'IOHIDFamily', 'IOKit/hid'),
        (iohid_src / 'IOHIDSystem/IOKit/hidsystem', 'IOKit/hidsystem'),
    ):
        dst = hid_inc / dst_sub
        dst.mkdir(parents=True, exist_ok=True)
        for h in sorted(src_sub.glob('*.h')):
            target_h = dst / h.name
            if not target_h.exists():
                shutil.copyfile(h, target_h)
    # Exact official compile recipe from core scripts/build-sheng-source-drivers.py + prepare-storage-headers.py
    # (verified on UniXNU-sheng macOS: public IOHIDFamily headers first, SDK Kernel.framework via -idirafter,
    # TargetConditionals.h from macOS SDK without TARGET_OS_OSX override, NO usr/include on search path).
    macos_sdk = Path(subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip())
    tc_sdk_hdr = macos_sdk / 'usr/include/TargetConditionals.h'
    require(tc_sdk_hdr.is_file(), f'Missing SDK TargetConditionals.h: {tc_sdk_hdr}')
    shutil.copyfile(tc_sdk_hdr, hid_inc / 'TargetConditionals.h')

    sdk_kernel = macos_sdk / 'System/Library/Frameworks/Kernel.framework/Versions/A/Headers'
    require(sdk_kernel.is_dir(), f'Missing SDK Kernel.framework headers: {sdk_kernel}')
    includes = ['-I', str(hid_inc), '-idirafter', str(sdk_kernel)]

    recipe_path = tree / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/iokit/DEVELOPMENT/IOPlatformExpert.cpo.json'
    record = json.loads(recipe_path.read_text().strip().rstrip(','))
    arguments = record['arguments']
    command = [arguments[0], *includes]
    index = 1
    replaced = False
    while index < len(arguments):
        value = arguments[index]
        if value == record['file']:
            command.append(str(sheng_hid))
            replaced = True
        elif value == '-o':
            command.extend(['-o', str(touch_out / 'NativeHidInput.o')])
            index += 1
        elif value in ('-MF', '-MT', '-MQ', '-MJ'):
            index += 1
        elif value in ('-MD', '-MMD', '-MP'):
            pass
        elif value == '-Xclang' and arguments[index + 1].startswith('-W'):
            index += 1
        elif not value.startswith('-W'):
            command.append(value)
        index += 1
    require(replaced, 'Kernel compilation record lacks source file argument')
    command += ['-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter', '-Wno-c99-designator',
                '-Wno-reorder-init-list', '-Wno-deprecated-enum-enum-conversion', '-Wno-unnecessary-virtual-specifier',
                '-Wno-unknown-warning-option', '-mgeneral-regs-only']
    command += ['-I', str(tree / '.cache/xnu-work/osfmk'), '-DNATIVE_HID_SOURCE_API=1']
    hid_obj = touch_out / 'NativeHidInput.o'
    run(command, cwd=record['directory'])
    hid_bindings = {n: int(v, 16) + slide for n, v in hid_abi['bindings'].items()}
    by_div = {}
    for i, (_, d) in enumerate(hid_slots):
        by_div.setdefault(d, []).append(i)
    slot_of = {}
    all_vtables = []
    all_undef = set()
    for obj_p in (hid_obj,):
        raw = obj_p.read_bytes()
        found = object_symbols(raw)
        vtables = [n for n, _, k in found if n.startswith('__ZTV') and k != 1 and '9MetaClassE' not in n]
        for vt_name in vtables:
            all_vtables.append((vt_name, raw, found))
            for i, entry in enumerate(object_vtable(raw, found, vt_name, len(hid_slots))):
                if entry and '11IOHIDDevice' in entry[0]:
                    require(slot_of.setdefault(entry[0], i) == i, f'{entry[0]}: slot mismatch')
        all_undef |= {n for n, _, k in found if k == 1 and '11IOHIDDevice' in n}
    for name in sorted(all_undef - set(hid_bindings)):
        if name in slot_of:
            slot = slot_of[name]
        else:
            matches = by_div.get(discriminator(name[1:]), [])
            require(len(matches) == 1, f'{name}: expected 1 IOHIDDevice slot by discriminator')
            slot = matches[0]
        require(slot not in hid_pure, f'{name}: abstract IOHIDDevice slot')
        hid_bindings[name] = hid_slots[slot][0] + slide
    for vt_name, raw, found in all_vtables:
        entries = object_vtable(raw, found, vt_name, len(hid_slots))
        require(all(entries), f'{vt_name}: expected {len(hid_slots)} IOHIDDevice slots')
        for i, (name, word) in enumerate(entries):
            require((word >> 63) and ((word >> 48) & 1) and ((word >> 49) & 3) == 0 and ((word >> 32) & 0xffff) == hid_slots[i][1],
                    f'{vt_name} slot {i} ({name}) diversity mismatch')
            if '11IOHIDDevice' in name:
                require(hid_bindings.get(name) == hid_slots[i][0] + slide, f'{vt_name} slot {i} ({name}) address mismatch')

    HID_DATA = {'__ZN11IOHIDDevice10gMetaClassE', '__ZTV11IOHIDDevice'}
    hid_text, hid_addrs = '.text\n.p2align 2\n', ''
    for name, va in sorted(hid_bindings.items()):
        if name in HID_DATA:
            hid_addrs += f'.globl {name}\n.set {name}, {va:#x}\n'
        else:
            hid_addrs += f'.globl {name}.original\n.set {name}.original, {va:#x}\n'
            hid_text += f'.globl {name}\n{name}:\n bti c\n b {name}.original\n'
    (touch_out / 'hid-bindings.S').write_text(hid_text)
    (touch_out / 'hid-addresses.S').write_text(hid_addrs)
    assemble(touch_out / 'hid-bindings.S', touch_out / 'hid-bindings.o')
    assemble(touch_out / 'hid-addresses.S', touch_out / 'hid-addresses.o')
    hid_late = touch_out / 'NativeHidInput.late.o'
    make_late(objcopy, hid_obj, hid_late, 'NativeHidInput.cpp')

    print(f'SUCCESS IcelandTouch+IOHIDDevice (26C5035r): {len(all_vtables)} HID vtables, {len(hid_bindings)} IOHIDDevice bindings, NT36536 FW {len(fw_data)} B')
    return [
        fw_o, geni_o, nvt_o, probe_o,
        hid_late, touch_out / 'hid-bindings.o', touch_out / 'hid-addresses.o', hid_probe_o,
    ]
