NSPiOS's own changes to the game shell (git diffs against the nxnative tree that scripts/build_shell.sh puts together).
They only apply to the shell we build ourselves, that is, to games without a profile.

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
