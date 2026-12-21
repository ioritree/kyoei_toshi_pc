#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Per-game launch settings for run.py.

`defaults` apply unless the variable is already set; `forced` always apply (they are what the
port was tested with). `native_modules` are the game's own sce_module libraries linked into the
image after libc and Fios2 (link_modules.py). Render resolution is a code patch in the probe for
each game (src/unicorn_render_scale.h).
"""

PROFILES = {
    'CUSA36381': {  # Unicorn Overlord
        # The bundled PSN libraries run natively: their C++ toolkit then reaches the runtime only
        # through the PSN C APIs, which answer as signed out.
        'native_modules': ('libSceNpToolkit2.prx', 'libSceNpCppWebApi.prx', 'libSceJobManager.prx'),
    },
    'CUSA03562': {  # City Shrouded in Shadow (巨影都市, Japan)
        # NpToolkit2 (SDK 4.5) as for Unicorn Overlord; libSceSecure.prx comes from module/prx/.
        'native_modules': ('libSceNpToolkit2.prx', 'libSceSecure.prx'),
        # One per stage, loaded and unloaded by the game; all export the same function.
        'stage_modules': 'module/MasterORBIS/*/StageModule.prx',
        # The game reads GPU results back on the CPU: a previous frame's copy (the port's
        # default for Unicorn Overlord) left NULL entries in an NPC list during the prologue
        # cutscenes (faults at 0x23c53b), a menu background black and a blur on screen.
        # Render targets written back for the CPU: the free-movement depth of field focuses
        # from one (everything stayed blurred), and the menu background (black). 2: only images
        # of 8x8 or less (both still right, owner 2026-10-22); 1 also wrote back every linear
        # image, which could land late on memory the game had reused. The save icons were right
        # only with 1 (the game reads a small linear target on the CPU); 3 adds linear images
        # up to 256x256 to 2. (The "reused memory" was the guest cond race, fixed since.)
        'forced': {'VW_DEFERRED_READBACK': '0', 'VW_STALE_READBACK': '0', 'VW_READBACK_LINEAR': '3'},
        # A Japanese release: its menus confirm with circle. Its save list is the system dialog
        # (the port draws it, vw_overlay.cpp), which follows the system's confirm button.
        # 60 FPS since the guest cond fix; the game's thread priorities and core pinning applied
        # as the PS4 schedules them (kyoei.bat sets the same).
        'defaults': {'VW_ENTER_BUTTON': 'circle', 'VW_FPS_LIMIT': '60', 'VW_PS4_SCHEDULING': '1'},
        # Uses addresses of the known eboot.bin: only set for that build (run.py).
        # R1 + d-pad up opens the game's own stage select (src/runtime_stage_select.c).
        'build_features': {'VW_STAGE_SELECT': '1'},
    },
}


def profile(title_id):
    return PROFILES.get(title_id or '', {})


def build_features(title_id):
    """Defaults that need the eboot.bin build the port's patches were checked against."""
    return profile(title_id).get('build_features', {})


def apply(title_id, env):
    """Sets the profile's variables in `env` (a dict, e.g. os.environ)."""
    p = profile(title_id)
    for key, value in p.get('defaults', {}).items():
        env.setdefault(key, value)
    env.update(p.get('forced', {}))


# GCN 3-5 under RADV (Polaris, Vega and their APUs): HiZ depth compression shows black halos
# and missing geometry; RADV_DEBUG=nohiz avoids it at some cost (found by bbport, its #54, #99).
NOHIZ_CHIPS = ('TONGA', 'ICELAND', 'CARRIZO', 'FIJI', 'STONEY', 'POLARIS', 'VEGA', 'RAVEN', 'RENOIR')


def radv_nohiz(env, device_name):
    """RADV_DEBUG=nohiz for the game's GPU when it needs it, unless RADV_DEBUG is the user's or
    VW_AUTO_NOHIZ=0. Returns whether it was set."""
    if env.get('VW_AUTO_NOHIZ', '1') == '0' or env.get('RADV_DEBUG'):
        return False
    if any(f'(RADV {chip}' in (device_name or '') for chip in NOHIZ_CHIPS):
        env['RADV_DEBUG'] = 'nohiz'
        return True
    return False


def device_name(probe):
    """The game's GPU name from vwport --gpu-device, or ''."""
    import subprocess
    try:
        out = subprocess.run([str(probe), '--gpu-device'], capture_output=True, text=True,
                             timeout=20, creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0)).stdout
    except (OSError, subprocess.SubprocessError):
        return ''
    return out.strip().partition('\t')[2]
