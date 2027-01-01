NSPiOS's own changes to the game shell (git diffs against the nxnative tree that scripts/build_shell.sh puts together).
They apply to the shell we build ourselves. Every game uses it; a game with a profile can be set back to the upstream shell.

0005-shader-prep-same-options-used-first.patch
  The preparation page compiles with the same options as the game (preserveInvariance, mathMode relaxed). Without them
  the system cache did not match, and the game compiled everything a second time while loading. The first time, the
  page waits for all shaders (those already used first, "Play now" button at any time, the next start continues).
  After that the marker Library/Application Support/nspios-metal/full-<iOS> exists: finished shaders come from the cache
  within seconds, and the page never waits longer than 3 min (DM_SHADER_PREP_MAX_S). The same folder holds a clonefile
  copy of Metal's cache, which is put back before the start if the system threw it away (DM_METAL_CACHE_KEEP=0: off).

0006-async-scene-pipelines.patch
  DM_PSO_ASYNC=1 (off if not set; the switch "Don't wait for new shaders" in a game's settings):
  When the game draws something into the scene (indexed, more than 6 indices, with a colour and depth target, vertex +
  fragment only) and a shader library or pipeline is still missing for it, that is built in the background and the object
  is left out until then instead of stopping the picture. Full-screen passes, compute, transform feedback and interfaces
  wait as before: a wrong picture would otherwise stay there. Log: "DM_PSO_ASYNC: N draws left out so far".

0007-no-copies-of-targets-drawn-every-frame.patch
  After every pass the shell copies what the GPU drew back into the game's memory, for games that read or move it there. A
  large target that is drawn again in every frame is overwritten before anybody could use the copy: after 30 frames in a
  row its copies are left out (Amnesia: Collection made 72-132 MB of them per frame, Outlast 2 18-28 MB). Log: "NSPiOS:
  GPU texture storage … not copied". DM_NVN_STORE_HOT=1: copy every time, as before.
  And: when the game starts while shaders are still unprepared ("Play now"), it does not wait for them (0006) unless
  DM_PSO_ASYNC says otherwise.

0008-unreal-resolution-and-closed-events.patch
  DM_RENDER_SCALE and DM_DYNAMIC_RESOLUTION for Unreal games: the packer names the engine's resolution variables in
  dm/env.txt (DM_UE_CVARS, py/nspios_engine/ue_res.py), the host writes them whenever the game sets them back. Neither
  set: the game's own values. DM_UE_TEXTURE_POOL (megabytes for textures) also takes back the engine's other savings on
  textures (r.Streaming.MipBias, LimitPoolSizeToVRAM, ...). The log names what the game asks for ("NSPiOS: the game sets Unreal r....") and the size
  its 3D scene is drawn at ("NSPiOS: 3D scene up to frame ...").
  And: an event that is closed between a thread's wake and its reset counts as reset instead of stopping the game
  (Wwise's audio thread when the app comes back to the front).

0009-own-shader-store-and-copy-fixes.patch
  Metal's system cache keeps libraries compiled from source up to 1024 MB; after that nothing new goes in, and every later
  shader was compiled again at each start (Mimic: 20,489 shaders, about 2 GB). dm/ios/Sources/nspios_lib_store.m keeps them
  in Library/Application Support/nspios-metal/lib.data + lib.idx, found by the SHA-256 of their source, without that limit
  (it stops when less than 2 GB of storage are free). DM_LIB_STORE=0: off. The page always waits for the shaders the game
  has already drawn with; the cap of 3 min counts for the others. Once all are stored, the system's copy is dropped at the
  next start. Log: "NSPiOS: shader store: ...".
  And: a buffer-to-texture copy whose source is no longer in a memory pool (or ends at the pool's end) is made from what can
  still be read instead of being left out; new block-compressed textures start as zeros instead of undefined blocks; the
  red lines about addresses in no pool say whether the game removed the pool and when.

0010-no-waiting-for-shaders-locks-and-logs.patch
  What still stopped the picture for a moment when a game brings something new (Mimic: 0.35-2 s, and rows of 25-45 ms).
  - Shaders are compiled into the store when the game creates the program, not when the first draw needs them (two at a
    time, the newest first, with rests when the phone is warm). Only with DM_PSO_ASYNC, that is, when the game was started
    before all shaders were prepared.
  - Where a draw has to wait (full-screen passes, shadow maps, compute), everything else the rest of the submission needs
    is compiled beside it on three threads, instead of one after the other. Two threads never compile the same source.
  - Instanced, indirect and non-indexed scene draws, and the depth pass of the scene, are left out until their shaders are
    built, like the others (0006). Shadow maps still wait.
  - Submitting commands and replacing programs no longer wait for the submission lock, which the replay thread holds for a
    whole list of commands. DM_NVN_SUBMIT_LOCK=1: submitting takes it, as before.
  - The list of all resources at a memory warning (0.4 s on the replay thread) comes only with DM_NVN_MEM_CENSUS=1. The
    count of dirty pages every 10 s (0.1-0.4 s with the memory map held) is left out while the disk has room for all of
    the device's memory. Memory given back is punched out of the file in small steps.
  - The log keeps frame times, waits, CPU, memory in short, slow frames and errors. The development statistics, some of
    which walk every texture under the locks of the game, come only with DM_LOG_DETAIL=1.
  Log: "NSPiOS: waited N ms for ...", "NSPiOS: waits for the shader compiler: ..."; the long-frame lines say how long the
  game waited and which of its threads were busy.

0011-relaxed-pass-barriers.patch
  Before this, each render pass began only when all earlier GPU work was finished (Mimic: 44-60 times a frame). Now the vertex
  work of a pass runs beside the pixel work of the pass before it, as the game's own barriers allow. Taken from later upstream
  work (default there as well), host side only: no shader changes, so finished shaders stay valid.
  - DM_NVN_BARRIER: game (default) or full (as before). The switch "Relaxed GPU barriers" in the game's settings.
  - A game's "order primitives" barrier waits until a draw really reads a texture or writes in a stage before the pixels
    (DM_NVN_BARRIER_PRIM=0: at once); after passes that wrote buffers it is a full barrier as before.
  - A vertex stage that reads a target drawn earlier gets a barrier of its own; memory shared by two textures is flushed for
    all stages; passes that only clear do not use up the game's barriers; recycled memory with one user needs no flush.
  Log: "NSPiOS: draw passes up to frame ..."; the long-frame lines also give the time of residency commits and of reading
  file pages.

0012-upstream-fixes.patch
  Later upstream work, host side only (no shader changes, so finished shaders stay valid):
  - Threads: a yield keeps the thread's priority (the system's yield could park a thread for up to 10 ms while other threads
    were busy; DM_YIELD_PRI=0: as before). A lock another thread holds is polled for up to 20 us before the waiter sleeps
    (DM_LOCK_SPIN=<us>, 0: off). Sleeps below 100 us really sleep. New threads take over the floating-point mode.
  - Graphics thread: finalized textures, alias IDs and written pages are found by index instead of by walking every entry at
    each submission; buffer textures that are made and dropped each frame no longer pile up; edge pages are hashed faster;
    a clear of several layers is one pass.
  - Memory: the buffer of a memory pool is made when the GPU first needs it; no padding on new texture memory on devices with
    8 GB; dropped textures are freed one or two submissions earlier.
  - Fixes: a search that never ended with many small buffer updates; stale texture copies after more than 64 stores; textures
    read through a second pool marked at the wrong place; a view freed while the GPU still used it; a wait of the graphics
    thread behind a file write; residency commits from two threads at once.
  - Sound: played buffers go back to the game sooner, and the thread that reports them runs at the game's priority.
  - Phone: no file locks while suspended (the system ends an app that holds one); a swipe that starts beside the picture
    counts once it crosses the edge.

0013-shorter-shaders.patch
  The text of a shader is shortened on the device just before it is compiled (dm/ios/Sources/nspios_msl_opt.h); packages and the
  translation chain stay as they are, and compiled libraries of a package (games with a profile) are not touched.
  - The rounding at the end of a pixel shader carried the code of every target format for every output and chose by two words
    from a buffer. Now each pipeline gets its two words as function constants, so only the code it needs is left. GPU code of
    Unreal style test shaders (applegpu_g17p): G-buffer 8106 -> 2768 bytes, masked 5356 -> 1716, tone mapping 2510 -> 1282.
  - Rounding to a 16-bit float uses the GPU's conversion (same result for all 2^32 floats); the render scale, always 1, is a
    constant.
  - Shaders the game has drawn with are compiled again once, on the page before the game; their older libraries are given
    back to the storage. For all others the library that is already stored is used as it is.
  DM_MSL_OPT=0: as before. The switch "Older shaders" in the game's settings.
  Log: "NSPiOS: shader store: ... MB of older ones given back"; "[RED] a shortened shader does not compile" names a fallback.

0014-memory-pool-lookups.patch
  Wrong or missing objects, stripes and flicker in many games: the table that finds the memory behind an address could answer
  with another pool's memory, or with none, after a large pool had been freed or moved in the table.
  - When an entry moves, every address step that points at it follows, also those of other pools that borrowed it.
  - The sorted index by address is made anew when a large pool is freed, not only when one is added.
  - Each answer is checked once more; a wrong one is made anew and logged ("[RED] memory pool ...: the chunk noted for ...").
  Log: "[RED] index buffer is in no memory pool, draw left out" now with a count instead of once.
  Tested on a Mac against the built code (60,000 random steps): without the patch wrong answers and a crash, with it 44,495
  lookups, all right.

0015-draw-order-and-coverage.patch
  Later upstream corrections of the picture, host side only (no shader changes, so finished shaders stay valid):
  - A copy of a target that the same pass reads (depth, colour) is taken again once a pass has written that target.
  - Clears that still wait come before a later copy or clear of the same texture, not after it.
  - A draw whose vertex data is declared longer than its memory pool is drawn with the part that exists instead of left out.
  - Small buffer copies inside a pass reach the GPU before the part of the frame that uses them.
  - Copies through a second address of the same memory are noticed by the textures that lie there.
  - Texture views with too many layers are cut to the layers that exist; copies into small levels of compressed textures.
  - The per-game texture upload options also work where only a profile compiled into the shell was asked before.
  The build machines have no GPU with Metal 4, so the picture itself can only be checked on a device.

0016-pacing-waits-and-measuring.patch
  - A 30 fps game on a 120 Hz screen follows the 120 Hz display link: a late frame comes 8.3 ms later instead of 16.7 (33 without
    frame generation). The speed of the game stays. Ticks are counted by the clock, so nothing slows down when the system holds
    the screen at 60 Hz. DM_PRESENT_FINE=0: as before. The switch "Older frame timing" in the game's settings.
  - Shaders the picture would stand still for (depth-only passes such as shadows, compute) are prepared before the others: on the
    page before the game, in the background after "Play now", and when the game creates its programs. Finished ones stay valid.
  - Frame generation: the motion search and its check read each patch of the newer frame once. On an Apple GPU the search takes half
    the time and the check two thirds, about a sixth of the whole; the vectors, and with them the picture, are the same bit for bit.
  - DM_GPU_MEASURE=1 (the switch "Measure graphics", off by default): the GPU time of the picture's parts as a short table, the
    twelve that cost most, about every 40 s. Lines start with "[gpu]".
  Log: "NSPiOS: display link asked for 120 Hz: ... callbacks a second", "NSPiOS: ... shaders the picture would stand still for".

0017-oldest-system-library.patch
  Games built with the oldest system library (nnSdk 0.x, for example LEGO CITY UNDERCOVER 1.0.0) stopped before the first picture,
  when they started their first thread. Later upstream corrections, for these games only:
  - The library takes fixed address limits for threads; they are replaced by the ones that hold here.
  - It leaves out the upper address bits in requests to services; they are restored.
  - Its version number 0 no longer counts as "unknown" (graphics interface 53 instead of 55, size of the memory report, languages).
  - NSPiOS: the memory block lies where the shortened addresses cannot be mistaken for modules or threads of the host.
  Log: "sdk0 address space layout: stack allocator -> ...".
